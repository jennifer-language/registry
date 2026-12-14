# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The candidate catalog: the published deck versions a resolution may choose
 * from, held as plain values with no idea where they came from. It is the seam
 * that keeps `resolver` from ever talking to a transport: the CLI fills a
 * catalog from a repository over HTTP (`registry`) and from git tags
 * (`gitsource`), both in one catalog, and a third source would be one more
 * filler rather than a change to the resolver.
 *
 * The registry (`../app-registry`) fills its catalogs from its own store, with
 * its own copy of this module and of `resolver`, `constraint` and `deckname`.
 * Keep the copies identical, and diff both ways before changing either.
 *
 * A catalog is a flat list of `Candidate`s (one per published deck version)
 * rather than a nested map, because Jennifer maps hold a single value type and a
 * map of name to list-of-struct is clumsier than a scan. The lookups here are
 * linear; the resolver reads a catalog into its own index once per resolution
 * rather than calling them in a loop.
 *
 * A (name, version) pair is held once: adding one the catalog already has is
 * a no-op, so the first source to announce a version wins, and every reader
 * (`get`, `requires`, the resolver) sees the same candidate for it.
 *
 * Every function is pure and value-semantic: `add` and `addAll` return a fresh
 * catalog and never mutate their argument. Growing a catalog one `add` at a
 * time copies it on every call, so a caller holding a batch passes the whole
 * batch to `addAll`, which copies once.
 * @module catalog
 * @example
 * import "./catalog.j" as catalog;
 * def cat as catalog.Catalog init catalog.empty();
 * $cat = catalog.add($cat, catalog.candidate("@jennifer/routeros", "0.1.0"));
 * def vs as list of string init catalog.versions($cat, "@jennifer/routeros");
 */

use maps;
import "./deckname.j" as deckname;

/**
 * One published deck version and everything a resolution or an install needs to
 * know about it.
 *
 * A deck reaches the catalog from one of two sources, told apart by `kind`:
 * `"tar.gz"` is a repository release, pinned by its artifact `checksum`;
 * `"git"` is a git remote, pinned by `ref` (the tag resolution chose) and
 * `commit` (the SHA that tag pointed at). The unused pin is "".
 * @field name {string} the deck name (`@scope/deck` for a registry deck)
 * @field version {string} the published version (SemVer)
 * @field url {string} the artifact fetch URL, or the git remote URL
 * @field checksum {string} the artifact checksum ("sha256:<hex>"; "" for a git deck)
 * @field kind {string} the delivery kind, "tar.gz" (repository) or "git"
 * @field ref {string} the git tag this version came from ("" for a repository deck)
 * @field commit {string} the git commit the ref pinned ("" for a repository deck)
 * @field description {string} a one-line summary ("" when absent)
 * @field requires {map of string to string} this version's own deps (deck -> constraint)
 * @field engines {map of string to string} the engines that can run it (engine -> range)
 * @field capabilities {list of string} host capabilities its code needs (net / exec / sql)
 * @field yanked {bool} whether the registry has yanked this version (server specification 9)
 * @field registry {string} the repository this version came from ("" for a git deck)
 */
export def struct Candidate {
    name as string,
    version as string,
    url as string,
    checksum as string,
    kind as string,
    ref as string,
    commit as string,
    description as string,
    requires as map of string to string,
    engines as map of string to string,
    capabilities as list of string,
    yanked as bool,
    registry as string
};

/**
 * A set of candidate versions to resolve against.
 * @field entries {list of Candidate} every known deck version, in insertion order
 */
export def struct Catalog {
    entries as list of Candidate
};

/**
 * Build an empty catalog.
 * @return {Catalog} a catalog with no candidates
 */
export func empty() as Catalog {
    def none as list of Candidate init [];
    return Catalog{entries: $none};
}

/**
 * Build a minimal candidate: a name and a version, `kind` `"tar.gz"`, and every
 * other field empty or false. For tests and for callers that only resolve
 * versions; use a `Candidate{...}` literal when the delivery fields matter.
 * @param name {string} the deck name
 * @param version {string} the published version
 * @return {Candidate} the candidate
 */
export func candidate(name as string, version as string) as Candidate {
    def noReqs as map of string to string init {};
    def noEngines as map of string to string init {};
    def noCaps as list of string init [];
    return Candidate{
        name: $name,
        version: $version,
        url: "",
        checksum: "",
        kind: "tar.gz",
        ref: "",
        commit: "",
        description: "",
        requires: $noReqs,
        engines: $noEngines,
        capabilities: $noCaps,
        yanked: false,
        registry: ""
    };
}

# entryKey is the identity of a candidate within a catalog. A deck name holds
# no "@" after its first character and a version holds none at all, so the
# join is unambiguous. The name is folded, as the resolver folds it: keyed by
# spelling, `@Acme/App` and `@acme/app` at one version were two entries here
# and one deck there, and which one's requirements counted depended on order.
func entryKey(name as string, version as string) {
    return deckname.fold($name) + "@" + $version;
}

