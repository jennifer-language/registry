# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for trustpub.j. Run with:
#
#     jennifer test src/trustpub_test.j
#
# Weighted toward refusals: every check in `check` has a test showing the
# refusal when its condition fails.

use testing;
use json;
use crypto;
use encoding;
use convert;
use strings;
use time;
use httpd;
use task;

# The registry's audience: the origin of its url (`config.trustpubAudienceOf`).
def const AUD as string init "https://registry.example";
def const ISS as string init "https://token.actions.githubusercontent.com";
def const REPO_ID as string init "123456789";
def const WORKFLOW as string init "acme/deck-routeros/.github/workflows/publish.yml";

# A binding as `deckadmin trust` would record it.
func binding() {
    return Binding{
        provider: GITHUB,
        repositoryId: REPO_ID,
        repository: "acme/deck-routeros",
        workflow: WORKFLOW,
        refPattern: "refs/tags/*",
        deck: "@acme/routeros",
        pending: false,
        createdAt: "1700000000",
        creatorProvider: "",
        creatorSubject: "",
        creatorLogin: "",
        creatorRole: ""
    };
}

func testOnlyAPendingBindingExpires() {
    def b as Binding init binding();
    def late as int init 1700000000 + PENDING_TTL_SECONDS + 1;
    testing.assertFalse(pendingExpired($b, $late));
    $b.pending = true;
    testing.assertFalse(pendingExpired($b, 1700000000 + PENDING_TTL_SECONDS));
    testing.assertTrue(pendingExpired($b, $late));
}

func testAnUnreadableTimestampReadsAsExpired() {
    # a hand-edited record must not throw on every publish, nor pass as fresh
    def b as Binding init binding();
    $b.pending = true;
    $b.createdAt = "yesterday";
    testing.assertTrue(pendingExpired($b, 1700000000));
}

func testAnAudienceListMatchesOnAnyValue() {
    def doc as json.Value init json.remove(token(), "/aud");
    $doc = json.set($doc, "/aud", json.decode('["some-other-service", "' + AUD + '"]'));
    def c as Claims init claimsFrom(GITHUB, $doc);
    testing.assertEqual(len($c.audiences), 2);
    testing.assertTrue(check(binding(), $c, AUD, GITHUB_ISSUER).allowed);
    def other as Claims init claimsFrom(GITHUB, json.set($doc, "/aud", json.decode('["x", "y"]')));
    testing.assertFalse(check(binding(), $other, AUD, GITHUB_ISSUER).allowed);
    def none as Claims init claimsFrom(GITHUB, json.set($doc, "/aud", 42));
    testing.assertEqual(len($none.audiences), 0);
    testing.assertFalse(check(binding(), $none, AUD, GITHUB_ISSUER).allowed);
}

# A token GitHub Actions would mint for a tag build of that repository.
func token() {
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/iss", ISS);
    $doc = json.set($doc, "/aud", AUD);
    $doc = json.set($doc, "/repository_id", REPO_ID);
    $doc = json.set($doc, "/repository", "acme/deck-routeros");
    $doc = json.set($doc, "/job_workflow_ref", WORKFLOW + "@refs/tags/v0.1.0");
    $doc = json.set($doc, "/ref", "refs/tags/v0.1.0");
    return $doc;
}

func claims() {
    return claimsFrom(GITHUB, token());
}

func allowed(c as Claims) {
    return check(binding(), $c, AUD, ISS).allowed;
}

# --- the happy path -----------------------------------------------------------

func testAMatchingBuildIsAuthorised() {
    def v as Verdict init check(binding(), claims(), AUD, ISS);
    testing.assertTrue($v.allowed);
    testing.assertContains($v.reason, "acme/deck-routeros");
}

func testClaimsAreLiftedFromTheGithubShape() {
    def c as Claims init claims();
    testing.assertEqual($c.repositoryId, REPO_ID);
    testing.assertEqual($c.repository, "acme/deck-routeros");
    testing.assertEqual($c.ref, "refs/tags/v0.1.0");
    # the ref suffix is stripped, or every binding would name one tag
    testing.assertEqual($c.workflow, WORKFLOW);
}

func testANumericRepositoryIdIsReadAsText() {
    # the binding stores text; comparing 42 to "42" would never match
    def doc as json.Value init json.set(token(), "/repository_id", 123456789);
    testing.assertEqual(claimsFrom(GITHUB, $doc).repositoryId, REPO_ID);
}

