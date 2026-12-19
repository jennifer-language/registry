# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The operator verbs behind `bin/deckadmin`, which only binds them to
 * `args.dispatch`. `parser` declares the grammar; each `cmd*` takes the current
 * DB, the parsed command line and a timestamp, and returns an `AdminResult`
 * with the (possibly edited) DB, whether to `store.save` it, and a message. All
 * editing goes through `store`.
 * @module admin
 * @example
 * import "./admin.j" as admin;
 * def parsed as args.Result init admin.parse(os.ARGS);
 * def r as admin.AdminResult init admin.cmdAdd($db, $parsed, "1700000000");
 * # if ($r.changed) { store.save($r.db); }
 */

use io;
use strings;
use convert;
use lists;
import "flatdb.j" as flatdb;
import "args.j" as args;
import "uri.j" as uri;
import "./store.j" as store;
import "./deckname.j" as deckname;
import "./scope.j" as scope;
import "./audit.j" as audit;
import "./identity.j" as identity;
import "./trustpub.j" as trustpub;
import "./publishview.j" as publishview;
import "./citoken.j" as citoken;
import "./reserved.j" as reserved;
import "./keywords.j" as keywords;
import "./token.j" as token;
import "./constraint.j" as constraint;
import "./enginerange.j" as enginerange;
import "./forge.j" as forge;

# The identity providers a scope may be bound to: the modules under
# src/identity/, as `config.IDENTITIES` names them (not exported, so repeated here).
def const PROVIDERS as list of string init ["github", "gitlab", "gitea", "forgejo", "oidc"];

/**
 * The outcome of an admin operation.
 * @field db {flatdb.DB} the resulting store (unchanged for read-only commands)
 * @field ok {bool} true when the command succeeded
 * @field changed {bool} true when the store was edited and should be saved
 * @field message {string} the message to print
 * @field event {audit.Event} what to record in the operational log (the null
 *     event for a command that changed nothing worth recording)
 */
export def struct AdminResult {
    db as flatdb.DB,
    ok as bool,
    changed as bool,
    message as string,
    event as audit.Event
};

# ownershipCommands adds the scope-ownership and credential half of the grammar.
# Split out of `parser` for length.
func ownershipCommands(p as args.Parser) {
    def out as args.Parser init $p;
    def ns as args.Parser init args.parser("register-namespace", "register a scope");
    $ns = args.positional($ns, "scope", "the scope to register (acme or @acme)");
    $ns = args.flag($ns, "owner", "", "", "the subject id to bind it to (omit to reserve)");
    $ns = args.flag($ns, "provider", "", "github", "the identity provider that issued it");
    $ns = args.flag($ns, "login", "", "", "the owner's username, a display label");
    $ns = args.boolFlag(
        $ns,
        "org",
        "",
        "the owner is an organisation: authorise by the memberships captured at login (8.7)");
    $out = args.command(
        $out,
        "register-namespace",
        "register a scope decks may publish under",
        $ns);

    def ao as args.Parser init args.parser(
        "add-owner",
        "let another principal write under a scope");
    $ao = args.positional($ao, "scope", "the scope");
    $ao = args.positional($ao, "subject", "the principal id to add");
    $out = args.command($out, "add-owner", "add a co-owner to a scope", $ao);

    def ro as args.Parser init args.parser("remove-owner", "revoke a co-owner");
    $ro = args.positional($ro, "scope", "the scope");
    $ro = args.positional($ro, "subject", "the principal id to remove");
    $out = args.command($out, "remove-owner", "remove a co-owner from a scope", $ro);

    def rn as args.Parser init args.parser(
        "remove-namespace",
        "unregister a scope no deck was ever published under");
    $rn = args.positional($rn, "scope", "the scope to remove (acme or @acme)");
    $out = args.command($out, "remove-namespace", "unregister a scope with no decks", $rn);

    def nsl as args.Parser init args.parser("namespaces", "list registered scopes");
    $nsl = args.boolFlag($nsl, "owned", "", "only scopes that have an owner");
    $nsl = args.boolFlag($nsl, "reserved", "", "only scopes held with no owner");
    $out = args.command($out, "namespaces", "list registered scopes", $nsl);

    def rs as args.Parser init args.parser(
        "reserve-defaults",
        "hold every reserved scope, so nobody can claim one");
    $rs = args.boolFlag($rs, "dry-run", "n", "list what would be reserved, change nothing");
    $out = args.command($out, "reserve-defaults", "hold every reserved scope operator-held", $rs);

    def kw as args.Parser init args.parser(
        "keywords",
        "inspect the refused-keyword list, or encode a term for it");
    $kw = args.positionalList($kw, "words", "terms to encode; with none, print the current list");
    $out = args.command(
        $out,
        "keywords",
        "show the refused-keyword list, or encode terms for it",
        $kw);

    def ct as args.Parser init args.parser(
        "mint-token",
        "mint a CI token for non-interactive publishing");
    $ct = args.positional($ct, "scope", "the scope it may write under");
    $ct = args.flag($ct, "deck", "", "", "narrow it to one deck within that scope");
    $ct = args.flag($ct, "name", "", "ci", "a label, shown in listings");
    $ct = args.flag($ct, "days", "", "90", "how long it lives (0 = never expires)");
    $out = args.command($out, "mint-token", "mint a CI token (shown once)", $ct);

    def ctl as args.Parser init args.parser("tokens", "list CI tokens");
    $out = args.command($out, "tokens", "list CI tokens", $ctl);

    def ctr as args.Parser init args.parser("revoke-token", "revoke one CI token");
    $ctr = args.positional($ctr, "fingerprint", "the token fingerprint from `tokens`");
    $out = args.command($out, "revoke-token", "revoke one CI token", $ctr);
    return $out;
}

/**
 * How this invocation logs, resolved from the command line and the environment.
 * @field path {string} the log file ("" for none)
 * @field level {string} the minimum level
 * @field format {string} the record format
 * @field console {bool} whether to also print each event
 * @field quiet {bool} whether to suppress the human result message
 */
export def struct LogOptions {
    path as string,
    level as string,
    format as string,
    console as bool,
    quiet as bool
};

/**
 * Resolve the logging configuration: a flag beats the environment, which beats
 * the default. Pure, so the precedence is testable without a process.
 *
 * The console defaults off, unlike the server, because `deckadmin` already
 * prints a result line; `--verbose` turns it on.
 * @param r {args.Result} the parsed command line
 * @param envPath {string} REGISTRY_LOG
 * @param envLevel {string} REGISTRY_LOG_LEVEL
 * @param envFormat {string} REGISTRY_LOG_FORMAT
 * @return {LogOptions} the resolved options
 */
export func logOptions(
    r as args.Result,
    envPath as string,
    envLevel as string,
    envFormat as string) as LogOptions {
    def path as string init args.asString($r, "log");
    if ($path == "") {
        $path = $envPath;
    }
    def level as string init args.asString($r, "log-level");
    if ($level == "") {
        $level = $envLevel;
    }
    def format as string init args.asString($r, "log-format");
    if ($format == "") {
        $format = $envFormat;
    }
    # A file defaults to a parseable format; the console gets text.
    if ($format == "") {
        $format = "logfmt";
    }
    return LogOptions{
        path: $path,
        level: $level,
        format: $format,
        console: args.asBool($r, "verbose"),
        quiet: args.asBool($r, "quiet")
    };
}

