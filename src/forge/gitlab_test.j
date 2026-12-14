# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for the GitLab forge. Run with:
#
#     jennifer test src/forge/gitlab_test.j
#
# The tests focus on encoded project ids and numeric access levels.

use testing;
use json;
use httpd;
use task;
use strings;
use convert;

func cfg() {
    return forge.Config{
        name: "gitlab",
        baseUrl: "",
        apiToken: "",
        host: "",
        trace: outbound.none()
    };
}

func doc(text as string) {
    return json.decode($text);
}

func testHandlesTheHostedInstance() {
    testing.assertTrue(handlesUrl(cfg(), "https://gitlab.com/group/project.git"));
    testing.assertFalse(handlesUrl(cfg(), "https://github.com/acme/deck.git"));
}

func testProjectIdEncodesNestedGroups() {
    # GitLab addresses a project by its URL-encoded path
    testing.assertEqual(
        projectId("https://gitlab.com/group/sub/project.git"),
        "group%2Fsub%2Fproject");
}

func testProjectIdHandlesTheFlatCase() {
    testing.assertEqual(projectId("https://gitlab.com/acme/deck.git"), "acme%2Fdeck");
}

func testDeveloperMayPush() {
    def body as string init '{"permissions":{"project_access":{"access_level":30}}}';
    def p as forge.Permission init permissionFrom(doc($body));
    testing.assertTrue($p.known);
    testing.assertTrue($p.push);
}

func testReporterMayNot() {
    # 20 is reporter, below the developer threshold
    def body as string init '{"permissions":{"project_access":{"access_level":20}}}';
    def p as forge.Permission init permissionFrom(doc($body));
    testing.assertTrue($p.known);
    testing.assertFalse($p.push);
    testing.assertContains($p.reason, "below developer");
}

func testInheritedGroupAccessCounts() {
    # group membership alone may grant push
    def body as string init '{"permissions":{"project_access":null,' +
        '"group_access":{"access_level":40}}}';
    def p as forge.Permission init permissionFrom(doc($body));
    testing.assertTrue($p.push);
}

func testTheHigherOfTheTwoDecides() {
    def body as string init '{"permissions":{"project_access":{"access_level":10},' +
        '"group_access":{"access_level":30}}}';
    def p as forge.Permission init permissionFrom(doc($body));
    testing.assertTrue($p.push);
}

func testNoMembershipIsARefusal() {
    def p as forge.Permission init permissionFrom(doc('{"permissions":{}}'));
    testing.assertTrue($p.known);
    testing.assertFalse($p.push);
}

func testAMissingPermissionsBlockIsUnknown() {
    def p as forge.Permission init permissionFrom(doc('{"id":7}'));
    testing.assertFalse($p.known);
}

func testRepoUsesTheNamespaceAsOwner() {
    def body as string init '{"id":42,"path":"project",' +
        '"namespace":{"id":9,"full_path":"group/sub"}}';
    def r as forge.Repo init repoFrom(doc($body));
    testing.assertEqual($r.id, "42");
    testing.assertEqual($r.ownerId, "9");
    testing.assertEqual($r.owner, "group/sub");
    testing.assertEqual($r.name, "project");
}

func testTagCommitIsTheCommitIdOnly() {
    testing.assertEqual(tagCommitFrom(doc('{"commit":{"id":"abc"},"target":"xyz"}')), "abc");
    # `target` is the tag object's: never a pin
    testing.assertEqual(tagCommitFrom(doc('{"target":"xyz"}')), "");
    testing.assertEqual(tagCommitFrom(doc('{"target":"xyz","commit":null}')), "");
}

# --- the service-account route (12.5) -----------------------------------------

func testAUserIsFoundByExactUsername() {
    def users as json.Value init doc('[{"id": 7, "username": "alice2"},' +
        '{"id": 9, "username": "Alice"}]');
    testing.assertEqual(userIdFrom($users, "alice"), "9");
    testing.assertEqual(userIdFrom($users, "ali"), "");
    testing.assertEqual(userIdFrom(doc('{"message": "403 Forbidden"}'), "alice"), "");
}

func testDeveloperAccessMayPush() {
    def body as string init '{"id": 9, "access_level": 30, "state": "active"}';
    def p as forge.Permission init memberPermissionFrom(doc($body));
    testing.assertTrue($p.push);
}

func testReporterAccessMayNot() {
    def body as string init '{"id": 9, "access_level": 20, "state": "active"}';
    def p as forge.Permission init memberPermissionFrom(doc($body));
    testing.assertTrue($p.known);
    testing.assertFalse($p.push);
}

func testABlockedMembershipGrantsNothing() {
    def body as string init '{"id": 9, "access_level": 50, "state": "blocked"}';
    def p as forge.Permission init memberPermissionFrom(doc($body));
    testing.assertFalse($p.push);
}

func testAMembershipWithoutALevelIsUnknown() {
    testing.assertFalse(memberPermissionFrom(doc('{"id": 9}')).known);
}

func testAFileIsAskedAboutAsOneSegment() {
    # one escaped path segment, and the commit as the ref so a moved branch cannot
    # change the answer
    testing.assertEqual(
        filePath("https://gitlab.com/acme/tool", "c0ffee", "src/tool.j"),
        "/projects/acme%2Ftool/repository/files/src%2Ftool.j?ref=c0ffee");
}

