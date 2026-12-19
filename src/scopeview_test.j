# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for scopeview.j. Run with:
#
#     jennifer test src/scopeview_test.j
#
# The decisions are tested in scope_test.j; these test the statuses and bodies.

use testing;
use json;
use convert;
import "./policy/derived.j" as derived;
import "./policy/operator.j" as operatorPolicy;
import "./policy/firstcome.j" as firstcome;

def const NOW as string init "1700000000";

func emptyDb() {
    return store.open("/no/such/jvc/scopeview/missing.json");
}

func alice() {
    return identity.Subject{
        provider: "github",
        id: "1234567",
        login: "alice",
        orgs: {},
        orgsCheckedAt: NOW,
        orgAdmins: []
    };
}

func stranger() {
    return identity.Subject{
        provider: "github",
        id: "9999999",
        login: "mallory",
        orgs: {},
        orgsCheckedAt: NOW,
        orgAdmins: []
    };
}

func none() {
    def empty as list of string init [];
    return $empty;
}

# --- claiming -----------------------------------------------------------------

func testAClaimSucceedsUnderDerived() {
    def out as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "alice", none(), NOW);
    testing.assertEqual($out.status, 201);
    testing.assertTrue($out.changed);
    testing.assertEqual(json.asString($out.body, "/scope"), "alice");
    testing.assertEqual(json.asString($out.body, "/owner"), "alice");
    testing.assertEqual(json.asString($out.body, "/kind"), "user");
    testing.assertTrue(store.ownsNamespace($out.db, "alice", "github", "1234567"));
}

func testAnOrganisationClaimNamesTheOrganisation() {
    # the scope binds to the organisation, so the reply and the audit event say
    # so; the member who claimed it is kept as claimedBy
    def member as identity.Subject init alice();
    $member.orgs = {"acme": "7654321"};
    def out as ScopeReply init claim(emptyDb(), derived.policy(), $member, "acme", none(), NOW);
    testing.assertEqual($out.status, 201);
    testing.assertEqual(json.asString($out.body, "/owner"), "acme");
    testing.assertEqual(json.asString($out.body, "/kind"), "org");
    testing.assertTrue(store.ownsNamespace($out.db, "acme", "github", "7654321"));
    testing.assertEqual($out.event.fields["subject"], "7654321");
    testing.assertEqual($out.event.fields["login"], "acme");
    testing.assertEqual($out.event.fields["claimedBy"], "alice");
}

func testTheThreeRefusalsAreDistinguishable() {
    # a typo, a taken name and a policy refusal each get their own status
    testing.assertEqual(claimStatus(policy.INVALID), 400);
    testing.assertEqual(claimStatus(policy.HELD), 409);
    testing.assertEqual(claimStatus(policy.RESERVED), 409);
    testing.assertEqual(claimStatus(policy.DENIED), 403);
    testing.assertEqual(claimStatus(""), 403);
}

func testAMalformedNameIsTheCallersMistake() {
    def out as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "a--b", none(), NOW);
    testing.assertEqual($out.status, 400);
    testing.assertFalse($out.changed);
}

func testAScopeSomebodyElseHoldsIsAConflict() {
    def db as flatdb.DB init claim(emptyDb(), derived.policy(), alice(), "alice", none(), NOW).db;
    def out as ScopeReply init claim($db, derived.policy(), stranger(), "alice", none(), NOW);
    testing.assertEqual($out.status, 409);
    testing.assertContains(json.asString($out.body, "/error"), "another account");
}

func testAPolicyRefusalIsAPermissionsAnswer() {
    def out as ScopeReply init claim(
        emptyDb(),
        operatorPolicy.policy(),
        alice(),
        "alice",
        none(),
        NOW);
    testing.assertEqual($out.status, 403);
}

func testAReservedNameIsRefused() {
    def out as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "alice", ["alice"], NOW);
    testing.assertFalse($out.status == 201);
}

func testAMissingScopeIsA400() {
    testing.assertEqual(claim(emptyDb(), derived.policy(), alice(), "", none(), NOW).status, 400);
}

func testAClaimIsRecorded() {
    def out as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "alice", none(), NOW);
    testing.assertEqual($out.event.fields["scope"], "alice");
    testing.assertEqual($out.event.fields["subject"], "1234567");
}

