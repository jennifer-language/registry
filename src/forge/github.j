# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * GitHub as a forge: resolving a tag, reading `deck.toml` at a commit, and
 * answering whether the caller may push (specification 12.3).
 *
 * The requirement is `push`, not ownership (7.1): `GET /repos/{owner}/{repo}`
 * returns a `permissions` object for the authenticated user, which also covers
 * an organisation repository the caller can write to.
 *
 * A missing or unusable answer is `unknown` (7.1: unverified, never granted).
 *
 * Verified against live github.com on 2026-08-16: `repo` returns the numeric
 * repository and owner ids, `resolveTag` resolves an annotated tag through its
 * tag object to the commit, and `readFile` reads a path at a commit.
 * `permission` is unverified, because it needs a real caller token.
 * @module github
 * @example
 * import "./github.j" as github;
 * def f as forge.Forge init github.forge();
 * def p as forge.Permission init $f.permission($cfg, $url, $callerToken);
 */

use json;
use strings;
use convert;
use time;
import "http.j" as http;
import "../forge.j" as forge;
import "../outbound.j" as outbound;

def const HOSTED_HOST as string init "github.com";
def const API_BASE as string init "https://api.github.com";
def const TIMEOUT_MS as int init 10000;
def const MAX_BYTES as int init 262144;
# The contents API answers a file with its base64 body, so the entry-module
# check reads up to this much; GitHub sends no body past 1 MB anyway.
def const ENTRY_MAX_BYTES as int init 2097152;

func jsonHeaders() {
    def h as map of string to string init {};
    $h["Accept"] = "application/vnd.github+json";
    $h["User-Agent"] = "jennifer-registry";
    return $h;
}

func apiBase(cfg as forge.Config) {
    if (strings.trim($cfg.baseUrl) == "") {
        return API_BASE;
    }
    return strings.trim($cfg.baseUrl);
}

func hostFor(cfg as forge.Config) {
    if (strings.trim($cfg.host) == "") {
        return HOSTED_HOST;
    }
    return strings.lower(strings.trim($cfg.host));
}

/**
 * Whether this instance claims a URL. Pure.
 * @param cfg {forge.Config} the forge configuration
 * @param url {string} the repository URL
 * @return {bool} true when this forge should handle it
 */
export func handlesUrl(cfg as forge.Config, url as string) as bool {
    return forge.hostOf($url) == hostFor($cfg);
}

/**
 * Interpret GitHub's repository payload as a push permission. Pure.
 * @param doc {json.Value} the decoded `/repos/{owner}/{repo}` response
 * @return {forge.Permission} granted, refused, or unknown
 */
export func permissionFrom(doc as json.Value) as forge.Permission {
    if (not json.has($doc, "/permissions")) {
        return forge.unknown("the forge returned no permissions for this caller");
    }
    if (not json.has($doc, "/permissions/push")) {
        return forge.unknown("the forge returned no push permission for this caller");
    }
    if (json.asBool($doc, "/permissions/push")) {
        return forge.granted("the caller has push access");
    }
    return forge.refused("the caller has no push access to this repository");
}

/**
 * Build a `Repo` from GitHub's repository payload. Pure.
 * @param doc {json.Value} the decoded response
 * @return {forge.Repo} the immutable identity of the repository
 */
export func repoFrom(doc as json.Value) as forge.Repo {
    def ownerId as string init "";
    if (json.has($doc, "/owner/id")) {
        $ownerId = convert.toString(json.asInt($doc, "/owner/id"));
    }
    def owner as string init "";
    if (json.has($doc, "/owner/login")) {
        $owner = json.asString($doc, "/owner/login");
    }
    def name as string init "";
    if (json.has($doc, "/name")) {
        $name = json.asString($doc, "/name");
    }
    def id as string init "";
    if (json.has($doc, "/id")) {
        $id = convert.toString(json.asInt($doc, "/id"));
    }
    return forge.Repo{id: $id, ownerId: $ownerId, owner: $owner, name: $name};
}

/**
 * The commit a tag payload points at. Pure.
 *
 * For a lightweight tag this is the commit; for an annotated tag it is the tag
 * object, which the caller dereferences.
 * @param doc {json.Value} the decoded `/git/ref/tags/{tag}` response
 * @return {string} the object SHA the ref names, or ""
 */