# parseRequires parses a "--requires" spec ("dep constraint, dep constraint")
# into a deck-name -> constraint map. A pair with no space defaults to "*".
func parseRequires(spec as string) {
    def out as map of string to string init {};
    if (strings.trim($spec) == "") {
        return $out;
    }
    for (def part in strings.split($spec, ",")) {
        def p as string init strings.trim($part);
        if ($p == "") {
            continue;
        }
        def sp as int init strings.indexOf($p, " ");
        if ($sp < 0) {
            $out[deckname.fold($p)] = "*";
        } else {
            def name as string init strings.trim($p[..$sp]);
            $out[deckname.fold($name)] = strings.trim($p[$sp + 1..len($p)]);
        }
    }
    return $out;
}

# parseList parses a comma-separated "--capabilities" spec ("net, exec") into a
# list, dropping blanks. Order and duplicates are the caller's business.
func parseList(spec as string) {
    def out as list of string init [];
    for (def part in strings.split($spec, ",")) {
        def p as string init strings.trim($part);
        if (not ($p == "")) {
            $out[] = $p;
        }
    }
    return $out;
}

# readResult / failResult / editResult build the three AdminResult shapes.
#
# A read records nothing. A failure records a `commandFailed`, so the log shows
# failed invocations too. An edit takes its event from the command that made
# the change, rather than reconstructing it from the message.
func readResult(db as flatdb.DB, message as string) {
    return AdminResult{db: $db, ok: true, changed: false, message: $message, event: audit.none()};
}

func failResult(db as flatdb.DB, message as string) {
    return AdminResult{
        db: $db,
        ok: false,
        changed: false,
        message: $message,
        event: audit.commandFailed("", $message)
    };
}

func editResult(db as flatdb.DB, message as string, ev as audit.Event) {
    return AdminResult{db: $db, ok: true, changed: true, message: $message, event: $ev};
}

# publishParser builds the shared shape of `add` and `update`, which are the
# same upsert under two names.
func publishParser(name as string, help as string) {
    def p as args.Parser init args.parser($name, $help);
    $p = args.positional($p, "deck", "the scoped deck name, @scope/deck");
    $p = args.positional($p, "version", "the SemVer version to publish");
    $p = args.positional($p, "url", "the git clone URL, or the artifact URL");
    $p = args.positionalOpt($p, "description", "", "a one-line summary of this version");
    $p = args.flag($p, "ref", "", "", "the tag this version was published from (git)");
    $p = args.flag($p, "commit", "", "", "the 40-hex SHA that tag pointed at (git)");
    $p = args.flag($p, "checksum", "", "", "sha256:<hex> of the artifact (tar.gz)");
    $p = args.flag($p, "requires", "", "", "runtime deps: \"dep constraint, ...\"");
    $p = args.flag($p, "engines", "", "", "engines: \"engine range, ...\"");
    $p = args.flag($p, "capabilities", "", "", "host capabilities: \"net, exec\"");
    return $p;
}

/**
 * The deckadmin command-line grammar: subcommands, positionals and flags. Also
 * the source of the `--help` text.
 * @return {args.Parser} the parser for the whole CLI
 */
export func parser() as args.Parser {
    def p as args.Parser init args.parser(
        "deckadmin",
        "maintain the jvc deck repository. A deck name is scoped (@scope/deck) " +
            "and its scope must be registered first. A git version is pinned by the " +
            "commit its tag pointed at, which is the integrity boundary; a tar.gz " +
            "version is pinned by its checksum.");
    # Logging flags belong to the root parser, so they go before the command:
    # `deckadmin --log data/registry.log add ...`. After the command they are
    # matched against its own grammar and rejected as unknown.
    $p = args.flag($p, "log", "", "", "append events to this file (REGISTRY_LOG)");
    $p = args.flag(
        $p,
        "log-level",
        "",
        "",
        "debug, info, warn, or error (REGISTRY_LOG_LEVEL; default info)");
    $p = args.flag(
        $p,
        "log-format",
        "",
        "",
        "text, logfmt, or json (REGISTRY_LOG_FORMAT; default logfmt for a file)");
    $p = args.boolFlag($p, "verbose", "v", "also print each event to the console");
    $p = args.boolFlag($p, "quiet", "q", "suppress the result message");
    $p = args.command(
        $p,
        "add",
        "publish a version (an upsert)",
        publishParser("add", "publish a version (an upsert)"));
    $p = args.command($p, "update", "an alias of add", publishParser("update", "an alias of add"));

    def rm as args.Parser init args.parser("remove", "remove a version, or a whole deck");
    $rm = args.positional($rm, "deck", "the deck name");
    $rm = args.positionalOpt($rm, "version", "", "the version to remove (omit for the whole deck)");
    $p = args.command($p, "remove", "remove a version, or a whole deck", $rm);

    def ls as args.Parser init args.parser("list", "list decks, or one deck's versions");
    $ls = args.positionalOpt($ls, "deck", "", "the deck whose versions to list");
    $p = args.command($p, "list", "list decks, or one deck's versions", $ls);

    $p = ownershipCommands($p);
    def yk as args.Parser init args.parser("yank", "withdraw a version from new resolutions");
    $yk = args.positional($yk, "deck", "the deck name");
    $yk = args.positional($yk, "version", "the version to withdraw");
    $p = args.command($p, "yank", "withdraw a version (it stays fetchable)", $yk);

    def uy as args.Parser init args.parser("unyank", "restore a withdrawn version");
    $uy = args.positional($uy, "deck", "the deck name");
    $uy = args.positional($uy, "version", "the version to restore");
    $p = args.command($p, "unyank", "restore a withdrawn version", $uy);

    def mv as args.Parser init args.parser(
        "move",
        "record that a deck moved to another name; jvc then refuses the old name " +
            "with a message naming the new one (no alias: the old name never " +
            "resolves to the new deck). Yank the old versions too, for older jvc releases.");
    $mv = args.positional($mv, "deck", "the deck that moved (@scope/deck)");
    $mv = args.positional($mv, "target", "the published deck it moved to (@scope/deck)");
    $p = args.command($p, "move", "record that a deck moved to another name", $mv);

    def um as args.Parser init args.parser("unmove", "clear a deck's move record");
    $um = args.positional($um, "deck", "the deck whose move record to clear");
    $p = args.command($p, "unmove", "clear a deck's move record", $um);

    def tp as args.Parser init args.parser(
        "trust",
        "let a CI workflow publish a deck with no stored credential");
    $tp = args.positional($tp, "deck", "the deck (@scope/deck) or scope (@scope) it may publish");
    $tp = args.positional($tp, "repositoryId", "the forge's immutable numeric repository id");
    $tp = args.flag(
        $tp,
        "provider",
        "",
        trustpub.GITHUB,
        "github-actions, gitlab-ci, or gitea-actions");
    $tp = args.flag($tp, "repository", "", "", "the repository path, a display label");
    $tp = args.flag($tp, "workflow", "", "", "the workflow file permitted to publish");
    $tp = args.flag($tp, "refs", "", "refs/tags/*", "which refs may publish");
    $p = args.command($p, "trust", "register a trusted publisher for a deck or scope", $tp);

    def tpl as args.Parser init args.parser("publishers", "list trusted publishers");
    $p = args.command($p, "publishers", "list trusted publishers", $tpl);

    def tpr as args.Parser init args.parser("untrust", "remove a trusted publisher");
    $tpr = args.positional($tpr, "deck", "the deck or @scope to cut off");
    $p = args.command($p, "untrust", "remove a deck's trusted publisher", $tpr);

    def rv as args.Parser init args.parser("revoke", "invalidate an identity's tokens");
    $rv = args.positional($rv, "subject", "the account's subject id at the identity provider");
    $p = args.command($p, "revoke", "invalidate an identity's refresh tokens", $rv);
    return $p;
}

