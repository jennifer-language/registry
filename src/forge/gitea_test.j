# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for the Gitea / Forgejo forge. Run with:
#
#     jennifer test src/forge/gitea_test.j

use testing;
use json;
use httpd;
use task;
use strings;
use convert;

func cfg() {
    return forge.Config{
        name: "gitea",
        baseUrl: "https://git.corp.test",
        apiToken: "",
        host: "git.corp.test",
        trace: outbound.none()
    };
}

func doc(text as string) {
    return json.decode($text);
}

func testHandlesOnlyItsConfiguredHost() {
    testing.assertTrue(handlesUrl(cfg(), "https://git.corp.test/acme/deck.git"));
    testing.assertFalse(handlesUrl(cfg(), "https://github.com/acme/deck.git"));
}

func testAnInstanceWithNoHostClaimsNothing() {
    # an unset host must not answer for a stranger's server
    def blank as forge.Config init forge.Config{
        name: "gitea",
        baseUrl: "https://git.corp.test",
        apiToken: "",
        host: "",
        trace: outbound.none()
    };
    testing.assertFalse(handlesUrl($blank, "https://git.corp.test/acme/deck.git"));
}

func testPermissionMirrorsGithubsShape() {
    testing.assertTrue(permissionFrom(doc('{"permissions":{"push":true}}')).push);
    def no as forge.Permission init permissionFrom(doc('{"permissions":{"push":false}}'));
    testing.assertTrue($no.known);
    testing.assertFalse($no.push);
    testing.assertFalse(permissionFrom(doc('{}')).known);
}

func testTagIsAlreadyDereferenced() {
    # Gitea nests the commit in the tag, so an annotated tag needs no second call
    testing.assertEqual(tagCommitFrom(doc('{"commit":{"sha":"deadbeef"}}')), "deadbeef");
}

func testATagWithoutItsCommitNamesNone() {
    # `id` is the tag object's: never a pin
    testing.assertEqual(tagCommitFrom(doc('{"id":"cafe"}')), "");
    testing.assertEqual(tagCommitFrom(doc('{"id":"cafe","commit":null}')), "");
    testing.assertEqual(tagCommitFrom(doc('{}')), "");
}

func testRepoCarriesTheIds() {
    def body as string init '{"id":7,"name":"deck","owner":{"id":3,"login":"acme"}}';
    def r as forge.Repo init repoFrom(doc($body));
    testing.assertEqual($r.id, "7");
    testing.assertEqual($r.ownerId, "3");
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
        $out.commit = resolveTag($c, "https://git.corp.test/acme/tool", "v1.0.0");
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

func testATagIsItsNestedCommit() {
    def r as Resolved init resolvedBy([
        [
            "/repos/acme/tool/tags/v1.0.0",
            "200",
            '{"name":"v1.0.0","id":"' + TAG_OBJECT + '","commit":{"sha":"' + COMMIT + '"}}'
        ]
    ]);
    testing.assertEqual($r.commit, COMMIT);
}

func testATagWithoutACommitIsRefused() {
    # 2026-12-06: the tag object's `id` was recorded as the pin
    def r as Resolved init resolvedBy([
        ["/repos/acme/tool/tags/v1.0.0", "200", '{"name":"v1.0.0","id":"' + TAG_OBJECT + '"}']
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
        ["/repos/acme/tool/tags/v1.0.0", "500", '{"message":"Server Error"}']
    ]);
    testing.assertEqual($failed.kind, "forge");
    testing.assertEqual($failed.step, forge.TAG_UNRESOLVED);
}