export func refTargetFrom(doc as json.Value) as string {
    if (not json.has($doc, "/object/sha")) {
        return "";
    }
    return json.asString($doc, "/object/sha");
}

/**
 * The type of the object a ref or tag-object payload names: "commit", "tag",
 * "tree" or "blob", or "" when it names none. Pure.
 * @param doc {json.Value} the decoded `/git/ref/...` or `/git/tags/...` response
 * @return {string} the object type, or ""
 */
export func refTypeFrom(doc as json.Value) as string {
    if (not json.has($doc, "/object/type") or
        not (json.typeOf($doc, "/object/type") == "string")) {
        return "";
    }
    return json.asString($doc, "/object/type");
}

func get(cfg as forge.Config, path as string, callerToken as string) {
    return getUpTo($cfg, $path, $callerToken, MAX_BYTES);
}

func getUpTo(cfg as forge.Config, path as string, callerToken as string, maxBytes as int) {
    def h as map of string to string init jsonHeaders();
    if (not ($callerToken == "")) {
        $h["Authorization"] = "Bearer " + $callerToken;
    } elseif (not ($cfg.apiToken == "")) {
        $h["Authorization"] = "Bearer " + $cfg.apiToken;
    }
    return outbound.request(
        $cfg.trace,
        "github",
        "GET",
        apiBase($cfg) + $path,
        $h,
        "",
        TIMEOUT_MS,
        $maxBytes);
}

func repoPath(url as string) {
    return "/repos/" + forge.pathOf($url);
}

# failed is the `forge.ForgeError` for an answer that is not the one wanted
# (`forge.answered`, rebuilt here as a literal so lint sees what is thrown). It
# records whose token was refused and what the forge said.
func failed(cfg as forge.Config, res as http.Response, callerToken as string, message as string) {
    def secret as string init $callerToken;
    if ($secret == "") {
        $secret = $cfg.apiToken;
    }
    def f as forge.ForgeError init forge.answered(
        $res.status,
        $res.headers,
        $res.body,
        forge.credentialOf($cfg, $callerToken),
        $secret,
        $message,
        nowSeconds());
    return forge.ForgeError{
        kind: $f.kind,
        message: $f.message,
        status: $f.status,
        retryAfter: $f.retryAfter,
        credential: $f.credential,
        said: $f.said,
        step: $f.step
    };
}

# complained is the `forge.ForgeError` for a forge that was not asked.
func complained(message as string) {
    return forge.ForgeError{
        kind: "forge",
        message: $message,
        status: 0,
        retryAfter: 0,
        credential: "",
        said: "",
        step: ""
    };
}

# present turns an answer about one ref or path into presence: `200` is there,
# `404` is not, anything else throws rather than guess (`forge.refPresence`).
func present(cfg as forge.Config, res as http.Response) {
    if ($res.status == 200) {
        return true;
    }
    if ($res.status == 404) {
        return false;
    }
    throw failed(
        $cfg,
        $res,
        "",
        "could not tell whether the repository has a ref of that name: " +
            "the forge answered " + convert.toString($res.status));
}

# nowSeconds is the clock a rate limit's reset time is measured against.
func nowSeconds() {
    return time.unix(time.utc());
}

func handles(cfg as forge.Config, url as string) {
    return handlesUrl($cfg, $url);
}

# tagRefused is `forge.notCommit`, rebuilt as a literal so lint sees what is
# thrown.
func tagRefused(tag as string, what as string) {
    def f as forge.ForgeError init forge.notCommit($tag, $what);
    return forge.ForgeError{
        kind: $f.kind,
        message: $f.message,
        status: $f.status,
        retryAfter: $f.retryAfter,
        credential: $f.credential,
        said: $f.said,
        step: $f.step
    };
}