# --- owners -------------------------------------------------------------------

func owned() {
    return claim(emptyDb(), derived.policy(), alice(), "alice", none(), NOW).db;
}

func testAnOwnerAddsACoOwner() {
    def out as ScopeReply init owners(owned(), alice(), "alice", "999", "add", NOW);
    testing.assertEqual($out.status, 200);
    testing.assertTrue($out.changed);
    testing.assertEqual(len(store.ownersOf($out.db, "alice")), 2);
}

func testAnOwnerCannotAddALoginAsACoOwner() {
    def out as ScopeReply init owners(owned(), alice(), "alice", "bob", "add", NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "numeric account id");
}

func testALoginStoredAsACoOwnerCanStillBeRemovedByTheOwner() {
    def db as flatdb.DB init store.addCoOwner(owned(), "alice", "bob");
    def out as ScopeReply init owners($db, alice(), "alice", "bob", "remove", NOW);
    testing.assertEqual($out.status, 200);
    testing.assertEqual(len(store.ownersOf($out.db, "alice")), 1);
}

func testAStrangerCannotChangeOwners() {
    def out as ScopeReply init owners(owned(), stranger(), "alice", "999", "add", NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
}

func testAddingTwiceIsIdempotent() {
    def db as flatdb.DB init owners(owned(), alice(), "alice", "999", "add", NOW).db;
    def again as ScopeReply init owners($db, alice(), "alice", "999", "add", NOW);
    testing.assertEqual($again.status, 200);
    testing.assertFalse($again.changed);
}

func testRemovingSomebodyWhoIsNotACoOwnerIs404() {
    testing.assertEqual(owners(owned(), alice(), "alice", "999", "remove", NOW).status, 404);
}

func testTheOwnerCannotBeRemovedThisWay() {
    def out as ScopeReply init owners(owned(), alice(), "alice", "1234567", "remove", NOW);
    testing.assertEqual($out.status, 409);
    testing.assertContains(json.asString($out.body, "/error"), "reassign");
}

func testAnUnknownScopeIs404() {
    testing.assertEqual(owners(emptyDb(), alice(), "ghost", "999", "add", NOW).status, 404);
}

func testAnAtPrefixIsAccepted() {
    # a caller who types the scope the way it appears in a deck name
    testing.assertEqual(owners(owned(), alice(), "@alice", "999", "add", NOW).status, 200);
}

# --- listing ------------------------------------------------------------------

func testTheListingReportsOwnedAndReserved() {
    def db as flatdb.DB init owned();
    $db = scope.grant($db, "jennifer", "", "", "", NOW).db;
    def out as ScopeReply init listScopes($db);
    testing.assertEqual($out.status, 200);
    testing.assertEqual(json.length($out.body, "/scopes"), 2);
    testing.assertEqual(json.asString($out.body, "/scopes/0/status"), "owned");
    testing.assertEqual(json.asString($out.body, "/scopes/0/owner"), "alice");
    testing.assertEqual(json.asString($out.body, "/scopes/1/status"), "reserved");
}

func testTheListingDoesNotPublishAccountIds() {
    # account ids are what ownership binds to; a public list helps an impersonator
    def out as ScopeReply init listScopes(owned());
    testing.assertFalse(strings.contains(json.encode($out.body), "1234567"));
}

func testACoOwnerCannotChangeTheCoOwners() {
    # otherwise a compromised co-owner could plant accounts or lock the rest out
    def db as flatdb.DB init owners(owned(), alice(), "alice", "999", "add", NOW).db;
    def bob as identity.Subject init stranger();
    $bob.id = "999";
    def out as ScopeReply init owners($db, $bob, "alice", "555", "add", NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "only the owner");
    testing.assertEqual(owners($db, $bob, "alice", "999", "remove", NOW).status, 403);
}

func testACoOwnerMustBeAUsableSubject() {
    # subjects are opaque (8.1); only an empty or whitespace-bearing one is refused
    for (def bad in ["", "a b", "x\ty"]) {
        testing.assertEqual(owners(owned(), alice(), "alice", $bad, "add", NOW).status, 400);
    }
}

# --- trusted publishers (8.9) -------------------------------------------------

func bindingFields() {
    def f as map of string to string init {"provider": "github-actions", "repositoryId": "42"};
    return $f;
}

func testTheOwnerRegistersAScopeWidePublisher() {
    def out as ScopeReply init publishers(owned(), alice(), "@alice", bindingFields(), "add", NOW);
    testing.assertEqual($out.status, 200);
    testing.assertTrue($out.changed);
    testing.assertEqual(store.bindingFor($out.db, "@alice/tool").repositoryId, "42");
    def removed as ScopeReply init publishers(
        $out.db,
        alice(),
        "@alice",
        bindingFields(),
        "remove",
        NOW);
    testing.assertEqual($removed.status, 200);
    testing.assertFalse(store.hasBinding($removed.db, "@alice"));
    def again as ScopeReply init publishers(
        $removed.db,
        alice(),
        "@alice",
        bindingFields(),
        "remove",
        NOW);
    testing.assertEqual($again.status, 404);
}

func testOnlyTheOwnerChangesPublishers() {
    # a binding is a standing grant, like a co-owner entry
    testing.assertEqual(
        publishers(owned(), stranger(), "@alice", bindingFields(), "add", NOW).status,
        403);
    def db as flatdb.DB init owners(owned(), alice(), "alice", "9999999", "add", NOW).db;
    def out as ScopeReply init publishers(
        $db,
        stranger(),
        "@alice/tool",
        bindingFields(),
        "add",
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "only the owner");
}

func testABadPublisherRequestIs400Or404() {
    def noId as map of string to string init {"provider": "github-actions"};
    testing.assertEqual(publishers(owned(), alice(), "@alice", $noId, "add", NOW).status, 400);
    testing.assertEqual(publishers(owned(), alice(), "", bindingFields(), "add", NOW).status, 400);
    testing.assertEqual(
        publishers(owned(), alice(), "@nobody", bindingFields(), "add", NOW).status,
        404);
}

func testAnActionOtherThanAddOrRemoveIsA400() {
    # a misspelt "remove" used to add
    for (def bad in ["delete", "Remove", "remove ", "ADD", "1"]) {
        def o as ScopeReply init owners(owned(), alice(), "alice", "999", $bad, NOW);
        testing.assertEqual($o.status, 400);
        testing.assertFalse($o.changed);
        testing.assertContains(json.asString($o.body, "/error"), "`action` must be");
        def p as ScopeReply init publishers(owned(), alice(), "@alice", bindingFields(), $bad, NOW);
        testing.assertEqual($p.status, 400);
        testing.assertFalse($p.changed);
    }
    # absent adds, as the client's register request sends none
    testing.assertEqual(owners(owned(), alice(), "alice", "999", "", NOW).status, 200);
    testing.assertEqual(
        publishers(owned(), alice(), "@alice", bindingFields(), "", NOW).status,
        200);
}

# --- organisation scopes: only an admin binds (H1, 8.9) -----------------------

# orgScope is a store where @acme is organisation 9000's.
func orgScope() {
    return store.registerNamespace(
        emptyDb(),
        store.Namespace{
            scope: "acme",
            provider: "github",
            subject: "9000",
            login: "acme",
            registeredAt: NOW,
            kind: store.SCOPE_ORG,
            coOwners: []
        });
}

func member() {
    def who as identity.Subject init stranger();
    $who.orgs = {"acme": "9000"};
    return $who;
}

func admin() {
    def who as identity.Subject init member();
    $who.orgAdmins = ["9000"];
    return $who;
}

func testAMemberCannotBindATrustedPublisherToTheOrgScope() {
    # 2026-12-06: any member bound a personal repository to @acme/tool
    def out as ScopeReply init publishers(
        orgScope(),
        member(),
        "@acme/tool",
        bindingFields(),
        "add",
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "admin");
    testing.assertEqual(
        publishers(orgScope(), member(), "@acme", bindingFields(), "add", NOW).status,
        403);
}

func testAMemberCannotRemoveTheOrgsBindings() {
    def bound as ScopeReply init publishers(
        orgScope(),
        admin(),
        "@acme",
        bindingFields(),
        "add",
        NOW);
    testing.assertEqual($bound.status, 200);
    def out as ScopeReply init publishers(
        $bound.db,
        member(),
        "@acme",
        bindingFields(),
        "remove",
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertTrue(store.hasBinding($out.db, "@acme"));
}

func testAnAdminsBindingRecordsWhoAndAs() {
    def out as ScopeReply init publishers(
        orgScope(),
        admin(),
        "@acme/tool",
        bindingFields(),
        "add",
        NOW);
    testing.assertEqual($out.status, 200);
    def b as trustpub.Binding init store.getBinding($out.db, "@acme/tool");
    testing.assertEqual($b.creatorProvider, "github");
    testing.assertEqual($b.creatorSubject, "9999999");
    testing.assertEqual($b.creatorLogin, "mallory");
    testing.assertEqual($b.creatorRole, trustpub.ROLE_ADMIN);
    testing.assertEqual($b.createdAt, NOW);
    testing.assertEqual(json.asString($out.body, "/createdAs"), trustpub.ROLE_ADMIN);
    testing.assertTrue(trustpub.hasStanding($b, true));
}

func testAnAdminOfAnotherOrgIsNotAnAdminHere() {
    def other as identity.Subject init member();
    $other.orgAdmins = ["777"];
    testing.assertEqual(
        publishers(orgScope(), $other, "@acme", bindingFields(), "add", NOW).status,
        403);
}

func testAnOwnersBindingIsRecordedAsTheOwners() {
    def out as ScopeReply init publishers(owned(), alice(), "@alice", bindingFields(), "add", NOW);
    testing.assertEqual(store.getBinding($out.db, "@alice").creatorRole, trustpub.ROLE_OWNER);
}

# --- caps (H5) ----------------------------------------------------------------

func testTheCoOwnerCapIsAConflict() {
    def db as flatdb.DB init owned();
    for (def i in 0..store.MAX_CO_OWNERS) {
        $db = store.addCoOwner($db, "alice", convert.toString(100 + $i));
    }
    def out as ScopeReply init owners($db, alice(), "alice", "5000", "add", NOW);
    testing.assertEqual($out.status, 409);
    testing.assertEqual(json.asString($out.body, "/reason"), "limit");
    # an existing one is still idempotent, and removing still works
    testing.assertEqual(owners($db, alice(), "alice", "100", "add", NOW).status, 200);
    testing.assertEqual(owners($db, alice(), "alice", "100", "remove", NOW).status, 200);
}

func testTheBindingCapIsAConflict() {
    def db as flatdb.DB init owned();
    for (def i in 0..store.MAX_BINDINGS) {
        $db = publishers(
            $db,
            alice(),
            "@alice/d" + convert.toString($i),
            bindingFields(),
            "add",
            NOW).db;
    }
    def out as ScopeReply init publishers($db, alice(), "@alice", bindingFields(), "add", NOW);
    testing.assertEqual($out.status, 409);
    testing.assertEqual(json.asString($out.body, "/reason"), "limit");
}

func testExpiredPendingBindingsArePurgedOnAWrite() {
    def db as flatdb.DB init owned();
    for (def i in 0..store.MAX_BINDINGS) {
        $db = publishers(
            $db,
            alice(),
            "@alice/d" + convert.toString($i),
            bindingFields(),
            "add",
            NOW).db;
    }
    # 31 days on, every one of them (pending: no versions) has expired unused
    def later as string init convert.toString(
        convert.toInt(NOW) + trustpub.PENDING_TTL_SECONDS + 1);
    def out as ScopeReply init publishers($db, alice(), "@alice", bindingFields(), "add", $later);
    testing.assertEqual($out.status, 200);
    testing.assertEqual(len(store.bindingsIn($out.db, "alice")), 1);
}

func testAReservedScopeIsAConflictUnderEveryPolicy() {
    # M4b: spec 7 answers a reserved scope 409, decided by the refusal's code
    def reserved as list of string init ["admin", "alice"];
    def first as ScopeReply init claim(
        emptyDb(),
        firstcome.policy(),
        alice(),
        "admin",
        $reserved,
        NOW);
    testing.assertEqual($first.status, 409);
    testing.assertContains(json.asString($first.body, "/error"), "reserved");
    testing.assertFalse($first.changed);
    def own as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "alice", $reserved, NOW);
    testing.assertEqual($own.status, 409);
    # a policy refusal that is not a reservation stays 403
    def other as ScopeReply init claim(emptyDb(), derived.policy(), alice(), "bob", $reserved, NOW);
    testing.assertEqual($other.status, 403);
}
