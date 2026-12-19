# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * `POST /publish`, as pure data (specification 7).
 *
 * A publish names a repository and a tag; the forge resolves the tag to a
 * commit and reads its manifest (`deck.toml`, `deck.yaml`, `deck.yml` or
 * `deck.json`) at that commit, and the record comes from there.
 * The request cannot name the deck, so the scope check checks a fact, not a
 * claim.
 *
 * Authorisation covers the halves of 7.1 differently:
 *
 * - **A bearer token** identifies a person and establishes name authority
 *   through the scope binding; source authority is route A, the forge's answer
 *   in `Source.authority` (route B, signed tags, is not built).
 * - **A CI identity token** (8.9) identifies a workload; its repository claim is
 *   the forge attesting where the build ran (route C), settling both halves.
 *
 * Everything here is a function of the store and its arguments. The forge calls
 * that produce a `Source` happen in `bin/serve`, so the order of checks is
 * testable without a network.
 * @module publishview
 * @example
 * import "./publishview.j" as publishview;
 * def out as publishview.PublishReply init publishview.byToken($db, $who, $src, $now);
 * # if (out.changed) { store.save(out.db); }
 */

use json;
use strings;
use convert;
use maps;
use encoding;
import "flatdb.j" as flatdb;
import "./store.j" as store;
import "./scope.j" as scope;
import "./identity.j" as identity;
import "./policy.j" as policy;
import "./manifest.j" as manifest;
import "./trustpub.j" as trustpub;
import "./deckname.j" as deckname;
import "./audit.j" as audit;
import "./citoken.j" as citoken;
import "./forge.j" as forge;

/**
 * What the forge produced for a publish request, assembled by the caller.
 * @field repository {string} the clone URL that was published from
 * @field tag {string} the tag named in the request, kept for display
 * @field commit {string} the 40-hex commit that tag resolved to (the pin)
 * @field repoId {string} the forge's immutable numeric repository id
 * @field repoOwnerId {string} the numeric id of the owning account
 * @field repoOwner {string} the owner's name, a display label
 * @field manifestName {string} which manifest the commit holds, one of
 *     `manifest.FILENAMES`; it decides how `manifestText` is decoded
 * @field manifestText {string} the bytes of that manifest at that commit
 * @field readmeText {string} the bytes of `README.md` at that commit ("" when
 *     the repository has none; a deck without one is not an error)
 * @field commitShadowed {bool} true when the repository also holds a branch or
 *     tag named exactly like the resolved commit, so the manifest may not have
 *     come from the commit (see `checkSource`)
 * @field entryPresent {bool} true when the tree at that commit holds the entry
 *     module the manifest's name implies, `src/<deck>.j` (specification 6.1)
 * @field authority {forge.Permission} what the forge said about the publishing
 *     account's push access to the repository (7.1 route A); unused by trusted
 *     publishing, whose token already proves the repository
 */
export def struct Source {
    repository as string,
    tag as string,
    commit as string,
    repoId as string,
    repoOwnerId as string,
    repoOwner as string,
    manifestName as string,
    manifestText as string,
    readmeText as string,
    commitShadowed as bool,
    entryPresent as bool,
    authority as forge.Permission
};

/**
 * The outcome of a publish: the response, and the store it wants persisted.
 * @field status {int} the HTTP status
 * @field body {json.Value} the response body
 * @field db {flatdb.DB} the resulting store
 * @field changed {bool} true when the store was edited and should be saved
 * @field event {audit.Event} what to record in the operational log
 */
export def struct PublishReply {
    status as int,
    body as json.Value,
    db as flatdb.DB,
    changed as bool,
    event as audit.Event
};

# refuse builds a reply that leaves the store untouched. Refusals are logged too,
# since that is how a misconfigured pipeline shows up for an operator.
func refuse(db as flatdb.DB, status as int, reason as string) {
    def body as json.Value init json.map();
    $body = json.set($body, "/error", $reason);
    return PublishReply{
        status: $status,
        body: $body,
        db: $db,
        changed: false,
        event: audit.publishRefused($reason, $status)
    };
}

/** The refusal's `reason` when a size or count cap would be passed. */
export def const LIMIT_REASON as string init "limit";

# refuseLimit is `refuse` for a cap the publish would pass (kind "limit"),
# marked with `LIMIT_REASON` so a client never reads the message for it.
func refuseLimit(db as flatdb.DB, status as int, reason as string) {
    def out as PublishReply init refuse($db, $status, $reason);
    $out.body = json.set($out.body, "/reason", LIMIT_REASON);
    return $out;
}

/**
 * Validate a `Source` before anything is decided from it.
 *
 * The commit becomes the record's identity, so an abbreviated or malformed SHA
 * is refused before it is stored as the pin.
 * @param src {Source} the forge's output
 * @return {string} "" when usable, or the complaint
 */
export func checkSource(src as Source) as string {
    if (strings.trim($src.repository) == "") {
        return "missing `repository`";
    }
    if (strings.trim($src.tag) == "") {
        return "missing `tag`";
    }
    # A tag shaped like an object id is refused: served as `ref`, a client that
    # resolves names before objects would fetch what that ref points at while the
    # record still reads as pinned.
    if (store.isObjectIdLike($src.tag)) {
        return "the tag " + $src.tag + " is shaped like a git object id, " +
            "which a client can resolve as a commit; publish from a tag that " +
            "cannot be read as one, such as v" + $src.tag;
    }
    if (not store.isCommit($src.commit)) {
        return "the tag did not resolve to a full commit SHA: " + $src.commit;
    }
    # The manifest was read through the forge's ref-or-sha parameter, which
    # resolves a name before an object, so a ref named after the commit means
    # the bytes in hand came from that ref. Refused, since they are already wrong.
    if ($src.commitShadowed) {
        return "the repository has a branch or tag named " + $src.commit +
            ", which shadows the commit of that id; delete it and publish again";
    }
    return "";
}

/**
 * The refusal for a commit without a manifest (specification 7, step 3).
 * @param tag {string} the tag published
 * @param commit {string} the commit it resolved to
 * @return {string} the message for a 400
 */
