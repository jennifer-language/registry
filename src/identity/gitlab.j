# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * GitLab as an identity provider, hosted or self-hosted; the two differ only in
 * `baseUrl` (specification 12.3).
 *
 * GitLab speaks standard OAuth 2.0, so the device-grant vocabulary is the one in
 * `identity.j`. The user endpoint is `/api/v4/user`, and the username field is
 * `username`, not `login`.
 *
 * > **Unverified.** The device-grant endpoint path is taken from GitLab's
 * > documentation and has not been exercised against a live instance. Confirm
 * > it, and that the instance has the device grant enabled, before relying on
 * > this module; `authcode` is the fallback.
 * @module gitlab
 * @example
 * import "./gitlab.j" as gitlab;
 * def p as identity.Provider init gitlab.provider();
 * def d as identity.Device init $p.startDevice($cfg);
 */

use json;
use strings;
use convert;
use encoding;
import "http.j" as http;
import "../identity.j" as identity;
import "../outbound.j" as outbound;

def const TIMEOUT_MS as int init 10000;
def const MAX_BYTES as int init 65536;

# The hosted instance, used when `baseUrl` is unset.
def const HOSTED_BASE as string init "https://gitlab.com";

# `read_user` is GitLab's spelling, with an underscore.
def const DEFAULT_SCOPES as string init "read_user";

func formField(name as string, value as string) {
    def raw as bytes init encoding.encode("utf-8", $value);
    return $name + "=" + encoding.toText("uri-form", $raw);
}

func jsonHeaders() {
    def h as map of string to string init {};
    $h["Accept"] = "application/json";
    return $h;
}

func optInt(doc as json.Value, field as string, fallback as int) {
    if (json.has($doc, $field)) {
        return json.asInt($doc, $field);
    }
    return $fallback;
}

# baseFor falls back to gitlab.com, a hosted service a deployment may mean.
func baseFor(cfg as identity.Config) {
    if (strings.trim($cfg.baseUrl) == "") {
        return HOSTED_BASE;
    }
    return strings.trim($cfg.baseUrl);
}

/**
 * The endpoints this provider uses.
 * @param cfg {identity.Config} the provider configuration
 * @param which {string} "device", "token", "authorize", or "user"
 * @return {string} the absolute URL
 */
export func endpointFor(cfg as identity.Config, which as string) as string {
    def base as string init baseFor($cfg);
    match ($which) {
        when "device" { return identity.endpoint($base, $base, "/oauth/authorize_device"); }
        when "token" { return identity.endpoint($base, $base, "/oauth/token"); }
        when "authorize" { return identity.endpoint($base, $base, "/oauth/authorize"); }
    }
    return identity.endpoint($base, $base, "/api/v4/user");
}

/**
 * The scopes this provider requests, defaulting when the deployment set none.
 * @param cfg {identity.Config} the provider configuration
 * @return {string} the scope string
 */
export func scopesFor(cfg as identity.Config) as string {
    if (strings.trim($cfg.scopes) == "") {
        return DEFAULT_SCOPES;
    }
    return $cfg.scopes;
}

/**
 * Build a `Subject` from GitLab's `/api/v4/user` payload. Pure.
 * @param cfg {identity.Config} the provider configuration, for its name
 * @param doc {json.Value} the decoded response
 * @return {identity.Subject} the caller
 * @throws {Error} when the payload carries no id
 */
export func subjectFrom(cfg as identity.Config, doc as json.Value) as identity.Subject {
    if (not json.has($doc, "/id")) {
        throw Error{
            kind: "identity",
            message: "the instance returned an account with no id",
            file: "",
            line: 0,
            col: 0
        };
    }
    def login as string init "";
    if (json.has($doc, "/username")) {
        $login = json.asString($doc, "/username");
    }
    def name as string init $cfg.name;
    if ($name == "") {
        $name = "gitlab";
    }
    return identity.Subject{
        provider: $name,
        id: convert.toString(json.asInt($doc, "/id")),
        login: $login,
        orgs: {},
        orgsCheckedAt: "",
        orgAdmins: []
    };
}

/**
 * Build a `Device` from GitLab's device-code payload. Pure.
 * @param doc {json.Value} the decoded response
 * @return {identity.Device} the issued authorization
 * @throws {Error} when the provider refused
 */
