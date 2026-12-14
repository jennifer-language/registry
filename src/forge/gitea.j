# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Gitea as a forge, also covering Forgejo, a Gitea fork with a compatible API
 * (specification 12.3).
 *
 * The payloads are GitHub-shaped: `permissions.push` on the repository,
 * `owner.id` for provenance. The differences are the base path (`/api/v1`) and
 * that there is no hosted default.
 *
 * > Verified against live codeberg.org (a Forgejo instance) on 2026-08-16:
 * > `repo` returns the repository and owner ids, `resolveTag` resolves a tag to
 * > its commit, and `readFile` reads a path at a commit. **`permission` is
 * > unverified**, as is the minimum token scope that returns a populated
 * > `permissions`.
 * @module gitea
 * @example
 * import "./gitea.j" as gitea;
 * def f as forge.Forge init gitea.forge();
 */

use json;
use strings;
use convert;
use time;
import "http.j" as http;
import "../forge.j" as forge;
import "../outbound.j" as outbound;

def const TIMEOUT_MS as int init 10000;
def const MAX_BYTES as int init 262144;
# The contents API answers a file with its base64 body (see forge/github.j).
def const ENTRY_MAX_BYTES as int init 2097152;

func jsonHeaders() {
    def h as map of string to string init {};
    $h["Accept"] = "application/json";
    return $h;
}

# requireBase refuses an unset base: there is no hosted Gitea to default to.
func requireBase(cfg as forge.Config) {
    if (strings.trim($cfg.baseUrl) == "") {
        throw complained("the gitea forge needs a baseUrl; there is no hosted default");
    }
    def base as string init strings.trim($cfg.baseUrl);
    if (strings.endsWith($base, "/")) {
        $base = $base[..len($base) - 1];
    }
    return $base + "/api/v1";
}

/**
 * Whether this instance claims a URL. Pure. An instance with no configured host
 * claims nothing, so it cannot answer for a stranger's server.
 * @param cfg {forge.Config} the forge configuration
 * @param url {string} the repository URL
 * @return {bool} true when this forge should handle it
 */
export func handlesUrl(cfg as forge.Config, url as string) as bool {
    def want as string init strings.lower(strings.trim($cfg.host));
    if ($want == "") {
        return false;
    }
    return forge.hostOf($url) == $want;
}

/**
 * Interpret Gitea's repository payload as a push permission. Pure.
 * @param doc {json.Value} the decoded repository response
 * @return {forge.Permission} granted, refused, or unknown
 */
export func permissionFrom(doc as json.Value) as forge.Permission {
    if (not json.has($doc, "/permissions/push")) {
        return forge.unknown("the forge returned no push permission for this caller");
    }
    if (json.asBool($doc, "/permissions/push")) {
        return forge.granted("the caller has push access");
    }
    return forge.refused("the caller has no push access to this repository");
}

/**
 * Build a `Repo` from Gitea's repository payload. Pure.
 * @param doc {json.Value} the decoded response
 * @return {forge.Repo} the immutable identity of the repository
 */
export func repoFrom(doc as json.Value) as forge.Repo {
    def id as string init "";
    if (json.has($doc, "/id")) {
        $id = convert.toString(json.asInt($doc, "/id"));
    }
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
    return forge.Repo{id: $id, ownerId: $ownerId, owner: $owner, name: $name};
}

/**
 * The commit a tag payload names. Pure. Gitea returns the tag with a nested
 * `commit.sha`, already dereferenced, so annotated tags need no second call.
 * A payload without it names no commit: `id` is the tag object's, never one
 * to pin.
 * @param doc {json.Value} the decoded tag response
 * @return {string} the commit SHA, or ""
 */
export func tagCommitFrom(doc as json.Value) as string {
    if (json.has($doc, "/commit/sha") and json.typeOf($doc, "/commit/sha") == "string") {
        return json.asString($doc, "/commit/sha");
    }
    return "";
}

func get(cfg as forge.Config, path as string, callerToken as string) {
    return getUpTo($cfg, $path, $callerToken, MAX_BYTES);
}

func getUpTo(cfg as forge.Config, path as string, callerToken as string, maxBytes as int) {
    def h as map of string to string init jsonHeaders();
    if (not ($callerToken == "")) {
        $h["Authorization"] = "token " + $callerToken;
    } elseif (not ($cfg.apiToken == "")) {
        $h["Authorization"] = "token " + $cfg.apiToken;
    }
    return outbound.request(
        $cfg.trace,
        "gitea",
        "GET",
        requireBase($cfg) + $path,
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
        repoPath($url) + "/tags/" + forge.encodeSegments($tag),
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
    def commit as string init tagCommitFrom(json.decode($res.body));
    if ($commit == "") {
        throw tagRefused($tag, "the forge names no commit for it");
    }
    return $commit;
}

func readFile(cfg as forge.Config, url as string, commit as string, path as string) {
    def res as http.Response init get(
        $cfg,
        repoPath($url) + "/raw/" + $path + "?ref=" + $commit,
        "");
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
# would shadow an object of the same name in a `?ref=` lookup, and Gitea and
# Forgejo permit ref names shaped like object ids.
func refExists(cfg as forge.Config, url as string, name as string) {
    def branch as http.Response init get($cfg, repoPath($url) + "/branches/" + $name, "");
    if (present($cfg, $branch)) {
        return true;
    }
    def tag as http.Response init get($cfg, repoPath($url) + "/tags/" + $name, "");
    return present($cfg, $tag);
}

# fileExists asks for the path itself (see forge/github.j).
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

# permission asks with the caller's token only (see forge/github.j).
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
 * The Gitea / Forgejo forge.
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

# accountById resolves an immutable account id to its current username (the user search by `uid`).
func accountById(cfg as forge.Config, id as string) {
    if (not forge.isAccountId($id)) {
        return forge.noAccount();
    }
    def res as http.Response init get($cfg, "/users/search?uid=" + $id, "");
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
    def found as forge.Account init forge.accountFromList(
        json.get(json.decode($res.body), "/data"),
        "login",
        "");
    if (not ($found.id == $id)) {
        return forge.noAccount();
    }
    return $found;
}

export func forge() as forge.Forge {
    return forge.Forge{
        name: "gitea",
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