export func missingManifest(tag as string, commit as string) as string {
    return "no deck manifest found at " + $tag + " (commit " + $commit[..12] +
        "); looked for " + strings.join(manifest.FILENAMES, ", ");
}

/**
 * The manifest a commit holds, chosen from what the forge returned.
 * @field name {string} which one, from `manifest.FILENAMES` ("" on a problem)
 * @field text {string} its bytes
 * @field problem {string} why none can be used, for a 400; "" when one can
 */
export def struct ManifestFile {
    name as string,
    text as string,
    problem as string
};

/**
 * Choose the commit's manifest: exactly one of `manifest.FILENAMES` must be
 * there. None, or more than one, is the publisher's to fix (specification 7,
 * step 3).
 * @param tag {string} the tag published
 * @param commit {string} the commit it resolved to
 * @param found {map of string to string} manifest name to bytes, for each the
 *     forge returned at the commit
 * @return {ManifestFile} the manifest, or `problem` set
 */
export func chooseManifest(
    tag as string,
    commit as string,
    found as map of string to string) as ManifestFile {
    def names as list of string init [];
    for (def name in manifest.FILENAMES) {
        if (maps.has($found, $name)) {
            $names[] = $name;
        }
    }
    if (len($names) == 0) {
        return ManifestFile{name: "", text: "", problem: missingManifest($tag, $commit)};
    }
    if (len($names) > 1) {
        return ManifestFile{name: "", text: "", problem: multipleManifests($tag, $names)};
    }
    return ManifestFile{name: $names[0], text: $found[$names[0]], problem: ""};
}

/**
 * The refusal for a commit holding more than one manifest. Which one counts
 * would depend on the reader, so none does, as clients refuse it locally.
 * @param tag {string} the tag published
 * @param found {list of string} the manifests the commit holds
 * @return {string} the message for a 400
 */
export func multipleManifests(tag as string, found as list of string) as string {
    return "more than one deck manifest at " + $tag + " (" + strings.join($found, ", ") +
        "); keep exactly one";
}

/**
 * The refusal for a tag the forge does not know: usually one tagged locally but
 * never pushed to the remote published from.
 * @param repository {string} the repository URL
 * @param tag {string} the tag
 * @return {string} the message for a 400
 */
export func missingTag(repository as string, tag as string) as string {
    return "the tag " + $tag + " was not found in " + $repository +
        "; push it there first (git push <remote> " + $tag + ")";
}

/**
 * How a publish whose forge reads failed is answered.
 * @field status {int} the HTTP status: 400 for the publisher's to fix, 503 for
 *     a forge that failed (never 502 or 504, which a CDN replaces)
 * @field why {string} the reason, for the client and the log
 * @field retryAfter {int} seconds for a `Retry-After` header, 0 for none
 * @field reason {string} what a client may act on, sent as the reply's
 *     `reason`: `ABSENT_REASON` when the forge has no such repository or tag
 *     (the publisher may be publishing from the wrong remote), `LIMIT_REASON`
 *     for a file past a size cap, else ""
 * @field credentialRefused {bool} the forge refused the registry's own token:
 *     the operator's to fix, logged as `forge credential refused`
 */
export def struct SourceRefusal {
    status as int,
    why as string,
    retryAfter as int,
    reason as string,
    credentialRefused as bool
};

/** `SourceRefusal.reason` when the forge has no such repository or tag. */
export def const ABSENT_REASON as string init "absent";

/**
 * The publish refusal's `reason` when the repository is on a host this
 * registry does not read from (`Forge.handles`).
 */
export def const HOST_REASON as string init "host";

/**
 * The answer to a publish whose forge reads threw. Pure.
 *
 * Not there (`absent`), a manifest that is missing or doubled, a tag that does
 * not end at a commit (`forge.NOT_COMMIT`), or a file past a size cap ("limit")
 * is the publisher's to fix (5.7: 400). A forge that failed is a 503; one that is
 * rate-limiting the registry is a 503 with the forge's wait as `Retry-After`,
 * and, when the registry reads anonymously, says that a forge token raises the
 * limit (GitHub allows 60 anonymous requests an hour, and a publish makes
 * about a dozen). A forge that refused the registry's own token is a 503 that
 * says the registry, not the repository, is at fault. Whatever the forge said
 * (`ForgeError.said`, printable, at most 200 characters, never a token) is
 * passed on.
 * @param repository {string} the repository URL
 * @param tag {string} the tag
 * @param e {forge.ForgeError} the error; any other error is passed as one with
 *     its kind and message (`absent`, "manifest", "forge", "net" for a forge
 *     not reached, or another transport kind: "timeout", "closed", ...)
 * @param hasToken {bool} whether the registry reads with a forge token
 * @return {SourceRefusal} the status, the reason, and the wait
 */
export func sourceRefusal(
    repository as string,
    tag as string,
    e as forge.ForgeError,
    hasToken as bool) as SourceRefusal {
    def out as SourceRefusal init SourceRefusal{
        status: 503,
        why: "",
        retryAfter: 0,
        reason: "",
        credentialRefused: false
    };
    if ($e.kind == forge.ABSENT or $e.kind == "manifest" or $e.kind == forge.NOT_COMMIT or
        $e.kind == "limit") {
        $out.status = 400;
        $out.why = $e.message;
        if ($e.kind == forge.ABSENT) {
            $out.reason = ABSENT_REASON;
        }
        if ($e.kind == "limit") {
            $out.reason = LIMIT_REASON;
        }
        # Worded by the step the forge adapter reports, never by the message.
        if ($e.kind == forge.ABSENT and $e.step == forge.TAG_UNRESOLVED) {
            $out.why = missingTag($repository, $tag);
        }
        return $out;
    }
    if ($e.kind == "net") {
        # A net.NetError: the forge was not reached at all.
        $out.why = "could not reach the forge for " + $repository + " at " + $tag + ": " +
            $e.message;
        return $out;
    }
    if ($e.retryAfter > 0) {
        $out.retryAfter = $e.retryAfter;
        $out.why = "the forge is rate-limiting this registry (" + $e.message + "); retry in " +
            convert.toString($e.retryAfter) + " s";
        if (not $hasToken) {
            $out.why = $out.why + ". The registry reads the forge without a token; its " +
                "operator can raise the limit by setting REGISTRY_FORGE_TOKEN";
        }
        return $out;
    }
    if (forge.credentialRefused($e)) {
        $out.credentialRefused = true;
        $out.why = "the forge refused the registry's own credential (" +
            convert.toString($e.status) + saidPart($e.said, ": ") + "); this is a registry " +
            "problem, not your repository; the operator has been told in the log";
        return $out;
    }
    $out.why = "could not read " + $repository + " at " + $tag + ": " + $e.message +
        saidPart($e.said, " (the forge said: ");
    if (not ($e.said == "")) {
        $out.why = $out.why + ")";
    }
    return $out;
}

