# The executables

Three Jennifer programs live in `bin/`, with no `.j` extension and run through
their shebangs. They are thin: they read the environment, call a module in
`src/`, and print the result. The logic and the tests are in the modules.

| | |
| - | - |
| `bin/serve` | the HTTP server and website, over `src/apiview.j` and `src/webview.j` |
| `bin/deckadmin` | the operator CLI, over `src/admin.j` |
| `bin/healthcheck` | the container's health probe, not run by hand |

`bin/entrypoint.sh` is the container's shell entrypoint (see Docker below).

`serve` and `deckadmin` read the same database, so `deckadmin` edits show up in
the server without a restart: the server re-parses the file when its mtime or
size changes, and at least every 30 seconds.

## Configuration

Settings come from three places, each overriding the one before:

1. built-in defaults: a read-only, plain-HTTP registry
2. `config.toml` (or `$REGISTRY_CONFIG`), if present
3. the environment

The file describes the deployment; the environment varies one instance or
injects a secret without editing a file into an image. `config.toml.example`
documents every key beside the variable that overrides it.

An environment variable set to an empty string counts as unset, so a stray blank
cannot erase what the file configured. Booleans are the exception and parse
their value (`1 true yes on` / `0 false no off`), so that `0` can switch off
what the file switched on.

Every variable `serve` and `deckadmin` read can instead be given as
`<NAME>_FILE`, naming a file that holds the value (trimmed), the way Docker and
Kubernetes mount secrets. The plain variable wins over `_FILE`, which wins over
the legacy `JVC_*` name.

A configuration that cannot be served is refused at startup with the reason.

## TLS and Let's Encrypt

The registry can obtain and renew its own certificate over the ACME HTTP-01
challenge, storing it in the data directory beside the database.

```toml
[tls]
enabled = true
domains = ["registry.example.com"]
email = "ops@example.com"
agreeTos = true
```

`agreeTos` defaults to `false`: accepting a CA's terms is the operator's
decision.

**Port 80 must reach the plain listener from the internet.** The CA connects
there for the challenge, so the plain listener is not a redirect to HTTPS. It
starts first and stays up, so the registry keeps serving while a certificate is
obtained or renewed.

**Use the staging directory first.** It issues untrusted certificates with far
higher rate limits; production limits are per registered domain per week, and a
misconfigured deployment can exhaust them. The registry logs at boot when it is
pointed at staging, since otherwise the first sign is a browser warning.

```
REGISTRY_ACME_DIRECTORY=https://acme-staging-v02.api.letsencrypt.org/directory
```

Renewal is decided from the recorded issue time, `renewBeforeDays` before the
90 day lifetime expires, and is checked **only at startup**: a long-running
server does not renew, so restart it within that window. `renewBeforeDays` must
be between 1 and 88: below that the renewal would follow the expiry, above it
every boot after the first day would re-issue, into the CA's
duplicate-certificate limit. A renewal that fails
while a certificate is still on disk serves the stored one, without logging the
failure; a failed first issuance leaves the registry on plain HTTP with an
`error` in the log.

## Environment

> **Renamed.** These variables were `JVC_*`, which collided with the `jvc`
> client on a host running both. The old names are still read and warn on use;
> a later version will stop reading them. They are not ignored because an unset
> variable falls back to a default, and a configured deployment would serve a
> different database instead of failing.
>
> `JVC_TOKEN` is unaffected: it belongs to the client.

| Variable | Default | Used by | Meaning |
| -------- | ------- | ------- | ------- |
| `REGISTRY_DB` | `data/decks.json` | both | the flatdb database path |
| `REGISTRY_ADDR` | `:8080` | `serve` | the listen address |
| `REGISTRY_URL` | unset | `serve` | the canonical base URL advertised in discovery |
| `REGISTRY_CLIENT_IP_HEADER` | unset | `serve` | header a trusted proxy puts the real client address in; read only from a peer in `REGISTRY_TRUSTED_PROXIES`, and only when it holds an IP address |
| `REGISTRY_TRUSTED_PROXIES` | unset | `serve` | CIDR ranges of the proxies whose client-address header and `CF-Ray` are believed, comma or space separated; unset believes none |
| `REGISTRY_POLICY` | `derived` | `serve` | who may claim a scope: `derived`, `operator`, `firstcome` |
| `REGISTRY_LOG` | unset | both | append the operational log to this file |
| `REGISTRY_LOG_LEVEL` | `info` | both | `debug`, `info`, `warn`, `error` |
| `REGISTRY_LOG_FORMAT` | `logfmt` | both | the *file* format: `text`, `logfmt`, `json` |
| `REGISTRY_LOG_REQUESTS` | `0` | `serve` | record one line per request |
| `REGISTRY_IDENTITY` | `github` | `serve` | which identity module: `github`, `gitlab`, `gitea`, `forgejo`, `oidc` |
| `REGISTRY_IDENTITY_CLIENTID` | unset | `serve` | the OAuth application id |
| `REGISTRY_IDENTITY_BASEURL` | unset | `serve` | the provider's base URL, for a self-hosted instance |
| `REGISTRY_IDENTITY_SECRET` | unset | `serve` | the client secret, for a provider that needs one |
| `REGISTRY_IDENTITY_SCOPES` | per module | `serve` | override the requested scopes |
| `REGISTRY_IDENTITY_TRUST_USERNAMES` | `0` | `serve` | trust the `oidc` provider's usernames as fixed per account; required for `oidc` with the `derived` policy or `service` source authority (below) |
| `REGISTRY_ORG_MAX_AGE` | `168` | `serve` | hours a login's organisation memberships stay usable; `0` is off |
| `REGISTRY_AUTH_RATE_LIMIT` | `30` | `serve` | requests a minute one client address may make to the `/auth` routes; `0` is off |
| `REGISTRY_WRITE_RATE_LIMIT` | `60` | `serve` | writes other than a publish, a minute per authenticated subject; `0` is off |
| `REGISTRY_PUBLISH_RATE_LIMIT` | `6` | `serve` | publishes a minute per subject, CI token, or trusted repository id (a publish refused before any forge call: per client address); `0` is off |
| `REGISTRY_READ_RATE_LIMIT` | `120` | `serve` | `/resolve-graph` and full `/search` listings a minute per client address; `0` is off |
| `REGISTRY_TOKEN_KEY` | unset | `serve` | the HMAC secret bearer tokens are signed with |
| `REGISTRY_CONFIG` | `config.toml` | `serve` | where the configuration file is |
| `REGISTRY_TLS` | `0` | `serve` | serve HTTPS and obtain a certificate |
| `REGISTRY_TLS_ADDR` | `:8443` | `serve` | the HTTPS listen address |
| `REGISTRY_TLS_DOMAINS` | unset | `serve` | the certificate's names, comma or space separated |
| `REGISTRY_TLS_EMAIL` | unset | `serve` | the account contact the CA requires |
| `REGISTRY_ACME_AGREE_TOS` | `0` | `serve` | accept the CA's terms |
| `REGISTRY_ACME_DIRECTORY` | Let's Encrypt production | `serve` | the ACME directory URL: `https://`, or `http://` to a loopback CA |
| `REGISTRY_TLS_CERTDIR` | `data/tls` | `serve` | where the certificate is stored |
| `REGISTRY_ACME_CHALLENGEDIR` | `data/acme-challenge` | `serve` | where challenge responses are written |
| `REGISTRY_TLS_RENEW_BEFORE_DAYS` | `30` | `serve` | how early to renew |
| `REGISTRY_FORGE` | `github` | `serve` | which forge module: `github`, `gitlab`, `gitea`, `forgejo` |
| `REGISTRY_FORGE_BASEURL` | unset | `serve` | the forge's API root, for a self-hosted instance |
| `REGISTRY_FORGE_TOKEN` | unset | `serve` | a service token, where the forge needs one to read; on GitHub, also what lifts the read limit (below) |
| `REGISTRY_FORGE_HOST` | unset | `serve` | the hostname whose URLs this forge claims |
| `REGISTRY_MAX_IN_FLIGHT` | `32` | `serve` | requests worked on at once, 1 to 4096 (below) |
| `REGISTRY_RESPOND_TIMEOUT` | `120` | `serve` | seconds before the server answers `503` itself, 1 to 3600 (below) |
| `REGISTRY_SOURCE_AUTHORITY` | chosen | `serve` | how a publish proves push access: `login` or `service` (below) |
| `REGISTRY_TRUSTPUB_AUDIENCE` | unset | `serve` | gates trusted publishing; must be the origin of `REGISTRY_URL` |
| `REGISTRY_TRUSTPUB_PROVIDER` | `github-actions` | `serve` | `github-actions`, `gitlab-ci`, or `gitea-actions` |
| `REGISTRY_TRUSTPUB_ISSUER` | per provider | `serve` | the OIDC issuer, required for anything self-hosted |