# checkPin validates the delivery pin for a kind, returning "" when it is well
# formed and the operator-facing complaint otherwise. A git version is pinned by
# its commit and a tar.gz version by its checksum; supplying the other kind's
# pin is an error.
func checkPin(kind as string, ref as string, commit as string, checksum as string) {
    if ($kind == store.KIND_GIT) {
        if ($ref == "" or $commit == "") {
            return "a git version needs both --ref and --commit";
        }
        if (not store.isCommit($commit)) {
            return "not a full 40-character lowercase commit SHA: " + $commit;
        }
        # As in the publish endpoint: a client that resolves a name before an
        # object would follow a ref shaped like an object id instead of the pin.
        # A record written here is indistinguishable from one written over HTTP.
        if (store.isObjectIdLike($ref)) {
            return "--ref " + $ref + " is shaped like a git object id, which a " +
                "client can resolve as a commit; use a tag that cannot be read as one";
        }
        if (not ($checksum == "")) {
            return "--checksum does not apply to a git version; the commit is the pin";
        }
        return "";
    }
    if ($checksum == "") {
        return "a tar.gz version needs --checksum sha256:<hex>, " +
            "or pass --ref and --commit to publish from a repository";
    }
    if (not store.isChecksum($checksum)) {
        return "not a sha256:<64 lowercase hex digits> checksum: " + $checksum;
    }
    return "";
}

# The schemes a version's URL may use. Anything else (empty, `javascript:`, a
# bare word) is a record no client can fetch from.
def const URL_SCHEMES as list of string init ["https://", "http://", "ssh://", "git://", "file://"];

# urlProblem is why a version's URL cannot be stored, or "". Looser than the
# publish endpoint's `forge.repositoryProblem`, which knows the forge: an
# operator may record a mirror or a local path (ssh, git and file URLs, a tar.gz
# anywhere, no owner/repository path). Whitespace, quotes and angle brackets are
# refused because the URL is printed into pages and shell snippets. The host and
# port are judged as the publish endpoint judges them (`forge.malformedAuthority`),
# and every scheme but file:// needs a host.
func urlProblem(url as string) {
    def known as bool init false;
    for (def scheme in URL_SCHEMES) {
        if (strings.startsWith($url, $scheme) and len($url) > len($scheme)) {
            $known = true;
        }
    }
    if (not $known) {
        return "not a fetchable URL: " + $url + " (" + strings.join(URL_SCHEMES, ", ") + ")";
    }
    for (def ch in strings.chars($url)) {
        if ($ch <= " " or $ch == "\u007f" or strings.contains("\"'<>`\\", $ch)) {
            return "the URL has a space, quote, or control character in it: " + $url;
        }
    }
    if (forge.malformedAuthority($url)) {
        return "the URL has a malformed host or port: " + $url;
    }
    if (not strings.startsWith($url, "file://") and uri.parse($url).host == "") {
        return "the URL names no host: " + $url;
    }
    return "";
}

# engineRangeProblem is why one `--engines` entry cannot be published, or "".
# The range of `jennifer` and `jennifer-tiny` takes only the two forms
# `enginerange` accepts, `>=X.Y.Z` and `>=X.Y.Z <A.B.C` with the bound above the
# floor: what jvc's manifest check and the interpreter's version pragma accept,
# and what jvc's resolver can judge. Another engine name takes any constraint.
func engineRangeProblem(engine as string, range as string) {
    if (enginerange.isEngineKey($engine)) {
        def parsed as enginerange.Range init enginerange.parse($range);
        if ($parsed.ok) {
            return "";
        }
        return "not a valid engine range for engine " + $engine + ": " + $range + " (" +
            $parsed.problem + "; write " + enginerange.FORMS + ")";
    }
    if (not constraint.isValidConstraint($range)) {
        return "not a valid version constraint for engine " + $engine + ": " + $range;
    }
    return "";
}