func testPermissionNeverAsksWithTheRegistrysOwnToken() {
    # an empty caller token must not fall back to the service token, which would
    # report the registry's push access as the caller's; answered before any request
    def c as forge.Config init cfg();
    $c.apiToken = "service-token";
    def p as forge.Permission init permission($c, "https://github.com/acme/deck", "");
    testing.assertFalse($p.known);
    testing.assertFalse($p.push);
    testing.assertContains($p.reason, "caller credential");
}

# --- tag resolution against a mock forge, on loopback (H6) ---------------------

# serveUntilShut answers every request until the server shuts down: the first
# `[suffix, status, body]` whose suffix ends the path, else 404. Returns how many
# requests it served.
func serveUntilShut(srv as httpd.Server, answers as list of list of string) {
    def served as int init 0;
    while (true) { # lint-disable: L105
        def req as httpd.Request;
        try {
            $req = httpd.accept($srv);
        } catch (err) {
            return $served;
        }
        $served = $served + 1;
        httpd.setHeader($req, "Content-Type", "application/json");
        def status as int init 404;
        def body as string init '{"message":"Not Found"}';
        for (def a in $answers) {
            if (strings.endsWith(httpd.path($req), $a[0])) {
                $status = convert.toInt($a[1]);
                $body = $a[2];
                break;
            }
        }
        httpd.respond($req, $status, $body);
    }
    return $served;
}

# Tag resolution's outcome against a mock: the commit, or the error's kind and
# status, and how many requests it made.
def struct Resolved {
    commit as string,
    kind as string,
    status as int,
    step as string,
    calls as int
};

func resolvedBy(answers as list of list of string) {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def server as task of int init spawn {
        return serveUntilShut($srv, $answers);
    };
    def c as forge.Config init cfg();
    $c.baseUrl = "http://" + httpd.address($srv);
    def out as Resolved init Resolved{commit: "", kind: "", status: 0, step: "", calls: 0};
    try {
        $out.commit = resolveTag($c, "https://gitlab.com/acme/tool", "v1.0.0");
    } catch (e) {
        $out.kind = $e.kind;
        if ($e.kind == "forge" or $e.kind == forge.ABSENT) {
            $out.status = $e.status;
            $out.step = $e.step;
        }
    }
    httpd.shutdown($srv);
    $out.calls = task.wait($server);
    return $out;
}

def const TAG_OBJECT as string init "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
def const COMMIT as string init "cccccccccccccccccccccccccccccccccccccccc";

func testATagIsItsDereferencedCommit() {
    def r as Resolved init resolvedBy([
        [
            "/repository/tags/v1.0.0",
            "200",
            '{"name":"v1.0.0","target":"' + TAG_OBJECT + '","commit":{"id":"' + COMMIT + '"}}'
        ]
    ]);
    testing.assertEqual($r.commit, COMMIT);
}

func testATagOfATreeIsRefused() {
    # GitLab leaves `commit` null for a tag of a tree; `target` was taken as the pin
    def r as Resolved init resolvedBy([
        [
            "/repository/tags/v1.0.0",
            "200",
            '{"name":"v1.0.0","target":"' + TAG_OBJECT + '","commit":null}'
        ]
    ]);
    testing.assertEqual($r.commit, "");
    testing.assertEqual($r.kind, forge.NOT_COMMIT);
}

# permissionOutcome is what the two permission checks make of a forge that
# answers every request with `status`: "answered" or the error's kind.
func permissionOutcome(status as string) {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def server as task of int init spawn {
        return serveUntilShut($srv, [["", $status, '{"message":"Server Error"}']]);
    };
    def c as forge.Config init cfg();
    $c.baseUrl = "http://" + httpd.address($srv);
    $c.apiToken = "service-token";
    def out as list of string init [];
    try {
        permission($c, "https://git.corp.test/acme/tool", "caller-token");
        $out[] = "answered";
    } catch (e) {
        $out[] = $e.kind;
    }
    try {
        permissionFor($c, "https://git.corp.test/acme/tool", "alice");
        $out[] = "answered";
    } catch (e) {
        $out[] = $e.kind;
    }
    httpd.shutdown($srv);
    task.wait($server);
    return $out;
}

func testAFailingForgeIsNotAPermissionAnswer() {
    # M4a: a 5xx throws (the publish answers 503); a 404 is still an answer
    testing.assertEqual(permissionOutcome("503"), ["forge", "forge"]);
    testing.assertEqual(permissionOutcome("404"), ["answered", "answered"]);
}

func testATagTheForgeDoesNotHaveReportsTheStep() {
    # publishview words "push it there first" by the step, never the message
    def r as Resolved init resolvedBy([]);
    testing.assertEqual($r.kind, forge.ABSENT);
    testing.assertEqual($r.status, 404);
    testing.assertEqual($r.step, forge.TAG_UNRESOLVED);
    def failed as Resolved init resolvedBy([
        ["/repository/tags/v1.0.0", "500", '{"message":"Server Error"}']
    ]);
    testing.assertEqual($failed.kind, "forge");
    testing.assertEqual($failed.step, forge.TAG_UNRESOLVED);
}