A number variable (`REGISTRY_MAX_IN_FLIGHT`, the rate limits, ...) that is not
a whole number stops the boot with `configuration: <NAME> must be a whole
number`; so does a `REGISTRY_TRUSTED_PROXIES` entry that is not a CIDR range.

`REGISTRY_IDENTITY_BASEURL`, `REGISTRY_FORGE_BASEURL` and
`REGISTRY_TRUSTPUB_ISSUER` must be `https` URLs, since users' provider tokens
and the registry's forge token travel to the first two, and the issuer names
the keys CI tokens are checked with. An `http` URL is accepted only for a
loopback host (`localhost`, `127.0.0.1`, `[::1]`); anything else is refused at
boot.

The server's console always receives the log as human-readable text; the file
is an extra copy and the only one that survives a restart. Both binaries write
to the same file: the server never sees a publish and `deckadmin` never sees a
request. Nothing rotates it, and nothing caps its size: rotation is the
operator's. Each record is appended with its own open and close, so logrotate's
default rename-and-create works without `copytruncate` or a signal:

```
/srv/registry/data/registry.log {
    size 64M
    rotate 3
    compress
    missingok
    notifempty
}
```

What a request can add is bounded: every field is cut at 300 characters, and a
client's publishes refused before any forge call log at their level once a
minute, at debug after that.

**Behind a proxy the access log records the proxy** unless you name the header
carrying the real address. Unset is the safe default: the connection's peer
cannot be forged, a header can be sent by anybody. Name one only if something in
front of the registry sets it and strips any client-supplied copy; otherwise the
audit log records what callers claim.

Behind Cloudflare use `CF-Connecting-IP`, which Cloudflare overwrites on every
request, so it survives any number of hops. Behind one proxy alone use
`X-Forwarded-For`; the last entry is taken, the address that proxy saw. The
first entry is the client only when every proxy strips what the client sent,
and a proxy that appends (the usual setting) leaves a forged one in front.

**The header is believed only from `trustedProxies`** (`REGISTRY_TRUSTED_PROXIES`),
the CIDR ranges the proxies connect from; empty, the default, believes no peer.
Loopback and private addresses are not trusted by themselves: under rootless
Docker, or on a shared network, every client can arrive from one. A value that
is not an IP address is ignored, logged at debug (`client address header
ignored`), and the peer counts instead, so a client cannot open a budget of its
own by inventing values. A header set with no `trustedProxies` is warned about
at boot.

| Deployment | `trustedProxies` |
| ---------- | ---------------- |
| reverse proxy on the same host | `["127.0.0.1/32", "::1/128"]` |
| proxy on the Docker bridge | the bridge gateway, such as `["172.17.0.1/32"]` |
| Cloudflare straight to a public address | Cloudflare's ranges from `https://www.cloudflare.com/ips-v4` and `/ips-v6`; they change, so keep the list current (the registry does not fetch it) |
| Cloudflare to a proxy in front | the proxy's range; the proxy passes `CF-Connecting-IP` on |

`REGISTRY_LOG_REQUESTS` is separate from the level because an access log is wanted at
`info` far more often than the rest of `debug`, and a container with a 30-second
health probe otherwise fills its log with probes.

### Request ids

