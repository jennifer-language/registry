# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * Per-address rate limiting for the token exchange (section 11).
 *
 * `/auth/device`, `/auth/token` and `/auth/refresh` are unauthenticated and each
 * calls the identity provider, so without a limit anybody can spend the
 * registry's provider quota. They share one sliding one-minute window per
 * client address.
 *
 * `webapi`'s own limiter is not used: it keys on `web.remoteAddr`, which carries
 * the source port, so every connection would get a fresh bucket, and it ignores
 * the configured client-address header.
 * @module throttle
 */

use strings;

import "ipnet.j" as ipnet;
import "kvstore.j" as kvstore;
import "ratelimit.j" as ratelimit;

/** The window, in seconds. */
export def const WINDOW_SECONDS as int init 60;

/**
 * A limiter for `perMinute` requests per key, in this process's memory. Counters
 * expire on their own, so nothing needs reaping.
 * @param perMinute {int} requests allowed per key per minute; below 1 counts as
 *     1, since `ratelimit` refuses 0 (a caller that turns limiting off skips it)
 * @return {ratelimit.Limiter} the limiter
 */
export func limiter(perMinute as int) as ratelimit.Limiter {
    def limit as int init $perMinute;
    if ($limit < 1) {
        $limit = 1;
    }
    return ratelimit.slidingWindow(kvstore.inProcessStore(), $limit, WINDOW_SECONDS);
}

/**
 * The bucket a client address counts against. An IPv4 address is its own
 * bucket; an IPv6 address counts against its /64, the smallest block a host is
 * routinely given, so rotating through one's own addresses does not reset the
 * count. A port, as `web.remoteAddr` reports it, is dropped. Anything that does
 * not parse as an address is used as it is (a peer only: `clientAddress` never
 * returns a header value that is not an address).
 * @param client {string} the address, as `clientAddress` returns it
 * @return {string} the key
 */
export func keyOf(client as string) as string {
    def host as string init hostOf(strings.trim($client));
    try {
        def addr as ipnet.Address init ipnet.parseAddress($host);
        if (ipnet.version($addr) == 4) {
            return ipnet.toString($addr);
        }
        return ipnet.networkString(ipnet.parse(ipnet.toString($addr) + "/64"));
    } catch (err) {
        return $host;
    }
}

/**
 * The trusted-proxy ranges, read once at boot (`config.Config.trustedProxies`,
 * already checked by `config.problem`).
 * @param ranges {list of string} CIDR ranges
 * @return {list of ipnet.Network} the networks
 * @throws {Error} kind "ipnet" for a range that does not parse
 */
export func networks(ranges as list of string) as list of ipnet.Network {
    def out as list of ipnet.Network init [];
    for (def r in $ranges) {
        $out[] = ipnet.parse($r);
    }
    return $out;
}

/**
 * Whether a connection peer is one whose client-address header (and `CF-Ray`)
 * may be believed: an address inside one of the configured trusted-proxy
 * ranges. Nothing else is, a loopback or private peer included: under
 * rootless Docker or a shared network every client can arrive from one. A
 * peer that does not parse is not trusted.
 * @param peer {string} the address, as `web.remoteAddr` reports it
 * @param proxies {list of ipnet.Network} the trusted ranges (`networks`)
 * @return {bool} true for a peer inside a trusted range
 */
export func isTrustedPeer(peer as string, proxies as list of ipnet.Network) as bool {
    if (len($proxies) == 0) {
        return false;
    }
    try {
        def addr as ipnet.Address init ipnet.parseAddress(hostOf(strings.trim($peer)));
        for (def net in $proxies) {
            if (ipnet.contains($net, $addr)) {
                return true;
            }
        }
        return false;
    } catch (err) {
        return false;
    }
}

/**
 * The client address a request counts and is logged under (`clientAddress`),
 * and the header value it ignored, if any.
 * @field address {string} the client address: the header's, or the peer
 * @field ignored {string} a header value from a trusted proxy that is not an
 *     address, which the caller logs at debug; "" otherwise
 */
export def struct Client {
    address as string,
    ignored as string
};

/**
 * Who a request is from. The configured header counts only from a trusted
 * proxy (`isTrustedPeer`), and only when its value is an IP address: its last
 * comma-separated entry, the one the nearest proxy wrote. Anything else is the
 * connection's peer, so a value that is not an address can never become a
 * budget of its own (rotating junk values escaped every budget).
 * @param headerValue {string} the configured header's value ("" when absent or
 *     none is configured)
 * @param peer {string} the connection's peer, as `web.remoteAddr` reports it
 * @param proxies {list of ipnet.Network} the trusted ranges
 * @return {Client} the address, and what was ignored
 */
export func clientAddress(
    headerValue as string,
    peer as string,
    proxies as list of ipnet.Network) as Client {
    def out as Client init Client{address: $peer, ignored: ""};
    def raw as string init strings.trim($headerValue);
    if ($raw == "" or not isTrustedPeer($peer, $proxies)) {
        return $out;
    }
    def parts as list of string init strings.split($raw, ",");
    def last as string init strings.trim($parts[len($parts) - 1]);
    try {
        ipnet.parseAddress($last);
        $out.address = $last;
    } catch (err) {
        $out.ignored = $raw;
    }
    return $out;
}

# hostOf strips a port: `[v6]:port` and `v4:port` lose it, a bare IPv6 address
# (more than one colon, no brackets) is left whole.
func hostOf(s as string) {
    if (strings.startsWith($s, "[")) {
        def close as int init strings.indexOf($s, "]");
        if ($close > 0) {
            return $s[1..$close];
        }
        return $s;
    }
    def colon as int init strings.indexOf($s, ":");
    if ($colon >= 0 and strings.lastIndexOf($s, ":") == $colon) {
        return $s[..$colon];
    }
    return $s;
}
