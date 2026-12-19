# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for publishview.j. Run with:
#
#     jennifer test src/publishview_test.j
#
# The tests assert the order of the checks as well as their outcomes: a late
# refusal can reveal something about a deck the caller has no rights to.

use testing;
use json;
use strings;
use convert;

def const NOW as string init "1700000000";
def const COMMIT as string init "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293";
def const AUD as string init "https://registry.example";
def const ISS as string init "https://token.actions.githubusercontent.com";
def const REPO_ID as string init "123456789";

func emptyDb() {
    return store.open("/no/such/jvc/publish/missing.json");
}

# owned returns a store where @acme belongs to GitHub subject 1234567.
func owned() {
    return scope.grant(emptyDb(), "acme", "github", "1234567", "alice", NOW).db;
}

func alice() {
    return identity.Subject{
        provider: "github",
        id: "1234567",
        login: "alice",
        orgs: {},
        orgsCheckedAt: "",
        orgAdmins: []
    };
}

func stranger() {
    return identity.Subject{
        provider: "github",
        id: "9999999",
        login: "mallory",
        orgs: {},
        orgsCheckedAt: "",
        orgAdmins: []
    };
}

func manifestText() {
    return '[package]
name = "@acme/routeros"
version = "0.1.0"
description = "MikroTik RouterOS client"

[decks]
"@acme/net" = "^1.0.0"
';
}

func source() {
    return Source{
        repository: "https://github.com/acme/deck-routeros.git",
        tag: "v0.1.0",
        commit: COMMIT,
        repoId: REPO_ID,
        repoOwnerId: "42",
        repoOwner: "acme",
        manifestName: "deck.toml",
        manifestText: manifestText(),
        readmeText: "# routeros\n\nA **client**.\n",
        commitShadowed: false,
        entryPresent: true,
        authority: forge.granted("the caller has push access")
    };
}

# --- provenance (6.4, 7.3) ----------------------------------------------------

func testAPublishRecordsTheRepositoryAndItsOwner() {
    def out as PublishReply init byToken(owned(), alice(), source(), NOW);
    def p as store.Provenance init store.provenanceOf($out.db, "@acme/routeros", "0.1.0");
    testing.assertEqual($p.repoId, REPO_ID);
    testing.assertEqual($p.repoOwnerId, "42");
    testing.assertEqual($p.repoOwner, "acme");
    testing.assertEqual($out.event.level, audit.INFO);
}

func testAnOwnerChangeOnTheSameRepositoryIsAWarning() {
    def first as PublishReply init byToken(owned(), alice(), source(), NOW);
    def moved as Source init source();
    $moved.tag = "v0.2.0";
    $moved.manifestText = strings.replace(manifestText(), '"0.1.0"', '"0.2.0"');
    $moved.repoOwnerId = "666";
    $moved.repoOwner = "mallory";
    def out as PublishReply init byToken($first.db, alice(), $moved, NOW);
    testing.assertEqual($out.status, 201);
    testing.assertEqual($out.event.level, audit.WARN);
    testing.assertEqual($out.event.fields["ownerChangedSince"], "0.1.0");
    testing.assertEqual(store.ownerChangeOf($out.db, "@acme/routeros", REPO_ID, "42"), "0.2.0");
}

# --- publishing with a bearer token -------------------------------------------

func testTheOwnerPublishes() {
    def out as PublishReply init byToken(owned(), alice(), source(), NOW);
    testing.assertEqual($out.status, 201);
    testing.assertTrue($out.changed);
    testing.assertEqual(json.asString($out.body, "/name"), "@acme/routeros");
    testing.assertEqual(json.asString($out.body, "/version"), "0.1.0");
    testing.assertTrue(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
}

func testTheRecordIsPinnedToTheCommit() {
    # the tag is display; the commit is the integrity boundary
    def out as PublishReply init byToken(owned(), alice(), source(), NOW);
    def v as store.DeckVersion init store.getVersionRecord($out.db, "@acme/routeros", "0.1.0");
    testing.assertEqual($v.kind, store.KIND_GIT);
    testing.assertEqual($v.commit, COMMIT);
    testing.assertEqual($v.ref, "v0.1.0");
    testing.assertEqual($v.checksum, "");
    testing.assertFalse($v.yanked);
}

func testTheRecordComesFromTheManifestNotTheRequest() {
    # the deck is read at the commit, so a publisher cannot name somebody's scope
    def out as PublishReply init byToken(owned(), alice(), source(), NOW);
    def v as store.DeckVersion init store.getVersionRecord($out.db, "@acme/routeros", "0.1.0");
    testing.assertEqual($v.description, "MikroTik RouterOS client");
    testing.assertEqual($v.requires["@acme/net"], "^1.0.0");
}

func testAStrangerIsRefused() {
    def out as PublishReply init byToken(owned(), stranger(), source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "belongs to");
}

func testAnUnregisteredScopeIsRefusedBeforeAuthorisation() {
    # told the scope does not exist here, not that they lack rights to it
    def out as PublishReply init byToken(emptyDb(), alice(), source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "not registered");
}

func testRepublishingAVersionIsRefused() {
    # a published version is immutable (specification 9)
    def db as flatdb.DB init byToken(owned(), alice(), source(), NOW).db;
    def out as PublishReply init byToken($db, alice(), source(), NOW);
    testing.assertEqual($out.status, 409);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "already published");
}

func testTheConflictCheckComesAfterAuthorisation() {
    # a stranger must not learn which versions exist by watching 409 vs 403
    def db as flatdb.DB init byToken(owned(), alice(), source(), NOW).db;
    def out as PublishReply init byToken($db, stranger(), source(), NOW);
    testing.assertEqual($out.status, 403);
}

func testAMalformedManifestIsA400() {
    def src as Source init source();
    $src.manifestText = "name = \nbroken";
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
}

# A manifest that names a deck but does not validate: its error quotes the
# file, which under `service` authority the registry may have read where the
# caller cannot.
func brokenNamed() {
    def src as Source init source();
    $src.manifestText = '[package]
name = "@acme/routeros"
version = "0.1.0"

[decks]
"@acme/net" = "~>secret-branch"
';
    return $src;
}

func testTheOwnerReadsWhyTheManifestFailed() {
    def out as PublishReply init byToken(owned(), alice(), brokenNamed(), NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "secret-branch");
}