# --- what must be refused -----------------------------------------------------

func testATokenForAnotherAudienceIsRefused() {
    # replay: a token minted for another service must not work here
    def c as Claims init claimsFrom(GITHUB, json.set(token(), "/aud", "some-other-service"));
    def v as Verdict init check(binding(), $c, AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "audience");
}

func testATokenForADifferentRegistryIsRefused() {
    # a valid token from the same issuer, for somebody else
    def c as Claims init claimsFrom(GITHUB, json.set(token(), "/aud", "registry.other.example"));
    testing.assertFalse(allowed($c));
}

func testAnotherSpellingOfThisRegistryIsRefused() {
    # the audience is compared exactly: a bare hostname, a trailing slash, a
    # path, or other case is a token minted for another audience
    for (def aud in [
        "registry.example",
        "https://registry.example/",
        "https://registry.example/v1",
        "https://Registry.example",
        "https://registry.example:443"
    ]) {
        testing.assertFalse(allowed(claimsFrom(GITHUB, json.set(token(), "/aud", $aud))));
    }
    testing.assertTrue(allowed(claims()));
}

func testAnUnconfiguredAudienceRefusesEverything() {
    # a missing audience must not read as "accept any"
    def v as Verdict init check(binding(), claims(), "", ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "no trusted-publishing audience");
}

func testAnUnconfiguredIssuerRefusesEverything() {
    def v as Verdict init check(binding(), claims(), AUD, "");
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "no issuer");
}

func testATokenFromAnotherIssuerIsRefused() {
    # a self-hosted Gitea signing its own tokens is not github.com
    def c as Claims init claimsFrom(GITHUB, json.set(token(), "/iss", "https://ci.evil.example"));
    testing.assertFalse(allowed($c));
}

func testAnotherRepositoryIsRefused() {
    def c as Claims init claimsFrom(GITHUB, json.set(token(), "/repository_id", "999"));
    def v as Verdict init check(binding(), $c, AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "not the one bound");
}

func testARenamedRepositoryStillPublishes() {
    # keyed on the id: the path changed, the project did not
    def doc as json.Value init json.set(token(), "/repository", "acme/deck-routeros-ng");
    $doc = json.set(
        $doc,
        "/job_workflow_ref",
        "acme/deck-routeros-ng/.github/workflows/publish.yml@refs/tags/v0.2.0");
    def b as Binding init binding();
    # the workflow claim carries the path, so a rename breaks a pinned workflow
    $b.workflow = "acme/deck-routeros-ng/.github/workflows/publish.yml";
    testing.assertTrue(check($b, claimsFrom(GITHUB, $doc), AUD, ISS).allowed);
}

func testWhoeverTakesTheFreedPathDoesNotInheritTheBinding() {
    # somebody registers the released path on a new repository, with a new id
    def doc as json.Value init json.set(token(), "/repository_id", "777777");
    testing.assertFalse(allowed(claimsFrom(GITHUB, $doc)));
}

func testAnEmptyRepositoryIdNeverMatches() {
    # an absent claim and an unconfigured binding must not authorise each other
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/iss", ISS);
    $doc = json.set($doc, "/aud", AUD);
    $doc = json.set($doc, "/ref", "refs/tags/v1");
    def v as Verdict init check(binding(), claimsFrom(GITHUB, $doc), AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "no repository id");

    def blank as Binding init binding();
    $blank.repositoryId = "";
    testing.assertFalse(check($blank, claims(), AUD, ISS).allowed);
}

func testAnotherWorkflowInTheSameRepositoryIsRefused() {
    # a pull-request workflow in the same repository must not publish
    def doc as json.Value init json.set(
        token(),
        "/job_workflow_ref",
        "acme/deck-routeros/.github/workflows/pr.yml@refs/heads/main");
    def v as Verdict init check(binding(), claimsFrom(GITHUB, $doc), AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "workflow");
}

func testABranchBuildIsRefusedWhenTheBindingWantsTags() {
    def doc as json.Value init json.set(token(), "/ref", "refs/heads/main");
    def v as Verdict init check(binding(), claimsFrom(GITHUB, $doc), AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "does not match");
}