/**
 * Publish a version (the `add` / `update` upsert). Reads its arguments from the
 * parsed command line and returns the edited store; the caller persists it when
 * `changed` is set.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} the publish timestamp (Unix seconds as text)
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdAdd(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def requires as map of string to string init parseRequires(args.asString($r, "requires"));
    def engines as map of string to string init parseRequires(args.asString($r, "engines"));
    def capabilities as list of string init parseList(args.asString($r, "capabilities"));
    def ref as string init args.asString($r, "ref");
    def commit as string init args.asString($r, "commit");
    def checksum as string init args.asString($r, "checksum");
    # Folded on the way in, so a lookup in any casing finds it (specification 2.1).
    def name as string init deckname.fold(args.asString($r, "deck"));
    def version as string init args.asString($r, "version");
    def url as string init args.asString($r, "url");
    if (not deckname.isValid($name)) {
        return failResult(
            $db,
            "not a valid deck name: " + $name +
                " (lowercase; the scope may carry hyphens, the deck may not)");
    }
    # A bare name denotes a bundled module or a local file, so only scoped names
    # are publishable.
    if (not deckname.isScoped($name)) {
        return failResult(
            $db,
            "not a registry deck name: " + $name +
                " (a published deck is scoped, as @scope/deck)");
    }
    # A version under a moved name would be refused by every jvc that knows the
    # record and chosen by every one that does not.
    def moved as string init store.movedTo($db, $name);
    if (not ($moved == "")) {
        return failResult(
            $db,
            $name + " moved to " + $moved + "; publish under that name, or clear the " +
                "record first ('deckadmin unmove " + $name + "')");
    }
    if (not constraint.isUsableVersion($version)) {
        return failResult(
            $db,
            "not a valid version: " + $version +
                " (SemVer, with no number longer than 18 digits)");
    }
    # The rules a publish applies to `[decks]` (manifest.j).
    for (def dep in $requires) {
        if (not deckname.isValid($dep) or not deckname.isScoped($dep)) {
            return failResult($db, "not a deck name in --requires: " + $dep);
        }
        if (not constraint.isValidConstraint($requires[$dep])) {
            return failResult(
                $db,
                "not a valid version constraint for " + $dep + ": " +
                    $requires[$dep]);
        }
    }
    for (def engine in $engines) {
        def badRange as string init engineRangeProblem($engine, $engines[$engine]);
        if (not ($badRange == "")) {
            return failResult($db, $badRange);
        }
    }
    def urlComplaint as string init urlProblem($url);
    if (not ($urlComplaint == "")) {
        return failResult($db, $urlComplaint);
    }
    # A scoped deck may only be published under a registered scope.
    def scope as string init deckname.scopeOf($name);
    if (not store.hasNamespace($db, $scope)) {
        return failResult(
            $db,
            "namespace @" + $scope +
                " is not registered; run 'deckadmin register-namespace " + $scope + "'");
    }
    # A repository pin selects git; without one the version is an artifact and
    # needs a checksum.
    def kind as string init store.KIND_TARGZ;
    if (not ($ref == "") or not ($commit == "")) {
        $kind = store.KIND_GIT;
    }
    def complaint as string init checkPin($kind, $ref, $commit, $checksum);
    if (not ($complaint == "")) {
        return failResult($db, $complaint);
    }
    def description as string init args.asString($r, "description");
    def ver as store.DeckVersion init store.DeckVersion{
        version: $version,
        kind: $kind,
        url: $url,
        ref: $ref,
        commit: $commit,
        checksum: $checksum,
        requires: $requires,
        engines: $engines,
        capabilities: $capabilities,
        description: $description,
        publishedAt: $now,
        yanked: false,
        license: "",
        keywords: []
    };
    # A version is replaced only by its exact string; a twin differing only in
    # build metadata would put a second commit behind one version number.
    def twin as string init store.publishedAs($db, $name, $version);
    if (not ($twin == "" or $twin == $version)) {
        return failResult(
            $db,
            $name + "@" + $twin + " is the same version as " + $version +
                " (build metadata does not count); give " + $twin + " to replace it");
    }
    # Asked before the edit: a replacement logs at a higher level.
    def replaced as bool init store.hasVersion($db, $name, $version);
    # A replacement adds no version; a new one must fit under the caps a
    # publish meets (a client refuses a longer record).
    if (not $replaced) {
        def capped as string init publishview.capProblem($db, $name);
        if (not ($capped == "")) {
            return failResult($db, $capped);
        }
    }
    def pin as string init $commit;
    if ($kind == store.KIND_TARGZ) {
        $pin = $checksum;
    }
    def out as flatdb.DB init store.putVersion($db, $name, $description, $ver);
    return editResult(
        $out,
        "stored " + $name + "@" + $version + " (" + $kind + ")",
        audit.deckPublished($name, $version, $kind, $pin, $replaced));
}

/**
 * Remove one version, or a whole deck when no version is given.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRemove(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def name as string init deckname.fold(args.asString($r, "deck"));
    def version as string init args.asString($r, "version");
    if ($version == "") {
        if (not store.hasDeck($db, $name)) {
            return failResult($db, "no such deck: " + $name + scopeHint($db, $name));
        }
        # The records naming it would point at nothing.
        def movedHere as list of string init store.movedInto($db, $name);
        if (len($movedHere) > 0) {
            return failResult(
                $db,
                strings.join($movedHere, ", ") + " moved to " + $name + "; clear or " +
                    "re-point that record first ('deckadmin unmove <deck>' or " +
                    "'deckadmin move <deck> <target>')");
        }
        return editResult(
            store.removeDeck($db, $name),
            "removed deck " + $name,
            audit.deckRemoved($name, ""));
    }
    if (not store.hasVersion($db, $name, $version)) {
        return failResult($db, "no such version: " + $name + "@" + $version);
    }
    def out as flatdb.DB init store.removeVersion($db, $name, $version);
    return editResult(
        $out,
        "removed " + $name + "@" + $version,
        audit.deckRemoved($name, $version));
}

# scopeHint points at `remove-namespace` when a name given to `remove` is a
# registered scope (`@acme` or `acme`) rather than a deck; "" otherwise.
func scopeHint(db as flatdb.DB, name as string) {
    if (strings.contains($name, "/")) {
        return "";
    }
    def bare as string init $name;
    if (strings.startsWith($bare, "@")) {
        $bare = $bare[1..len($bare)];
    }
    if (not store.hasNamespace($db, $bare)) {
        return "";
    }
    return "; @" + $bare + " is a scope, not a deck: to unregister it, use " +
        "'deckadmin remove-namespace " + $bare + "'";
}

/**
 * Register a scope so scoped decks may publish under it.
 *
 * With `--owner` it binds the scope to that principal; without one it reserves
 * the scope operator-held: nobody may claim it or write under it. Re-running it
 * with an owner reassigns the scope.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} the registration timestamp (Unix seconds as text)
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRegisterNamespace(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scope as string init deckname.fold(args.asString($r, "scope"));
    # accept either "@jennifer" or "jennifer"
    if (strings.startsWith($scope, "@")) {
        $scope = $scope[1..len($scope)];
    }
    # The scope grammar permits hyphens; the deck grammar does not.
    if (not deckname.isScopeIdent($scope)) {
        return failResult(
            $db,
            "not a valid scope name: " + $scope +
                " (lowercase letters, digits and hyphens; not leading, trailing or doubled)");
    }
    def owner as string init strings.trim(args.asString($r, "owner"));
    def provider as string init args.asString($r, "provider");
    if (not lists.contains(PROVIDERS, $provider)) {
        return failResult(
            $db,
            "unknown identity provider \"" + $provider + "\"; expected one of " +
                strings.join(PROVIDERS, ", "));
    }
    if (not ($owner == "")) {
        def wrongOwner as string init identity.subjectProblem($provider, $owner);
        if (not ($wrongOwner == "")) {
            return failResult($db, $wrongOwner);
        }
    }
    if (store.hasNamespace($db, $scope) and $owner == "") {
        return readResult($db, "namespace @" + $scope + " already registered");
    }
    # An operator grant bypasses the policy and may re-grant an existing scope:
    # it covers what derivation cannot, such as a dispute (specification 8.2).
    def reassigned as bool init store.hasNamespace($db, $scope);
    # A change of owner drops the old owner's CI tokens and trusted publishers.
    # Re-granting to the same owner (a kind change, say) keeps them.
    def handover as bool init false;
    def kept as list of string init [];
    if ($reassigned) {
        def before as store.Namespace init store.getNamespace($db, $scope);
        $handover = not ($before.subject == $owner and $before.provider == $provider);
        if (not $handover) {
            $kept = $before.coOwners;
        }
    }
    def kind as string init store.SCOPE_USER;
    if (args.asBool($r, "org")) {
        $kind = store.SCOPE_ORG;
    }
    def out as scope.ClaimResult init scope.grantAs(
        $db,
        $scope,
        $provider,
        $owner,
        args.asString($r, "login"),
        $kind,
        $now);
    if (not $out.allowed) {
        return failResult($db, $out.reason);
    }
    def granted as flatdb.DB init $out.db;
    def message as string init $out.reason;
    if ($handover) {
        $granted = store.dropDelegations($granted, $scope);
        $message = $message + "; its CI tokens and trusted publishers were dropped";
    }
    # `grantAs` writes a fresh record; the same owner keeps the co-owners.
    for (def other in $kept) {
        $granted = store.addCoOwner($granted, $scope, $other);
    }
    if (len($kept) > 0) {
        $message = $message + "; its " + convert.toString(len($kept)) + " co-owner(s) were kept";
    }
    return editResult(
        $granted,
        $message,
        audit.scopeRegistered($scope, $provider, $owner, args.asString($r, "login"), $reassigned));
}

/**
 * Invalidate every refresh token of an account (specification 8.5). Issued
 * bearer tokens are stateless and expire on their own.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRevoke(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def raw as string init strings.trim(args.asString($r, "subject"));
    if (not identity.isSubject($raw)) {
        return failResult($db, "not a subject id: " + $raw);
    }
    def held as int init store.countRefresh($db, $raw);
    def out as flatdb.DB init store.revokeAccount($db, $raw);
    return editResult(
        $out,
        "revoked the refresh tokens of account " + $raw,
        audit.tokensRevoked($raw, $held));
}

/**
 * Register every reserved scope operator-held, so no self-service claim can take
 * one (see `reserved.j` for what is on the list and why brands are not).
 *
 * Idempotent, and never touches an existing scope: an owned name is reported and
 * left alone. Taking a name back is an operator grant. `--dry-run` prints the
 * plan.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} the registration timestamp (Unix seconds as text)
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdReserveDefaults(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def names as list of string init reserved.defaults();
    def malformed as list of string init reserved.invalidAmong($names);
    if (len($malformed) > 0) {
        return failResult(
            $db,
            "the reserved list contains names the grammar rejects: " +
                strings.join($malformed, ", "));
    }
    def dry as bool init args.asBool($r, "dry-run");
    def out as flatdb.DB init $db;
    def added as list of string init [];
    def held as list of string init [];
    def owned as list of string init [];
    for (def name in $names) {
        if (not store.hasNamespace($db, $name)) {
            $added[] = $name;
            if (not $dry) {
                $out = scope.grant($out, $name, "", "", "", $now).db;
            }
            continue;
        }
        if (store.getNamespace($db, $name).subject == "") {
            $held[] = $name;
        } else {
            $owned[] = $name;
        }
    }
    def lines as list of string init [];
    if ($dry) {
        $lines[] = "dry run; nothing was changed.";
    }
    $lines[] = "would reserve " + convert.toString(len($added)) + " scope(s)";
    if (not $dry) {
        $lines[len($lines) - 1] = "reserved " + convert.toString(len($added)) + " scope(s)";
    }
    if (len($added) > 0) {
        $lines[] = "  " + strings.join($added, " ");
    }
    if (len($held) > 0) {
        $lines[] = "already reserved: " + convert.toString(len($held));
    }
    if (len($owned) > 0) {
        # Somebody owns a listed name: named and left for the operator.
        $lines[] = "OWNED BY SOMEBODY, left untouched: " + strings.join($owned, " ");
    }
    if (len($added) == 0 or $dry) {
        return readResult($db, strings.join($lines, "\n"));
    }
    return editResult(
        $out,
        strings.join($lines, "\n"),
        audit.scopesReserved(len($added), len($owned)));
}

/**
 * Mint a CI token: the non-interactive fallback where trusted publishing is
 * unavailable (specification 8.10).
 *
 * The secret is printed once; only its SHA-256 is stored. A lost token is
 * revoked and replaced.
 *
 * It expires by default (`--days 90`); `--days 0` opts out.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} the minting timestamp (Unix seconds as text)
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdMintToken(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scopeName as string init deckname.fold(args.asString($r, "scope"));
    if (strings.startsWith($scopeName, "@")) {
        $scopeName = $scopeName[1..len($scopeName)];
    }
    if (not deckname.isScopeIdent($scopeName)) {
        return failResult($db, "not a valid scope name: " + $scopeName);
    }
    if (not store.hasNamespace($db, $scopeName)) {
        return failResult($db, "namespace @" + $scopeName + " is not registered");
    }
    # A reserved scope has nobody to delegate for, and `publishview.checkDeck`
    # would refuse every use of the token, so refuse to mint it here.
    if (store.getNamespace($db, $scopeName).subject == "") {
        return failResult(
            $db,
            "@" + $scopeName + " is reserved: it is held by " +
                "an operator and has no owner for a token to act for");
    }
    def deck as string init deckname.fold(args.asString($r, "deck"));
    if (not ($deck == "")) {
        if (not deckname.isScoped($deck)) {
            return failResult($db, "not a registry deck name: " + $deck);
        }
        if (not (deckname.scopeOf($deck) == $scopeName)) {
            return failResult($db, $deck + " is not under @" + $scopeName);
        }
    }
    def days as int init -1;
    try {
        $days = convert.toInt(strings.trim(args.asString($r, "days")));
    } catch (err) {
        $days = -1;
    }
    if ($days < 0) {
        return failResult(
            $db,
            "--days takes a whole number of days (0 = never expires): " +
                args.asString($r, "days"));
    }
    def secret as string init citoken.PREFIX + token.newRefresh();
    def rec as citoken.Token init citoken.Token{
        fingerprint: token.fingerprint($secret),
        name: args.asString($r, "name"),
        scope: $scopeName,
        deck: $deck,
        provider: "",
        subject: "",
        createdAt: $now,
        expiresAt: citoken.expiryOf(convert.toInt($now), $days * 86400),
        lastUsedAt: ""
    };
    def where as string init "@" + $scopeName;
    if (not ($deck == "")) {
        $where = $deck;
    }
    def lines as list of string init [
        "minted a CI token for " + $where + " (shown once, not recoverable):",
        "",
        "    " + $secret,
        "",
        "fingerprint: " + $rec.fingerprint
    ];
    if ($rec.expiresAt == "") {
        $lines[] = "expires:     never (consider --days)";
    } else {
        $lines[] = "expires:     " + $rec.expiresAt;
    }
    return editResult(
        store.putCiToken($db, $rec),
        strings.join($lines, "\n"),
        audit.ciTokenMinted($rec.fingerprint, $rec.name, $where, $rec.expiresAt));
}

/**
 * List CI tokens by fingerprint, with when each was last used.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} unused; kept so every command shares one handler shape
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} a read-only result carrying the listing
 */