func saidPart(said as string, lead as string) {
    if ($said == "") {
        return "";
    }
    return $lead + $said;
}

/**
 * Where the entry module of the deck a manifest names must be, or "" when the
 * manifest does not parse or names no valid deck (the parse error is then what
 * the publish reports). The caller asks the forge about this file before
 * `entryProblem` judges the answer.
 * @param manifestName {string} which manifest it is, one of `manifest.FILENAMES`
 * @param manifestText {string} its bytes at the commit
 * @return {string} the path, such as `src/routeros.j`, or ""
 */
export func entryPathFor(manifestName as string, manifestText as string) as string {
    def m as manifest.Manifest init manifest.parseAs($manifestName, $manifestText);
    if (not $m.ok or not deckname.isValid($m.name)) {
        return "";
    }
    return "src/" + deckname.entryFile($m.name);
}

/**
 * The deck name a manifest gives, folded, or "" when it does not parse.
 * @param manifestName {string} which manifest it is, one of `manifest.FILENAMES`
 * @param manifestText {string} its bytes at the commit
 * @return {string} the deck name, or ""
 */
export func deckNameOf(manifestName as string, manifestText as string) as string {
    def m as manifest.Manifest init manifest.parseAs($manifestName, $manifestText);
    if (not $m.ok) {
        return "";
    }
    return deckname.fold($m.name);
}

/**
 * Whether the tag and the manifest name the same version (specification 7,
 * step 6), allowing one leading `v` on the tag (2.3); otherwise the record's
 * `ref` and `version` disagree.
 * @param src {Source} the forge's output
 * @param m {manifest.Manifest} the parsed manifest, already `ok`
 * @return {string} "" when they agree, or the complaint
 */
export func versionProblem(src as Source, m as manifest.Manifest) as string {
    def tagged as string init $src.tag;
    if (strings.startsWith($tagged, "v")) {
        $tagged = $tagged[1..len($tagged)];
    }
    if (not ($tagged == $m.version)) {
        return "the tag " + $src.tag + " disagrees with the version in " + $src.manifestName +
            ", " +
            $m.version + "; tag the release " + $m.version + " or v" + $m.version;
    }
    return "";
}

/**
 * Whether the tree holds the entry module (specification 7, step 8; 6.1),
 * without which a client installs nothing.
 * @param src {Source} the forge's output
 * @return {string} "" when it does, or the complaint
 */
export func entryProblem(src as Source) as string {
    if (not $src.entryPresent) {
        return "the tree at " + $src.commit + " has no " +
            entryPathFor($src.manifestName, $src.manifestText) +
            ", the entry module a deck must contain";
    }
    return "";
}

# releaseChecks runs section 7's steps 6, 7 and 8, in that order, once the
# caller is authorised (step 4): a stranger learns neither which versions exist
# nor what a repository holds. Answers status 0 when all pass.
func releaseChecks(db as flatdb.DB, m as manifest.Manifest, src as Source) {
    def mislabelled as string init versionProblem($src, $m);
    if (not ($mislabelled == "")) {
        return refuse($db, 400, $mislabelled);
    }
    if (alreadyPublished($db, $m)) {
        return refuse($db, 409, $m.name + "@" + $m.version + " is already published");
    }
    def capped as string init capProblem($db, $m.name);
    if ($capped == "") {
        $capped = readmeProblem($src.tag, $src.readmeText);
    }
    if (not ($capped == "")) {
        return refuseLimit($db, 400, $capped);
    }
    def noEntry as string init entryProblem($src);
    if (not ($noEntry == "")) {
        return refuse($db, 400, $noEntry);
    }
    def passed as PublishReply init refuse($db, 0, "");
    return $passed;
}

/**
 * Why one more version of `name` cannot be stored, or "": the deck holds
 * `store.MAX_VERSIONS` already (a client refuses a longer record), or it is new
 * and its scope holds `store.MAX_DECKS`. Pure.
 * @param db {flatdb.DB} the store to read
 * @param name {string} the folded deck name
 * @return {string} the complaint, or ""
 */
export func capProblem(db as flatdb.DB, name as string) as string {
    if (store.hasDeck($db, $name)) {
        if (len(store.listVersions($db, $name)) >= store.MAX_VERSIONS) {
            return $name + " holds " + convert.toString(store.MAX_VERSIONS) +
                " versions, the most a deck may; publish under a new name";
        }
        return "";
    }
    def scopeName as string init deckname.scopeOf($name);
    if (store.deckCountIn($db, $scopeName) >= store.MAX_DECKS) {
        return "@" + $scopeName + " holds " + convert.toString(store.MAX_DECKS) +
            " decks, the most a scope may";
    }
    return "";
}

/**
 * The refusal for a README past `store.MAX_README_BYTES`. A README is rendered
 * on every view of its deck's page, so a larger one is refused rather than
 * stored or cut (H2). Pure.
 * @param tag {string} the tag published
 * @return {string} the message for a 400
 */