func testAProviderMismatchIsRefused() {
    def b as Binding init binding();
    $b.provider = GITLAB;
    testing.assertFalse(check($b, claims(), AUD, ISS).allowed);
}

func testAnUnknownProviderIsRefused() {
    def c as Claims init claimsFrom("jenkins", token());
    def v as Verdict init check(binding(), $c, AUD, ISS);
    testing.assertFalse($v.allowed);
    testing.assertContains($v.reason, "unknown CI provider");
}

# --- ref patterns -------------------------------------------------------------

func testRefPatterns() {
    testing.assertTrue(refMatches("refs/tags/v1.0.0", "refs/tags/v1.0.0"));
    testing.assertFalse(refMatches("refs/tags/v1.0.0", "refs/tags/v1.0.1"));
    testing.assertTrue(refMatches("refs/tags/*", "refs/tags/v1.0.0"));
    testing.assertFalse(refMatches("refs/tags/*", "refs/heads/main"));
    testing.assertTrue(refMatches("*", "anything"));
    # an empty pattern is the permissive default a binding should narrow
    testing.assertTrue(refMatches("", "refs/heads/main"));
}

func testAPatternIsAFullRefWithAtMostATrailingStar() {
    for (def ok in ["refs/tags/*", "refs/tags/v1.0.0", "refs/heads/release/*"]) {
        testing.assertEqual(refPatternProblem($ok), "");
    }
    for (def bad in ["", "*", "v*", "tags/*", "refs/tags/*foo", "refs/*/v1", "refs/tags/**"]) {
        testing.assertFalse(refPatternProblem($bad) == "");
    }
}

func testAPrefixPatternDoesNotMatchASiblingPrefix() {
    # refs/tags/v1* must not admit refs/tags/v2
    testing.assertTrue(refMatches("refs/tags/v1*", "refs/tags/v1.5.0"));
    testing.assertFalse(refMatches("refs/tags/v1*", "refs/tags/v2.0.0"));
}

# --- other providers ----------------------------------------------------------

func testGitlabClaimNames() {
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/iss", "https://gitlab.example");
    $doc = json.set($doc, "/aud", AUD);
    $doc = json.set($doc, "/project_id", "42");
    $doc = json.set($doc, "/project_path", "acme/routeros");
    $doc = json.set($doc, "/workflow_ref", "acme/routeros//.gitlab-ci.yml@refs/tags/v1");
    $doc = json.set($doc, "/ref", "refs/tags/v1");
    def c as Claims init claimsFrom(GITLAB, $doc);
    testing.assertEqual($c.repositoryId, "42");
    testing.assertEqual($c.repository, "acme/routeros");
}

func testGiteaNamesTheWorkflowPlainly() {
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/repository_id", "7");
    $doc = json.set($doc, "/workflow", "publish.yml");
    testing.assertEqual(claimsFrom(GITEA, $doc).workflow, "publish.yml");
}

func testASelfHostedIssuerMustBeConfigured() {
    # an unset self-hosted issuer must refuse rather than accept any instance
    testing.assertEqual(expectedIssuer(GITHUB, ""), GITHUB_ISSUER);
    testing.assertEqual(expectedIssuer(GITEA, ""), "");
    testing.assertEqual(expectedIssuer(GITEA, "https://git.example"), "https://git.example");
    # a configured issuer overrides even for github, for GitHub Enterprise
    testing.assertEqual(expectedIssuer(GITHUB, "https://ghe.example"), "https://ghe.example");
}

func testWorkflowPathStripsTheRef() {
    testing.assertEqual(
        workflowPath("a/b/.github/workflows/p.yml@refs/tags/v1"),
        "a/b/.github/workflows/p.yml");
    testing.assertEqual(workflowPath("publish.yml"), "publish.yml");
}

func testTheDeckKeyIsFolded() {
    testing.assertEqual(keyFor("@Acme/Tool"), "@acme/tool");
}

# --- signature and expiry, against a real key set --------------------------

# segment is one unpadded base64url JWT segment.
func segment(raw as bytes) {
    return strings.replace(encoding.toText("base64-url", $raw), "=", "");
}