func resolveTag(cfg as forge.Config, url as string, tag as string) {
    def res as http.Response init get(
        $cfg,
        repoPath($url) + "/git/ref/tags/" + forge.encodeSegments($tag),
        "");
    if (not ($res.status == 200)) {
        def f as forge.ForgeError init failed(
            $cfg,
            $res,
            "",
            "could not resolve the tag " + $tag + ": the forge answered " +
                convert.toString($res.status));
        $f.step = forge.TAG_UNRESOLVED;
        throw $f;
    }
    def target as json.Value init json.decode($res.body);
    # An annotated tag names a tag object, which may name another; each is
    # followed until a commit, at most `MAX_TAG_DEPTH` times. A dereference that
    # fails is the forge's (503): a tag object's id is never taken for the commit.
    def depth as int init 0;
    while (refTypeFrom($target) == "tag") {
        if ($depth == forge.MAX_TAG_DEPTH) {
            throw tagRefused(
                $tag,
                "more than " + convert.toString(forge.MAX_TAG_DEPTH) + " nested tag objects");
        }
        $depth = $depth + 1;
        def sha as string init refTargetFrom($target);
        if (not forge.isObjectId($sha)) {
            throw complained("the forge named no usable tag object for " + $tag);
        }
        def obj as http.Response init get($cfg, repoPath($url) + "/git/tags/" + $sha, "");
        if (not ($obj.status == 200)) {
            # The tag resolved, so its object not answering is the forge's
            # fault, never `ABSENT`.
            def f as forge.ForgeError init failed(
                $cfg,
                $obj,
                "",
                "could not read the tag object of " + $tag + ": the forge answered " +
                    convert.toString($obj.status));
            $f.kind = "forge";
            throw $f;
        }
        $target = json.decode($obj.body);
    }
    def kind as string init refTypeFrom($target);
    if ($kind == "") {
        throw complained("the forge named no object type for the tag " + $tag);
    }
    if (not ($kind == "commit")) {
        throw tagRefused($tag, "a " + $kind);
    }
    return refTargetFrom($target);
}

func readFile(cfg as forge.Config, url as string, commit as string, path as string) {
    def h as map of string to string init jsonHeaders();
    $h["Accept"] = "application/vnd.github.raw";
    if (not ($cfg.apiToken == "")) {
        $h["Authorization"] = "Bearer " + $cfg.apiToken;
    }
    def target as string init apiBase($cfg) + repoPath($url) + "/contents/" + $path +
        "?ref=" + $commit;
    def res as http.Response init outbound.request(
        $cfg.trace,
        "github",
        "GET",
        $target,
        $h,
        "",
        TIMEOUT_MS,
        MAX_BYTES);
    if (not ($res.status == 200)) {
        throw failed(
            $cfg,
            $res,
            "",
            "could not read " + $path + " at " + $commit + ": the forge answered " +
                convert.toString($res.status));
    }
    return $res.body;
}

# refExists reports whether a branch or tag of this exact name is present; either
# would shadow an object of the same name in a `?ref=` lookup.
# `/git/ref/{ns}/{name}` matches exactly; `/git/matching-refs` matches a prefix.
func refExists(cfg as forge.Config, url as string, name as string) {
    def heads as http.Response init get($cfg, repoPath($url) + "/git/ref/heads/" + $name, "");
    if (present($cfg, $heads)) {
        return true;
    }
    def tags as http.Response init get($cfg, repoPath($url) + "/git/ref/tags/" + $name, "");
    return present($cfg, $tags);
}

# fileExists asks for the path itself: a file answers as one object, a
# directory as a listing (`forge.isFile`), an absent path `404`; any other
# failure throws through `refPresence`. Asking for the directory instead would
# page out past 1,000 entries.
func fileExists(cfg as forge.Config, url as string, commit as string, path as string) {
    def res as http.Response init getUpTo(
        $cfg,
        repoPath($url) + "/contents/" + forge.encodeSegments($path) + "?ref=" + $commit,
        "",
        ENTRY_MAX_BYTES);
    if (not present($cfg, $res)) {
        return false;
    }
    return forge.isFile(json.decode($res.body), "file");
}

