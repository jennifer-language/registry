# The HTTP API

A JSON API over a `flatdb` file: deck metadata and version resolution for anyone,
plus a write surface (publishing, yanking, claiming a scope, co-owners) for an
authenticated caller. The operator's own commands, such as granting a scope,
minting a CI token, or registering a trusted publisher, go through
[`deckadmin`](cli.md) on the server's filesystem and have no HTTP route.

The normative contract is [specs-server.md](/specs/specs-server.html). Where this page and
that one disagree, the specification wins, or the specification needs changing
first. The client's own obligations (negotiating a version, fetching at the
commit, verifying a checksum) are in [specs-client.md](/specs/specs-client.html).

Every API response is `application/json`, except where `/` and `/search` answer
HTML to a browser (below). Every error body is `{"error": "<message>"}`, written
for a developer reading it in a terminal.

## Discovery

A client determines what this registry speaks before it calls anything, from a
fixed path that never changes and is the one thing a client may hard-code:

```
GET /.well-known/jennifer-registry
```

With no login surface configured:

```json
{
  "registry": "jennifer-registry",
  "spec": "0.1.0",
  "apis": [
    { "version": 1, "basePath": "/v1", "deprecated": false },
    { "version": 1, "basePath": "/", "deprecated": false }
  ],
  "features": ["health", "decks", "deck", "resolve", "resolveGraph", "search",
               "scopes", "publish"]
}
```

`url` is added when the deployment declares its public base URL
(`REGISTRY_URL`, [cli.md](cli.md)), and omitted otherwise rather than guessed.

The `auth` object appears when logins or trusted publishing are configured. With
neither, its absence means this deployment accepts no logins, and a client
reports that instead of guessing an endpoint. Set
`REGISTRY_IDENTITY_CLIENTID` and `REGISTRY_TOKEN_KEY` ([cli.md](cli.md)) and the
features grow `claim`, `owners`, `yank`, and `auth`, and the document grows an
`auth` object:

```json
"auth": {
  "provider": "github",
  "flow": "device",
  "deviceUrl": "/v1/auth/device",
  "tokenUrl": "/v1/auth/token",
  "refreshUrl": "/v1/auth/refresh"
}
```

`provider` is the configured identity provider, and `flow` is what that
provider offers (`device`, or `authcode` for an OIDC provider that has no device
endpoint).

With trusted publishing configured (an audience and an issuer, and the issuer's
key set fetched at boot), `auth` also carries a `trustedPublishing` object. Its
`audience` is the origin of the registry's `url` (scheme, lowercase host, port
unless the default), the only `aud` a publish accepts:

```json
"trustedPublishing": {
  "audience": "https://registry.example",
  "providers": ["github-actions"],
  "url": "/v1/publish"
}
```

With trusted publishing on and logins off, `auth` holds only that object, and
the missing `deviceUrl` means "accepts no logins".

Those URLs are absolute paths used verbatim, the one exception to prefixing
requests with `basePath`. The endpoints behind them are section 8.4 of
[specs-server.md](/specs/specs-server.html), and the flow a client runs is section 5 of
[specs-client.md](/specs/specs-client.html).

A client intersects `apis[].version` with the versions it supports, uses the
highest, and prefixes every later request with that version's `basePath`. An
empty intersection is a failure naming both sides' versions, not a call that
404s. A path under a version this registry does not serve (`/v2/...`) is `400`
with `{"error": "unsupported API version", "apis": [1]}`.

A version appears once per base path it is served at, canonical path first.
v1 is listed twice here because it is served both at `/v1` and at the bare root;
a client uses the first entry and must not read the repetition as two API
versions.

`apis` and `features` are both derived from the router's own table by
`webapi.discovery`, so the document cannot advertise an operation that is not
served, or a mount that does not exist. `auth` is the one member a registry adds
itself, and it is added only when the endpoints behind it exist.

`features` names the optional operations offered, so a client can refuse an
operation up front instead of provoking a 404. Several routes share a label:
`decks` covers the three `/decks` routes, `yank` covers `/yank` and `/unyank`,
`auth` the three token-exchange routes.

Additive changes do not bump the major. A new field or a new feature name is
not breaking, so clients must ignore what they do not recognise.

## The token exchange