# signedBy builds an RS256 token carrying `kid`, the way a CI issuer signs one.
# `jwt.sign` takes no header, and the key set picks its key by `kid`.
func signedBy(privatePem as bytes, claims as string) {
    def head as string init segment(encoding.encode(
        "utf-8",
        '{"alg":"RS256","kid":"ci-1","typ":"JWT"}'));
    def body as string init segment(encoding.encode("utf-8", $claims));
    def input as string init $head + "." + $body;
    def signed as bytes init encoding.encode("utf-8", $input);
    def sig as bytes init crypto.sign("rsa-pkcs1-sha256", $signed, $privatePem);
    return $input + "." + segment($sig);
}

# keySetOf is the JWKS an issuer would publish for the key.
func keySetOf(privatePem as bytes) {
    def jwk as json.Value init json.decode(crypto.jwkPublic($privatePem));
    $jwk = json.set($jwk, "/kid", "ci-1");
    return '{"keys":[' + json.encode($jwk) + ']}';
}

func testATokenSignedByTheIssuerVerifies() {
    def key as bytes init crypto.keypair("rsa2048").private;
    def exp as string init convert.toString(time.unix(time.utc()) + 300);
    def token as string init signedBy($key, '{"repository_id":"42","exp":' + $exp + '}');
    def c as Claims init verified($token, keySetOf($key), GITHUB);
    testing.assertEqual($c.repositoryId, "42");
}

func testATokenWithoutExpiryIsRefused() {
    # a token without exp never expires (RFC 7519) and must not publish
    def key as bytes init crypto.keypair("rsa2048").private;
    def token as string init signedBy($key, '{"repository_id":"42"}');
    def message as string init "";
    try {
        verified($token, keySetOf($key), GITHUB);
    } catch (err) {
        $message = $err.message;
    }
    testing.assertContains($message, "exp");
}

func testATokenFromAnotherKeyIsRefused() {
    def key as bytes init crypto.keypair("rsa2048").private;
    def exp as string init convert.toString(time.unix(time.utc()) + 300);
    def token as string init signedBy($key, '{"repository_id":"42","exp":' + $exp + '}');
    def threw as bool init false;
    try {
        verified($token, keySetOf(crypto.keypair("rsa2048").private), GITHUB);
    } catch (err) {
        $threw = true;
    }
    testing.assertTrue($threw);
}

func testDiscoveryUrlJoin() {
    testing.assertEqual(
        discoveryUrl("https://token.actions.githubusercontent.com"),
        "https://token.actions.githubusercontent.com/.well-known/openid-configuration");
    # a trailing slash must not produce a doubled one
    testing.assertEqual(
        discoveryUrl("https://git.example/"),
        "https://git.example/.well-known/openid-configuration");
    testing.assertEqual(
        discoveryUrl("  https://git.example//  "),
        "https://git.example/.well-known/openid-configuration");
}

func testGitlabBareRefsAreCompletedFromTheirType() {
    # a bare `v1` must not match `v*` as both tag and branch
    def doc as json.Value init json.map();
    $doc = json.set($doc, "/project_id", "42");
    $doc = json.set($doc, "/ref", "v1");
    $doc = json.set($doc, "/ref_type", "branch");
    testing.assertEqual(claimsFrom(GITLAB, $doc).ref, "refs/heads/v1");
    $doc = json.set($doc, "/ref_type", "tag");
    testing.assertEqual(claimsFrom(GITLAB, $doc).ref, "refs/tags/v1");
    $doc = json.set($doc, "/ref_type", "other");
    testing.assertFalse(refMatches("refs/tags/*", claimsFrom(GITLAB, $doc).ref));
}

func testTheRunMustHaveBuiltTheRelease() {
    def commit as string init "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293";
    def other as string init "0f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293";
    def c as Claims init claimsFrom(GITHUB, token());
    $c.sha = $commit;
    $c.ref = "refs/tags/v1.0.0";
    testing.assertTrue(matchesRelease($c, "v1.0.0", $commit, 1000).allowed);
    testing.assertFalse(matchesRelease($c, "v0.9.0", $commit, 1000).allowed);
    testing.assertFalse(matchesRelease($c, "v1.0.0", $other, 1000).allowed);
    # a branch run may publish a tag on the commit it built
    $c.ref = "refs/heads/main";
    testing.assertTrue(matchesRelease($c, "v1.0.0", $commit, 1000).allowed);
    $c.issuedAt = 2000;
    testing.assertFalse(matchesRelease($c, "v1.0.0", $commit, 1000).allowed);
}