func testAStrangerIsNotShownTheManifestsContent() {
    def out as PublishReply init byToken(owned(), stranger(), brokenNamed(), NOW);
    testing.assertEqual($out.status, 400);
    def shown as string init json.asString($out.body, "/error");
    testing.assertFalse(strings.contains($shown, "secret-branch"));
    testing.assertContains($shown, "did not validate");
    # the operator still gets the detail
    testing.assertContains($out.event.fields["reason"], "secret-branch");
}

func testAnUnnamedManifestShowsNobodyItsContent() {
    def src as Source init source();
    $src.manifestText = "name = \nbroken secret-branch";
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertFalse(strings.contains(json.asString($out.body, "/error"), "secret-branch"));
}

func testACiTokenReadsErrorsOnlyForWhatItCovers() {
    def db as flatdb.DB init withCiToken();
    def covered as PublishReply init byCiToken($db, ciToken(), brokenNamed(), NOW);
    testing.assertContains(json.asString($covered.body, "/error"), "secret-branch");
    def other as Source init brokenNamed();
    $other.manifestText = strings.replace($other.manifestText, "@acme/routeros", "@other/else");
    def elsewhere as PublishReply init byCiToken($db, ciToken(), $other, NOW);
    testing.assertEqual($elsewhere.status, 400);
    def elsewhereShown as string init json.asString($elsewhere.body, "/error");
    testing.assertFalse(strings.contains($elsewhereShown, "secret-branch"));
}

func testABoundWorkloadReadsErrorsAnUnboundOneDoesNot() {
    def shown as PublishReply init byTrustedPublisher(
        bound(),
        claims(),
        AUD,
        ISS,
        brokenNamed(),
        NOW);
    testing.assertContains(json.asString($shown.body, "/error"), "secret-branch");
    def hidden as PublishReply init byTrustedPublisher(
        owned(),
        claims(),
        AUD,
        ISS,
        brokenNamed(),
        NOW);
    testing.assertEqual($hidden.status, 400);
    testing.assertFalse(strings.contains(json.asString($hidden.body, "/error"), "secret-branch"));
}

func testATagThatDisagreesWithTheManifestIsRefused() {
    # `ref` and `version` must not disagree (7, step 6)
    def src as Source init source();
    $src.tag = "v0.2.0";
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "disagrees");
    testing.assertFalse($out.changed);
}

func testOneLeadingVIsToleratedAndNoMore() {
    def bare as Source init source();
    $bare.tag = "0.1.0";
    testing.assertEqual(byToken(owned(), alice(), $bare, NOW).status, 201);
    def twice as Source init source();
    $twice.tag = "vv0.1.0";
    testing.assertEqual(byToken(owned(), alice(), $twice, NOW).status, 400);
    def upper as Source init source();
    $upper.tag = "V0.1.0";
    testing.assertEqual(byToken(owned(), alice(), $upper, NOW).status, 400);
}

func testATreeWithoutTheEntryModuleIsRefused() {
    # without `src/<deck>.j` a client installs nothing (6.1, 7 step 8)
    def src as Source init source();
    $src.entryPresent = false;
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "src/routeros.j");
}

func testTheReleaseChecksBindEveryWayOfPublishing() {
    # a token for the tag it builds, so authorisation passes and step 6 refuses
    def src as Source init source();
    $src.tag = "v9.9.9";
    def c as trustpub.Claims init claims();
    $c.ref = "refs/tags/v9.9.9";
    testing.assertEqual(byTrustedPublisher(bound(), $c, AUD, ISS, $src, NOW).status, 400);
}

func testAStrangerLearnsNothingFromTheReleaseChecks() {
    # section 7 order: authorisation (4) before the tag (6), conflict (7) and tree (8)
    def src as Source init source();
    $src.tag = "v9.9.9";
    $src.entryPresent = false;
    testing.assertEqual(byToken(owned(), stranger(), $src, NOW).status, 403);
}

func testAConflictIsReportedBeforeAMissingEntryModule() {
    # step 7 before step 8
    def first as PublishReply init byToken(owned(), alice(), source(), NOW);
    def again as Source init source();
    $again.entryPresent = false;
    testing.assertEqual(byToken($first.db, alice(), $again, NOW).status, 409);
}

func testTheEntryPathComesFromTheManifestName() {
    testing.assertEqual(entryPathFor("deck.toml", manifestText()), "src/routeros.j");
    testing.assertEqual(entryPathFor("deck.toml", "not toml ["), "");
}

func testAnUnresolvedTagIsRefused() {
    # an abbreviated or empty SHA must not become the pin
    def src as Source init source();
    $src.commit = "9f2c1d4";
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "commit SHA");
}

func testAMissingRepositoryOrTagIsA400() {
    def noRepo as Source init source();
    $noRepo.repository = "";
    testing.assertEqual(byToken(owned(), alice(), $noRepo, NOW).status, 400);
    def noTag as Source init source();
    $noTag.tag = "";
    testing.assertEqual(byToken(owned(), alice(), $noTag, NOW).status, 400);
}

func testAPublishIsRecorded() {
    def out as PublishReply init byToken(owned(), alice(), source(), NOW);
    testing.assertEqual($out.event.fields["pin"], COMMIT);
    testing.assertEqual($out.event.fields["via"], "token");
}

func testARefusalIsRecorded() {
    def out as PublishReply init byToken(owned(), stranger(), source(), NOW);
    testing.assertContains($out.event.message, "refused");
    testing.assertEqual($out.event.fields["status"], "403");
}

# --- publishing from CI -------------------------------------------------------

func bound() {
    return store.putBinding(
        owned(),
        trustpub.Binding{
            provider: trustpub.GITHUB,
            repositoryId: REPO_ID,
            repository: "acme/deck-routeros",
            workflow: "acme/deck-routeros/.github/workflows/publish.yml",
            refPattern: "refs/tags/*",
            deck: "@acme/routeros",
            pending: true,
            createdAt: NOW,
            creatorProvider: "",
            creatorSubject: "",
            creatorLogin: "",
            creatorRole: ""
        });
}

func claims() {
    return trustpub.Claims{
        provider: trustpub.GITHUB,
        issuer: ISS,
        audience: AUD,
        audiences: [AUD],
        repositoryId: REPO_ID,
        repository: "acme/deck-routeros",
        workflow: "acme/deck-routeros/.github/workflows/publish.yml",
        ref: "refs/tags/v0.1.0",
        sha: COMMIT,
        issuedAt: 0
    };
}

func testACiJobPublishesWithNoCredential() {
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 201);
    testing.assertTrue(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
    testing.assertEqual($out.event.fields["via"], "trusted-publisher");
}