Every request gets an id: Cloudflare's `CF-Ray` when a peer in
`trustedProxies` sent one (letters, digits and `-`, at most 64), else 16
random hex digits. From any other peer `CF-Ray` is ignored, so a client cannot
choose the id its lines are logged under. The id names log lines only: what
the registry keeps per request (a publish's notes, its forge call count) is
under a key of its own, fresh for every request. It is sent
back as `X-Request-Id`, and every line the request writes carries it as
`request=`, so one publish's lines are found with
`grep 'request=a5b027ff28098e61-VIE' data/registry.log`. Behind Cloudflare the
id is the ray id `jvc` prints for a Cloudflare error page (`[answered by
cloudflare, request ...]`), so a reply Cloudflare replaced can still be
traced. The one line without it is `handler failed`, which the engine writes
after the request is gone.

### What a publish logs

Each publish attempt ends with one `publish attempt` line, however it ends, so
an attempt with no other trace shows by this line, and one that never reached
the registry by its absence:

| Field | Value |
| ----- | ----- |
| `deck` | the deck the manifest names, "" when the manifest was not read |
| `tag`, `repository` | what the publish asked for |
| `outcome` | `published`; `refused` (any answer the registry gave, with `status`); `failed` (the handler threw, `status=0`) |
| `status` | the HTTP status answered |
| `ms` | how long the attempt took |
| `forgeCalls` | how many forge requests it made |

It is `info` when published and `warn` otherwise. A refusal also has its
`publish refused` line with the `reason` the client was told; a rate-limited
forge adds `retryAfter`, the seconds sent as `Retry-After`.

**`forge credential refused`** (warn) means the forge answered `401` or `403`
to a read made with `REGISTRY_FORGE_TOKEN`: the token expired, was revoked, or
an organisation's policy forbids it (GitHub: "The '<org>' organization forbids
access via a fine-grained personal access tokens if the token's lifetime is
greater than 366 days"). Fields: `forge`, `status`, `message` (the forge's own
words) and `read` (what was being read). Every publish from that organisation
fails with a `503` telling the publisher it is the registry's problem until the
token is replaced.

### Outbound calls

Every request the registry makes to the forge or the identity provider that
fails is one `outbound call failed` line at `warn`; the rest are `debug`, so
they show only at `REGISTRY_LOG_LEVEL=debug`. A `404` is not a failure: it is
how the registry asks whether a manifest name, a ref or a file exists.