export func deviceFrom(doc as json.Value) as identity.Device {
    if (json.has($doc, "/error")) {
        throw Error{
            kind: "identity",
            message: "device authorization refused: " + json.asString($doc, "/error"),
            file: "",
            line: 0,
            col: 0
        };
    }
    return identity.Device{
        deviceCode: json.asString($doc, "/device_code"),
        userCode: json.asString($doc, "/user_code"),
        verificationUri: json.asString($doc, "/verification_uri"),
        expiresIn: optInt($doc, "/expires_in", 900),
        interval: optInt($doc, "/interval", 5)
    };
}

/**
 * Build a `Poll` from GitLab's token payload. Pure.
 * @param doc {json.Value} the decoded response
 * @return {identity.Poll} the outcome
 */
export func pollFrom(doc as json.Value) as identity.Poll {
    def code as string init "";
    if (json.has($doc, "/error")) {
        $code = json.asString($doc, "/error");
    }
    def state as string init identity.pollState($code);
    if (not ($state == identity.STATE_OK)) {
        return identity.Poll{state: $state, accessToken: "", detail: $code};
    }
    return identity.Poll{
        state: identity.STATE_OK,
        accessToken: json.asString($doc, "/access_token"),
        detail: ""
    };
}

func post(cfg as identity.Config, url as string, body as string) {
    def res as http.Response init outbound.request(
        $cfg.trace,
        "identity",
        "POST",
        $url,
        jsonHeaders(),
        $body,
        TIMEOUT_MS,
        MAX_BYTES);
    return json.decode($res.body);
}

# clientFields is the client authentication of a token-endpoint body: the client
# id, and the secret when the application is confidential (RFC 6749 2.3.1). A
# public client (the default) sends the id alone.
func clientFields(cfg as identity.Config) {
    def out as string init formField("client_id", $cfg.clientId);
    if (not (strings.trim($cfg.clientSecret) == "")) {
        $out = $out + "&" + formField("client_secret", $cfg.clientSecret);
    }
    return $out;
}

# discoverOf: this provider's endpoints are fixed, so there is nothing to fetch.
func discoverOf(cfg as identity.Config) {
    return "";
}

func flowOf(cfg as identity.Config) {
    return "device";
}

func start(cfg as identity.Config) {
    def body as string init clientFields($cfg) + "&" +
        formField("scope", scopesFor($cfg));
    return deviceFrom(post($cfg, endpointFor($cfg, "device"), $body));
}

func pollOnce(cfg as identity.Config, deviceCode as string) {
    def body as string init clientFields($cfg) + "&" +
        formField("device_code", $deviceCode) + "&" +
        formField("grant_type", "urn:ietf:params:oauth:grant-type:device_code");
    return pollFrom(post($cfg, endpointFor($cfg, "token"), $body));
}

func authorize(cfg as identity.Config) {
    return endpointFor($cfg, "authorize");
}

func exchange(cfg as identity.Config, code as string, verifier as string, redirectUri as string) {
    def body as string init clientFields($cfg) + "&" +
        formField("grant_type", "authorization_code") + "&" +
        formField("code", $code) + "&" +
        formField("code_verifier", $verifier) + "&" +
        formField("redirect_uri", $redirectUri);
    def doc as json.Value init post($cfg, endpointFor($cfg, "token"), $body);
    return json.asString($doc, "/access_token");
}

func subjectOf(cfg as identity.Config, accessToken as string) {
    def h as map of string to string init jsonHeaders();
    $h["Authorization"] = "Bearer " + $accessToken;
    def res as http.Response init outbound.request(
        $cfg.trace,
        "identity",
        "GET",
        endpointFor($cfg, "user"),
        $h,
        "",
        TIMEOUT_MS,
        MAX_BYTES);
    if (not ($res.status == 200)) {
        throw Error{
            kind: identity.rejectionKind($res.status),
            message: "the instance rejected the token: " + convert.toString($res.status),
            file: "",
            line: 0,
            col: 0
        };
    }
    return subjectFrom($cfg, json.decode($res.body));
}

# membershipsOf reports no organisations. Organisation scopes are implemented for
# GitHub only (8.7); an empty answer makes an organisation scope unwritable
# through this provider.
func membershipsOf(cfg as identity.Config, accessToken as string) {
    return identity.noMemberships();
}

/**
 * The GitLab identity provider.
 * @return {identity.Provider} the vtable; every call takes an `identity.Config`
 */
export func provider() as identity.Provider {
    return identity.Provider{
        name: "gitlab",
        discover: discoverOf,
        flow: flowOf,
        startDevice: start,
        poll: pollOnce,
        authorizeUrl: authorize,
        exchangeCode: exchange,
        scopes: scopesFor,
        subject: subjectOf,
        memberships: membershipsOf
    };
}