export func cmdTokens(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def prints as list of string init store.listCiTokens($db);
    if (len($prints) == 0) {
        return readResult($db, "no CI tokens");
    }
    def lines as list of string init ["CI tokens:"];
    for (def fp in $prints) {
        def t as citoken.Token init store.getCiToken($db, $fp);
        def where as string init "@" + $t.scope;
        if (not ($t.deck == "")) {
            $where = $t.deck;
        }
        def used as string init "never used";
        if (not ($t.lastUsedAt == "")) {
            $used = "last used " + $t.lastUsedAt;
        }
        def expires as string init "no expiry";
        if (not ($t.expiresAt == "")) {
            $expires = "expires " + $t.expiresAt;
        }
        $lines[] = "  " + $t.name + " -> " + $where + " (" + $expires + ", " +
            $used + ")";
        $lines[] = "    " + $fp;
    }
    return readResult($db, strings.join($lines, "\n"));
}

/**
 * Revoke one CI token.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRevokeToken(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def fp as string init strings.trim(args.asString($r, "fingerprint"));
    def t as citoken.Token init store.getCiToken($db, $fp);
    if ($t.fingerprint == "") {
        return failResult($db, "no such token: " + $fp);
    }
    return editResult(
        store.deleteCiToken($db, $fp),
        "revoked the CI token " + $t.name,
        audit.ciTokenRevoked($fp, $t.name));
}

/**
 * Withdraw a version from new resolutions, or restore it.
 *
 * The version stays recorded and fetchable, so a lockfile that pins it still
 * installs; only fresh resolutions skip it (specification 9).
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @param yanked {bool} true to withdraw, false to restore
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdSetYanked(
    db as flatdb.DB,
    r as args.Result,
    now as string,
    yanked as bool) as AdminResult {
    def name as string init deckname.fold(args.asString($r, "deck"));
    def version as string init args.asString($r, "version");
    if (not store.hasVersion($db, $name, $version)) {
        return failResult($db, "no such version: " + $name + "@" + $version);
    }
    def verb as string init "yanked";
    if (not $yanked) {
        $verb = "restored";
    }
    if (store.isYanked($db, $name, $version) == $yanked) {
        return readResult($db, $name + "@" + $version + " is already " + $verb);
    }
    return editResult(
        store.setYanked($db, $name, $version, $yanked),
        $verb + " " + $name + "@" + $version,
        audit.versionYanked($name, $version, $yanked));
}

/**
 * Record that a deck moved to another name (roadmap M29.55): `GET /deck` and
 * `GET /resolve` then carry `movedTo`, the deck page says so, and jvc refuses
 * to add, install or update the old name with a message naming the new one.
 *
 * Not an alias: the old name keeps its own versions and never resolves to the
 * new deck's. The target must be a published deck, so the record never points
 * at nothing; it may not be the deck itself, nor a deck that moved on, nor may
 * a deck others moved to move on, so a record is never a chain. Re-running it
 * with another target re-points the record.
 *
 * The versions stay live until yanked; older jvc releases ignore the record and
 * stop choosing them only then, so the result lists the ones still live.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdMove(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def name as string init deckname.fold(args.asString($r, "deck"));
    def target as string init deckname.fold(args.asString($r, "target"));
    if (not store.hasDeck($db, $name)) {
        return failResult($db, "no such deck: " + $name + scopeHint($db, $name));
    }
    if (not deckname.isValid($target) or not deckname.isScoped($target)) {
        return failResult(
            $db,
            "not a registry deck name: " + $target + " (a deck moves to a scoped " +
                "name, @scope/deck)");
    }
    if ($target == $name) {
        return failResult($db, "cannot move " + $name + " to itself");
    }
    def onward as string init store.movedTo($db, $target);
    if (not ($onward == "")) {
        return failResult(
            $db,
            $target + " itself moved to " + $onward + "; move " + $name + " to " +
                $onward + " instead (a move record never chains)");
    }
    def movedHere as list of string init store.movedInto($db, $name);
    if (len($movedHere) > 0) {
        return failResult(
            $db,
            strings.join($movedHere, ", ") + " moved to " + $name + "; re-point that " +
                "record to the new name first, so no record chains");
    }
    if (not store.hasDeck($db, $target)) {
        return failResult(
            $db,
            "no such deck: " + $target + "; publish it before recording the move, " +
                "so the record never points at nothing");
    }
    def previous as string init store.movedTo($db, $name);
    if ($previous == $target) {
        return readResult($db, $name + " already moved to " + $target);
    }
    def message as string init "moved " + $name + " to " + $target;
    if (not ($previous == "")) {
        $message = $message + " (it named " + $previous + ")";
    }
    def live as list of string init store.listLiveVersions($db, $name);
    if (len($live) > 0) {
        $message = $message + "\n" + convert.toString(len($live)) + " version(s) still " +
            "live, which jvc releases older than the record keep choosing; yank each:";
        for (def v in $live) {
            $message = $message + "\n  deckadmin yank " + $name + " " + $v;
        }
    }
    return editResult(
        store.setMovedTo($db, $name, $target),
        $message,
        audit.deckMoved($name, $target, $previous, true));
}

/**
 * Clear a deck's move record, so jvc resolves the old name again. Versions
 * yanked for the move stay yanked until `unyank`.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdUnmove(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def name as string init deckname.fold(args.asString($r, "deck"));
    if (not store.hasDeck($db, $name)) {
        return failResult($db, "no such deck: " + $name + scopeHint($db, $name));
    }
    def previous as string init store.movedTo($db, $name);
    if ($previous == "") {
        return readResult($db, $name + " has no move record");
    }
    def message as string init "cleared the move of " + $name + " (it named " + $previous + ")";
    if (len(store.listLiveVersions($db, $name)) == 0 and
        len(store.listVersions($db, $name)) > 0) {
        $message = $message + "; every version is still yanked, so nothing resolves " +
            "until one is unyanked";
    }
    return editResult(
        store.setMovedTo($db, $name, ""),
        $message,
        audit.deckMoved($name, $previous, "", false));
}

/**
 * Register a trusted publisher: the CI workflow permitted to publish a deck
 * with no stored credential (specification 8.9).
 *
 * Validated by `publishview.newBinding`: a deck or a whole `@scope`, under a
 * registered, owned scope. A deck binding with no versions is pending.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} the registration timestamp (Unix seconds as text)
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdTrust(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    # Expired pending bindings go before the cap is counted (`store.MAX_BINDINGS`).
    def purged as flatdb.DB init store.purgeExpiredPending($db, convert.toInt($now));
    def nb as publishview.NewBinding init publishview.newBinding(
        $purged,
        args.asString($r, "deck"),
        args.asString($r, "provider"),
        args.asString($r, "repositoryId"),
        args.asString($r, "repository"),
        args.asString($r, "workflow"),
        args.asString($r, "refs"),
        $now);
    if (not $nb.ok) {
        return failResult($db, $nb.error);
    }
    def b as trustpub.Binding init $nb.binding;
    # Recorded as the operator's: it stands under an organisation scope too (8.9).
    $b.creatorRole = trustpub.ROLE_OPERATOR;
    def what as string init "trusted " + $b.repositoryId + " to publish " + $b.deck;
    if (store.isScopeKey($b.deck)) {
        $what = $what + " (every deck in the scope)";
    } elseif ($b.pending) {
        $what = $what + " (pending: the deck has no versions yet)";
    }
    return editResult(
        store.putBinding($purged, $b),
        $what,
        audit.publisherTrusted(
            $b.deck,
            $b.provider,
            $b.repositoryId,
            $b.repository,
            $b.pending,
            "",
            $b.creatorRole));
}

/**
 * Remove a deck's trusted publisher, cutting off its repository.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdUntrust(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def deck as string init deckname.fold(args.asString($r, "deck"));
    if (not store.hasBinding($db, $deck)) {
        return failResult($db, "no trusted publisher for " + $deck);
    }
    def b as trustpub.Binding init store.getBinding($db, $deck);
    return editResult(
        store.removeBinding($db, $deck),
        "removed the trusted publisher for " + $deck,
        audit.publisherUntrusted($deck, $b.repositoryId, ""));
}

/**
 * List every deck with a trusted publisher.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} unused; kept so every command shares one handler shape
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} a read-only result carrying the listing
 */