Served only when configured. The registry drives the device flow against the
identity provider, so a client never talks to the provider and never holds its
token.

| Route | Does |
| ----- | ---- |
| `POST /auth/device` | begin a device authorization; returns the code the user types |
| `POST /auth/token` | poll with `{"deviceCode": ...}` until it resolves, or (`authcode`) send `{"code", "codeVerifier", "redirectUri"}` once |
| `POST /auth/refresh` | exchange `{"refreshToken": ...}` for a new pair |

Polling outcomes ride on the status code: `200` approved, `202` pending, `429`
slow down, `403` denied, `410` expired. A success carries `token`, `expiresIn`
(3600), `refreshToken`, `login`, `subject` (the provider's subject id, a string),
`accountId` (the same as a number, only when it is one), and `orgs`, the
organisation logins the token carries. A body without its field is `400`; a provider that cannot be
reached is `503`. A rejected or expired refresh token is `401`.

Under `authcode` (an OIDC provider without a device endpoint) discovery carries
`authorizeUrl`, `clientId` and `scopes` (an array) instead of `deviceUrl`. The
client runs authorization code with PKCE against the provider and sends the
result to `/auth/token`. `redirectUri` must be `http://127.0.0.1:<port>/...` or
`http://[::1]:<port>/...`; anything else, or a code the provider refuses, is `400`.

Every refresh asks the provider, with the provider token kept sealed from the
login, whether it still names the same account. A revoked or expired provider
token ends the login (`401`); a provider that cannot be asked is `503` and leaves
the refresh token valid. A provider whose user tokens expire (a GitHub App with
expiring user tokens: 8 hours) therefore bounds a login to that lifetime.

Refresh tokens rotate. The presented token is spent on use and a new one
issued, so a captured token works exactly once and the theft surfaces as an
unexpected logout. Only a SHA-256 fingerprint is stored, never the token, so the
database holds no live credentials. A login lasts 30 days from the device flow
however often it is refreshed. An account holds at most 32 live refresh tokens: a
33rd login (or refresh) drops the one that expires soonest.

The token carries the organisations the account is an active member of and,
on GitHub, those it administers (`role: admin`), both read at login and
bounded in age by `identity.orgMaxAge`; a refresh keeps them as they were read.

## Routes

Every route is served under `/v1` canonically, and at the bare path as a v1
alias for clients that predate discovery. `/` and the well-known path are
unversioned.

| Route | Returns |
| ----- | ------- |
| `GET /` | service identity and a list of the core read routes |
| `GET /health` | `{"status": "ok"}` |
| `GET /decks` | `{"decks": [names...], "page", "pages", "total"}`: 1,000 names a page, sorted by name, `?page=N` (below) |
| `GET /deck?name=<deck>` | one deck's full record, scoped-name safe |
| `GET /decks/:name` | one deck's full record, bare names only |
| `GET /decks/:name/:version` | one version's record |
| `GET /resolve?name=&constraint=` | the best matching version and its pin |
| `GET /resolve-graph?roots=<json>` | the whole transitive graph, flattened and locked |
| `GET /search?q=<query>[&all=1]` | active decks matching a query, best first; `all=1` includes yanked and moved ones |
| `GET /scopes` | every registered scope and who holds it |
| `POST /publish` | publish a version from a repository and a tag |
| `POST /yank`, `POST /unyank` | withdraw a version, or restore it (logins only) |
| `POST /claim` | claim a scope for the caller (logins only) |
| `POST /owners` | add or remove a co-owner of a scope (logins only) |
| `POST /publishers` | register or remove a trusted publisher on a deck or scope (logins only) |

"Logins only" routes are registered only when the login surface is configured;
otherwise they are `404`.

The feeds of new and updated decks (`/feed.atom`, `/feed.rss`, and one per
scope) are website routes, unversioned, described [below](#the-feeds).

Two of these answer HTML when the request's `Accept` prefers it, because the
website lives on the same origin: `/` is the landing page for a browser and the
service index for an API client, and `/search` is the results page or the JSON
result set. Both representations run the same code. The website's
own routes are in [cli.md](cli.md#the-website).

### Scoped names must be query parameters

A scoped name like `@acme/routeros` contains a `/`, and percent-encoding does
not help: routers decode `%2F` before matching, so
`GET /decks/%40acme%2Frouteros` matches the two-segment `/decks/:name/:version`
route and resolves to the wrong thing.

`GET /deck?name=...` is the contract, and it is what a client's resolver calls.
The `/decks/:name` path route works for bare names only.

`/deck`, `/resolve` and `/resolve-graph` take only a valid scoped name
(`@scope/deck`, specification 2.1); anything else, a bare name included, is
`400`. The path routes refuse a name outside the grammar with `400`.

## GET /decks

Every deck name, sorted by the whole folded name, 1,000 to a page.

| `?page=` | Answer |
| -------- | ------ |
| absent | page 1 |
| `1` to `999999` | that page; past the last, an empty `decks` |
| anything else (`0`, `-1`, `abc`, `1000000`) | `400` |

The website's listings (`/browse`, `/search`, `/tag/`, `/scope/`) take the same
`?page=`, and `/search` as JSON too; a malformed one is a `400` (an HTML page
on the website).

## GET /deck?name=&lt;deck&gt;

The one endpoint a client requires. Everything else is optional.

```json
{
  "name": "@acme/routeros",
  "description": "MikroTik RouterOS client",
  "versions": {
    "0.1.0": {
      "version": "0.1.0",
      "kind": "git",
      "url": "https://github.com/acme/deck-routeros.git",
      "ref": "v0.1.0",
      "commit": "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293",
      "checksum": "",
      "requires": { "@acme/net": "^1.0.0" },
      "engines": { "jennifer": ">=0.24.0" },
      "capabilities": ["net"],
      "keywords": ["mikrotik", "net"],
      "license": "MIT",
      "yanked": false,
      "description": "first release",
      "publishedAt": "1770000000"
    }
  }
}
```

An unknown deck is `404`; a missing `name`, or one that is not a valid scoped
deck name, is `400`. The README is not part of the record (the website shows
it); a publish that would make the record larger than 4,032 KiB is refused
with `reason: "limit"`, so a client capping a reply at 4 MiB can always read
it.

### A moved deck

A deck the operator recorded as moved (`deckadmin move`) carries `movedTo`, the
deck that replaced it:

```json
{ "name": "@jennifer/slack", "movedTo": "@deckyard/slack", "versions": { ... } }
```

| | |
| - | - |
| Present | only on a moved deck; a deck that has not moved has no field |
| Value | a folded, scoped deck name that is published here and has not moved itself (records never chain) |
| Versions | the old name's own, unchanged: no alias, the old name never resolves to the new deck's versions |
| jvc | `add`, `install` and `update` refuse the old name, naming the new one; an install from a lockfile still fetches the pinned version and warns |
| Older clients | ignore the field; the move procedure yanks every old version, so they stop choosing them |

The field is additive, so the API version is unchanged.

### The version record

| Field | Meaning |
| ----- | ------- |
| `version` | the SemVer version |
| `kind` | `"git"` for a repository-hosted deck, `"tar.gz"` for an uploaded artifact |
| `url` | the git clone URL, or the artifact URL |
| `ref` | the tag the version was published from (git) |
| `commit` | the full 40-character SHA that tag pointed at, at publish time (git) |
| `checksum` | `sha256:<hex>` of the artifact bytes (tar.gz) |
| `requires` | this version's runtime dependencies, deck name to constraint |
| `engines` | interpreters that can run it, engine name to constraint |
| `capabilities` | host capabilities its code needs (`net`, `exec`, `sql`) |
| `keywords` | the version's tags, normalised, at most five |
| `license` | the manifest's `license`, `""` when it has none |
| `yanked` | whether the version is withdrawn from new resolutions |
| `description` | a one-line summary |
| `publishedAt` | publication time, Unix seconds as text |

The pin depends on the kind, and the field the kind does not use is stored empty
rather than omitted:

- **`git`**: `commit` is the integrity boundary and `checksum` is meaningless.
  Fetch the repository at the commit, not at the ref. A tag is a mutable
  pointer that can be force-pushed after publication; a commit SHA is a content
  hash, and git verifies object hashes on receipt, so the commit that arrives is
  the commit that was published. The `ref` is kept for display and provenance.
- **`tar.gz`**: `checksum` must be present and verified against the fetched
  bytes before unpacking, and `ref` / `commit` are empty.

An absent `requires` / `engines` / `capabilities` / `keywords` is empty, not an
error, an absent `yanked` is false, and an absent `kind` reads as `"tar.gz"` for
records written before the field existed.

## GET /resolve

Turns a name and a constraint into one version and its pin. An empty
`constraint` means `*`. Yanked versions are never chosen.

```json
{
  "found": true,
  "name": "@acme/routeros",
  "version": "0.1.0",
  "kind": "git",
  "url": "https://github.com/acme/deck-routeros.git",
  "ref": "v0.1.0",
  "commit": "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293",
  "checksum": "",
  "description": "MikroTik RouterOS client"
}
```

`name` is the folded name, whatever case was asked for. Nothing satisfying is
`404` with `{"found": false, "name": ..., "error": ...}`; a missing `name`, one
that is not a valid scoped deck name, or a constraint outside the grammar is
`400`. A moved deck adds
`movedTo` to either answer; the version, when one is found, is the old name's
own.

## GET /resolve-graph

`roots` is a URL-encoded JSON object of deck name to constraint. The reply is
the whole dependency graph, flattened and version-locked, one entry per deck in
the order a client should install them:

```json
{
  "ok": true,
  "resolved": [
    {
      "name": "@acme/routeros",
      "version": "0.1.0",
      "kind": "git",
      "url": "https://github.com/acme/deck-routeros.git",
      "ref": "v0.1.0",
      "commit": "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293",
      "checksum": "",
      "engines": { "jennifer": ">=0.24.0" },
      "capabilities": ["net"],
      "description": "..."
    }
  ]
}
```

When several requirements constrain one deck, the chosen version satisfies all
of them simultaneously and is the highest published version that does. Exactly
one version of each deck appears, never a yanked one. A cycle terminates rather
than recursing.

An unsatisfiable graph is `200` with `{"ok": false, "error": "..."}`: the
request was well-formed, the graph was not. A reached cap is the same answer
with `reason: "limit"`, so a client tells it apart without reading the message.
A `400` answers a malformed `roots`.

| Cap | Value | Counts | Answer |
| --- | ----- | ------ | ------ |
| roots | 64 | names in `roots` | `400` |
| `MAX_GRAPH_DECKS` | 256 | decks the chosen versions need, missing ones included (jvc's own cap, counted as jvc counts its fetches) | `200`, `reason: "limit"` |
| `MAX_GRAPH_READ` | 1,024 | decks read through every version, chosen or not (a bound on the work) | `200`, `reason: "limit"` |

A `roots` is malformed when it is not a JSON object of strings, names more than
64 roots, a root that is not a valid scoped deck name (a bare name included),
one name under two spellings, or a constraint outside the grammar.

The registry is not the authority on resolution. [jvc](https://jvc.jennifer-lang.dev/) resolves locally from
`/deck` metadata; this endpoint is a convenience for other clients and is
optional per the specification. It answers with the same resolver a client
runs: `deckcatalog` gathers every deck the roots reach through any version in
one pass, feeds them into `catalog`, and calls `resolver` once; the decks the
chosen versions need are counted against `MAX_GRAPH_DECKS`. The resolver does
not backtrack.

## GET /search

Active decks whose name or description contains `q`, case-insensitively,
with name matches ranked above description-only matches. A deck is active when
it has not moved and at least one version is not yanked; `all=1` includes the
others (any other value lists only the active ones). An empty query with
`all=1` matches every deck, so its pages are also the machine-readable deck
listing. A `q` longer than 200 characters is `400`.

```json
{
  "query": "router",
  "count": 1,
  "results": [
    { "name": "@acme/routeros", "description": "MikroTik RouterOS client",
      "latest": "0.2.0", "versions": 2, "live": true,
      "keywords": ["mikrotik", "net"] }
  ],
  "page": 1,
  "pages": 1,
  "total": 1
}
```

| Field | Is |
| ----- | -- |
| `results` | this page's matches, at most 100 |
| `count`, `total` | the matches on every page |
| `page`, `pages` | as `/decks`: `?page=` takes the same values, a page past the last has an empty `results` |

`latest` is the highest live (not yanked) version by SemVer precedence; when
every version is yanked it is the highest of those and `live` is false. `""`
for a deck with none. `keywords` are the newest version's. A moved deck also
carries `movedTo`, the deck it moved to; other decks have no such field. No match is `200`
with an empty `results`, never a `404`: the query was well-formed, nothing
matched it.

The JSON results come 100 to a page, whatever the query matches (`@` matches
every deck). The HTML results page, like `/browse`, shows 25 decks at a time
with `?page=`, or 10, 50 or 100 with `?size=`; any other `size` is a `400`
page. Its "Include yanked and moved decks" box sets `all=1`, and
without it the page links to the matches it left out. `/browse` always lists
every deck. Listings are ordered by deck name, then scope.

The contract leaves the ranking unspecified: display the order you are given
rather than depending on a particular one. Matching is a substring scan over one
deck index the server shares between requests and rebuilds when the database
changes.

## GET /scopes

```json
{ "scopes": [
  { "scope": "acme", "kind": "org", "status": "owned", "owner": "acme-admin" },
  { "scope": "admin", "kind": "user", "status": "reserved" }
] }
```

`status` is `owned` or `reserved`; an owned scope names its owner's **login**,
never the account id that ownership binds to.

## The feeds

| Route | Returns |
| ----- | ------- |
| `GET /feed.atom` | new and updated decks, Atom 1.0 (`application/atom+xml`) |
| `GET /feed.rss` | the same, RSS 2.0 (`application/rss+xml`) |
| `GET /feed/@<scope>.atom`, `GET /feed/@<scope>.rss` | the same for one scope |

One item per published version that is not yanked, newest first; versions
published in the same second are ordered by deck name, then version. A version
without a `publishedAt` is left out.

| Field | Atom | RSS |
| ----- | ---- | --- |
| `@scope/deck 1.2.0` | `title` | `title` |
| the deck's page, `/deck/<scope>/<deck>` | `link` | `link` |
| `tag:<host>,<publish day>:@scope/deck/1.2.0` | `id` | `guid isPermaLink="false"` |
| `publishedAt` | `published`, `updated` (RFC 3339) | `pubDate` (RFC 822) |
| the version's description, else the deck's | `summary` | `description` |
| `@scope` | `author/name` | `dc:creator` |
| `new` for a deck's first version, else `updated` | `category term` | `category` |

The host in the id, and every absolute link, come from the registry's `url`
(`REGISTRY_URL`); without one, from the first TLS name, else the listen
address. Set it, or the ids change with the deployment. A deck's first version
is its earliest, yanked ones included, so yanking it does not make the next
version "new".

**Limits.** The newest 50 items, none older than 30 days; when fewer than 10
are that recent, the newest 10 anyway (never more than `limit`), so a quiet
registry's feed is not empty. Two query parameters change that:

| Parameter | Range | Default |
| --------- | ----- | ------- |
| `limit` | 1 to 100 | 50 |
| `days` | 1 to 365 | 30 |

Each is a plain decimal number, given at most once: a sign, a leading zero, an
escape, an empty value or a repeat is `400` with the usual `{"error": ...}`
body. Other parameters are ignored. A scope that is neither registered nor has
decks is `404`; a registered scope with nothing published is an empty feed.

**Caching.** A feed carries `Cache-Control: public, max-age=300`, an `ETag`
(a hash of each item's id, time, kind and summary) and `Last-Modified` (the
newest item, or the moment the window last pushed an older item out). A
matching `If-None-Match` is answered `304`; so is an `If-Modified-Since` no
earlier than `Last-Modified`, but only on a request without `If-None-Match`.
A yank that removes an item without adding one changes the `ETag` but not
`Last-Modified`, so a reader revalidating by date alone sees it with the next
publish. The feeds are not rate-limited; they read a sorted list of every item
that the server builds once per change of the database.

## Writes

Every write is a `POST` with a JSON body, and is authorised by the caller, not
by the route. Bodies are capped at 64 KB.

### Who may write

| Credential | Sent as | Accepted on |
| ---------- | ------- | ----------- |
| registry bearer token, from the token exchange | `Authorization: Bearer <token>` | every write (logins only) |
| CI token, minted by `deckadmin mint-token` | `Authorization: Bearer jvcp_...` | `POST /publish` |
| CI identity token (trusted publishing) | `Authorization: Bearer <identity token>`, or `"identityToken"` in the body | `POST /publish` |

A bearer token establishes **name authority**: the caller must own the scope or
be a co-owner, or be an active member of an organisation scope. A CI token is
bound to one scope or one deck. A bearer JWT whose `iss` is the configured CI
issuer is treated as a trusted-publishing token. It is matched against the
deck's binding, else its scope's, registered with `POST /publishers` or
`deckadmin trust` and keyed on the repository id; its `aud` must be this
registry's audience (the origin of its `url`), its commit the one the tag
resolves to, and, for a tag ref, its tag the one published.

### POST /publish

```json
{ "repository": "https://github.com/acme/deck-routeros.git", "tag": "v0.1.0" }
```

Nothing else about the deck comes from the body. The registry resolves the tag
to a commit, reads the manifest (`deck.toml`, `deck.yaml`, `deck.yml` or
`deck.json`, exactly one; and `README.md`, if any) at that commit, and
takes the name, version, dependencies, engines, capabilities, keywords, and
license from it. For a bearer or CI token it also asks the forge whether the
account behind the publish may push to the repository (source authority, route
A). Success is `201`:

```json
{ "name": "@acme/routeros", "version": "0.1.0", "kind": "git",
  "url": "https://github.com/acme/deck-routeros.git", "ref": "v0.1.0",
  "commit": "9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293" }
```

| Status | When |
| ------ | ---- |
| `400` | the body is not JSON; a repository URL or tag over 256 characters, one with leading or trailing whitespace, one this registry will not read from, or a tag shaped like an object id; a tag that does not resolve to a commit (one of a tree or a blob, or nested through more than 4 tag objects), or a ref shadowing the commit; a manifest that fails to parse or validate (below); a manifest version that disagrees with the tag; a missing entry module; a cap (`reason: "limit"`): a manifest nested deeper than 32 levels or holding more than 100,000 values, a file over the forge read cap (256 KiB, or 2 MiB for the entry module's answer), a `README.md` over 64 KiB, a deck's 4097th version, a scope's 1001st deck, a deck record over 4,032 KiB |
| `401` | no credential, an invalid or expired one, an unknown or revoked CI token, or an identity token that does not verify |
| `403` | the caller holds no scope at all (bearer), the CI token expired or its scope has no owner, or the identity token's audience, issuer, repository (no binding) or tag does not fit, all before any forge call; the forge answers that the account may not push, or answers without a role, or the repository is not the identity token's; the scope is not registered or not the caller's; the deck moved to another name (`movedTo`); the token or binding does not cover this deck, or the binding was not registered by an organisation admin or operator |
| `409` | that version, build metadata aside, is already published |
| `501` | a bearer token without the login surface, or an identity token without trusted publishing |
| `429` | the publish budget (`publishRateLimit`) is spent, with `Retry-After` |
| `503` | the forge could not be read or reached (a tag object it would not return, a timeout, or a `5xx` to the push-access check included; `Retry-After: 30`), is rate-limiting the registry (with `Retry-After`, the forge's wait), or refused the registry's own credential (`REGISTRY_FORGE_TOKEN` expired, revoked, or forbidden by an organisation's policy: the registry's to fix, not the repository's); or the forge calls ran past 75% of the respond timeout (90 s of 120), after which none is made |

A refusal is `{"error": "<why>"}`. When the forge's own error message explains
it, the reason quotes it, cut to 200 printable characters; a message holding
the token the registry sent is never passed on. Two refusals add `reason`, so a
client can act on them without reading the message:

| `reason` | Status | When |
| -------- | ------ | ---- |
| `absent` | `400` | the forge has no such repository, or no such tag in it (a private repository the registry cannot see looks the same) |
| `host` | `400` | the repository is on a host this registry does not read from |
| `limit` | `400` | a cap: a manifest past the decode caps, a file past the forge read cap, a README over 64 KiB, a deck or scope already at its version or deck count, or a deck record that would pass 4,032 KiB |

`jvc` suggests publishing from another remote only for `absent` and `host`.

The manifest is read as `jvc` reads it, and stricter where the two could
disagree:

| Refused (`400`) | Why |
| --------------- | --- |
| `version`, `name`, a `[decks]` or `[engines]` name or value with leading or trailing whitespace (Unicode whitespace included) | recorded exactly as spelled (2.3); nothing is trimmed |
| `name`, `version`, `description`, `license`, `urls`, `authors`, `keywords`, `capabilities`, `bin` or `bin-dir` at the top level | they belong in `[package]`; `jvc` refuses the same fields there (0.4.0), so the registry and the client accept the same manifests |

The order is: the credential, and everything about it that needs no forge call
(a bearer caller must hold some scope; a CI token must be unexpired with an
owned scope; an identity token must carry this registry's audience and issuer,
a repository id some binding names, and, for a tag run, the tag published);
then the publish budget; then the request's fields; then source authority
(push access, or for an identity token the repository's id), before any
content is read; then the tag, the manifest and the README. The
version-conflict `409` comes after every authorisation check, so a stranger
cannot learn which versions exist, and nothing about a repository's content
reaches a caller who may not push to it.

A publish refused before any forge call counts against the client address's
publish budget, and is logged at its level once per address per minute, at
debug after that; every logged field is cut at 300 characters.

### POST /yank, POST /unyank

```json
{ "name": "@acme/routeros", "version": "0.1.0" }
```

Bearer token only. `200` with `{"name", "version", "yanked"}`, also when the
version was already in that state. `400` for a missing field or a name that is
not scoped, `401` without a token, `403` when the scope is not the caller's,
then `404` for an unknown version.

### POST /claim

```json
{ "scope": "acme" }
```

Bearer token only. Claims an unregistered scope under the deployment's claim
policy (`derived` by default: the caller's own login, or an organisation the
login carries). `201` with `{"scope", "owner", "kind"}`: `kind` is `user` or
`org`, and `owner` is the login the scope is now bound to, which for an
organisation claim is the organisation, not the caller. `400` for a missing or
invalid name, `409` for one already held or reserved (reserved by the
deployment's list or held by an operator), `403` when the policy declines
otherwise. The status follows the refusal's kind, never its wording.

### POST /owners

```json
{ "scope": "acme", "subject": "1234567", "action": "add" }
```

Bearer token only, and only the scope's **owner**: a co-owner cannot change the
list. `subject` is the co-owner's subject id at the provider; `action` is `add`
(the default when absent) or `remove`. `200` with `{"scope", "provider", "kind",
"owners"}`, the owner and co-owner ids. `400` for a missing field, an `action`
other than `add` or `remove`, or a subject that is empty or contains whitespace,
`403` for anybody but the owner, `404` for an unregistered scope or removing a
non-co-owner, `409` for removing the owner, or with `reason: "limit"` for adding
a 33rd co-owner.

### POST /publishers

```json
{ "target": "@acme/tool", "provider": "github-actions", "repositoryId": "123456789",
  "repository": "acme/deck-tool", "workflow": "acme/deck-tool/.github/workflows/publish.yml",
  "refs": "refs/tags/*" }
```

Bearer token only. Registers a trusted publisher (8.9) on a deck, or on a whole
scope with `"target": "@acme"`; `"action": "remove"` removes it, and `action`
absent or `add` registers.

| Scope | May register or remove |
| ----- | ---------------------- |
| user | its owner; not a co-owner |
| organisation | an admin of the organisation (`role: admin` at the provider, read at login like the memberships, so a promotion needs a new login); not a plain member |
| either | an operator, with `deckadmin trust` / `untrust` |

The binding records who registered it (provider, subject, login), as what
(`owner`, `admin`, `operator`) and when. Under an organisation scope only an
admin's or an operator's binding authorises a publish; a deck binding of any
other kind (one stored before roles were recorded) neither publishes nor
overrides the scope's binding, and must be registered again.

`provider` defaults to `github-actions` and `refs` to `refs/tags/*`;
`repositoryId` must be the forge's numeric id; `repository`, `workflow` and
`refs` are at most 256 characters. `200` with the binding (`target`,
`provider`, `repositoryId`, `repository`, `workflow`, `refs`, `createdBy` (a
login), `createdAs` (the role), `pending`), or `{"target", "removed": true}`.
`400` for a malformed request (any other `action` included), `403` for anybody
else, `404` for an unregistered scope or removing an absent binding, `409` with
`reason: "limit"` for a new binding past 64 under the scope (pending bindings
that expired unused are dropped first; replacing one is always allowed).

## Status codes

| Status | When |
| ------ | ---- |
| `400` | malformed or missing parameters, an unsupported API version, a refused publish request |
| `401` | missing or invalid credentials on a write |
| `403` | authenticated, but not permitted |
| `404` | no such deck, version, scope, or endpoint |
| `409` | the version is already published; the scope is already held or reserved; a co-owner or binding list is full (`reason: "limit"`) |
| `501` | a write mechanism this deployment has not configured |
| `503` | the forge or identity provider could not be reached; or the respond timeout (120 s by default) passed, which the engine answers itself |

The HTTP engine answers three more before the registry sees the request, with
a `text/plain` body rather than `{"error": ...}`:

| Status | When |
| ------ | ---- |
| `408` | the request body did not arrive within 10 s |
| `413` | the request body is over 64 KiB |
| `431` | the request line and headers are over 64 KiB |

Upstream failures are `503`, not `502`: Cloudflare, and other CDNs, replace an
origin's `502` and `504` bodies with their own, so the message would not reach
`jvc`.

Every response carries `X-Request-Id`, the id the registry logs the request
under: Cloudflare's `CF-Ray` when a trusted proxy (`trustedProxies`) sent one,
else a random id. Quote it to the operator.

A manifest that fails validation is `400`.

`429` carries a `Retry-After` header and comes from four budgets, each a
sliding one-minute window:

| Budget | Routes | Counted per | Default |
| ------ | ------ | ----------- | ------- |
| `identity.rateLimit` (`REGISTRY_AUTH_RATE_LIMIT`) | `/auth/device`, `/auth/token`, `/auth/refresh` | client address | 30 |
| `writeRateLimit` (`REGISTRY_WRITE_RATE_LIMIT`) | `/claim`, `/owners`, `/publishers`, `/yank`, `/unyank` | authenticated subject | 60 |
| `publishRateLimit` (`REGISTRY_PUBLISH_RATE_LIMIT`) | `/publish` | authenticated subject, CI token, or the repository id of an identity token; the client address for a publish refused before any forge call | 6 |
| `readRateLimit` (`REGISTRY_READ_RATE_LIMIT`) | `/resolve-graph`, and `/search` as JSON with an empty query (the listing) | client address | 120 |

`0` turns a budget off. A device poll at GitHub's 5-second interval uses 12 of
the login budget. An IPv6 client counts against its /64. Behind a proxy, set
`clientIpHeader` and `trustedProxies`, or every client shares the proxy's
budget. The header is read only on a connection from a peer inside
`trustedProxies` (empty by default: no peer, a loopback or private one
included), and only when its value is an IP address; otherwise the peer
counts, so a client cannot name its own address or a new budget. Other reads
are not rate-limited.

## Plain HTTP when TLS is on

With `tls.enabled`, the plain listener (`addr`, port 80 in the container) serves
only `/.well-known/acme-challenge/` for HTTP-01, `/health`, and a `301` to the
same path on `https://<first tls.domains entry>` for anything else (the query
string is not carried). Bearer and refresh tokens therefore never travel in
clear, and every TLS response carries `Strict-Transport-Security` for a year.
A failed certificate issuance leaves that listener up for a restart to retry;
it does not fall back to serving the registry over plain HTTP.

## Caching

A published version is immutable, so `/deck` responses are safe to cache with a
validator. Every response carries `Vary: Accept`.

The pages and listings that are a function of the database alone (`/`,
`/search`, `/decks`, `/scopes`, `/resolve-graph`, and the website's pages) are
answered `304 Not Modified` to a matching `If-None-Match`, from a tag of the
database file's size and change time, before the database is read. For a few
seconds after a write the tag also carries a hash of the file, so two writes of
one size inside one timestamp tick still make two tags. The three
counted lookups (`/deck`, `/decks/:name`, `/resolve`) are excluded, since a
`304` would skip the count. The feeds have validators of their own (see
[The feeds](#the-feeds)) and `Vary: Accept-Encoding` instead, since they have
one representation.

Reads share one parsed copy of the database, re-parsed when the file changes
and at most 30 seconds old, so `deckadmin` edits appear without a restart.
