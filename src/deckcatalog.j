# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * Adapter from the registry store to the shared resolver: reads decks from a
 * `flatdb`-backed `store` into a `catalog`, the resolver's only input.
 *
 * The server uses the same resolver as the CLI. Only decks reachable from the
 * roots are read, so a `/resolve-graph` call costs one store read per deck in
 * the graph, not a walk of the registry.
 * @module deckcatalog
 * @example
 * import "./deckcatalog.j" as deckcatalog;
 * def g as deckcatalog.GraphResult init deckcatalog.resolveGraph($db, {"ansi": "^1.2.0"});
 */

use maps;
use convert;
import "flatdb.j" as flatdb;
import "./store.j" as store;
import "./catalog.j" as catalog;
import "./resolver.j" as resolver;
import "./deckname.j" as deckname;

# The most decks one resolution may draw in: jvc's own `MAX_GRAPH_DECKS`,
# counted the way jvc counts it, through the versions the resolution chooses
# (`resolveGraph`), so the server refuses no graph the client resolves for its
# size. Unbounded, a chain of decks under one scope made a single anonymous
# `/resolve-graph` cost minutes of CPU.
export def const MAX_GRAPH_DECKS as int init 256;

# The most decks the store is read for in one resolution, through every
# version (also those not chosen): a bound on the work, four times
# `MAX_GRAPH_DECKS`, so old versions requiring other decks rarely reach it.
export def const MAX_GRAPH_READ as int init 1024;

/**
 * The outcome of a server-side transitive resolution. A copy of
 * `resolver.GraphResult`'s shape, so `apiview` does not need to import the
 * resolver, plus `limited`.
 * @field ok {bool} true when the whole graph resolved
 * @field resolved {list of catalog.Candidate} the locked set (empty on failure)
 * @field missing {list of string} decks absent from the registry (empty on success)
 * @field error {string} the failure reason ("" on success)
 * @field limited {bool} true when it failed for reaching `MAX_GRAPH_DECKS`
 *     (kind "limit"), not because the graph cannot be satisfied
 */
export def struct GraphResult {
    ok as bool,
    resolved as list of catalog.Candidate,
    missing as list of string,
    error as string,
    limited as bool
};

/**
 * The catalog candidates for every version of a deck, or none when the store
 * does not hold it. Yanked versions are included with `yanked` set; the
 * resolver never chooses them (`catalog.selectableVersions`) but can then
 * report the deck as unsatisfiable rather than missing. A lockfile pinning a
 * yanked version installs from its pin without the catalog.
 *
 * Dependency names are folded as read: older records may spell one deck two
 * ways, which would resolve as two decks at two versions.
 * @param db {flatdb.DB} the registry to read
 * @param name {string} the deck name, folded
 * @return {list of catalog.Candidate} one candidate per version
 */
func candidatesOf(db as flatdb.DB, name as string) {
    def out as list of catalog.Candidate init [];
    if (not store.hasDeck($db, $name)) {
        return $out;
    }
    for (def version in store.listVersions($db, $name)) {
        def v as store.DeckVersion init store.getVersionRecord($db, $name, $version);
        def requires as map of string to string init {};
        for (def dep in $v.requires) {
            $requires[deckname.fold($dep)] = $v.requires[$dep];
        }
        $out[] = catalog.Candidate{
            name: $name,
            version: $v.version,
            url: $v.url,
            checksum: $v.checksum,
            kind: $v.kind,
            ref: $v.ref,
            commit: $v.commit,
            description: $v.description,
            requires: $requires,
            engines: $v.engines,
            capabilities: $v.capabilities,
            yanked: $v.yanked,
            registry: ""
        };
    }
    return $out;
}

/**
 * Add every version of a deck to a catalog, yanked ones with `yanked` set (see
 * `candidatesOf`).
 * @param db {flatdb.DB} the registry to read
 * @param cat {catalog.Catalog} the catalog to extend
 * @param name {string} the deck name
 * @return {catalog.Catalog} the catalog with that deck's versions added
 */