export func cmdPublishers(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def decks as list of string init store.listBindings($db);
    if (len($decks) == 0) {
        return readResult($db, "no trusted publishers registered");
    }
    def lines as list of string init ["trusted publishers:"];
    for (def d in $decks) {
        def b as trustpub.Binding init store.getBinding($db, $d);
        def label as string init $b.repository;
        if ($label == "") {
            $label = "repository " + $b.repositoryId;
        }
        def line as string init "  " + $b.deck + " <- " + $label +
            " (" + $b.provider + ", id " + $b.repositoryId + ", " + $b.refPattern + ")" +
            creatorNote($b);
        if (not trustpub.hasStanding($b, store.isOrgBinding($db, $b.deck))) {
            $line = $line + " [no standing: an organisation admin or operator must register it]";
        }
        if (trustpub.pendingExpired($b, convert.toInt($now))) {
            $line = $line + " [pending, expired]";
        } elseif ($b.pending) {
            $line = $line + " [pending]";
        }
        $lines[] = $line;
    }
    return readResult($db, strings.join($lines, "\n"));
}

# creatorNote says who registered a binding, for the `publishers` listing.
func creatorNote(b as trustpub.Binding) {
    if ($b.creatorRole == trustpub.ROLE_OPERATOR) {
        return " by an operator";
    }
    if ($b.creatorRole == "") {
        return " by an unrecorded account";
    }
    def who as string init $b.creatorLogin;
    if ($who == "") {
        $who = $b.creatorSubject;
    }
    return " by " + $who + " (" + $b.creatorRole + ")";
}

