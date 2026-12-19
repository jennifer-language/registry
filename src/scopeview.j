# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The scope surface over HTTP, as pure data: claiming one, listing them, and
 * changing who may write under one.
 *
 * `scope.claim` and `scope.authorise` make the decisions; this module maps their
 * answers to statuses and bodies, as `apiview` and `publishview` do.
 * @module scopeview
 * @example
 * import "./scopeview.j" as scopeview;
 * def out as scopeview.ScopeReply init scopeview.claim($db, $pol, $who, "alice",
 *     $reserved, $now);
 * # if (out.changed) { store.save(out.db); }
 */

use json;
use strings;
use maps;
use lists;
use convert;
import "flatdb.j" as flatdb;
import "./store.j" as store;
import "./scope.j" as scope;
import "./policy.j" as policy;
import "./identity.j" as identity;
import "./deckname.j" as deckname;
import "./audit.j" as audit;
import "./trustpub.j" as trustpub;
import "./publishview.j" as publishview;

/**
 * The outcome of a scope operation: the response, and the store it wants saved.
 * @field status {int} the HTTP status
 * @field body {json.Value} the response body
 * @field db {flatdb.DB} the resulting store
 * @field changed {bool} true when the store was edited and should be saved
 * @field event {audit.Event} what to record in the operational log
 */
export def struct ScopeReply {
    status as int,
    body as json.Value,
    db as flatdb.DB,
    changed as bool,
    event as audit.Event
};

func refuse(db as flatdb.DB, status as int, reason as string) {
    def body as json.Value init json.map();
    $body = json.set($body, "/error", $reason);
    return ScopeReply{status: $status, body: $body, db: $db, changed: false, event: audit.none()};
}

# refuseLimit is a `409` for a list that is full (kind "limit"), marked with
# `publishview.LIMIT_REASON`.
func refuseLimit(db as flatdb.DB, reason as string) {
    def out as ScopeReply init refuse($db, 409, $reason);
    $out.body = json.set($out.body, "/reason", publishview.LIMIT_REASON);
    return $out;
}

/**
 * The HTTP status for a refused claim, by its code (`scope.ClaimResult.code`),
 * never its wording: `400` for a malformed name, `409` for a name already held
 * or reserved (as for a duplicate publish), `403` for a policy refusal.
 * Exported so the mapping is tested directly.
 * @param code {string} the refusal's code from `scope.claim`
 * @return {int} the HTTP status to answer with
 */
export func claimStatus(code as string) as int {
    match ($code) {
        when policy.INVALID { return 400; }
        when policy.HELD, policy.RESERVED { return 409; }
    }
    return 403;
}

/**
 * Claim a scope for the authenticated caller (specification 8.2).
 *
 * The policy decides whether a self-service claim is allowed: under `derived`,
 * only the caller's own login or an organisation it belongs to; under
 * `firstcome`, any unreserved scope; under `operator`, never.
 * @param db {flatdb.DB} the store
 * @param pol {policy.Policy} the deployment's claim policy
 * @param who {identity.Subject} the authenticated caller
 * @param name {string} the scope being asked for
 * @param reserved {list of string} names the deployment holds back
 * @param now {string} the timestamp (Unix seconds as text)
 * @return {ScopeReply} the outcome, and the store to persist on success
 */
export func claim(
    db as flatdb.DB,
    pol as policy.Policy,
    who as identity.Subject,
    name as string,
    reserved as list of string,
    now as string) as ScopeReply {
    if (strings.trim($name) == "") {
        return refuse($db, 400, "missing `scope`");
    }
    def out as scope.ClaimResult init scope.claim($db, $pol, $who, $name, $reserved, $now);
    if (not $out.allowed) {
        return refuse($db, claimStatus($out.code), $out.reason);
    }
    def folded as string init deckname.fold($name);
    # The reply names the recorded owner, which for an organisation claim is
    # the organisation, not the caller.
    def ns as store.Namespace init store.getNamespace($out.db, $folded);
    def body as json.Value init json.map();
    $body = json.set($body, "/scope", $folded);
    $body = json.set($body, "/owner", $ns.login);
    $body = json.set($body, "/kind", $ns.kind);
    def event as audit.Event init audit.scopeRegistered(
        $folded,
        $ns.provider,
        $ns.subject,
        $ns.login,
        false);
    if ($ns.kind == store.SCOPE_ORG) {
        $event.fields["claimedBy"] = $who.login;
    }
    return ScopeReply{status: 201, body: $body, db: $out.db, changed: true, event: $event};
}