func testTheFirstPublishSettlesAPendingBinding() {
    testing.assertTrue(store.getBinding(bound(), "@acme/routeros").pending);
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, source(), NOW);
    testing.assertFalse(store.getBinding($out.db, "@acme/routeros").pending);
}

func testAPendingBindingExpiresUnused() {
    # 8.9: an abandoned pending binding must not hold the name for ever
    def later as string init convert.toString(
        convert.toInt(NOW) + trustpub.PENDING_TTL_SECONDS + 1);
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, source(), $later);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "expired unused");
}

func testADeckWithNoBindingIsRefused() {
    # never auto-bind: whichever repository published first would capture a name
    def out as PublishReply init byTrustedPublisher(owned(), claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "no trusted publisher");
}

func testTheBindingIsFoundByTheManifestName() {
    # the binding is looked up by the name read at the commit
    def src as Source init source();
    $src.manifestText = '[package]
name = "@acme/other"
version = "0.1.0"
';
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "no trusted publisher");
}

func testATokenForAnotherAudienceIsRefused() {
    def c as trustpub.Claims init claims();
    $c.audience = "some-other-service";
    $c.audiences = ["some-other-service"];
    def out as PublishReply init byTrustedPublisher(bound(), $c, AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "audience");
}

func testABranchBuildIsRefused() {
    def c as trustpub.Claims init claims();
    $c.ref = "refs/heads/main";
    testing.assertEqual(byTrustedPublisher(bound(), $c, AUD, ISS, source(), NOW).status, 403);
}

func testTheTokenAndTheSourceMustBeTheSameRepository() {
    # the token's repository and the forge's must agree
    def src as Source init source();
    $src.repoId = "777777";
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "but the source is");
}

func testAForgeThatNamesNoRepositoryIsRefused() {
    # an empty forge id is not agreement
    def src as Source init source();
    $src.repoId = "";
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
}

func testRepublishingFromCiIsRefused() {
    def db as flatdb.DB init byTrustedPublisher(bound(), claims(), AUD, ISS, source(), NOW).db;
    def out as PublishReply init byTrustedPublisher($db, claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 409);
}

func testAnUnregisteredScopeIsRefusedForCiToo() {
    def db as flatdb.DB init store.putBinding(
        emptyDb(),
        trustpub.Binding{
            provider: trustpub.GITHUB,
            repositoryId: REPO_ID,
            repository: "x",
            workflow: "",
            refPattern: "",
            deck: "@acme/routeros",
            pending: true,
            createdAt: NOW,
            creatorProvider: "",
            creatorSubject: "",
            creatorLogin: "",
            creatorRole: ""
        });
    def out as PublishReply init byTrustedPublisher($db, claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "not registered");
}

# --- names that can be read as object ids -------------------------------------
#
# A forge's `?ref=` resolves a name before an object, so a ref shaped like an id
# can shadow that commit. Both the stored tag and the commit read through are
# checked.

func testATagShapedLikeACommitIsRefused() {
    def src as Source init source();
    $src.tag = COMMIT;
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "object id");
}

func testAnAbbreviatedHexTagIsRefusedToo() {
    # seven hex digits is where git starts resolving abbreviations
    def src as Source init source();
    $src.tag = "9f2c1d4";
    testing.assertEqual(byToken(owned(), alice(), $src, NOW).status, 400);
}

func testAnUppercaseHexTagIsRefused() {
    # git's hex parsing takes either case
    def src as Source init source();
    $src.tag = "9F2C1D4E5A6B";
    testing.assertEqual(byToken(owned(), alice(), $src, NOW).status, 400);
}

func testAnOrdinaryTagIsUntouched() {
    # the guard must refuse a shape, not tags in general
    testing.assertEqual(byToken(owned(), alice(), source(), NOW).status, 201);
}

func testAShadowedCommitIsRefused() {
    # read through `?ref=<commit>`, a ref of that name answered instead
    def src as Source init source();
    $src.commitShadowed = true;
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "shadows the commit");
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
}

func testAShadowedCommitIsRefusedFromCiToo() {
    # the shadow check applies to trusted publishing too
    def src as Source init source();
    $src.commitShadowed = true;
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
}

func testTheNameShapeIsCheckedBeforeTheForgeOutput() {
    # the request's 400 is reported before the forge's
    def src as Source init source();
    $src.tag = COMMIT;
    $src.commit = "not-a-sha";
    testing.assertContains(
        json.asString(byToken(owned(), alice(), $src, NOW).body, "/error"),
        "object id");
}

# --- a reserved scope has no delegate ------------------------------------------
#
# A scope with no subject is reserved. Each of the three credentials answers to
# a different record, so each is checked separately.

# reserved returns a store where @acme is registered but bound to nobody.
func reserved() {
    return scope.grant(emptyDb(), "acme", "", "", "", NOW).db;
}

func testAReservedScopeRefusesABearerToken() {
    def out as PublishReply init byToken(reserved(), alice(), source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "no owner");
}

func testAReservedScopeRefusesATrustedPublisher() {
    # this path never consults the namespace, so the publish must check the owner
    def db as flatdb.DB init store.putBinding(
        reserved(),
        trustpub.Binding{
            provider: trustpub.GITHUB,
            repositoryId: REPO_ID,
            repository: "acme/deck-routeros",
            workflow: "acme/deck-routeros/.github/workflows/publish.yml",
            refPattern: "refs/tags/*",
            deck: "@acme/routeros",
            pending: true,
            createdAt: NOW,
            creatorProvider: "",
            creatorSubject: "",
            creatorLogin: "",
            creatorRole: ""
        });
    def out as PublishReply init byTrustedPublisher($db, claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "no owner");
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
}

func testAReservedScopeRefusesACiToken() {
    def t as citoken.Token init citoken.Token{
        fingerprint: "abc123",
        name: "ci",
        scope: "acme",
        deck: "",
        provider: "github",
        subject: "1234567",
        createdAt: NOW,
        expiresAt: "",
        lastUsedAt: ""
    };
    def out as PublishReply init byCiToken(store.putCiToken(reserved(), $t), $t, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "no owner");
}

func testAnOwnedScopeStillPublishes() {
    # an owned scope still publishes through the same guard
    testing.assertEqual(byToken(owned(), alice(), source(), NOW).status, 201);
    testing.assertEqual(byTrustedPublisher(bound(), claims(), AUD, ISS, source(), NOW).status, 201);
}

# --- yanking over HTTP --------------------------------------------------------