func testAnIdentityTokenIsRecognisedByItsIssuer() {
    # 8.9: sent in place of a bearer token, routed by its unverified `iss`
    def key as bytes init crypto.keypair("rsa2048").private;
    def token as string init signedBy($key, '{"iss":"https://ci.example","repository_id":"42"}');
    testing.assertTrue(isIdentityToken($token, "https://ci.example"));
    testing.assertFalse(isIdentityToken($token, "https://other.example"));
    testing.assertFalse(isIdentityToken($token, ""));
    testing.assertFalse(isIdentityToken("jvcp_abc", "https://ci.example"));
    testing.assertFalse(isIdentityToken("a.b", "https://ci.example"));
}

# --- fetching the key set ------------------------------------------------------

# serveIssuer answers one request per entry of `statuses`, with the matching
# body, the way an issuer's discovery and JWKS endpoints would.
func serveIssuer(srv as httpd.Server, statuses as list of int, bodies as list of string) {
    for (def i in 0..len($statuses)) {
        def req as httpd.Request init httpd.accept($srv);
        httpd.setHeader($req, "Content-Type", "application/json");
        httpd.respond($req, $statuses[$i], $bodies[$i]);
    }
    return null;
}

# jwksRefusal is the error `fetchJwks` throws for an issuer answering `statuses`
# and `bodies` ("" in the body list is filled with the issuer's own address),
# as "kind: message", or "" when it returned.
func jwksRefusal(statuses as list of int, bodies as list of string) {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    defer httpd.shutdown($srv);
    def issuer as string init "http://" + httpd.address($srv);
    def filled as list of string init [];
    for (def b in $bodies) {
        $filled[] = strings.replace($b, "ISSUER", $issuer);
    }
    def server as task of null init spawn {
        return serveIssuer($srv, $statuses, $filled);
    };
    def got as string init "";
    try {
        fetchJwks($issuer);
    } catch (e) {
        $got = $e.kind + ": " + $e.message;
    }
    task.wait($server);
    return $got;
}

func testTheKeySetIsFetchedThroughDiscovery() {
    testing.assertEqual(jwksRefusal([200, 200], ['{"jwks_uri":"ISSUER/keys"}', '{"keys":[]}']), "");
}

func testAKeyFetchThatIsNotA200IsRefused() {
    # an error page is not a key set, nor a discovery document
    testing.assertContains(
        jwksRefusal([404], ["not found"]),
        "trustpub: the OIDC discovery document at http://");
    testing.assertContains(jwksRefusal([404], ["not found"]), "answered 404, not 200");
    testing.assertContains(
        jwksRefusal([200, 503], ['{"jwks_uri":"ISSUER/keys"}', '{"keys":[]}']),
        "trustpub: the key set at http://");
}

func testAJwksUriThatIsNotHttpsIsRefused() {
    # whoever answers it chooses the keys every CI token is checked with
    for (def bad in ["ftp://127.0.0.1/keys", "http://127.0.0.2:1/keys", ""]) {
        testing.assertContains(
            jwksRefusal([200], ['{"jwks_uri":"' + $bad + '"}']),
            "trustpub: the jwks_uri of http://127.0.0.1:");
    }
}

func testAnIssuerThatIsNotHttpsIsNotAsked() {
    def got as string init "";
    try {
        fetchJwks("http://127.0.0.2:1");
    } catch (e) {
        $got = $e.kind + ": " + $e.message;
    }
    testing.assertEqual($got, "trustpub: the issuer http://127.0.0.2:1 is not an https URL");
}

# --- H1, H3 -------------------------------------------------------------------

func testOnlyAnAdminsOrOperatorsBindingStandsUnderAnOrgScope() {
    def b as Binding init binding();
    testing.assertTrue(hasStanding($b, false));
    testing.assertFalse(hasStanding($b, true));
    $b.creatorRole = ROLE_OWNER;
    testing.assertFalse(hasStanding($b, true));
    $b.creatorRole = ROLE_ADMIN;
    testing.assertTrue(hasStanding($b, true));
    $b.creatorRole = ROLE_OPERATOR;
    testing.assertTrue(hasStanding($b, true));
}

func testThePrecheckRefusesWhatNoBindingCouldAccept() {
    def c as Claims init claims();
    $c.audiences = ["x"];
    testing.assertFalse(precheck($c, "jennifer-registry", GITHUB_ISSUER).allowed);
}