/**
 * Whether `action` is one `POST /owners` and `POST /publishers` take: `add`,
 * `remove`, or "" (absent), which adds. Exact: a misspelt `remove` must not
 * add instead.
 * @param action {string} the `action` field as sent ("" when absent)
 * @return {bool} true when it is one of the three
 */
export func isAction(action as string) as bool {
    return $action == "" or $action == "add" or $action == "remove";
}

/** The 400 for any other `action`. */
export def const ACTION_PROBLEM as string init "`action` must be \"add\" or \"remove\"";

/**
 * Add or remove a co-owner. Only the scope's owner may change the list
 * (specification 2.2); a compromised co-owner could otherwise add accounts that
 * keep write access after its removal, or remove the others.
 * @param db {flatdb.DB} the store
 * @param who {identity.Subject} the authenticated caller
 * @param name {string} the scope
 * @param subject {string} the principal to add or remove
 * @param action {string} `add` (or "", absent) or `remove`; anything else is a 400
 * @param now {string} unused; kept so the shape matches its siblings
 * @return {ScopeReply} the outcome, and the store to persist on success
 */
export func owners(
    db as flatdb.DB,
    who as identity.Subject,
    name as string,
    subject as string,
    action as string,
    now as string) as ScopeReply {
    if (not isAction($action)) {
        return refuse($db, 400, ACTION_PROBLEM);
    }
    def add as bool init not ($action == "remove");
    def folded as string init deckname.fold(strings.trim($name));
    if (strings.startsWith($folded, "@")) {
        $folded = $folded[1..len($folded)];
    }
    if ($folded == "" or strings.trim($subject) == "") {
        return refuse($db, 400, "missing `scope` or `subject`");
    }
    if (not store.hasNamespace($db, $folded)) {
        return refuse($db, 404, "@" + $folded + " is not a registered scope");
    }
    if (not identity.isSubject(strings.trim($subject))) {
        return refuse($db, 400, "`subject` is not a subject id: " + $subject);
    }
    # Asked of the scope first, so a stranger hears what they would hear on any
    # write; then narrowed to the owner, since `authorise` admits co-owners too.
    def verdict as policy.Decision init scope.authorise($db, $who, $folded);
    if (not $verdict.allowed) {
        return refuse($db, 403, $verdict.reason);
    }
    def ns as store.Namespace init store.getNamespace($db, $folded);
    if (not ($ns.provider == $who.provider and $ns.subject == $who.id)) {
        return refuse($db, 403, "only the owner of @" + $folded + " may change its co-owners");
    }
    # Strict on adding only: a malformed entry stored earlier must stay removable.
    if ($add) {
        def wrongSubject as string init identity.subjectProblem(
            $ns.provider,
            strings.trim($subject));
        if (not ($wrongSubject == "")) {
            return refuse($db, 400, $wrongSubject);
        }
    }
    if ($ns.subject == strings.trim($subject) and not $add) {
        return refuse(
            $db,
            409,
            "the owner of @" + $folded +
                " cannot be removed as a co-owner; ask an operator to reassign it");
    }
    def before as int init len(store.ownersOf($db, $folded));
    if ($add and len($ns.coOwners) >= store.MAX_CO_OWNERS and
        not lists.contains($ns.coOwners, strings.trim($subject))) {
        return refuseLimit(
            $db,
            "@" + $folded + " has " + convert.toString(store.MAX_CO_OWNERS) +
                " co-owners, the most a scope may; remove one first");
    }
    def out as flatdb.DB init $db;
    if ($add) {
        $out = store.addCoOwner($db, $folded, strings.trim($subject));
    } else {
        $out = store.removeCoOwner($db, $folded, strings.trim($subject));
    }
    if (len(store.ownersOf($out, $folded)) == $before) {
        # No change: adding an existing co-owner is idempotent; removing an
        # absent one is a 404.
        if ($add) {
            return ScopeReply{
                status: 200,
                body: ownersBody($out, $folded),
                db: $db,
                changed: false,
                event: audit.none()
            };
        }
        return refuse($db, 404, strings.trim($subject) + " is not a co-owner of @" +
            $folded);
    }
    def event as audit.Event init audit.coOwnerAdded($folded, $ns.provider, strings.trim($subject));
    if (not $add) {
        $event = audit.coOwnerRemoved($folded, $ns.provider, strings.trim($subject));
    }
    return ScopeReply{
        status: 200,
        body: ownersBody($out, $folded),
        db: $out,
        changed: true,
        event: $event
    };
}