/**
 * Add a co-owner: a second principal that may write under a scope.
 *
 * Not a transfer: the scope keeps its one owner, and a co-owner may publish and
 * yank under it. Transfer is `register-namespace`.
 *
 * Co-owners are subject ids under the scope's provider, with no login stored,
 * since only the id authorises.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdAddOwner(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scopeName as string init deckname.fold(args.asString($r, "scope"));
    if (strings.startsWith($scopeName, "@")) {
        $scopeName = $scopeName[1..len($scopeName)];
    }
    if (not store.hasNamespace($db, $scopeName)) {
        return failResult($db, "namespace @" + $scopeName + " is not registered");
    }
    def subject as string init strings.trim(args.asString($r, "subject"));
    if ($subject == "") {
        return failResult($db, "a co-owner is a principal id, not a login");
    }
    def ns as store.Namespace init store.getNamespace($db, $scopeName);
    # Co-owners live under the scope's own provider (see the module docblock).
    def wrongSubject as string init identity.subjectProblem($ns.provider, $subject);
    if (not ($wrongSubject == "")) {
        return failResult($db, $wrongSubject);
    }
    if ($ns.subject == "") {
        return failResult(
            $db,
            "@" + $scopeName + " is reserved and has no owner; " +
                "grant it first with 'register-namespace " + $scopeName + " --owner <id>'");
    }
    if ($ns.subject == $subject) {
        return readResult($db, $subject + " already owns @" + $scopeName);
    }
    if (lists.contains($ns.coOwners, $subject)) {
        return readResult($db, $subject + " is already a co-owner of @" + $scopeName);
    }
    if (len($ns.coOwners) >= store.MAX_CO_OWNERS) {
        return failResult(
            $db,
            "@" + $scopeName + " has " + convert.toString(store.MAX_CO_OWNERS) +
                " co-owners, the most a scope may; remove one first");
    }
    def out as flatdb.DB init store.addCoOwner($db, $scopeName, $subject);
    return editResult(
        $out,
        "added " + $subject + " as a co-owner of @" + $scopeName,
        audit.coOwnerAdded($scopeName, $ns.provider, $subject));
}

/**
 * Remove a co-owner. The owner cannot be removed this way, which would leave
 * decks nobody can yank; reassignment is `register-namespace`.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRemoveOwner(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scopeName as string init deckname.fold(args.asString($r, "scope"));
    if (strings.startsWith($scopeName, "@")) {
        $scopeName = $scopeName[1..len($scopeName)];
    }
    if (not store.hasNamespace($db, $scopeName)) {
        return failResult($db, "namespace @" + $scopeName + " is not registered");
    }
    def subject as string init strings.trim(args.asString($r, "subject"));
    def ns as store.Namespace init store.getNamespace($db, $scopeName);
    if ($ns.subject == $subject and not ($subject == "")) {
        return failResult(
            $db,
            $subject + " is the owner of @" + $scopeName +
                ", not a co-owner; reassign it with 'register-namespace " + $scopeName +
                " --owner <id>'");
    }
    def out as flatdb.DB init store.removeCoOwner($db, $scopeName, $subject);
    def before as int init len(store.ownersOf($db, $scopeName));
    if (len(store.ownersOf($out, $scopeName)) == $before) {
        return failResult($db, $subject + " is not a co-owner of @" + $scopeName);
    }
    return editResult(
        $out,
        "removed " + $subject + " from @" + $scopeName,
        audit.coOwnerRemoved($scopeName, $ns.provider, $subject));
}

/**
 * Unregister a scope, so it may be claimed again: a mistaken grant or
 * reservation. Refused while any deck exists under it, yanked ones included,
 * so a name somebody installs never comes free for another publisher; refused
 * for a scope on the reserved list, which `reserve-defaults` holds on purpose.
 * The record goes, and with it the owner and co-owners; the scope's CI tokens
 * and trusted publishers are dropped as on a reassignment.
 *
 * A deck removed with `remove` leaves no record, so its name cannot be told
 * from one never used; removing the decks first is how a scope is emptied.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} the result: the (edited) store, flags, and a message
 */
export func cmdRemoveNamespace(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scopeName as string init deckname.fold(strings.trim(args.asString($r, "scope")));
    if (strings.startsWith($scopeName, "@")) {
        $scopeName = $scopeName[1..len($scopeName)];
    }
    if (not store.hasNamespace($db, $scopeName)) {
        return failResult($db, "namespace @" + $scopeName + " is not registered");
    }
    if (lists.contains(reserved.defaults(), $scopeName)) {
        return failResult(
            $db,
            "@" + $scopeName + " is on the reserved list; it stays held so nobody can claim it");
    }
    def decks as list of string init [];
    for (def name in store.listDecks($db)) {
        if (deckname.scopeOf($name) == $scopeName) {
            $decks[] = $name;
        }
    }
    if (len($decks) > 0) {
        return failResult(
            $db,
            "@" + $scopeName + " has " + convert.toString(len($decks)) + " deck(s) (" +
                strings.join(lists.sort($decks), ", ") +
                "); a scope with published decks is never freed, so their names cannot " +
                "pass to another publisher");
    }
    def ns as store.Namespace init store.getNamespace($db, $scopeName);
    def out as flatdb.DB init store.dropDelegations($db, $scopeName);
    $out = store.removeNamespace($out, $scopeName);
    def message as string init "removed @" + $scopeName;
    if (not ($ns.subject == "")) {
        $message = $message + " (owner " + $ns.subject + ", " +
            convert.toString(len($ns.coOwners)) + " co-owner(s))";
    }
    return editResult(
        $out,
        $message + "; its CI tokens and trusted publishers were dropped",
        audit.scopeRemoved($scopeName, $ns.provider, $ns.subject));
}