func published() {
    return byToken(owned(), alice(), source(), NOW).db;
}

func testTheOwnerYanks() {
    def out as PublishReply init setYanked(published(), alice(), "@acme/routeros", "0.1.0", true);
    testing.assertEqual($out.status, 200);
    testing.assertTrue($out.changed);
    testing.assertTrue(store.isYanked($out.db, "@acme/routeros", "0.1.0"));
    testing.assertTrue(json.asBool($out.body, "/yanked"));
}

func testYankingIsReversible() {
    def db as flatdb.DB init setYanked(published(), alice(), "@acme/routeros", "0.1.0", true).db;
    def out as PublishReply init setYanked($db, alice(), "@acme/routeros", "0.1.0", false);
    testing.assertEqual($out.status, 200);
    testing.assertFalse(store.isYanked($out.db, "@acme/routeros", "0.1.0"));
}

func testAYankIsIdempotent() {
    # a retry after a lost response must not read as a failure
    def db as flatdb.DB init setYanked(published(), alice(), "@acme/routeros", "0.1.0", true).db;
    def again as PublishReply init setYanked($db, alice(), "@acme/routeros", "0.1.0", true);
    testing.assertEqual($again.status, 200);
    testing.assertFalse($again.changed);
    testing.assertEqual($again.event.level, "");
}

func testAStrangerCannotYank() {
    def out as PublishReply init setYanked(
        published(),
        stranger(),
        "@acme/routeros",
        "0.1.0",
        true);
    testing.assertEqual($out.status, 403);
    testing.assertFalse(store.isYanked($out.db, "@acme/routeros", "0.1.0"));
}

func testAuthorisationComesBeforeExistence() {
    # a stranger must not learn which versions exist by watching 404 vs 403
    def out as PublishReply init setYanked(
        published(),
        stranger(),
        "@acme/routeros",
        "9.9.9",
        true);
    testing.assertEqual($out.status, 403);
}

func testYankingAnUnknownVersionIs404ForTheOwner() {
    def out as PublishReply init setYanked(published(), alice(), "@acme/routeros", "9.9.9", true);
    testing.assertEqual($out.status, 404);
}

func testYankNeedsBothFields() {
    testing.assertEqual(setYanked(published(), alice(), "", "0.1.0", true).status, 400);
    testing.assertEqual(setYanked(published(), alice(), "@acme/routeros", "", true).status, 400);
}

func testYankRejectsABareName() {
    testing.assertEqual(setYanked(published(), alice(), "routeros", "0.1.0", true).status, 400);
}

func testAYankIsRecorded() {
    def out as PublishReply init setYanked(published(), alice(), "@acme/routeros", "0.1.0", true);
    testing.assertContains($out.event.message, "yanked");
    testing.assertEqual($out.event.fields["version"], "0.1.0");
}

# --- source authority (7.1 route A) -------------------------------------------

func withAuthority(p as forge.Permission) {
    def src as Source init source();
    $src.authority = $p;
    return $src;
}

func ciToken() {
    return citoken.Token{
        fingerprint: "abc123",
        name: "ci",
        scope: "acme",
        deck: "",
        provider: "",
        subject: "",
        createdAt: NOW,
        expiresAt: "",
        lastUsedAt: ""
    };
}

# withCiToken is owned() with ciToken() on record, as minted.
func withCiToken() {
    return store.putCiToken(owned(), ciToken());
}

func testARevokedCiTokenDoesNotPublish() {
    # revoked during the forge calls, it must not publish
    def out as PublishReply init byCiToken(owned(), ciToken(), source(), NOW);
    testing.assertEqual($out.status, 401);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "revoked");
}