# delegationRefusal is why `who` may not register or remove trusted publishers
# under a scope, or "". The owner of a user scope; an admin of the organisation
# behind an organisation scope, as the provider reported at login (8.7); never a
# co-owner or a plain member, since a binding is a standing write grant that
# would outlive their removal.
func delegationRefusal(db as flatdb.DB, who as identity.Subject, folded as string) {
    def verdict as policy.Decision init scope.authorise($db, $who, $folded);
    if (not $verdict.allowed) {
        return $verdict.reason;
    }
    def ns as store.Namespace init store.getNamespace($db, $folded);
    if ($ns.kind == store.SCOPE_ORG) {
        if (not lists.contains($who.orgAdmins, $ns.subject)) {
            return "only an admin of the organisation behind @" + $folded +
                " may change its trusted publishers (log in again if you became one since); " +
                "a member may ask an admin or the registry's operator (deckadmin trust)";
        }
        return "";
    }
    if (not ($ns.provider == $who.provider and $ns.subject == $who.id)) {
        return "only the owner of @" + $folded + " may change its trusted publishers";
    }
    return "";
}

# bindingBody renders a binding as `POST /publishers` answers it.
func bindingBody(b as trustpub.Binding) {
    def body as json.Value init json.map();
    $body = json.set($body, "/target", $b.deck);
    $body = json.set($body, "/provider", $b.provider);
    $body = json.set($body, "/repositoryId", $b.repositoryId);
    $body = json.set($body, "/repository", $b.repository);
    $body = json.set($body, "/workflow", $b.workflow);
    $body = json.set($body, "/refs", $b.refPattern);
    $body = json.set($body, "/createdBy", $b.creatorLogin);
    $body = json.set($body, "/createdAs", $b.creatorRole);
    return json.set($body, "/pending", $b.pending);
}

/**
 * `POST /publishers`: register or remove a trusted publisher (8.9) on a deck
 * (`@scope/deck`) or a whole scope (`@scope`), as the scope's owner (8.8: the
 * one-time browser step).
 *
 * Re-registering replaces the binding, which is how a repository migration is
 * done. Removing an absent one is `404`.
 * @param db {flatdb.DB} the store, opened under the write lock
 * @param who {identity.Subject} the authenticated caller
 * @param target {string} `@scope/deck` or `@scope`
 * @param fields {map of string to string} `provider`, `repositoryId`, `repository`,
 *     `workflow`, `refs` (ignored on removal)
 * @param action {string} `add` (or "", absent) to register, `remove` to remove;
 *     anything else is a 400
 * @param now {string} the timestamp (Unix seconds as text)
 * @return {ScopeReply} the outcome, and the store to persist on success
 */