| Field | Value |
| ----- | ----- |
| `service` | `github`, `gitea`, `gitlab`, or `identity` |
| `method`, `path` | the request, without host or query string (a query can carry a token) |
| `status` | the status the service answered, `0` when it did not answer |
| `ms` | how long the call took |
| `kind` | `status` for an answer that is not wanted; else the error kind: `net` (with `reason`, `sent` and `replied` from the `net.NetError`), `timeout`, `closed`, `limit`, `http` |
| `x-github-request-id` | GitHub's id for the request, to quote to GitHub support |
| `x-ratelimit-remaining`, `x-ratelimit-reset`, `retry-after` | the rate-limit headers, when sent (GitLab's `ratelimit-*` too) |
| `message` | the first 200 characters of the service's own error `message` |

No line holds a header the registry sent, a token, or a response body other
than that error message.

**`REGISTRY_IDENTITY_CLIENTID` and `REGISTRY_TOKEN_KEY` gate the login surface.**
Set both and the registry serves the token exchange, `POST /claim`, `/owners`,
`/yank` and `/unyank`, and advertises them; leave either unset and those routes
are not registered, no `auth` object appears in the discovery document, and a
client reports that this registry accepts no logins. `POST /publish` is served
either way, but without logins it accepts only trusted publishing and CI tokens.

`REGISTRY_TOKEN_KEY` is a secret of at least 32 characters (`openssl rand -hex 32`;
a shorter one is refused at boot). Changing it invalidates every outstanding
bearer token at once, the remedy if one leaks.

**`REGISTRY_TRUSTPUB_AUDIENCE` gates publishing from CI** (specification 8.9). Set it
and `POST /publish` accepts a CI identity token in place of a bearer token. The
audience a token must carry, and the one the discovery document advertises, is
the origin of `REGISTRY_URL`: the value a client derives from the registry URL
it was configured with.

| `REGISTRY_URL` | audience |
|---|---|
| `https://Registry.Example.com/` | `https://registry.example.com` |
| `https://registry.example.com:443/jvc` | `https://registry.example.com` |
| `https://registry.example.com:8443` | `https://registry.example.com:8443` |

The variable must repeat that origin exactly. Any other value, an unset
`REGISTRY_URL`, or one with no origin (not an absolute `http` or `https` URL, or
one with user info, a query or a fragment) stops the boot with a message naming
both values.

The issuer's key set is fetched once at boot and held for the process, so a key
rotation needs a restart. Fetching per request would add two round trips to
every publish and make the registry unavailable whenever the issuer is. The
discovery document's `jwks_uri` must be `https` (loopback `http` aside), and
both fetches must answer `200`; otherwise the server starts with a warning and
trusted publishing off.

`REGISTRY_FORGE*` configures how a publish reads a repository: resolving a tag to a
commit and reading the manifest at it. Identity and forge are configured
separately; they coincide only on `github.com`.

**Set `REGISTRY_FORGE_TOKEN` on GitHub, even for public repositories.** Without
it the registry reads anonymously, and GitHub allows 60 anonymous requests an
hour per address. A publish makes about a dozen forge reads (a tag, the ref
checks, four manifest names, the repository, the README, the entry module), so
the fifth publish within an hour runs out. GitHub then answers `403` with
`x-ratelimit-remaining: 0`, and the publish is answered `503` with a
`Retry-After` taken from GitHub's reset time and a reason that names this
setting. A fine-grained token with read-only access to public repositories is
enough, and raises the limit to 5,000 an hour. A `429`, or a `403` with
`retry-after` (GitHub's secondary limit, GitLab, Gitea and Forgejo), is treated
the same way.

A missing database file opens as an empty registry, so a first run needs no seed
file.

## serve

```sh
jennifer serve bin/serve
REGISTRY_DB=/srv/registry.json REGISTRY_ADDR=:9000 jennifer serve bin/serve
```

It serves the JSON routes in [api.md](api.md) and the website below. The write
routes are `POST /publish` (always served), and `POST /claim`, `/owners`,
`/yank`, `/unyank` and the token exchange (served only when logins are
configured); everything else an operator changes goes through `deckadmin` on the
server's filesystem.

### Sizing: requests in flight

Every read shares one parsed copy of the database, parsed again only when the
file changes (and at least every 30 seconds). A copy takes about **4 times the
database file's size** in memory (measured: a 3.9 MB file of 5,000 decks is about
15 MB), so concurrent lookups cost little. Every listing and search reads one
shared deck index built from that copy, once per change of the file: at 5,000
decks building it takes about 0.7 seconds, and the request that triggers it
waits that long while the others wait for its copy. Listing pages show 25 decks
at a time (`?page=`), or 10, 50 or 100 (`?size=`, any other value a `400`); 100
is the most a page holds, JSON search included, so the measurements below are
the largest page.

`REGISTRY_MAX_IN_FLIGHT` (`maxInFlight` in `config.toml`, default 32, at most
4096) bounds how many requests are handled at once; a request beyond the limit waits rather than
being refused. A publish holds its place through its forge calls, so the default
is not lower. Measured at 5,000 decks: with 8 in flight, twenty
concurrent `/browse` requests peaked at about 0.2 GB; with 32, sixty-four
concurrent `/browse` requests at about 0.3 GB and sixty-four searches for a term
matching every deck at about 0.5 GB. A page of a listing answers in 10 to 50 ms
once the index is built.

**Slow uploads do not hold a place.** The HTTP engine reads a request's body
before the request takes one of the `maxInFlight` places, and answers `408` to
a body that has not arrived within 10 seconds, so connections that trickle a
body cannot stall other requests (measured: 40 such connections with the limit
at 8 left health checks answering at once). Interpreters before
0.24.0-dev+167 take the place first, and there 8 such connections stop the
server; run those behind a buffering reverse proxy.

A request not answered within `REGISTRY_RESPOND_TIMEOUT` seconds (default 120,
at most 3600) is answered `503` by the HTTP engine, so a limit set too low for the load shows
up as slow pages first and as those errors after. A publish makes no forge call
after 75% of the timeout (90 s of 120) and answers `503` (`the forge took too
long to answer`); each call takes up to 10 seconds, so the last one ends before
the timeout. A publish whose client the timeout answered makes no further forge
call, is dropped, not recorded, and the operational log says so.

Repeat reads of pages and listings are answered `304 Not Modified` from a tag of
the database file without parsing it, so a browser or caching proxy in front
costs nothing until the registry changes.

### The website

Read-only: no form that writes anything, no session, no account UI.

| Route | Is |
| ----- | -- |
| `/` | search, links to `/browse` and `/tags`, and the deck count (HTML), or the service index (JSON) |
| `/search?q=` | active decks matching `q`, or every match with `&all=1` (HTML, or JSON 100 to a page) |
| `/browse` | every deck by deck name then scope, 25 to a page (`?page=`, `?size=10\|25\|50\|100`) |
| `/tags`, `/tag/<keyword>` | the keywords in use, and the decks carrying one |
| `/scope/<name>` | the decks under one scope |
| `/deck/<scope>/<deck>` | a deck page: versions, pins, dependencies, engines, capabilities |
| `/feed.atom`, `/feed.rss` | new and updated decks as a feed (`?limit=`, `?days=`; see [api.md](api.md#the-feeds)) |
| `/feed/@<scope>.atom`, `.rss` | the same for one scope |
| `/manual/` | the user manual: finding, using, and publishing decks |
| `/reference/` | these pages, rendered |
| `/specs/` | the server and client specifications |

Every page's head links the Atom and RSS feeds (`rel="alternate"`), and a
scope page its own; the front page and scope pages also link them in the text.
The feeds' links and ids are absolute, built on `url` (`REGISTRY_URL`): set it.
Behind Cloudflare, `.atom` and `.rss` are not cached by default; a Cache Rule
for `/feed*` with "Eligible for cache" and the origin's cache-control lets the
edge answer them for five minutes (keep the query string in the cache key).

A deck page renders the README without raw HTML, and every image in it as a
link to the image (its alt text, or the URL where there is none); inside a link,
such as a badge, the alt text alone. A README is rendered once per text and
kept for an hour, within 2 s: one that takes longer, or is over 64 KiB (a
publish refuses those; an older record may hold one), shows as "too large to
display". Pages allow images only from the registry
itself (`img-src 'self' data:`), so a publisher's host never learns who reads
the page.

`/` and `/search` pick their format from the request's `Accept` header, so a
browser and a client can share one URL. Deck pages sit under `/deck/` because
`/decks/:name/:version` belongs to the JSON API and would match a two-segment
scoped deck page as a name plus a version.

The three static sections are three
[Grimoire](https://github.com/jennifer-language/grimoire) books; grimoire builds one source directory into one output
directory. Each output directory must be named for the URL it serves at, because
`web.serveDir` joins the whole request path onto the static root.

| Source | Config | Served from | At |
| ------ | ------ | ----------- | -- |
| `manual/` | `grimoire-manual.toml` | `public/manual/` | `/manual/` |
| `reference/` | `grimoire.toml` | `public/reference/` | `/reference/` |
| `specs/` | `grimoire-specs.toml` | `public/specs/` | `/specs/` |

```sh
docker run --rm --pull always --user "$(id -u):$(id -g)" \
    -v "$PWD:/work" ghcr.io/jennifer-language/grimoire build --clean
docker run --rm --pull always --user "$(id -u):$(id -g)" -v "$PWD:/work" \
    ghcr.io/jennifer-language/grimoire build --clean \
    --config grimoire-manual.toml
docker run --rm --pull always --user "$(id -u):$(id -g)" -v "$PWD:/work" \
    ghcr.io/jennifer-language/grimoire build --clean \
    --config grimoire-specs.toml
```

`public/` is gitignored, and the container image builds all three books in its own
stage, so no rendered copy is committed or shipped stale. A deployment that has
not built a section answers it with a page naming the command that produces it.

`--clean` empties the output directory first. Grimoire defaults to `--no-clean`,
so without it a deleted or renamed page keeps serving under its old URL.

## deckadmin

```sh
jennifer run bin/deckadmin [logging flags] <command> [args]
```

### Logging flags

These are root flags and go before the command, where the argument parser
resolves them. `deckadmin --log x.log add ...` works;
`deckadmin add ... --log x.log` is rejected as an unknown flag on `add`.

| Flag | Environment | Default | Means |
| ---- | ----------- | ------- | ----- |
| `--log <path>` | `REGISTRY_LOG` | none | append events to this file |
| `--log-level <level>` | `REGISTRY_LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |
| `--log-format <fmt>` | `REGISTRY_LOG_FORMAT` | `logfmt` | `text`, `logfmt`, `json` |
| `-v`, `--verbose` | | off | also print each event to the console |
| `-q`, `--quiet` | | off | suppress the result message |

A flag beats the environment, which beats the default, so a container can set
`REGISTRY_LOG` once and a single command can still be redirected. `--verbose` is off
by default because `deckadmin` already prints a result line; turn it on to read
the structured form.

The file is the same one the server appends to. The server never sees a publish
and `deckadmin` never sees a request, so only the shared file shows both.

| Command | Does |
| ------- | ---- |
| `add <deck> <version> <url> [description] [flags]` | publish a version (an upsert; see below; a new version within a publish's caps: 4096 per deck, 1000 decks per scope) |
| `update ...` | an alias of `add` |
| `remove <deck> [version]` | remove one version, or a whole deck (a scope: `remove-namespace`); a deck others moved to is kept |
| `list [deck]` | list decks with their move records, or one deck's versions with the yanked ones marked |
| `register-namespace <scope> [flags]` | grant a scope to a principal, or reserve it |
| `remove-namespace <scope>` | unregister a scope no deck exists under |
| `add-owner <scope> <subject>` | let another principal write under a scope (at most 32 co-owners) |
| `remove-owner <scope> <subject>` | revoke a co-owner |
| `namespaces [--owned\|--reserved]` | list registered scopes and who owns each |
| `trust <deck or @scope> <repositoryId> [flags]` | let a CI workflow publish a deck, or every deck in a scope (8.9) |
| `untrust <deck or @scope>` | remove a trusted publisher |
| `publishers` | list trusted publishers |
| `reserve-defaults [-n\|--dry-run]` | hold every reserved scope so nobody can claim one |
| `keywords [words...]` | print the refused-keyword list decoded, or encode terms for it |
| `mint-token <scope> [flags]` | mint a CI token, shown once (8.10) |
| `tokens` | list CI tokens and when each was last used |
| `revoke-token <fingerprint>` | revoke one CI token |
| `yank <deck> <version>` | withdraw a version from new resolutions |
| `unyank <deck> <version>` | restore a withdrawn version |
| `move <deck> <target>` | record that a deck moved to another name (no alias) |
| `unmove <deck>` | clear a deck's move record |
| `revoke <subject>` | invalidate an identity's refresh tokens and drop its kept provider token |

#### Organisation scopes

`--org` marks the owner as an organisation rather than a person. Every later
write then asks whether the caller is an active member of that organisation.

```sh
jennifer run bin/deckadmin register-namespace acme \
    --owner 77777 --login acme-inc --org
```

`--owner` is then the organisation's numeric id. Active members can publish
under the scope and removed members cannot, with no list for an operator to
maintain. Pending invitations and billing managers are excluded.

Memberships are read at login and carried in the registry's own token; nothing
asks the provider again for them. The provider token is kept sealed for every
login: each refresh uses it to check that the grant still stands (a revoked grant
ends the login), and in `login` source authority a publish uses it to ask whether
the caller may push. It is never used to re-read memberships. A refresh reissues them without renewing the
timestamp, and refuses once they are older than `REGISTRY_ORG_MAX_AGE` hours
(`identity.orgMaxAge`, default 168; `0` turns the check off). Somebody removed
from an organisation therefore keeps write access for at most that window plus
one bearer-token lifetime (1 h); a login without memberships is not affected.

Implemented for GitHub. The other identity modules return no memberships, which
makes an organisation scope unwritable there rather than writable by anybody.

#### Co-owners

A scope has one owner and any number of co-owners. A co-owner publishes and
yanks under the scope as the owner does but does not become the scope's
identity; `register-namespace` remains the way to hand a scope on.

```sh
jennifer run bin/deckadmin add-owner acme 67890
jennifer run bin/deckadmin remove-owner acme 67890
```

The argument is the principal id, not a login, so a rename never changes who may
write; it is checked as a subject id under the scope's provider (numeric for all
but OIDC), as `POST /owners` checks it. Removing is not checked that strictly,
so an entry stored before the check can still be taken out. Co-owners live
under the scope's own provider; the same numeric id at a different provider is a
different person and is refused.

- **A reserved scope cannot take a co-owner.** There is no owner to co-own with,
  and accepting one would leave a scope nobody holds that somebody can write to.
  Grant it first.
- **The owner cannot be removed this way.** Losing the last owner would leave
  decks nobody can yank. Reassign with `register-namespace` instead.

The scope's owner can also add and remove co-owners itself, through
`POST /owners` (`jvc owners`). A co-owner cannot: one compromised account could
otherwise add others that outlive its own removal, or remove the rest.

Reassigning a scope to a different owner drops its CI tokens and trusted
publishers, since the old owner granted them; the new owner mints and binds
their own. Re-granting to the same owner keeps them. Removing a deck removes
its trusted publisher too.

#### Removing a scope

`remove-namespace` undoes a mistaken grant or reservation, so the scope can be
claimed again:

```sh
jennifer run bin/deckadmin remove-namespace acme
```

- **Refused while any deck exists under the scope**, yanked ones included. A
  name somebody installs must never pass to another publisher.
- **Refused for a scope on the reserved list.** `reserve-defaults` holds those
  on purpose.
- **What goes with the record:** the owner and the co-owners. The scope's CI
  tokens and trusted publishers are dropped, as on a reassignment.
- **The log records it** as a warning, `scope removed`, with the former owner.

A deck removed with `remove` leaves no record behind, so its name cannot be
told apart from one never used. Removing a scope's decks first therefore does
free the scope; do that only when the names were never in use.

A team that only needs to publish rarely needs co-owners: a CI token scoped to
the namespace, or a trusted publisher per deck, lets people and pipelines
publish without a second administrative credential. Add a co-owner when somebody
needs to manage the scope.

#### Handing a reserved scope to somebody

A reserved scope is registered with no owner, so the command that grants any
scope hands it over:

```sh
jennifer run bin/deckadmin register-namespace jennifer --owner 12345 --login mplx
```

This makes `@jennifer`, `@official`, or any other held name publishable; from
then on the ordinary ownership rules apply. `reserve-defaults` does not take
it back; it reports the scope as owned and leaves it alone.

`namespaces` shows which is which; `--owned` and `--reserved` filter, since a
registry that has reserved the defaults holds scores of names:

```
namespaces: 1 owned, 76 reserved
  @jennifer  mplx [github 12345]
  @admin  (reserved, no owner)
```

#### `reserve-defaults`

Registers every scope in `src/reserved.j` as operator-held, so no self-service
claim can take one. Run it on a fresh registry before it is public, and again
whenever the list grows.

Idempotent. It never seizes a scope somebody already owns; it reports the
conflict and leaves it. `--dry-run` prints the plan without writing.

The list holds names that would mislead a reader whoever owns them: `official`,
`admin`, `security`, `api`, `www`, the project's own names, and placeholders like
`test` and `example`.

Brand names are not on it. Under the `derived` claim policy, `@microsoft` can
only be claimed by the account called `microsoft`, so the identity provider
decides; a brand list has no clear edge and would imply that this registry
adjudicates trademarks. Disputes go through the operator path.

#### `mint-token`

| Flag | Default | Means |
| ---- | ------- | ----- |
| `--deck <name>` | none | narrow it to one deck within the scope |
| `--name <label>` | `ci` | a label, shown in listings |
| `--days <n>` | `90` | how long it lives (`0` = never); a whole number, never negative |

The fallback for non-interactive publishing where trusted publishing (8.9) is
unavailable: a laptop, a cron job, a CI system that mints no identity token.
Prefer `trust` where possible; a credential that does not exist cannot leak.

The scope must already be owned, as for `trust`: a token is a delegated
credential, and a reserved scope has nobody to delegate for. The mint is
refused, so the failure does not surface later at a publish.

The token is printed once and never stored; only its SHA-256 is kept, so a lost
token is replaced, not recovered. It expires by default, since a forgotten token
is the one that leaks; `--days 0` must be asked for. Present it as
`Authorization: Bearer jvcp_...`; the prefix distinguishes it from a login token
and lets a secret scanner find one in a public repository.

`tokens` shows when each was last used, so unused ones can be found and retired.
`revoke-token` drops one without disturbing the others.

A CI token is name authority only (specification 8.10): it says the holder may
publish under the scope, and nothing about the repository. A publish with one is
still checked for push access against the account it acts for: the minting
account where the token records one, otherwise the scope's owner. So an
operator-minted token needs an owner who can push to the repository and, in
`login` mode, who has logged in since credentials were kept. An organisation
scope has no person as its owner, so a token for one cannot pass this check.

#### `yank`

Withdraws a version from new resolutions. It stays fetchable, so a lockfile that
already pins it keeps installing; for that reason deletion is not offered.
Reversible with `unyank`.

Also available over HTTP as `POST /yank` and `POST /unyank` for the scope owner.

#### `move` and `unmove`

`move <deck> <target>` records that a deck moved to another name: the deck's
`movedTo` field, served by `GET /deck` and `GET /resolve` and shown on the deck
page. jvc then refuses to add, install or update the old name, with a message
naming the new one and its import path; an install from a lockfile still
fetches the pinned version and warns. It is not an alias: the old name keeps
its own versions and never resolves to the new deck's.

| Refused when | Why |
| ------------ | --- |
| the deck does not exist | there is nothing to record on |
| the target is not a scoped deck name | a move names a published deck |
| the target is the deck itself | |
| the target moved on itself, or another deck moved to the deck | a record never chains; re-point the older record first |
| the target is not published | the record would point at nothing; publish it first |

Running it again with another target re-points the record. Both directions log
at `warn` (`deck moved`, `deck move cleared`). While the record stands, `add`
and `POST /publish` refuse the old name, and `remove` of the whole target deck
is refused.

The move does not yank. Older jvc releases ignore `movedTo` and keep choosing a
live version, so yank every version of the old name as well; `move` prints a
`deckadmin yank` line for each version still live. For `@jennifer/slack` moving
to `@deckyard/slack`, once `@deckyard/slack` is published:

```sh
deckadmin move @jennifer/slack @deckyard/slack
deckadmin yank @jennifer/slack 0.1.0
deckadmin yank @jennifer/slack 0.2.0
deckadmin list @jennifer/slack     # every version marked (yanked)
```

`unmove <deck>` clears the record; the versions stay yanked until `unyank`.

#### `register-namespace`

| Flag | Default | Means |
| ---- | ------- | ----- |
| `--owner <subject>` | none | the principal the scope binds to |
| `--provider <name>` | `github` | which identity provider issued that subject |
| `--login <name>` | none | the owner's username, kept as a display label |
| `--org` | off | the owner is an organisation; authorise by live membership (8.7) |

The operator grant of section 8.2. It bypasses the policy, to cover what
self-service derivation cannot: an organisation, a name the provider does not
have, a dispute, a departure.

With `--owner` it grants. Without `--owner` it reserves: the scope is
registered, so nobody can claim it, and bound to nobody, so nobody can publish
under it.

Re-running it on an existing scope **reassigns** it. This is the only way a
scope changes hands. A change of owner or provider drops the scope's co-owners,
CI tokens and trusted publishers; re-running it for the same owner (to set
`--org`, say) keeps all three and says so.

`--provider` must be one of the identity modules (`github`, `gitlab`, `gitea`,
`forgejo`, `oidc`), and `--owner` a subject id under it
(`identity.subjectProblem`). For GitHub, GitLab, Gitea and Forgejo that is the
**numeric account id**, never the login: a login presents the number, so a
scope bound to `mplx` would match nobody. The GitHub id is the `id` field of
`https://api.github.com/users/<login>`. An OIDC `sub` is opaque and only has to
be 1 to 255 printable ASCII characters without whitespace. Anything else is
refused, since a scope bound to it could never be written under.

#### `trust`

| Flag | Default | Means |
| ---- | ------- | ----- |
| `--provider <name>` | `github-actions` | `github-actions`, `gitlab-ci`, or `gitea-actions` |
| `--repository <path>` | none | the repository path, a display label |
| `--workflow <path>` | none | the workflow file permitted to publish |
| `--refs <pattern>` | `refs/tags/*` | which refs may publish |

Publishing from CI with no stored credential (specification 8.9). The workflow
presents the identity token its CI system mints for the job; the registry
verifies it against the issuer's keys and matches its claims to this binding.

**The positional is the repository id, not its path**: the immutable numeric id
the forge assigns. A path can be renamed and the freed path registered by
somebody else, as a username can, so a binding on the path would follow the name
rather than the project. Find it with:

```sh
gh api repos/acme/deck-routeros --jq .id
```

The scope must already be owned: a binding is a standing grant to write under it,
so it is gated as a publish is. A binding on a deck with no versions is
**pending** until the first publish, so a deck can be bound before it exists.
A pending binding unused for 30 days expires: publishes through it are refused,
`trust` lists it as `[pending, expired]`, and registering it again renews it.

`trust @acme <repositoryId>` binds a whole scope instead: every deck under
`@acme`, existing or not, may be published by that workflow. A deck's own binding
takes precedence over its scope's. Scope owners, and the admins of an
organisation behind an organisation scope, register bindings themselves with
`POST /publishers` (see the API reference); `trust` is the operator's path, and
the only one for an organisation scope on a provider that reports no admin role.

A binding records who registered it and as what; `trust` records the operator.
Under an organisation scope only an operator's or an organisation admin's
binding publishes. `publishers` shows each binding's creator, and marks one
without that standing (stored before roles were recorded) `[no standing]`:
register it again with `trust`, or have an admin do so.

| Cap | Value | On reaching it |
| --- | ----- | -------------- |
| bindings per scope | 64 | refused; pending ones that expired are dropped first |
| `--repository`, `--workflow`, `--refs` | 256 characters | refused |

`--workflow` and `--refs` stop other jobs in that repository from publishing.
Without a workflow, a pull-request build proposed by a contributor runs with the
same repository identity as the release job.

`--owner` and `revoke` both take the subject identifier the identity provider
issued (a numeric id on GitHub), not a login, because a login can be renamed or
released to somebody else while the subject cannot.

```sh
# @acme belongs to GitHub user 1234567, whatever they call themselves later
jennifer run bin/deckadmin register-namespace acme --owner 1234567 --login alice

# hold @jennifer against anybody claiming it
jennifer run bin/deckadmin register-namespace jennifer
```

`revoke` drops every refresh token the subject holds, so the holder cannot mint
new bearer tokens; bearer tokens already issued are signed and stateless and
expire on their own within an hour (`TOKEN_TTL` in `bin/serve`).

### Running against something other than GitHub

A private registry usually delegates identity to its own SSO and hosts code on
its own forge. These are two independent choices
([specs-server.md](/specs/specs-server.html) section 12):

| Role | Answers | Examples |
| ---- | ------- | -------- |
| identity provider | who is this caller, stably? | GitHub (default), Authelia, GitLab, Gitea, Forgejo, any OIDC provider |
| forge | what is in this repository, and who may push? | GitHub (default), GitLab, Gitea, Forgejo |

On `github.com` one service plays both roles, so the defaults look like a single
setting. Inside an organisation they are usually different services, and the
registry must be configured for each.

Before deploying:

- **Scopes should be operator-granted, not derived.** Derived claiming stops
  strangers squatting names; inside an organisation there are none, and an
  operator-granted namespace maps onto teams rather than onto usernames.
  Section 12.5 makes the policy configurable and recommends `operator` for
  private deployments.
- **Source authority needs a route to the forge.** Every publish by a person or
  a CI token asks the forge whether that account may push to the repository
  (specification 7.1, route A), and refuses unless the answer is yes.
  `REGISTRY_SOURCE_AUTHORITY` (`forge.sourceAuthority`) says how:

  | Value | Asks with | Use when |
  | ----- | --------- | -------- |
  | `login` | the caller's own provider token, kept **sealed** from their login | identity and forge are one service |
  | `service` | `REGISTRY_FORGE_TOKEN`, about the forge account **linked** at login | identity and forge differ but share one user directory |

  Unset, it is `login` when identity and forge are the same service (same
  provider family and base URL) and `service` otherwise. The server refuses to
  start with `login` across two services, or with `service` and no forge token.

  The token is kept in both modes (refresh re-checks the grant with it), sealed
  with AES-256-GCM under a key derived from `REGISTRY_TOKEN_KEY`, replaced at each
  login, never returned, and dropped by `revoke`. Rotating the signing key makes every kept token unreadable, so those
  accounts are asked to log in again. Accounts that logged in before tokens were
  kept are in the same position.

  In `service` mode each login is linked to a forge account: the registry looks
  up the username the identity provider asserted and links the forge account
  that reports exactly that username, recorded by its immutable id. A publish
  then asks about that account under its current username, so later renames on
  either side do not matter. This assumes both services read one directory (one
  LDAP or OIDC source); display names are never matched (12.5).

  **With `oidc` this trusts the provider's usernames.** OIDC guarantees only
  that `sub` is stable; `preferred_username` is whatever the provider puts
  there, and some let a user edit it. Both `service` source authority (the
  forge account linked at login) and the `derived` claim policy (a scope
  matching the username) would then follow an edited name to another person's
  forge account or scope. The server refuses to start with `oidc` and either,
  unless `REGISTRY_IDENTITY_TRUST_USERNAMES` (`identity.trustUsernames`) states
  that the provider's usernames are unique and cannot be changed by their users. An account
  with no link (it never logged in since, or the forge has no such user) cannot
  publish until it logs in again, and a CI token acts through the link of its
  minter or the scope owner. The forge token must see every repository decks are
  published from, and be allowed to look users up.

There is one module per provider, `src/identity/<name>.j` and
`src/forge/<name>.j`, each exporting a `provider()` that returns a struct of
`func` values the core calls without knowing which module supplied them. Before
adding one:

- **Self-hosted is configuration, not a new module.** GitLab, Gitea, and Forgejo
  self-hosted speak the same API as their hosted counterparts and differ only in
  base URL, so there is one module per API family. Forgejo is a Gitea fork and
  needs no module of its own. A generic OIDC module covers Authelia and anything
  else standards-compliant; write a bespoke module only for a service that
  deviates from the standard.
- **A pair carries policy, and policy may only subtract.** Here a policy decides
  who may claim a scope (`operator`, `derived`, `firstcome`); reserved names are
  operator records. Narrowing the name grammar, which the specification allows,
  is not built. A policy may never widen section 2.1, because a name outside it
  produces records a conforming client cannot install.

The identity modules for GitHub, GitLab, Gitea, and generic OIDC, and the forge
modules for GitHub, GitLab, and Gitea, exist behind that interface. Organisation
memberships are read from GitHub only; the others report none.

The grammar is declared once with [`args`](https://jennifer-lang.dev/), which
generates the help text. `--help` works at both levels:

```sh
jennifer run bin/deckadmin --help         # the subcommands
jennifer run bin/deckadmin add --help     # add's positionals and flags
```

The process exits non-zero when a command fails, so it composes in a script. A
malformed command line (an unknown flag, a missing positional, a bad value) is
reported the same way, before anything touches the store.

### Flags for add and update

| Flag | Meaning |
| ---- | ------- |
| `--ref <tag>` | the tag this version was published from (git) |
| `--commit <sha>` | the full 40-character lowercase SHA that tag pointed at (git) |
| `--checksum sha256:<hex>` | the digest of the uploaded artifact (tar.gz) |
| `--requires "dep constraint, ..."` | this version's runtime dependencies |
| `--engines "engine range, ..."` | the interpreters that can run it |
| `--capabilities "net, exec"` | the host capabilities its code needs |

Flags may appear anywhere; they are stripped before the positional arguments are
read, so `[description]` keeps its place whatever precedes or follows it. In
`--requires` and `--engines`, each comma-separated entry is a `name constraint`
pair separated by a space, and an entry with no space defaults to `*`. The range
of `jennifer` and `jennifer-tiny` takes only the two forms the interpreter's
version pragma takes, `>=X.Y.Z` or `>=X.Y.Z <A.B.C` (one space, an exclusive
upper bound above the floor), so `--engines "jennifer >=0.25.0 <0.26.0"` is a
release for 0.25 only; a caret, tilde or bare name is refused for them. jvc's
resolver skips a version whose range does not admit the consumer's interpreter.

`add` over an existing version replaces the whole record: a `yanked` flag, and
the licence and keywords a `POST /publish` recorded, are reset, so re-add a
yanked version only to restore it.

### The refused-keyword list: `keywords`

With no arguments, prints the refused-keyword list decoded, by group. With
terms, prints each folded and base64-encoded, ready to paste into
`src/keywords.j`, and says whether it is already refused. It reads no registry
and takes no lock.

### The two delivery kinds

The pin supplied selects the kind; supplying the wrong one is an error.

**`git`, the normal case.** Pass `--ref` and `--commit` together. The commit is
the integrity boundary: git verifies object hashes on fetch, so the commit that
arrives is the commit that was published, and no checksum is recorded. The tag is
kept for display and provenance only. The registry hands out the commit, so
force-pushing the tag afterwards changes nothing for consumers.

```sh
jennifer run bin/deckadmin add @acme/routeros 0.1.0 \
    https://github.com/acme/deck-routeros.git \
    --ref v0.1.0 --commit 9f2c1d4e5a6b7c8d9e0f1a2b3c4d5e6f70819293 \
    "MikroTik RouterOS client" \
    --requires "@acme/net ^1.0.0" \
    --engines "jennifer >=0.24.0" \
    --capabilities "net"
```

An abbreviated SHA is rejected: a version is pinned to the whole hash, and a
short prefix can turn ambiguous as a repository grows.

**A `--ref` shaped like an object id is rejected too**: 7 to 64 hex digits, in
either case. A git ref and a git object id share one syntactic space, so a tag
called `4a3b1c...` is ambiguous with the commit of that id, and wherever a name
is resolved before an object it answers in the commit's place. The fetch then
verifies an object hash correctly, but the object is not the pin. The publish
endpoint refuses such a ref as well, since a record written here is
indistinguishable from one written over HTTP. The commit is the integrity
boundary only if the client asks for the object and checks what it got, which
[the client specification](/specs/specs-client.html) section 4.1.1 requires.

**`tar.gz`, for an uploaded artifact.** Pass `--checksum` instead. Uploaded bytes
are stable, so the digest is meaningful and is verified before unpacking.

```sh
jennifer run bin/deckadmin add @acme/routeros 0.1.0 \
    https://example.com/routeros-0.1.0.tar.gz \
    --checksum sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 \
    "MikroTik RouterOS client"
```

Do not point a `tar.gz` version at a GitHub-generated source tarball. Those
bytes are not stable over time, so a digest over one can stop matching without
anybody changing anything. Publish such a deck as `git`.

### Scopes

Every registry deck is scoped, as `@scope/deck`. A bare name is a module bundled
with the interpreter or a local file, so `add` rejects it.

A scope must be registered before anything can publish under it:

```sh
jennifer run bin/deckadmin register-namespace acme     # or @acme
jennifer run bin/deckadmin namespaces
```

Registration is idempotent and is the operator's grant. The specification also
describes deriving scope ownership from a GitHub account; see
[specs-server.md](/specs/specs-server.html) section 8.

## Docker

```sh
REGISTRY_UID=$(id -u) REGISTRY_GID=$(id -g) docker compose up -d --build
docker compose logs -f
docker compose exec jvc jennifer run bin/deckadmin list
docker compose down
```

The image builds on the official interpreter image,
`ghcr.io/jennifer-language/jennifer`, whose module library ships everything this
app imports (`webapi`, `args`, `html`, `http`, `web`, `flatdb`, `semver`), so
imports resolve with no `-I` flag. The documentation is rendered in its own
stage.

### Who the container runs as

The database is bind-mounted from `./data`, so it is readable on the host and
survives a rebuild.

**A bind mount keeps the host's ownership.** The container process is a numeric
uid to the kernel, so if it does not match the host directory's owner, every
write is denied. `store.save` is crash-atomic and writes a temp file beside the
target, so the directory must be writable, not only the file. The error looks
like:

```
fs.writeString: /app/data/decks.json.tmp.59fcd1d6-...: permission denied
```

Two build arguments set the runtime user:

| Argument | Default | Meaning |
| -------- | ------- | ------- |
| `UID` | `10001` | the uid the server runs as |
| `GID` | `999` | its gid |

The Dockerfile defaults are the base image's `jennifer` user, which suits a
named volume: Docker initialises one from the image, so ownership matches.
Compose passes `${REGISTRY_UID:-1000}` / `${REGISTRY_GID:-1000}` instead,
because it bind-mounts.

```sh
REGISTRY_UID=$(id -u) REGISTRY_GID=$(id -g) docker compose up -d --build
```

Put them in a `.env` beside `docker-compose.yml` to avoid repeating them.

They are not called `UID` and `GID` at the compose level because bash makes
`UID` readonly and does not export it, so `${UID}` in a compose file resolves to
nothing and the default is used without warning.

The uid need not name an account inside the container: the `USER` is numeric, so
any host id works without a passwd entry.

Started as root instead (`user: "0:0"`), `bin/entrypoint.sh` chowns the data
directory to the build-time uid and gid when they differ, then drops to them
before running the interpreter, so the registry never runs as root. Its
variables are `REGISTRY_DATA_DIR` (default `/app/data`) and `REGISTRY_RUN_UID` /
`REGISTRY_RUN_GID`, which the image bakes from the build arguments.

Before changing the base:

- **The image is pinned to the 0.29.0 release.** Every `.j` file here declares
  `pragma-jennifer-version: >=0.29.0`, so no older release runs it. Move the
  pin only once the tests pass and the server starts on the newer version.
- **`dev` is a moving tag.** A base taken from it needs `--pull`, or a stale
  local copy is used without warning: `docker run` does not re-check a tag it
  already has, and an older `dev` predates `webapi`.

There is no `curl` in the base image, so the container healthcheck is
`bin/healthcheck`, which polls `/health` and exits non-zero when it does not
answer. It probes `http://127.0.0.1:8080/health` and does not follow
`REGISTRY_ADDR`; `REGISTRY_HEALTHURL` overrides the URL.