export func readmeTooLarge(tag as string) as string {
    return "README.md at " + $tag + " is larger than " +
        convert.toString(store.MAX_README_BYTES // 1024) + " KiB, the most a deck page shows; " +
        "shorten it or link to the full text";
}

/**
 * Why a README cannot be recorded, or "": larger than `store.MAX_README_BYTES`
 * in UTF-8. Pure.
 * @param tag {string} the tag published
 * @param text {string} the README's text
 * @return {string} the complaint, or ""
 */
export func readmeProblem(tag as string, text as string) as string {
    # Characters are at most 4 bytes, so a short text needs no encoding.
    if (len($text) * 4 <= store.MAX_README_BYTES) {
        return "";
    }
    if (len(encoding.encode("utf-8", $text)) > store.MAX_README_BYTES) {
        return readmeTooLarge($tag);
    }
    return "";
}

# storeVersion writes the version the manifest describes, pinned to the commit
# the tag resolved to. Always KIND_GIT: a publish names a repository and a tag,
# and the commit is the integrity boundary (3.2).
func storeVersion(db as flatdb.DB, m as manifest.Manifest, src as Source, now as string) {
    def ver as store.DeckVersion init store.DeckVersion{
        version: $m.version,
        kind: store.KIND_GIT,
        url: $src.repository,
        ref: $src.tag,
        commit: $src.commit,
        checksum: "",
        requires: $m.requires,
        engines: $m.engines,
        capabilities: $m.capabilities,
        description: $m.description,
        publishedAt: $now,
        yanked: false,
        license: $m.license,
        # Already normalised by `manifest.parse`.
        keywords: $m.keywords
    };
    def out as flatdb.DB init store.putVersion($db, $m.name, $m.description, $ver);
    # The README is recorded only when present: an absent one must not blank a
    # previously published one.
    if (not (strings.trim($src.readmeText) == "")) {
        $out = store.putReadme($out, $m.name, $src.readmeText);
    }
    return $out;
}

# succeed writes the version and builds the 201.
func succeed(db as flatdb.DB, m as manifest.Manifest, src as Source, now as string, how as string) {
    # 6.4: a repository that changed hands keeps its id; compare the owner with
    # the earlier versions before this one is written.
    def movedFrom as string init store.ownerChangeOf($db, $m.name, $src.repoId, $src.repoOwnerId);
    def out as flatdb.DB init storeVersion($db, $m, $src, $now);
    # The record a client reads must stay readable (jvc caps a reply at 4 MiB).
    if (store.deckRecordBytes($out, $m.name) > store.MAX_RECORD_BYTES) {
        return refuseLimit(
            $db,
            400,
            $m.name + "'s record would be larger than " +
                convert.toString(store.MAX_RECORD_BYTES // 1024) + " KiB with " + $m.version +
                ", more than a client reads; publish under a new name");
    }
    def p as store.Provenance init store.Provenance{
        repoId: $src.repoId,
        repoOwnerId: $src.repoOwnerId,
        repoOwner: $src.repoOwner
    };
    $out = store.putProvenance($out, $m.name, $m.version, $p);
    def body as json.Value init json.map();
    $body = json.set($body, "/name", $m.name);
    $body = json.set($body, "/version", $m.version);
    $body = json.set($body, "/kind", store.KIND_GIT);
    $body = json.set($body, "/url", $src.repository);
    $body = json.set($body, "/ref", $src.tag);
    $body = json.set($body, "/commit", $src.commit);
    return PublishReply{
        status: 201,
        body: $body,
        db: $out,
        changed: true,
        event: publishEvent($m, $src, $how, $movedFrom)
    };
}

# publishEvent is the audit event for a publish, raised to a warning when the
# repository's owner differs from the one an earlier version recorded (6.4).
func publishEvent(m as manifest.Manifest, src as Source, how as string, movedFrom as string) {
    def ev as audit.Event init audit.deckPublishedFrom(
        $m.name,
        $m.version,
        $src.commit,
        $src.repository,
        $how);
    if (not ($movedFrom == "")) {
        $ev.level = audit.WARN;
        $ev.message = "deck version published from a repository whose owner changed";
        $ev.fields["ownerChangedSince"] = $movedFrom;
        $ev.fields["repoOwnerId"] = $src.repoOwnerId;
    }
    return $ev;
}

/**
 * The scope checks every publish makes, whoever is calling.
 *
 * An unknown scope is a refusal naming the missing registration, and a scope
 * held by an operator with no owner is refused too, and so is a deck that moved
 * to another name (`deckadmin move`). The version-exists check
 * comes after these in every caller, so "already published" never hides a real
 * problem.
 * @param db {flatdb.DB} the store to read
 * @param m {manifest.Manifest} the parsed manifest, already `ok`
 * @return {string} "" when the publish may proceed, or the complaint
 */
export func checkDeck(db as flatdb.DB, m as manifest.Manifest) as string {
    def scopeName as string init deckname.scopeOf($m.name);
    if (not store.hasNamespace($db, $scopeName)) {
        return "namespace @" + $scopeName + " is not registered on this registry";
    }
    # A registered scope bound to nobody is reserved, and every publish here
    # arrives on a delegated credential, which under no owner acts for nobody.
    # Trusted publishers and CI tokens never consult the namespace, so the check
    # lives in the one place all three paths share. `deckadmin add` bypasses
    # this module, so the operator can still write a reserved scope.
    if (store.getNamespace($db, $scopeName).subject == "") {
        return "@" + $scopeName +
            " is held by an operator and has no owner to publish under it";
    }
    # A moved deck's record is public on its page, so naming the new deck tells
    # a caller nothing it could not read there.
    def moved as string init store.movedTo($db, $m.name);
    if (not ($moved == "")) {
        return $m.name + " moved to " + $moved + "; publish under that name";
    }
    return "";
}

# sourceAuthorityProblem is why the forge's answer does not establish source
# authority (7.1), or "".
func sourceAuthorityProblem(src as Source) {
    return authorityProblem($src.repository, $src.authority);
}

/**
 * Why the forge's answer does not establish source authority over a
 * repository (7.1), or "". Only a known grant counts; an unanswered check
 * fails. Pure.
 * @param repository {string} the repository URL
 * @param p {forge.Permission} what the forge said
 * @return {string} the complaint, or ""
 */
export func authorityProblem(repository as string, p as forge.Permission) as string {
    if ($p.known and $p.push) {
        return "";
    }
    if ($p.known) {
        return "you may not publish from " + $repository + ": " + $p.reason;
    }
    return "could not establish that you may push to " + $repository + ": " + $p.reason;
}

/**
 * A refusal made before any forge call (`bearerPrecheck`, `ciPrecheck`,
 * `trustedPrecheck`): the status and why, or status 0 when the publish may
 * go on.
 * @field status {int} the HTTP status, 0 when nothing was refused
 * @field why {string} the reason
 */
export def struct Precheck {
    status as int,
    why as string
};

func passed() {
    return Precheck{status: 0, why: ""};
}

/**
 * What a bearer-token publish must hold before the registry asks the forge
 * anything (7, step 1): some scope on this registry, as owner, co-owner or
 * active organisation member. Which scope the deck needs is known only from
 * the manifest; this stops a caller with none from spending forge calls. Pure.
 * @param db {flatdb.DB} the store to read
 * @param who {identity.Subject} the authenticated caller
 * @return {Precheck} 403 when the caller holds no scope
 */
export func bearerPrecheck(db as flatdb.DB, who as identity.Subject) as Precheck {
    for (def name in store.listNamespaces($db)) {
        if (scope.authorise($db, $who, $name).allowed) {
            return passed();
        }
    }
    return Precheck{
        status: 403,
        why: "you hold no scope on this registry, so you cannot publish; claim one first"
    };
}

/**
 * What a CI-token publish must hold before any forge call (7, step 1; 8.10):
 * an unexpired token whose scope is still registered and owned. Whether it
 * covers the deck is checked against the manifest later (`byCiToken`). Pure.
 * @param db {flatdb.DB} the store to read
 * @param t {citoken.Token} the token's record
 * @param now {int} the current time (Unix seconds)
 * @return {Precheck} 403 when the token cannot publish anything
 */
export func ciPrecheck(db as flatdb.DB, t as citoken.Token, now as int) as Precheck {
    if (citoken.isExpired($t, $now)) {
        return Precheck{status: 403, why: "this token expired on " + $t.expiresAt};
    }
    def scopeName as string init deckname.fold($t.scope);
    if ($scopeName == "" or not store.hasNamespace($db, $scopeName) or
        store.getNamespace($db, $scopeName).subject == "") {
        return Precheck{
            status: 403,
            why: "this token's scope @" + $scopeName + " has no owner to publish under"
        };
    }
    return passed();
}

/**
 * What a trusted publish must hold before any forge call (8.9): the token's
 * provider, audience and issuer this registry's (`trustpub.precheck`), a
 * binding with standing for its repository id, and, for a tag run, the tag
 * published. Pure.
 * @param db {flatdb.DB} the store to read
 * @param c {trustpub.Claims} the verified token's claims
 * @param audience {string} the audience this registry requires
 * @param issuer {string} the issuer required for the provider
 * @param tag {string} the tag in the request
 * @param now {int} the current time (Unix seconds)
 * @return {Precheck} 403 when the token cannot publish this
 */
export func trustedPrecheck(
    db as flatdb.DB,
    c as trustpub.Claims,
    audience as string,
    issuer as string,
    tag as string,
    now as int) as Precheck {
    def v as trustpub.Verdict init trustpub.precheck($c, $audience, $issuer);
    if (not $v.allowed) {
        return Precheck{status: 403, why: $v.reason};
    }
    if (not store.isBoundRepository($db, $c.provider, $c.repositoryId, $now)) {
        return Precheck{
            status: 403,
            why: "no trusted publisher is registered for repository " + $c.repositoryId
        };
    }
    if (strings.startsWith($c.ref, "refs/tags/") and not ($c.ref == "refs/tags/" + $tag)) {
        return Precheck{
            status: 403,
            why: "the token is for " + $c.ref + ", not for the tag " + $tag
        };
    }
    return passed();
}

/**
 * Whose push access a CI-token publish is checked against, from the token
 * alone (7.1, 8.10): its recorded minter, otherwise the owner of its scope
 * (`ciPrincipal` for the scope the token is bound to). Asked before the
 * manifest is read.
 * @param db {flatdb.DB} the store to read
 * @param t {citoken.Token} the token's record
 * @return {identity.Subject} the account to check, or an empty one
 */
export func ciPrincipalOf(db as flatdb.DB, t as citoken.Token) as identity.Subject {
    return principalIn($db, $t, deckname.fold($t.scope));
}

/**
 * Whose push access a CI-token publish is checked against (7.1, 8.10).
 *
 * A CI token proves nothing about a repository, so an account stands behind it:
 * its recorded minter, otherwise the owner of the scope it writes under. An
 * organisation scope has no person as owner, so a token there needs a recorded
 * minter. Returns an empty subject when nobody qualifies.
 * @param db {flatdb.DB} the store to read
 * @param t {citoken.Token} the token's record
 * @param deckName {string} the deck the manifest names
 * @return {identity.Subject} the account to check, or an empty one
 */
export func ciPrincipal(
    db as flatdb.DB,
    t as citoken.Token,
    deckName as string) as identity.Subject {
    return principalIn($db, $t, deckname.scopeOf(deckname.fold($deckName)));
}

# principalIn is `ciPrincipal` for a scope already known.
func principalIn(db as flatdb.DB, t as citoken.Token, scopeName as string) {
    def none as map of string to string init {};
    if (not ($t.subject == "")) {
        return identity.Subject{
            provider: $t.provider,
            id: $t.subject,
            login: "",
            orgs: $none,
            orgsCheckedAt: "",
            orgAdmins: []
        };
    }
    if ($scopeName == "" or not store.hasNamespace($db, $scopeName)) {
        return identity.Subject{
            provider: "",
            id: "",
            login: "",
            orgs: $none,
            orgsCheckedAt: "",
            orgAdmins: []
        };
    }
    def ns as store.Namespace init store.getNamespace($db, $scopeName);
    if ($ns.kind == store.SCOPE_ORG) {
        return identity.Subject{
            provider: "",
            id: "",
            login: "",
            orgs: $none,
            orgsCheckedAt: "",
            orgAdmins: []
        };
    }
    return identity.Subject{
        provider: $ns.provider,
        id: $ns.subject,
        login: $ns.login,
        orgs: $none,
        orgsCheckedAt: "",
        orgAdmins: []
    };
}

# alreadyPublished reports whether this version already exists, build metadata
# aside: `1.0.0+b` is the same release as a published `1.0.0+a` (SemVer 10).
# A published version never changes (specification 9), so a lockfile always
# resolves to the same code.
func alreadyPublished(db as flatdb.DB, m as manifest.Manifest) {
    return not (store.publishedAs($db, $m.name, $m.version) == "");
}

# parsed reads the manifest; callers turn a parse failure into a 400. A missing
# or unreadable manifest is reported by the caller before this.
func parsed(src as Source) {
    return manifest.parseAs($src.manifestName, $src.manifestText);
}

# manifestRefusal is the 400 for a manifest that did not validate (7, step 3).
# Its detail quotes manifest content, which under `service` source authority
# the registry may have read from a repository the caller cannot see, so it is
# echoed only to a caller authorised for the name the manifest tries to give,
# and logged otherwise.
func manifestRefusal(db as flatdb.DB, src as Source, m as manifest.Manifest, authorised as bool) {
    if ($authorised) {
        return refuse($db, 400, $m.error);
    }
    def shown as string init $src.manifestName + " at " + $src.tag + " did not validate";
    def out as PublishReply init refuse($db, 400, $shown);
    $out.event = audit.publishRefused($shown + ": " + $m.error, 400);
    return $out;
}

# mayReadErrors is whether a person is authorised for the scope of the name a
# broken manifest still carries; "" (no readable name) authorises nobody.
func mayReadErrors(db as flatdb.DB, who as identity.Subject, name as string) {
    if ($name == "" or not store.hasNamespace($db, deckname.scopeOf($name))) {
        return false;
    }
    return scope.authorise($db, $who, deckname.scopeOf($name)).allowed;
}

/**
 * Publish authorised by a bearer token: a person with a scope binding.
 *
 * The token establishes name authority only. Source authority (7.1) comes from
 * `src.authority`, which the caller obtained from the forge.
 * @param db {flatdb.DB} the store
 * @param who {identity.Subject} the authenticated caller
 * @param src {Source} what the forge produced
 * @param now {string} the publish timestamp (Unix seconds as text)
 * @return {PublishReply} the outcome, and the store to persist on success
 */
export func byToken(
    db as flatdb.DB,
    who as identity.Subject,
    src as Source,
    now as string) as PublishReply {
    def complaint as string init checkSource($src);
    if (not ($complaint == "")) {
        return refuse($db, 400, $complaint);
    }
    def m as manifest.Manifest init parsed($src);
    if (not $m.ok) {
        def name as string init manifest.nameOfAs($src.manifestName, $src.manifestText);
        return manifestRefusal($db, $src, $m, mayReadErrors($db, $who, $name));
    }
    def deckComplaint as string init checkDeck($db, $m);
    if (not ($deckComplaint == "")) {
        return refuse($db, 403, $deckComplaint);
    }
    def verdict as policy.Decision init scope.authorise($db, $who, deckname.scopeOf($m.name));
    if (not $verdict.allowed) {
        return refuse($db, 403, $verdict.reason);
    }
    # Source authority (7.1) comes after the scope check, so a stranger learns
    # nothing from it, and before the conflict check, which stays last.
    def sourceComplaint as string init sourceAuthorityProblem($src);
    if (not ($sourceComplaint == "")) {
        return refuse($db, 403, $sourceComplaint);
    }
    def checked as PublishReply init releaseChecks($db, $m, $src);
    if (not ($checked.status == 0)) {
        return $checked;
    }
    return succeed($db, $m, $src, $now, "token");
}

/**
 * Publish authorised by a CI token (8.10), the fallback where trusted
 * publishing is unavailable.
 *
 * Establishes name authority only, like a bearer token, but bound to one scope
 * or one deck.
 *
 * The token is stamped as used on success (8.10), so unused tokens can be found
 * and retired.
 * @param db {flatdb.DB} the store
 * @param t {citoken.Token} the record found for the presented token
 * @param src {Source} what the forge produced
 * @param now {string} the publish timestamp (Unix seconds as text)
 * @return {PublishReply} the outcome, and the store to persist on success
 */
export func byCiToken(
    db as flatdb.DB,
    t as citoken.Token,
    src as Source,
    now as string) as PublishReply {
    def complaint as string init checkSource($src);
    if (not ($complaint == "")) {
        return refuse($db, 400, $complaint);
    }
    def m as manifest.Manifest init parsed($src);
    if (not $m.ok) {
        def name as string init manifest.nameOfAs($src.manifestName, $src.manifestText);
        def covered as bool init not ($name == "") and
            citoken.check($t, $name, convert.toInt($now)).allowed;
        return manifestRefusal($db, $src, $m, $covered);
    }
    def deckComplaint as string init checkDeck($db, $m);
    if (not ($deckComplaint == "")) {
        return refuse($db, 403, $deckComplaint);
    }
    # Re-read under the caller's lock, so a token revoked during the forge calls
    # does not publish.
    def current as citoken.Token init store.getCiToken($db, $t.fingerprint);
    if ($current.fingerprint == "") {
        return refuse($db, 401, "the CI token was revoked");
    }
    # The token is matched against the name read at the commit, so a token for
    # one deck cannot publish another by naming it in the request.
    def v as citoken.Verdict init citoken.check($current, $m.name, convert.toInt($now));
    if (not $v.allowed) {
        return refuse($db, 403, $v.reason);
    }
    # A CI token is name authority only (8.10); the repository is checked against
    # the account behind it, which `ciPrincipal` chose for the caller.
    def sourceComplaint as string init sourceAuthorityProblem($src);
    if (not ($sourceComplaint == "")) {
        return refuse($db, 403, $sourceComplaint);
    }
    def checked as PublishReply init releaseChecks($db, $m, $src);
    if (not ($checked.status == 0)) {
        return $checked;
    }
    def out as PublishReply init succeed($db, $m, $src, $now, "ci-token");
    $out.db = store.touchCiToken($out.db, $t.fingerprint, $now);
    return $out;
}

/**
 * Publish authorised by a CI identity token (8.9): a workload with a binding.
 *
 * The caller has verified the signature; this checks the binding registered for
 * this deck against the claims (audience and issuer included), the repository
 * id against the forge's, and that the run built this tag and commit.
 *
 * The binding is looked up by the deck name from the manifest, so a repository
 * cannot publish to another deck by naming it. No binding is created on first
 * use (8.9 forbids it), since that would let the first publisher capture a name.
 * @param db {flatdb.DB} the store
 * @param claims {trustpub.Claims} the verified token's claims
 * @param audience {string} the audience this registry publishes and requires
 * @param issuer {string} the issuer required for the claims' provider
 * @param src {Source} what the forge produced
 * @param now {string} the publish timestamp (Unix seconds as text)
 * @return {PublishReply} the outcome, and the store to persist on success
 */
export func byTrustedPublisher(
    db as flatdb.DB,
    claims as trustpub.Claims,
    audience as string,
    issuer as string,
    src as Source,
    now as string) as PublishReply {
    def complaint as string init checkSource($src);
    if (not ($complaint == "")) {
        return refuse($db, 400, $complaint);
    }
    def m as manifest.Manifest init parsed($src);
    if (not $m.ok) {
        def name as string init manifest.nameOfAs($src.manifestName, $src.manifestText);
        def bound as bool init not ($name == "") and not ($claims.repositoryId == "") and
            store.bindingFor($db, $name).repositoryId == $claims.repositoryId;
        return manifestRefusal($db, $src, $m, $bound);
    }
    def deckComplaint as string init checkDeck($db, $m);
    if (not ($deckComplaint == "")) {
        return refuse($db, 403, $deckComplaint);
    }
    # The deck's own binding, else its scope's (8.9).
    def b as trustpub.Binding init store.bindingFor($db, $m.name);
    if ($b.repositoryId == "") {
        return refuse(
            $db,
            403,
            "no trusted publisher is registered for " + $m.name + " or its scope");
    }
    # 8.9: under an organisation scope only an admin's or an operator's binding
    # authorises; a member's could outlive the membership.
    if (not trustpub.hasStanding($b, store.isOrgBinding($db, $b.deck))) {
        return refuse(
            $db,
            403,
            "the trusted publisher for " + $b.deck + " was not registered by an admin of " +
                "the organisation or an operator; an admin must register it again");
    }
    if (trustpub.pendingExpired($b, convert.toInt($now))) {
        return refuse(
            $db,
            403,
            "the pending trusted publisher for " + $m.name + " expired unused after " +
                convert.toString(trustpub.PENDING_TTL_SECONDS / 86400) +
                " days; register it again");
    }
    def v as trustpub.Verdict init trustpub.check($b, $claims, $audience, $issuer);
    if (not $v.allowed) {
        return refuse($db, 403, $v.reason);
    }
    # The build's repository (token) and the URL's repository (forge) must match,
    # or a build in one repository could publish code from another (7.1). An
    # empty forge id is a refusal.
    if ($src.repoId == "" or not ($src.repoId == $claims.repositoryId)) {
        return refuse(
            $db,
            403,
            "the token is for repository " + $claims.repositoryId +
                " but the source is repository " + $src.repoId);
    }
    def run as trustpub.Verdict init
        trustpub.matchesRelease($claims, $src.tag, $src.commit, convert.toInt($now));
    if (not $run.allowed) {
        return refuse($db, 403, $run.reason);
    }
    def checked as PublishReply init releaseChecks($db, $m, $src);
    if (not ($checked.status == 0)) {
        return $checked;
    }
    def out as PublishReply init succeed($db, $m, $src, $now, "trusted-publisher");
    # A pending binding becomes a normal one on the first successful publish.
    if ($b.pending) {
        def settled as trustpub.Binding init $b;
        $settled.pending = false;
        $out.db = store.putBinding($out.db, $settled);
    }
    return $out;
}

/**
 * A trusted-publisher binding to record, or why it cannot be.
 * @field ok {bool} true when `binding` may be stored
 * @field error {string} why not, for the operator or the caller
 * @field binding {trustpub.Binding} the binding
 * @field scope {string} the folded scope it falls under
 * @field limited {bool} true when it was refused for a cap (kind "limit"):
 *     the scope holds `store.MAX_BINDINGS` bindings
 */
export def struct NewBinding {
    ok as bool,
    error as string,
    binding as trustpub.Binding,
    scope as string,
    limited as bool
};

# bindingError is a refused NewBinding.
func bindingError(message as string) {
    def none as trustpub.Binding init trustpub.Binding{
        provider: "",
        repositoryId: "",
        repository: "",
        workflow: "",
        refPattern: "",
        deck: "",
        pending: false,
        createdAt: "",
        creatorProvider: "",
        creatorSubject: "",
        creatorLogin: "",
        creatorRole: ""
    };
    return NewBinding{ok: false, error: $message, binding: $none, scope: "", limited: false};
}

/**
 * Validate a trusted-publisher binding (8.9) for `target`, a deck
 * (`@scope/deck`) or a whole scope (`@scope`). Shared by `deckadmin trust` and
 * `POST /publishers`; neither authorises the caller here.
 *
 * The scope must be registered and owned, so a binding never bypasses name
 * authority. A deck binding on a deck with no versions is pending (8.9 first
 * publish); a scope binding covers decks yet to exist and is never pending.
 * @param db {flatdb.DB} the store to read
 * @param target {string} `@scope/deck` or `@scope`
 * @param provider {string} the CI issuer, e.g. `github-actions`
 * @param repositoryId {string} the forge's immutable numeric repository id
 * @param repository {string} the repository path, a display label
 * @param workflow {string} the workflow file permitted to publish ("" for any)
 * @param refs {string} the ref pattern permitted to publish ("" for every tag)
 * @param now {string} the registration timestamp (Unix seconds as text)
 * @return {NewBinding} the binding, or the refusal
 */
export func newBinding(
    db as flatdb.DB,
    target as string,
    provider as string,
    repositoryId as string,
    repository as string,
    workflow as string,
    refs as string,
    now as string) as NewBinding {
    def key as string init deckname.fold(strings.trim($target));
    def scopeName as string init "";
    if (store.isScopeKey($key)) {
        $scopeName = $key[1..len($key)];
        if (not deckname.isScopeIdent($scopeName)) {
            return bindingError("not a scope: " + $target);
        }
    } elseif (deckname.isValid($key) and deckname.isScoped($key)) {
        $scopeName = deckname.scopeOf($key);
    } else {
        return bindingError("not a registry deck name or @scope: " + $target);
    }
    if (not trustpub.isKnownProvider($provider)) {
        return bindingError("unknown CI provider: " + $provider +
            " (github-actions, gitlab-ci, or gitea-actions)");
    }
    def repoId as string init strings.trim($repositoryId);
    if (not forge.isAccountId($repoId)) {
        return bindingError("a trusted publisher needs the numeric repository id, not " +
            "the path: a path can be renamed and re-registered by somebody else");
    }
    if (not store.hasNamespace($db, $scopeName)) {
        return bindingError("namespace @" + $scopeName + " is not registered");
    }
    # A reserved scope has no owner for the publisher to act for.
    if (store.getNamespace($db, $scopeName).subject == "") {
        return bindingError("@" + $scopeName + " is reserved: held by an operator, with no " +
            "owner for a trusted publisher to act for");
    }
    def pattern as string init strings.trim($refs);
    if ($pattern == "") {
        $pattern = "refs/tags/*";
    }
    def patternComplaint as string init trustpub.refPatternProblem($pattern);
    if (not ($patternComplaint == "")) {
        return bindingError($patternComplaint);
    }
    def texts as map of string to string init {
        "repository": strings.trim($repository),
        "workflow": strings.trim($workflow),
        "refs": $pattern
    };
    for (def field in ["repository", "workflow", "refs"]) {
        if (len($texts[$field]) > store.MAX_FIELD) {
            return bindingError("`" + $field + "` is longer than " +
                convert.toString(store.MAX_FIELD) + " characters");
        }
    }
    # Replacing a binding adds none; a new one must fit under the cap. Expired
    # pending bindings are purged by the caller first.
    if (not store.hasBinding($db, $key) and
        len(store.bindingsIn($db, $scopeName)) >= store.MAX_BINDINGS) {
        def full as NewBinding init bindingError("@" + $scopeName + " holds " +
            convert.toString(store.MAX_BINDINGS) +
            " trusted publishers, the most a scope may; remove one first");
        $full.limited = true;
        return $full;
    }
    def b as trustpub.Binding init trustpub.Binding{
        provider: $provider,
        repositoryId: $repoId,
        repository: strings.trim($repository),
        workflow: strings.trim($workflow),
        refPattern: $pattern,
        deck: $key,
        pending: not store.isScopeKey($key) and not store.hasDeck($db, $key),
        createdAt: $now,
        creatorProvider: "",
        creatorSubject: "",
        creatorLogin: "",
        creatorRole: ""
    };
    return NewBinding{ok: true, error: "", binding: $b, scope: $scopeName, limited: false};
}

/**
 * `POST /yank` and `POST /unyank`: withdraw a version from new resolutions, or
 * restore it (specification 9).
 *
 * Authorised as a bearer-token publish, since yanking changes what every fresh
 * resolution produces. Takes a deck name and version, since only a flag on an
 * existing record changes.
 *
 * Reversible. The version stays fetchable, so a lockfile that pins it keeps
 * installing; a mistaken yank is undone by unyanking.
 * @param db {flatdb.DB} the store
 * @param who {identity.Subject} the authenticated caller
 * @param name {string} the deck name
 * @param version {string} the version to withdraw or restore
 * @param yanked {bool} true to withdraw, false to restore
 * @return {PublishReply} the outcome, and the store to persist on success
 */
export func setYanked(
    db as flatdb.DB,
    who as identity.Subject,
    name as string,
    version as string,
    yanked as bool) as PublishReply {
    def deck as string init deckname.fold($name);
    if ($deck == "" or $version == "") {
        return refuse($db, 400, "missing `name` or `version`");
    }
    if (not deckname.isScoped($deck)) {
        return refuse($db, 400, "not a registry deck name: " + $deck);
    }
    # The scope check runs before the existence check, so a caller with no rights
    # to a scope cannot learn which versions it holds by watching 404 vs 403.
    def verdict as policy.Decision init scope.authorise($db, $who, deckname.scopeOf($deck));
    if (not $verdict.allowed) {
        return refuse($db, 403, $verdict.reason);
    }
    if (not store.hasVersion($db, $deck, $version)) {
        return refuse($db, 404, "no such version: " + $deck + "@" + $version);
    }
    def body as json.Value init json.map();
    $body = json.set($body, "/name", $deck);
    $body = json.set($body, "/version", $version);
    $body = json.set($body, "/yanked", $yanked);
    if (store.isYanked($db, $deck, $version) == $yanked) {
        # Idempotent, so a retry after a lost response succeeds.
        return PublishReply{status: 200, body: $body, db: $db, changed: false, event: audit.none()};
    }
    return PublishReply{
        status: 200,
        body: $body,
        db: store.setYanked($db, $deck, $version, $yanked),
        changed: true,
        event: audit.versionYanked($deck, $version, $yanked)
    };
}