# permission asks with the caller's token only: substituting the registry's
# own token would report its push access as the caller's.
func permission(cfg as forge.Config, url as string, callerToken as string) {
    if ($callerToken == "") {
        return forge.unknown("no caller credential to ask the forge with");
    }
    def res as http.Response init get($cfg, repoPath($url), $callerToken);
    if (not ($res.status == 200)) {
        # A rate limit says nothing about access: the publish is a 503, not a refusal.
        if (forge.rateLimitWait($res.status, $res.headers, nowSeconds()) > 0) {
            throw failed($cfg, $res, $callerToken, "the forge is rate-limiting permission checks");
        }
        # A forge that failed has not said no: the publish is a 503 (5.7), not
        # a refusal.
        if ($res.status >= 500) {
            throw failed(
                $cfg,
                $res,
                $callerToken,
                "the forge answered " + convert.toString($res.status) +
                    " when asked about push access");
        }
        return forge.unknown("the forge answered " + convert.toString($res.status) +
            " when asked about this repository");
    }
    return permissionFrom(json.decode($res.body));
}

# permissionFor asks, with the registry's own token, what a named account may do
# in this repository (12.5, the service-account route). Anything but a stated
# role is unknown.
func permissionFor(cfg as forge.Config, url as string, username as string) {
    def problem as string init forge.askProblem($cfg, $username);
    if (not ($problem == "")) {
        return forge.unknown($problem);
    }
    def res as http.Response init get(
        $cfg,
        repoPath($url) + "/collaborators/" + $username + "/permission",
        "");
    if (not ($res.status == 200)) {
        # A rate limit says nothing about access: the publish is a 503, not a refusal.
        if (forge.rateLimitWait($res.status, $res.headers, nowSeconds()) > 0) {
            throw failed($cfg, $res, "", "the forge is rate-limiting permission checks");
        }
        # A forge that failed has not said no: the publish is a 503 (5.7), not
        # a refusal.
        if ($res.status >= 500) {
            throw failed(
                $cfg,
                $res,
                "",
                "the forge answered " + convert.toString($res.status) +
                    " when asked about push access");
        }
        return forge.unknown("the forge answered " + convert.toString($res.status) +
            " when asked what " + $username + " may do in this repository");
    }
    return forge.collaboratorPermissionFrom(json.decode($res.body));
}

func repo(cfg as forge.Config, url as string) {
    def res as http.Response init get($cfg, repoPath($url), "");
    if (not ($res.status == 200)) {
        throw failed(
            $cfg,
            $res,
            "",
            "could not read the repository: the forge answered " +
                convert.toString($res.status));
    }
    return repoFrom(json.decode($res.body));
}

/**
 * The GitHub forge.
 * @return {forge.Forge} the vtable; every call takes a `forge.Config`
 */
# account looks up the forge account with exactly this username (12.5). A
# missing account is `noAccount()`; any other failure throws, never "none".
func account(cfg as forge.Config, username as string) {
    def problem as string init forge.askProblem($cfg, $username);
    if (not ($problem == "")) {
        throw complained($problem);
    }
    def res as http.Response init get($cfg, "/users/" + $username, "");
    if ($res.status == 404) {
        return forge.noAccount();
    }
    if (not ($res.status == 200)) {
        throw failed(
            $cfg,
            $res,
            "",
            "the forge answered " + convert.toString($res.status) +
                " when asked for the account " + $username);
    }
    return forge.accountFrom(json.decode($res.body), "login");
}

# accountById resolves an immutable account id to its current username (`GET /user/{id}`).
func accountById(cfg as forge.Config, id as string) {
    if (not forge.isAccountId($id)) {
        return forge.noAccount();
    }
    def res as http.Response init get($cfg, "/user/" + $id, "");
    if ($res.status == 404) {
        return forge.noAccount();
    }
    if (not ($res.status == 200)) {
        throw failed(
            $cfg,
            $res,
            "",
            "the forge answered " + convert.toString($res.status) +
                " when asked for account " + $id);
    }
    def found as forge.Account init forge.accountFrom(json.decode($res.body), "login");
    if (not ($found.id == $id)) {
        return forge.noAccount();
    }
    return $found;
}

export func forge() as forge.Forge {
    return forge.Forge{
        name: "github",
        handles: handles,
        resolveTag: resolveTag,
        readFile: readFile,
        refExists: refExists,
        fileExists: fileExists,
        permission: permission,
        permissionFor: permissionFor,
        repo: repo,
        account: account,
        accountById: accountById
    };
}