/**
 * Return a fresh catalog with one more candidate appended. A (name, version)
 * the catalog already holds, the name compared folded, is ignored, so the first
 * one added wins; that is
 * the one `get` returned anyway, and ignoring the repeat keeps every reader in
 * agreement about which candidate a version means.
 *
 * Each call copies the catalog. To add many candidates use `addAll`, which
 * copies once: a loop of `add` calls is quadratic in the catalog's size.
 * @param cat {Catalog} the catalog to extend
 * @param cand {Candidate} the candidate to add
 * @return {Catalog} a fresh catalog including cand
 */
export func add(cat as Catalog, cand as Candidate) as Catalog {
    def key as string init entryKey($cand.name, $cand.version);
    for (def e in $cat.entries) {
        if (entryKey($e.name, $e.version) == $key) {
            return $cat;
        }
    }
    def out as list of Candidate init $cat.entries;
    $out[] = $cand;
    return Catalog{entries: $out};
}

/**
 * Return a fresh catalog with a whole batch of candidates appended, in order,
 * copying the catalog once rather than once per candidate. As with `add`, a
 * (name, version) already present (in the catalog or earlier in the batch,
 * the name compared folded) is ignored, so the first one wins.
 * @param cat {Catalog} the catalog to extend
 * @param candidates {list of Candidate} the candidates to add, in order
 * @return {Catalog} a fresh catalog including every new candidate
 */
export func addAll(cat as Catalog, candidates as list of Candidate) as Catalog {
    def seen as map of string to bool init {};
    for (def e in $cat.entries) {
        $seen[entryKey($e.name, $e.version)] = true;
    }
    def out as list of Candidate init $cat.entries;
    for (def c in $candidates) {
        def key as string init entryKey($c.name, $c.version);
        if (not maps.has($seen, $key)) {
            $seen[$key] = true;
            $out[] = $c;
        }
    }
    return Catalog{entries: $out};
}

/**
 * Report whether the catalog knows any version of a deck, yanked or not. The
 * name is compared exactly as written, like every lookup here, so a caller
 * folds it first (`deckname.fold`) to ask about a deck rather than a spelling.
 * The resolver does not use this: it folds every catalog name into its own
 * index once and asks that.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @return {bool} true when at least one version of the deck is present
 */
export func hasDeck(cat as Catalog, name as string) as bool {
    for (def e in $cat.entries) {
        if ($e.name == $name) {
            return true;
        }
    }
    return false;
}

/**
 * List every deck name in the catalog, deduplicated, in first-seen order.
 * @param cat {Catalog} the catalog to read
 * @return {list of string} the deck names
 */
export func names(cat as Catalog) as list of string {
    def seen as map of string to bool init {};
    def out as list of string init [];
    for (def e in $cat.entries) {
        if (not maps.has($seen, $e.name)) {
            $seen[$e.name] = true;
            $out[] = $e.name;
        }
    }
    return $out;
}

/**
 * List a deck's known version strings, in insertion order. Empty when the deck
 * is not in the catalog.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @return {list of string} the version strings
 */
export func versions(cat as Catalog, name as string) as list of string {
    def out as list of string init [];
    for (def e in $cat.entries) {
        if ($e.name == $name) {
            $out[] = $e.version;
        }
    }
    return $out;
}

/**
 * List the versions of one deck that a fresh resolution may choose, which is
 * every known version except the ones the repository has yanked. A yanked
 * version stays in the catalog because an existing lockfile may pin it, and a
 * pinned install must keep working; only new choices avoid it.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @return {list of string} the selectable versions, in catalog order
 */
export func selectableVersions(cat as Catalog, name as string) as list of string {
    def out as list of string init [];
    for (def e in $cat.entries) {
        if ($e.name == $name and not $e.yanked) {
            $out[] = $e.version;
        }
    }
    return $out;
}

/**
 * Report whether one specific deck version is in the catalog.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @param version {string} the version string
 * @return {bool} true when that version is present
 */
export func hasVersion(cat as Catalog, name as string, version as string) as bool {
    for (def e in $cat.entries) {
        if ($e.name == $name and $e.version == $version) {
            return true;
        }
    }
    return false;
}

/**
 * Return one candidate by name and version. Guard with `hasVersion`: an unknown
 * version throws rather than returning a hollow candidate, so a resolver bug
 * surfaces instead of installing nothing.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @param version {string} the version string
 * @return {Candidate} the matching candidate
 * @throws {Error} when that deck version is not in the catalog
 */
export func get(cat as Catalog, name as string, version as string) as Candidate {
    for (def e in $cat.entries) {
        if ($e.name == $name and $e.version == $version) {
            return $e;
        }
    }
    throw Error{
        kind: "catalog",
        message: "no such candidate: " + $name + "@" + $version,
        file: "",
        line: 0,
        col: 0
    };
}

/**
 * Return a version's own requirements (deck name -> constraint), or an empty map
 * when the version is unknown or declares none.
 * @param cat {Catalog} the catalog to read
 * @param name {string} the deck name
 * @param version {string} the version string
 * @return {map of string to string} the version's requirements
 */
export func requires(cat as Catalog, name as string, version as string) as map of string to string {
    for (def e in $cat.entries) {
        if ($e.name == $name and $e.version == $version) {
            return $e.requires;
        }
    }
    def none as map of string to string init {};
    return $none;
}