export func publishers(
    db as flatdb.DB,
    who as identity.Subject,
    target as string,
    fields as map of string to string,
    action as string,
    now as string) as ScopeReply {
    if (not isAction($action)) {
        return refuse($db, 400, ACTION_PROBLEM);
    }
    def add as bool init not ($action == "remove");
    if (strings.trim($target) == "") {
        return refuse($db, 400, "missing `target` (@scope/deck or @scope)");
    }
    def key as string init deckname.fold(strings.trim($target));
    def folded as string init store.bindingScopeOf($key);
    if ($folded == "" or not store.hasNamespace($db, $folded)) {
        return refuse($db, 404, "no registered scope for " + $target);
    }
    def refusal as string init delegationRefusal($db, $who, $folded);
    if (not ($refusal == "")) {
        return refuse($db, 403, $refusal);
    }
    def ns as store.Namespace init store.getNamespace($db, $folded);
    def role as string init trustpub.ROLE_OWNER;
    if ($ns.kind == store.SCOPE_ORG) {
        $role = trustpub.ROLE_ADMIN;
    }
    if (not $add) {
        if (not store.hasBinding($db, $key)) {
            return refuse($db, 404, "no trusted publisher is registered for " + $key);
        }
        def gone as trustpub.Binding init store.getBinding($db, $key);
        def removed as json.Value init json.set(json.map(), "/target", $key);
        return ScopeReply{
            status: 200,
            body: json.set($removed, "/removed", true),
            db: store.removeBinding($db, $key),
            changed: true,
            event: audit.publisherUntrusted($key, $gone.repositoryId, $who.login)
        };
    }
    # Expired pending bindings go before the cap is counted (`store.MAX_BINDINGS`).
    def purged as flatdb.DB init store.purgeExpiredPending($db, convert.toInt($now));
    def provider as string init fieldOr($fields, "provider", "github-actions");
    def nb as publishview.NewBinding init publishview.newBinding(
        $purged,
        $key,
        $provider,
        fieldOr($fields, "repositoryId", ""),
        fieldOr($fields, "repository", ""),
        fieldOr($fields, "workflow", ""),
        fieldOr($fields, "refs", ""),
        $now);
    if ($nb.limited) {
        return refuseLimit($db, $nb.error);
    }
    if (not $nb.ok) {
        return refuse($db, 400, $nb.error);
    }
    def b as trustpub.Binding init $nb.binding;
    $b.creatorProvider = $who.provider;
    $b.creatorSubject = $who.id;
    $b.creatorLogin = $who.login;
    $b.creatorRole = $role;
    return ScopeReply{
        status: 200,
        body: bindingBody($b),
        db: store.putBinding($purged, $b),
        changed: true,
        event: audit.publisherTrusted(
            $b.deck,
            $b.provider,
            $b.repositoryId,
            $b.repository,
            $b.pending,
            $b.creatorLogin,
            $b.creatorRole)
    };
}

# fieldOr reads a request field, or `fallback` when it is absent or blank.
func fieldOr(fields as map of string to string, name as string, fallback as string) {
    if (not maps.has($fields, $name) or strings.trim($fields[$name]) == "") {
        return $fallback;
    }
    return strings.trim($fields[$name]);
}

# ownersBody renders a scope's principals.
func ownersBody(db as flatdb.DB, folded as string) {
    def ns as store.Namespace init store.getNamespace($db, $folded);
    def body as json.Value init json.map();
    $body = json.set($body, "/scope", $folded);
    $body = json.set($body, "/provider", $ns.provider);
    $body = json.set($body, "/kind", $ns.kind);
    def ids as json.Value init json.list();
    for (def one in store.ownersOf($db, $folded)) {
        $ids = json.append($ids, "", $one);
    }
    $body = json.set($body, "/owners", $ids);
    return $body;
}

/**
 * Every registered scope, with who holds it.
 *
 * Reports the login, not the subject id: the login is already public on deck
 * pages, while a public list of the ids ownership binds to would help an
 * impersonator. A caller's own id is in their token.
 * @param db {flatdb.DB} the store
 * @return {ScopeReply} a 200 listing the scopes
 */
export func listScopes(db as flatdb.DB) as ScopeReply {
    def arr as json.Value init json.list();
    for (def name in store.listNamespaces($db)) {
        def ns as store.Namespace init store.getNamespace($db, $name);
        def one as json.Value init json.map();
        $one = json.set($one, "/scope", $ns.scope);
        $one = json.set($one, "/kind", $ns.kind);
        if ($ns.subject == "") {
            $one = json.set($one, "/status", "reserved");
        } else {
            $one = json.set($one, "/status", "owned");
            $one = json.set($one, "/owner", $ns.login);
        }
        $arr = json.append($arr, "", $one);
    }
    def body as json.Value init json.map();
    $body = json.set($body, "/scopes", $arr);
    return ScopeReply{status: 200, body: $body, db: $db, changed: false, event: audit.none()};
}
