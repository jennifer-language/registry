# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The registry's own credential: minting and verifying the short-lived bearer
 * token a client sends on writes, and generating the opaque refresh token that
 * renews it.
 *
 * The registry issues its own token instead of storing the user's provider
 * token (specification 8.4): a JWT signed with HS256.
 *
 * The subject is the numeric account id, never the login (8.1): a login
 * released by a rename can be re-registered by somebody else. The login is a
 * display label.
 *
 * Pure: no I/O, no store.
 * @module token
 * @example
 * import "./token.j" as token;
 * def t as string init token.mint($key, "github", "1234567", "alice", $orgs, [], $now, 3600, $now);
 * def who as token.Identity init token.verify($key, "github", $t);
 */

use json;
use convert;
use time;
use hash;
use crypto;
use encoding;
import "jwt.j" as jwt;

# The signing algorithm. `verify` is told the algorithm it expects, which stops
# algorithm confusion.
#
# HS256 is symmetric, which is safe only while this registry is the sole
# verifier. With HMAC, verifying requires the signing key, so any second
# verifier (a CDN edge, a companion service) could mint tokens for any account.
# Adding one means switching to an asymmetric algorithm (`jwt` supports ES256
# over a `crypto.keypair("p256")` pair) and publishing the public key
# (specification 8.5).
def const ALG as string init "HS256";

# Bytes of crypto-grade entropy in a refresh token (256 bits).
def const REFRESH_BYTES as int init 32;

/**
 * Who a token authenticates.
 * @field subject {string} the provider's subject id, opaque (8.1); ownership binds to it
 * @field login {string} the provider login, a display label only
 * @field expiresAt {int} when the token stops working (Unix seconds)
 * @field orgs {map of string to string} folded organisation login to provider id,
 *     read at login (8.7)
 * @field orgsCheckedAt {int} when `orgs` was read (Unix seconds); 0 when the
 *     token carries no `orgsAt` claim
 * @field orgAdmins {list of string} the ids of the organisations in `orgs` the
 *     account administers, read with them; empty when the token carries no
 *     `orgAdmins` claim
 */
export def struct Identity {
    subject as string,
    login as string,
    expiresAt as int,
    orgs as map of string to string,
    orgsCheckedAt as int,
    orgAdmins as list of string
};

/**
 * Mint a signed bearer token for an account.
 *
 * `iss` names the identity provider the subject belongs to, so a token minted
 * under one provider cannot authenticate as the same subject id under another
 * (a deployment that switches providers, or two registries sharing a key).
 * @param key {bytes} the HMAC signing secret
 * @param issuer {string} the identity provider's name, the token's `iss`
 * @param subject {string} the provider's subject id
 * @param login {string} the provider login, carried as a display label
 * @param orgs {map of string to string} the organisations the account actively
 *     belongs to, folded login -> id, read at login (8.7)
 * @param admins {list of string} the ids of those organisations the account
 *     administers, read with them
 * @param checkedAt {int} when that membership was read (Unix seconds). Separate
 *     from `iat` because a refreshed token is newer than its memberships.
 * @param ttl {int} how long the token is valid, in seconds
 * @param now {int} the current time (Unix seconds)
 * @return {string} the compact JWT
 */
export func mint(
    key as bytes,
    issuer as string,
    subject as string,
    login as string,
    orgs as map of string to string,
    admins as list of string,
    checkedAt as int,
    ttl as int,
    now as int) as string {
    def claims as json.Value init json.map();
    $claims = json.set($claims, "/iss", $issuer);
    $claims = json.set($claims, "/sub", $subject);
    $claims = json.set($claims, "/login", $login);
    $claims = json.set($claims, "/iat", $now);
    $claims = json.set($claims, "/exp", $now + $ttl);
    def ids as json.Value init json.map();
    for (def name in $orgs) {
        $ids = json.set($ids, "/" + $name, $orgs[$name]);
    }
    $claims = json.set($claims, "/orgs", $ids);
    def adminIds as json.Value init json.list();
    for (def id in $admins) {
        $adminIds = json.append($adminIds, "", $id);
    }
    $claims = json.set($claims, "/orgAdmins", $adminIds);
    $claims = json.set($claims, "/orgsAt", $checkedAt);
    return jwt.sign(ALG, $claims, $key);
}

/**
 * Verify a bearer token and return who it authenticates. Rejects a bad
 * signature, a token signed with a different algorithm, an expired one, one
 * with no `exp` (which `jwt.verify` alone would accept for ever), and one
 * issued for another identity provider.
 * @param key {bytes} the HMAC signing secret
 * @param issuer {string} the identity provider's name the token must carry as `iss`
 * @param token {string} the compact JWT
 * @return {Identity} the authenticated identity
 * @throws {Error} when the token is malformed, forged, expired, or foreign
 */
export func verify(key as bytes, issuer as string, token as string) as Identity {
    def policy as jwt.Policy init requireExpiry();
    $policy.iss = $issuer;
    def claims as json.Value init jwt.verifyWith(ALG, $token, $key, $policy);
    def orgs as map of string to string init {};
    if (json.has($claims, "/orgs")) {
        for (def name in json.keys($claims, "/orgs")) {
            $orgs[$name] = json.asString($claims, "/orgs/" + $name);
        }
    }
    def checkedAt as int init 0;
    if (json.has($claims, "/orgsAt")) {
        $checkedAt = json.asInt($claims, "/orgsAt");
    }
    def admins as list of string init [];
    if (json.has($claims, "/orgAdmins")) {
        for (def i in 0..json.length($claims, "/orgAdmins")) {
            $admins[] = json.asString($claims, "/orgAdmins/" + convert.toString($i));
        }
    }
    return Identity{
        subject: json.asString($claims, "/sub"),
        login: json.asString($claims, "/login"),
        expiresAt: json.asInt($claims, "/exp"),
        orgs: $orgs,
        orgsCheckedAt: $checkedAt,
        orgAdmins: $admins
    };
}

/**
 * Generate an opaque refresh token: 32 crypto-grade random bytes as hex. It
 * carries no claims; it is a lookup key into the store, so one use can revoke it.
 * @return {string} the refresh token
 */
export func newRefresh() as string {
    return encoding.toText("hex", crypto.randBytes(REFRESH_BYTES));
}

/**
 * The fingerprint a refresh token is stored under: its SHA-256, as hex.
 *
 * The token itself is never stored, so a leaked database holds hashes rather
 * than live credentials.
 * @param token {string} the refresh token
 * @return {string} its fingerprint
 */
export func fingerprint(token as string) as string {
    def raw as bytes init encoding.encode("utf-8", $token);
    return encoding.toText("hex", hash.compute("sha256", $raw));
}

/**
 * The current time as Unix seconds. The only clock read in this module.
 * @return {int} the current time (Unix seconds)
 */
export func now() as int {
    return time.unix(time.utc());
}

# requireExpiry is a policy that requires `exp` and checks nothing else. It is
# filled in field by field, not written as a literal: `jwt.Policy` is a struct
# from a bundled .j module, so a literal must name every field, and a release
# that adds one would otherwise refuse to load this.
# A field left unset takes its zero value (no issuer, no audience, no leeway).
func requireExpiry() {
    def policy as jwt.Policy;
    $policy.requireExp = true;
    return $policy;
}