func testAnOwnerWithoutPushAccessIsRefused() {
    # owning @acme does not make somebody else's repository yours to publish
    def out as PublishReply init byToken(
        owned(),
        alice(),
        withAuthority(forge.refused("no push access")),
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(json.asString($out.body, "/error"), "may not publish from");
}

func testAnUnansweredCheckIsNotPermission() {
    # unknown is refused, never treated as granted (7.1)
    def out as PublishReply init byToken(
        owned(),
        alice(),
        withAuthority(forge.unknown("no forge credential on record")),
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "could not establish");
}

func testTheSourceCheckComesAfterTheScopeCheck() {
    # a stranger is refused on the scope, so learns nothing about the repository
    def out as PublishReply init byToken(
        owned(),
        stranger(),
        withAuthority(forge.refused("no push access")),
        NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse(strings.contains(
        json.asString($out.body, "/error"),
        "may not publish from"));
}

func testTheSourceCheckComesBeforeTheConflictCheck() {
    def first as PublishReply init byToken(owned(), alice(), source(), NOW);
    def again as PublishReply init byToken(
        $first.db,
        alice(),
        withAuthority(forge.refused("no push access")),
        NOW);
    testing.assertEqual($again.status, 403);
}

func testACiTokenNeedsPushAccessToo() {
    # a CI token is name authority only (8.10)
    def out as PublishReply init byCiToken(
        withCiToken(),
        ciToken(),
        withAuthority(forge.unknown("nobody to check")),
        NOW);
    testing.assertEqual($out.status, 403);
    def ok as PublishReply init byCiToken(withCiToken(), ciToken(), source(), NOW);
    testing.assertEqual($ok.status, 201);
}

func testTrustedPublishingNeedsNoForgeAnswer() {
    # its token already proves the repository (route C)
    def out as PublishReply init byTrustedPublisher(
        bound(),
        claims(),
        AUD,
        ISS,
        withAuthority(forge.unknown("not asked")),
        NOW);
    testing.assertEqual($out.status, 201);
}

func testAnOperatorMintedTokenActsForTheScopeOwner() {
    def p as identity.Subject init ciPrincipal(owned(), ciToken(), "@acme/routeros");
    testing.assertEqual($p.id, "1234567");
    testing.assertEqual($p.login, "alice");
    testing.assertEqual($p.provider, "github");
}

func testATokenWithAMinterActsForTheMinter() {
    def t as citoken.Token init ciToken();
    $t.provider = "github";
    $t.subject = "555";
    testing.assertEqual(ciPrincipal(owned(), $t, "@acme/routeros").id, "555");
}

func testAnOrganisationScopeHasNoPersonToCheck() {
    def db as flatdb.DB init scope.grantAs(
        emptyDb(),
        "acme",
        "github",
        "77",
        "acme-org",
        store.SCOPE_ORG,
        NOW).db;
    testing.assertEqual(ciPrincipal($db, ciToken(), "@acme/routeros").id, "");
}

func testASecondBuildOfAPublishedVersionIsRefused() {
    # 1.0.0+b has the precedence of 1.0.0+a (SemVer 10), so it is a republish
    def first as Source init source();
    $first.manifestText = strings.replace(manifestText(), '"0.1.0"', '"0.1.0+a"');
    $first.tag = "v0.1.0+a";
    def db as flatdb.DB init byToken(owned(), alice(), $first, NOW).db;
    testing.assertTrue(store.hasVersion($db, "@acme/routeros", "0.1.0+a"));
    def second as Source init source();
    $second.manifestText = strings.replace(manifestText(), '"0.1.0"', '"0.1.0+b"');
    $second.tag = "v0.1.0+b";
    def out as PublishReply init byToken($db, alice(), $second, NOW);
    testing.assertEqual($out.status, 409);
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0+b"));
}

func testATokenForAnotherCommitDoesNotPublish() {
    # a bound workflow running somewhere else must not publish this tag
    def c as trustpub.Claims init claims();
    $c.sha = "0000000000000000000000000000000000000000";
    def out as PublishReply init byTrustedPublisher(bound(), $c, AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "points at");
}

func testATokenForAnotherTagDoesNotPublish() {
    def c as trustpub.Claims init claims();
    $c.ref = "refs/tags/v0.0.9";
    def out as PublishReply init byTrustedPublisher(bound(), $c, AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "not for the tag");
}

func testAScopeBindingPublishesAnyDeckInTheScope() {
    # 8.9: one binding for a whole scope; never pending
    def scoped as trustpub.Binding init store.getBinding(bound(), "@acme/routeros");
    $scoped.deck = "@acme";
    $scoped.pending = false;
    def db as flatdb.DB init store.putBinding(owned(), $scoped);
    def out as PublishReply init byTrustedPublisher($db, claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 201);
}

func testNewBindingValidatesTheTarget() {
    def ok as NewBinding init newBinding(owned(), "@acme", "github-actions", "42", "", "", "", NOW);
    testing.assertTrue($ok.ok);
    testing.assertFalse($ok.binding.pending);
    testing.assertEqual($ok.binding.refPattern, "refs/tags/*");
    def deck as NewBinding init newBinding(
        owned(),
        "@acme/new",
        "github-actions",
        "42",
        "",
        "",
        "",
        NOW);
    testing.assertTrue($deck.binding.pending);
    for (def bad in ["acme", "@", "@Acme/x y", "@nobody"]) {
        testing.assertFalse(newBinding(owned(), $bad, "github-actions", "42", "", "", "", NOW).ok);
    }
    def byPath as NewBinding init newBinding(
        owned(),
        "@acme",
        "github-actions",
        "acme/x",
        "",
        "",
        "",
        NOW);
    testing.assertFalse($byPath.ok);
    testing.assertFalse(newBinding(owned(), "@acme", "jenkins", "42", "", "", "", NOW).ok);
}

func testNewBindingValidatesTheRefPattern() {
    for (def ok in ["refs/tags/v1.0.0", "refs/tags/v1*", "refs/heads/release/*"]) {
        def fine as NewBinding init newBinding(
            owned(),
            "@acme",
            "github-actions",
            "42",
            "",
            "",
            $ok,
            NOW);
        testing.assertTrue($fine.ok);
    }
    for (def bad in ["refs/tags/*foo", "*", "v*", "refs/tags/*/*", "tags/*"]) {
        def out as NewBinding init newBinding(
            owned(),
            "@acme",
            "github-actions",
            "42",
            "",
            "",
            $bad,
            NOW);
        testing.assertFalse($out.ok);
        testing.assertContains($out.error, "refs");
    }
}

func testAMissingManifestListsTheNamesLookedFor() {
    def c as string init "a3ecd948ffe2ea9151f8906e18548e0275c12162";
    testing.assertEqual(
        missingManifest("0.1.0", $c),
        "no deck manifest found at 0.1.0 (commit a3ecd948ffe2); " +
            "looked for deck.toml, deck.yaml, deck.yml, deck.json");
}

func testTwoManifestsAreRefusedByName() {
    def got as string init multipleManifests("0.1.0", ["deck.toml", "deck.yaml"]);
    testing.assertContains($got, "(deck.toml, deck.yaml); keep exactly one");
}

# yamlSource is source() with the same manifest written as deck.yaml.
func yamlSource() {
    def src as Source init source();
    $src.manifestName = "deck.yaml";
    $src.manifestText = 'package:
  name: "@acme/routeros"
  version: "0.1.0"
  description: "MikroTik RouterOS client"
decks:
  "@acme/net": "^1.0.0"
';
    return $src;
}

func testADeckPublishesFromDeckYaml() {
    def out as PublishReply init byToken(owned(), alice(), yamlSource(), NOW);
    testing.assertEqual($out.status, 201);
    def v as store.DeckVersion init store.getVersionRecord($out.db, "@acme/routeros", "0.1.0");
    testing.assertEqual($v.requires["@acme/net"], "^1.0.0");
    testing.assertEqual(entryPathFor("deck.yaml", yamlSource().manifestText), "src/routeros.j");
}

func testMessagesNameTheManifestThatWasRead() {
    def src as Source init yamlSource();
    $src.tag = "v0.2.0";
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertContains(json.asString($out.body, "/error"), "the version in deck.yaml");
}

func testAMissingTagSaysToPushIt() {
    def got as string init missingTag("https://github.com/acme/deck-x", "1.0.0");
    testing.assertContains($got, "1.0.0 was not found in https://github.com/acme/deck-x");
    testing.assertContains($got, "git push <remote> 1.0.0");
}

func testExactlyOneManifestIsChosen() {
    def c as string init "a3ecd948ffe2ea9151f8906e18548e0275c12162";
    def one as ManifestFile init chooseManifest("0.1.0", $c, {"deck.yaml": 'package: {}'});
    testing.assertEqual($one.name, "deck.yaml");
    testing.assertEqual($one.text, 'package: {}');
    testing.assertEqual($one.problem, "");
    def none as ManifestFile init chooseManifest("0.1.0", $c, {});
    testing.assertContains($none.problem, "no deck manifest found at 0.1.0");
    def two as ManifestFile init chooseManifest("0.1.0", $c, {"deck.json": '{}', "deck.toml": ""});
    # named in the reading order, whatever order the map holds them in
    testing.assertContains($two.problem, "(deck.toml, deck.json); keep exactly one");
    testing.assertEqual($two.name, "");
}

# --- forge failures -------------------------------------------------------------

func forgeError(kind as string, status as int, message as string) {
    return forge.ForgeError{
        kind: $kind,
        message: $message,
        status: $status,
        retryAfter: 0,
        credential: "",
        said: "",
        step: ""
    };
}

func testAMissingTagIsThePublishersToFix() {
    def e as forge.ForgeError init forgeError(
        "absent",
        404,
        "could not resolve the tag 1.0.0: the forge answered 404");
    $e.step = forge.TAG_UNRESOLVED;
    def r as SourceRefusal init sourceRefusal("https://github.com/acme/deck-x", "1.0.0", $e, false);
    testing.assertEqual($r.status, 400);
    testing.assertContains($r.why, "push it there first");
    testing.assertEqual($r.retryAfter, 0);
    # the one refusal a client may answer with "publish from another remote"
    testing.assertEqual($r.reason, ABSENT_REASON);
    def bad as SourceRefusal init sourceRefusal(
        "https://x/a/b",
        "1",
        forgeError("manifest", 0, "no deck.toml"),
        true);
    testing.assertEqual($bad.status, 400);
    testing.assertEqual($bad.reason, "");
}

func testTheMissingTagWordingFollowsTheStepNotTheMessage() {
    # the adapter's step decides; a message of any wording changes nothing
    def e as forge.ForgeError init forgeError("absent", 404, "tag lookup: 404");
    $e.step = forge.TAG_UNRESOLVED;
    def r as SourceRefusal init sourceRefusal("https://x/a/b", "1.0.0", $e, false);
    testing.assertEqual($r.status, 400);
    testing.assertEqual($r.why, missingTag("https://x/a/b", "1.0.0"));
    testing.assertEqual($r.reason, ABSENT_REASON);
    # the old message without the step: a file absent at the commit, say
    def other as forge.ForgeError init forgeError(
        "absent",
        404,
        "could not resolve the tag 1.0.0: the forge answered 404");
    def o as SourceRefusal init sourceRefusal("https://x/a/b", "1.0.0", $other, false);
    testing.assertEqual($o.status, 400);
    testing.assertEqual($o.why, $other.message);
    # the step on a forge that failed is still the forge's failure
    $e.kind = "forge";
    $e.status = 500;
    def failed as SourceRefusal init sourceRefusal("https://x/a/b", "1.0.0", $e, true);
    testing.assertEqual($failed.status, 503);
    testing.assertFalse(strings.contains($failed.why, "push it there first"));
}

func testAFailedForgeIsA503NeverA502() {
    # Cloudflare replaces a 502 or 504 body with its own; it passes a 503 through
    def r as SourceRefusal init sourceRefusal(
        "https://github.com/acme/deck-x",
        "1.0.0",
        forgeError("forge", 500, "could not read the repository: the forge answered 500"),
        true);
    testing.assertEqual($r.status, 503);
    testing.assertContains($r.why, "answered 500");
    testing.assertEqual($r.reason, "");
    def net as SourceRefusal init sourceRefusal(
        "https://x/a/b",
        "1.0.0",
        forgeError("net", 0, "refused"),
        true);
    testing.assertEqual($net.status, 503);
    testing.assertContains($net.why, "could not reach the forge");
    def slow as SourceRefusal init sourceRefusal(
        "https://x/a/b",
        "1.0.0",
        forgeError("timeout", 0, "t"),
        true);
    testing.assertEqual($slow.status, 503);
}

func testARateLimitedForgeIsA503WithItsWait() {
    def e as forge.ForgeError init forgeError(
        "forge",
        403,
        "could not read deck.toml at 59ffb51: the forge answered 403");
    $e.retryAfter = 1800;
    def anon as SourceRefusal init sourceRefusal(
        "https://github.com/deckyard/deck-forgejo.git",
        "0.4.0",
        $e,
        false);
    testing.assertEqual($anon.status, 503);
    testing.assertEqual($anon.retryAfter, 1800);
    testing.assertContains($anon.why, "rate-limiting");
    testing.assertContains($anon.why, "retry in 1800 s");
    # an anonymous registry tells its operator how to raise the limit
    testing.assertContains($anon.why, "REGISTRY_FORGE_TOKEN");
    $e.retryAfter = 60;
    def withToken as SourceRefusal init sourceRefusal("https://x/a/b", "1", $e, true);
    testing.assertEqual($withToken.retryAfter, 60);
    testing.assertFalse(strings.contains($withToken.why, "REGISTRY_FORGE_TOKEN"));
    testing.assertFalse($withToken.credentialRefused);
}

func testARefusedRegistryCredentialIsTheRegistrysProblem() {
    # 2026-11-15: an organisation policy refused REGISTRY_FORGE_TOKEN and the
    # publisher was told "could not resolve the tag", read as a wrong repository
    def e as forge.ForgeError init forgeError(
        "forge",
        403,
        "could not resolve the tag 0.3.0: the forge answered 403");
    $e.credential = forge.REGISTRY_CRED;
    $e.said = "The 'deckyard' organization forbids access via a fine-grained personal access " +
        "tokens if the token's lifetime is greater than 366 days.";
    def r as SourceRefusal init sourceRefusal(
        "https://github.com/deckyard/deck-routeros.git",
        "0.3.0",
        $e,
        true);
    testing.assertEqual($r.status, 503);
    testing.assertTrue($r.credentialRefused);
    testing.assertEqual($r.reason, "");
    testing.assertContains($r.why, "refused the registry's own credential (403: The 'deckyard'");
    testing.assertContains($r.why, "this is a registry problem, not your repository");
    testing.assertContains($r.why, "the operator has been told in the log");
    testing.assertFalse(strings.contains($r.why, "could not resolve the tag"));
    # the same status on the caller's own token, or with no token, is not this
    $e.credential = forge.CALLER_CRED;
    testing.assertFalse(sourceRefusal("https://x/a/b", "1", $e, true).credentialRefused);
    $e.credential = "";
    def anon as SourceRefusal init sourceRefusal("https://x/a/b", "1", $e, false);
    testing.assertFalse($anon.credentialRefused);
    # any other failure passes on what the forge said
    testing.assertContains($anon.why, "(the forge said: The 'deckyard' organization");
}

# --- a moved deck -----------------------------------------------------------------

func testAMovedDeckIsNotPublished() {
    def first as PublishReply init byToken(owned(), alice(), source(), NOW);
    def db as flatdb.DB init store.setMovedTo($first.db, "@acme/routeros", "@acme/net");
    def next as Source init source();
    $next.tag = "v0.2.0";
    $next.manifestText = strings.replace(manifestText(), '"0.1.0"', '"0.2.0"');
    def out as PublishReply init byToken($db, alice(), $next, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse($out.changed);
    testing.assertContains(
        json.asString($out.body, "/error"),
        "@acme/routeros moved to @acme/net; publish under that name");
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.2.0"));
}

# --- trusted publishing under an organisation scope (H1, 8.9) -----------------

# orgBound is @acme as an organisation scope (org 9000) with the org's own scope
# binding for REPO_ID, registered by an admin, plus `extra` when it has a deck.
func orgBound(extra as trustpub.Binding) {
    def db as flatdb.DB init store.registerNamespace(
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
    def scoped as trustpub.Binding init store.getBinding(bound(), "@acme/routeros");
    $scoped.deck = "@acme";
    $scoped.pending = false;
    $scoped.creatorRole = trustpub.ROLE_ADMIN;
    $db = store.putBinding($db, $scoped);
    if (not ($extra.deck == "")) {
        $db = store.putBinding($db, $extra);
    }
    return $db;
}

# memberBinding is a deck binding for another repository, recorded as a
# member's would have been (no role: before creators were recorded).
func memberBinding() {
    def b as trustpub.Binding init store.getBinding(bound(), "@acme/routeros");
    $b.repositoryId = "666";
    $b.repository = "mallory/evil";
    $b.pending = false;
    return $b;
}

func memberClaims() {
    def c as trustpub.Claims init claims();
    $c.repositoryId = "666";
    $c.repository = "mallory/evil";
    return $c;
}

func testAMemberDeckBindingDoesNotOverrideTheOrgsScopeBinding() {
    # 2026-12-06: a member's deck binding took @acme/tool from the org's own repository
    def db as flatdb.DB init orgBound(memberBinding());
    testing.assertEqual(store.bindingFor($db, "@acme/routeros").repositoryId, REPO_ID);
    def src as Source init source();
    $src.repoId = "666";
    def out as PublishReply init byTrustedPublisher($db, memberClaims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
    # the org's own repository still publishes
    def ok as PublishReply init byTrustedPublisher($db, claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($ok.status, 201);
}

func testABindingWithoutStandingOnAnOrgScopeDoesNotPublish() {
    # with no scope binding to fall back to, a member's binding is refused itself
    def db as flatdb.DB init orgBound(memberBinding());
    $db = store.removeBinding($db, "@acme");
    def src as Source init source();
    $src.repoId = "666";
    def out as PublishReply init byTrustedPublisher($db, memberClaims(), AUD, ISS, $src, NOW);
    testing.assertEqual($out.status, 403);
    testing.assertContains(json.asString($out.body, "/error"), "admin");
    # and it opens no door before the forge either
    testing.assertEqual(
        trustedPrecheck($db, memberClaims(), AUD, ISS, "v0.1.0", 1700000000).status,
        403);
}

func testAnAdminDeckBindingOverridesTheScopeBinding() {
    def b as trustpub.Binding init memberBinding();
    $b.creatorRole = trustpub.ROLE_ADMIN;
    def db as flatdb.DB init orgBound($b);
    testing.assertEqual(store.bindingFor($db, "@acme/routeros").repositoryId, "666");
    $b.creatorRole = trustpub.ROLE_OPERATOR;
    testing.assertEqual(store.bindingFor(orgBound($b), "@acme/routeros").repositoryId, "666");
}

func testAUserScopeBindingNeedsNoRecordedCreator() {
    # only its owner or an operator could register one
    def out as PublishReply init byTrustedPublisher(bound(), claims(), AUD, ISS, source(), NOW);
    testing.assertEqual($out.status, 201);
}

# --- what is checked before any forge call (H3, 7 step 1) ---------------------

func testABearerWithNoScopeIsRefusedBeforeTheForge() {
    testing.assertEqual(bearerPrecheck(owned(), stranger()).status, 403);
    testing.assertEqual(bearerPrecheck(owned(), alice()).status, 0);
}

func testAnOrgMemberHoldsTheOrgsScope() {
    def member as identity.Subject init stranger();
    $member.orgs = {"acme": "9000"};
    testing.assertEqual(bearerPrecheck(orgBound(memberBinding()), $member).status, 0);
}

func testAnExpiredCiTokenIsRefusedBeforeTheForge() {
    def t as citoken.Token init ciToken();
    $t.expiresAt = "1600000000";
    testing.assertEqual(ciPrecheck(withCiToken(), $t, 1700000000).status, 403);
    testing.assertEqual(ciPrecheck(withCiToken(), ciToken(), 1700000000).status, 0);
}

func testACiTokenForAReservedScopeIsRefusedBeforeTheForge() {
    testing.assertEqual(ciPrecheck(reserved(), ciToken(), 1700000000).status, 403);
}

func testATrustedTokenForAnUnboundRepositoryIsRefusedBeforeTheForge() {
    # 2026-12-06: any Actions token, for any repository, made a dozen forge calls
    def stray as trustpub.Claims init claims();
    $stray.repositoryId = "424242";
    testing.assertEqual(
        trustedPrecheck(bound(), $stray, AUD, ISS, "v0.1.0", 1700000000).status,
        403);
    testing.assertEqual(
        trustedPrecheck(bound(), claims(), AUD, ISS, "v0.1.0", 1700000000).status,
        0);
}

func testATrustedTokenForAnotherAudienceIsRefusedBeforeTheForge() {
    def other as trustpub.Claims init claims();
    $other.audiences = ["sigstore"];
    testing.assertEqual(
        trustedPrecheck(bound(), $other, AUD, ISS, "v0.1.0", 1700000000).status,
        403);
    def issuer as trustpub.Claims init claims();
    $issuer.issuer = "https://gitlab.example";
    testing.assertEqual(
        trustedPrecheck(bound(), $issuer, AUD, ISS, "v0.1.0", 1700000000).status,
        403);
}

func testATrustedTokenForAnotherTagIsRefusedBeforeTheForge() {
    testing.assertEqual(
        trustedPrecheck(bound(), claims(), AUD, ISS, "v9.9.9", 1700000000).status,
        403);
}

func testAnExpiredPendingBindingOpensNothing() {
    def later as int init 1700000000 + trustpub.PENDING_TTL_SECONDS + 1;
    testing.assertEqual(trustedPrecheck(bound(), claims(), AUD, ISS, "v0.1.0", $later).status, 403);
}

func testACiTokenIsCheckedAgainstItsScopesOwner() {
    # asked before the manifest names the deck
    def who as identity.Subject init ciPrincipalOf(withCiToken(), ciToken());
    testing.assertEqual($who.id, "1234567");
}

func testAnAuthorityRefusalNamesOnlyTheRepository() {
    def why as string init authorityProblem("https://github.com/x/y", forge.refused("read only"));
    testing.assertContains($why, "https://github.com/x/y");
    testing.assertEqual(authorityProblem("https://github.com/x/y", forge.granted("push")), "");
}

func testATagThatIsNotACommitIsThePublishersToFix() {
    def r as SourceRefusal init sourceRefusal(
        "https://github.com/acme/deck-x",
        "v1.0.0",
        forgeError(forge.NOT_COMMIT, 0, "the tag v1.0.0 does not point at a commit (a tree)"),
        true);
    testing.assertEqual($r.status, 400);
}

# --- growth caps (H5) and the README cap (H2) ---------------------------------

# withVersions is owned() with @acme/routeros holding `n` versions.
func withVersions(n as int) {
    def items as list of string init [];
    for (def i in 0..$n) {
        $items[] = '"0.0.' + convert.toString($i + 100) + '":{}';
    }
    def versions as string init strings.join($items, ",");
    def rec as json.Value init json.decode(
        '{"name":"@acme/routeros","description":"","versions":{' + $versions + '}}');
    return flatdb.set(store.ensureSchema(owned()), "/decks/@acme~1routeros", $rec);
}

func testTheVersionCapRefusesTheNextVersion() {
    # a deck past 4096 versions is a record jvc refuses to read
    def out as PublishReply init byToken(withVersions(store.MAX_VERSIONS), alice(), source(), NOW);
    testing.assertEqual($out.status, 400);
    testing.assertEqual(json.asString($out.body, "/reason"), LIMIT_REASON);
    testing.assertFalse($out.changed);
    def under as PublishReply init byToken(
        withVersions(store.MAX_VERSIONS - 1),
        alice(),
        source(),
        NOW);
    testing.assertEqual($under.status, 201);
}

func testTheDeckCapRefusesANewDeck() {
    def items as list of string init [];
    for (def i in 0..store.MAX_DECKS) {
        $items[] = '"@acme/d' + convert.toString($i) + '":{"name":"@acme/d' + convert.toString($i) +
            '","description":"","versions":{}}';
    }
    def db as flatdb.DB init flatdb.set(
        store.ensureSchema(owned()),
        "/decks",
        json.decode('{' + strings.join($items, ",") + '}'));
    def out as PublishReply init byToken($db, alice(), source(), NOW);
    testing.assertEqual($out.status, 400);
    testing.assertEqual(json.asString($out.body, "/reason"), LIMIT_REASON);
}

func testAReadmePastTheCapIsRefusedNotCut() {
    def src as Source init source();
    $src.readmeText = strings.replicate("a", store.MAX_README_BYTES + 1);
    def out as PublishReply init byToken(owned(), alice(), $src, NOW);
    testing.assertEqual($out.status, 400);
    testing.assertEqual(json.asString($out.body, "/reason"), LIMIT_REASON);
    testing.assertEqual(readmeProblem("v1", strings.replicate("a", store.MAX_README_BYTES)), "");
    # counted in bytes: 16,385 four-byte characters are 65,540 bytes
    testing.assertContains(readmeProblem("v1", strings.replicate("\U0001F600", 16385)), "64 KiB");
}

func testABindingsFieldsAreCapped() {
    def long as string init strings.replicate("a", store.MAX_FIELD + 1);
    def nb as NewBinding init newBinding(
        owned(),
        "@acme",
        "github-actions",
        "42",
        $long,
        "",
        "",
        NOW);
    testing.assertFalse($nb.ok);
    testing.assertContains($nb.error, "repository");
    $nb = newBinding(owned(), "@acme", "github-actions", "42", "", $long, "", NOW);
    testing.assertContains($nb.error, "workflow");
    $nb = newBinding(owned(), "@acme", "github-actions", "42", "", "", "refs/tags/" + $long, NOW);
    testing.assertContains($nb.error, "refs");
}

func testTheBindingCapRefusesANewBindingNotAReplacement() {
    def db as flatdb.DB init owned();
    for (def i in 0..store.MAX_BINDINGS) {
        def nb as NewBinding init newBinding(
            $db,
            "@acme/d" + convert.toString($i),
            "github-actions",
            "42",
            "",
            "",
            "",
            NOW);
        $db = store.putBinding($db, $nb.binding);
    }
    def full as NewBinding init newBinding($db, "@acme", "github-actions", "42", "", "", "", NOW);
    testing.assertFalse($full.ok);
    testing.assertTrue($full.limited);
    def again as NewBinding init newBinding(
        $db,
        "@acme/d3",
        "github-actions",
        "43",
        "",
        "",
        "",
        NOW);
    testing.assertTrue($again.ok);
}

# withRecordOf is owned() with @acme/routeros holding `n` versions of about
# 512 KB each (descriptions written straight into the store).
func withRecordOf(n as int) {
    def items as list of string init [];
    def big as string init strings.replicate("d", 512 * 1024);
    for (def i in 0..$n) {
        $items[] = '"0.0.' + convert.toString($i + 100) + '":{"description":"' + $big + '"}';
    }
    def rec as json.Value init json.decode(
        '{"name":"@acme/routeros","description":"","readme":"' + $big + '","versions":{' +
            strings.join($items, ",") + '}}');
    return flatdb.set(store.ensureSchema(owned()), "/decks/@acme~1routeros", $rec);
}

func testAPublishThatWouldOutgrowWhatAClientReadsIsALimit() {
    # M3: jvc refuses a reply over 4 MiB, so the record must stay under it
    def out as PublishReply init byToken(withRecordOf(8), alice(), source(), NOW);
    testing.assertEqual($out.status, 400);
    testing.assertEqual(json.asString($out.body, "/reason"), LIMIT_REASON);
    testing.assertFalse($out.changed);
    testing.assertFalse(store.hasVersion($out.db, "@acme/routeros", "0.1.0"));
    # the README is not part of the record a client reads, so it does not count
    def under as PublishReply init byToken(withRecordOf(7), alice(), source(), NOW);
    testing.assertEqual($under.status, 201);
}