/**
 * List the registered namespace scopes.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} unused; kept so every command shares one handler shape
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} a read-only result carrying the listing
 */
export func cmdNamespaces(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def scopes as list of string init store.listNamespaces($db);
    if (len($scopes) == 0) {
        return readResult($db, "(no namespaces registered)");
    }
    # The reserved defaults are many, so each line says whether the scope has an
    # owner, and `--owned` / `--reserved` filter.
    def onlyOwned as bool init args.asBool($r, "owned");
    def onlyReserved as bool init args.asBool($r, "reserved");
    def lines as list of string init [];
    def owned as int init 0;
    def held as int init 0;
    for (def scope in $scopes) {
        def ns as store.Namespace init store.getNamespace($db, $scope);
        def isHeld as bool init $ns.subject == "";
        if ($isHeld) {
            $held = $held + 1;
        } else {
            $owned = $owned + 1;
        }
        if ($onlyOwned and $isHeld) {
            continue;
        }
        if ($onlyReserved and not $isHeld) {
            continue;
        }
        if ($isHeld) {
            $lines[] = "  @" + $scope + "  (reserved, no owner)";
        } else {
            def who as string init $ns.login;
            if ($who == "") {
                $who = "(no login recorded)";
            }
            def line as string init "  @" + $scope + "  " + $who + " [" +
                $ns.provider + " " + $ns.subject + "]";
            if ($ns.kind == store.SCOPE_ORG) {
                $line = $line + " (org)";
            }
            if (len($ns.coOwners) > 0) {
                $line = $line + " +" + convert.toString(len($ns.coOwners)) +
                    " co-owner(s): " + strings.join($ns.coOwners, " ");
            }
            $lines[] = $line;
        }
    }
    def head as string init "namespaces: " + convert.toString($owned) + " owned, " +
        convert.toString($held) + " reserved";
    if (len($lines) == 0) {
        return readResult($db, $head + "\n  (none matching)");
    }
    return readResult($db, $head + "\n" + strings.join($lines, "\n"));
}

/**
 * List every deck, or one deck's versions.
 * @param db {flatdb.DB} the current registry store
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so every command shares one handler shape
 * @return {AdminResult} a read-only result carrying the listing
 */
export func cmdList(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def name as string init deckname.fold(args.asString($r, "deck"));
    if ($name == "") {
        def decks as list of string init store.listDecks($db);
        if (len($decks) == 0) {
            return readResult($db, "(registry is empty)");
        }
        # Joined once: appending to a growing string is quadratic in the registry.
        def lines as list of string init ["decks:"];
        for (def deck in $decks) {
            def count as int init len(store.listVersions($db, $deck));
            def line as string init "  " + $deck + " (" + io.sprintf("%d", $count) + " version(s))";
            def moved as string init store.movedTo($db, $deck);
            if (not ($moved == "")) {
                $line = $line + " moved to " + $moved;
            }
            $lines[] = $line;
        }
        return readResult($db, strings.join($lines, "\n"));
    }
    if (not store.hasDeck($db, $name)) {
        return failResult($db, "no such deck: " + $name);
    }
    def lines as list of string init ["versions of " + $name + ":"];
    def moved as string init store.movedTo($db, $name);
    if (not ($moved == "")) {
        $lines[0] = "versions of " + $name + " (moved to " + $moved + "):";
    }
    for (def version in store.listVersions($db, $name)) {
        def line as string init "  " + $version;
        if (store.isYanked($db, $name, $version)) {
            $line = $line + " (yanked)";
        }
        $lines[] = $line;
    }
    return readResult($db, strings.join($lines, "\n"));
}

/**
 * `deckadmin keywords`: read the refused-keyword list, or encode terms for it.
 *
 * The list is stored base64 (see `keywords.j`). This command decodes it and
 * encodes additions; it is not an endpoint, so the decoded list is never
 * fetchable.
 *
 * With no arguments it prints the list by group; with words, the lines to paste
 * into the module. Reads and writes nothing, so it needs no registry.
 * @param db {flatdb.DB} the store, returned untouched
 * @param r {args.Result} the parsed command line
 * @param now {string} unused; kept so the shape matches its siblings
 * @return {AdminResult} the listing or the encoded terms
 */
export func cmdKeywords(db as flatdb.DB, r as args.Result, now as string) as AdminResult {
    def words as list of string init args.asList($r, "words");
    if (len($words) == 0) {
        return readResult($db, keywordListing());
    }
    def msg as string init "encoded, newest first - paste into the right group " +
        "in src/keywords.j:";
    for (def word in $words) {
        def folded as string init keywords.fold($word);
        def note as string init "";
        if (not keywords.isWellFormed($folded)) {
            # Lookups run on folded, well-formed keywords, so this never matches.
            $note = "   # WARNING: not a well-formed keyword; it would never match";
        }
        if (keywords.isBlocked($folded)) {
            $note = "   # already refused";
        }
        $msg = $msg + "\n  \"" + keywords.encode($folded) + "\"," + $note;
    }
    return readResult($db, $msg);
}

# keywordListing renders the refused list in plaintext, grouped by reason.
func keywordListing() {
    def msg as string init "refused keywords (decoded; " +
        io.sprintf("%d", len(keywords.blocked())) + " terms)";
    def groups as list of list of string init [
        ["child sexual abuse - never relax this group", "abuse"],
        ["sexual content - refused as a category here", "adult"],
        ["hate speech aimed at people", "slur"]
    ];
    for (def group in $groups) {
        $msg = $msg + "\n\n  " + $group[0] + ":";
        $msg = $msg + "\n    " + strings.join(keywordGroup($group[1]), " ");
    }
    $msg = $msg + "\n\n  also refused as a substring of any longer keyword:";
    $msg = $msg + "\n    " + strings.join(keywords.blockedSubstrings(), " ");
    return $msg;
}

# keywordGroup returns one group of the list by name.
func keywordGroup(which as string) {
    if ($which == "abuse") {
        return keywords.abuse();
    }
    if ($which == "adult") {
        return keywords.adult();
    }
    return keywords.slur();
}

/**
 * Parse an argument vector against the CLI grammar. `-h` / `--help` sets the
 * result's `done` flag with `helpText` to print instead of exiting.
 * @param argv {list of string} the argument vector (os.ARGS; index 0 is skipped)
 * @return {args.Result} the parsed command line
 * @throws {Error} kind "args" on an unknown flag, a missing required argument,
 *     or a bad-type value
 */
export func parse(argv as list of string) as args.Result {
    return args.parse(parser(), $argv);
}