export func addDeck(db as flatdb.DB, cat as catalog.Catalog, name as string) as catalog.Catalog {
    def entries as list of catalog.Candidate init $cat.entries;
    for (def c in candidatesOf($db, deckname.fold($name))) {
        $entries[] = $c;
    }
    return catalog.Catalog{entries: $entries};
}

# failure is a resolution that did not succeed, with the reason.
func failure(message as string) {
    def noDecks as list of catalog.Candidate init [];
    def noNames as list of string init [];
    return GraphResult{
        ok: false,
        resolved: $noDecks,
        missing: $noNames,
        error: $message,
        limited: false
    };
}

# limited is the failure for a graph past a cap (kind "limit").
func limited(message as string) {
    def out as GraphResult init failure($message);
    $out.limited = true;
    return $out;
}

/**
 * Resolve root requirements against the store, transitively.
 *
 * Every deck the roots reach through any version is read in one breadth-first
 * pass, at most `MAX_GRAPH_READ` of them, then the resolver runs once over
 * them. A resolution is counted as jvc counts its fetches: the decks the
 * chosen versions need, so a deck only an old version requires does not
 * count. More than `MAX_GRAPH_DECKS` fails with `limited` set; so does a
 * graph whose versions reach more than `MAX_GRAPH_READ` decks. A deck the
 * store lacks counts too: when one is missing, every deck read and every one
 * missing is counted, since the resolution has failed either way and only the
 * cap decides how.
 * @param db {flatdb.DB} the registry to read
 * @param roots {map of string to string} deck name to constraint
 * @return {GraphResult} the version-locked set, or why there is none
 */
export func resolveGraph(db as flatdb.DB, roots as map of string to string) as GraphResult {
    # Store names are folded, so the roots are too: `@Acme/Tool` is `@acme/tool`.
    def folded as map of string to string init {};
    for (def name in $roots) {
        $folded[deckname.fold($name)] = $roots[$name];
    }
    def entries as list of catalog.Candidate init [];
    def queue as list of string init maps.keys($folded);
    def seen as map of string to bool init {};
    def held as int init 0;
    def at as int init 0;
    while ($at < len($queue)) {
        def name as string init $queue[$at];
        $at = $at + 1;
        if (maps.has($seen, $name)) {
            continue;
        }
        $seen[$name] = true;
        def found as list of catalog.Candidate init candidatesOf($db, $name);
        if (len($found) == 0) {
            continue;
        }
        $held = $held + 1;
        if ($held > MAX_GRAPH_READ) {
            return limited("the versions of this dependency graph reach more than " +
                convert.toString(MAX_GRAPH_READ) + " decks, more than one resolution here " +
                "may read");
        }
        for (def c in $found) {
            $entries[] = $c;
            for (def dep in $c.requires) {
                $queue[] = $dep;
            }
        }
    }
    def g as resolver.GraphResult init resolver.resolveGraph(
        catalog.Catalog{entries: $entries},
        $folded);
    if ($g.ok) {
        if (len($g.resolved) > MAX_GRAPH_DECKS) {
            return limited(tooMany(len($g.resolved)));
        }
        return GraphResult{
            ok: true,
            resolved: $g.resolved,
            missing: $g.missing,
            error: "",
            limited: false
        };
    }
    # Everything reachable is already in the catalog, so a name the resolver
    # still asks for is one the store does not hold.
    if (len($g.missing) > 0) {
        if ($held + len($g.missing) > MAX_GRAPH_DECKS) {
            return limited(tooMany($held + len($g.missing)));
        }
        def none as GraphResult init failure("no such deck in registry: " + $g.missing[0]);
        $none.missing = $g.missing;
        return $none;
    }
    return failure($g.error);
}

# tooMany is the message for a graph of `count` decks, past MAX_GRAPH_DECKS.
func tooMany(count as int) {
    return "the dependency graph reaches " + convert.toString($count) + " decks, over the " +
        "limit of " + convert.toString(MAX_GRAPH_DECKS) + " one resolution may draw in";
}
