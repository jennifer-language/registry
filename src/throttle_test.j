# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for throttle.j. Run with:
#
#     jennifer test src/throttle_test.j

use testing;

func testAPortDoesNotMakeANewBucket() {
    testing.assertEqual(keyOf("203.0.113.7:51234"), "203.0.113.7");
    testing.assertEqual(keyOf("203.0.113.7:51235"), "203.0.113.7");
    testing.assertEqual(keyOf("203.0.113.7"), "203.0.113.7");
}

func testAnIPv6ClientCountsAgainstItsSlash64() {
    testing.assertEqual(keyOf("[2001:db8:1:2::1]:443"), "2001:db8:1:2::/64");
    testing.assertEqual(keyOf("2001:db8:1:2:ffff::9"), "2001:db8:1:2::/64");
    testing.assertEqual(keyOf("2001:db8:1:3::1"), "2001:db8:1:3::/64");
}

func testAMappedIPv4AddressIsTheIPv4Bucket() {
    testing.assertEqual(keyOf("[::ffff:203.0.113.7]:80"), "203.0.113.7");
}

func testSomethingThatIsNotAnAddressIsUsedAsItIs() {
    testing.assertEqual(keyOf(" unix-socket "), "unix-socket");
    testing.assertEqual(keyOf(""), "");
}

func testTheLimiterRefusesPastTheLimitPerKey() {
    def lim as ratelimit.Limiter init limiter(2);
    testing.assertTrue(ratelimit.check($lim, "a").allowed);
    testing.assertTrue(ratelimit.check($lim, "a").allowed);
    def third as ratelimit.Result init ratelimit.check($lim, "a");
    testing.assertFalse($third.allowed);
    testing.assertTrue($third.retryAfter > 0);
    testing.assertTrue(ratelimit.check($lim, "b").allowed);
}

func testALimitOfZeroStillBuildsALimiter() {
    testing.assertEqual(limiter(0).limit, 1);
}

func testOnlyAConfiguredProxyMayNameTheClient() {
    # M1: loopback and private peers are not trusted by themselves (rootless
    # Docker makes every peer look private); only the configured ranges are
    def none as list of ipnet.Network init [];
    testing.assertFalse(isTrustedPeer("127.0.0.1:40000", $none));
    testing.assertFalse(isTrustedPeer("10.1.2.3:5", $none));
    def proxies as list of ipnet.Network init networks(["10.0.0.0/8", "2001:db8::/32"]);
    testing.assertTrue(isTrustedPeer("10.1.2.3:5", $proxies));
    testing.assertTrue(isTrustedPeer("[2001:db8::1]:443", $proxies));
    testing.assertFalse(isTrustedPeer("127.0.0.1:40000", $proxies));
    testing.assertFalse(isTrustedPeer("192.168.1.1:5", $proxies));
    testing.assertFalse(isTrustedPeer("203.0.113.7:51234", $proxies));
    testing.assertFalse(isTrustedPeer("unix-socket", $proxies));
    testing.assertFalse(isTrustedPeer("", $proxies));
}

func testAHeaderThatIsNotAnAddressIsIgnored() {
    # M1: a junk value became its own bucket, so rotating it escaped every budget
    def proxies as list of ipnet.Network init networks(["10.0.0.0/8"]);
    def peer as string init "10.0.0.5:4000";
    testing.assertEqual(clientAddress("203.0.113.7", $peer, $proxies).address, "203.0.113.7");
    testing.assertEqual(
        clientAddress("198.51.100.1, 203.0.113.7", $peer, $proxies).address,
        "203.0.113.7");
    for (def junk in ["junk-1", "x", "203.0.113.7 evil", "203.0.113.999"]) {
        def c as Client init clientAddress($junk, $peer, $proxies);
        testing.assertEqual($c.address, $peer);
        testing.assertEqual($c.ignored, $junk);
        testing.assertEqual(keyOf($c.address), "10.0.0.5");
    }
    # from a peer outside the ranges the header is not read at all
    def direct as Client init clientAddress("203.0.113.7", "198.51.100.9:1", $proxies);
    testing.assertEqual($direct.address, "198.51.100.9:1");
    testing.assertEqual($direct.ignored, "");
    testing.assertEqual(clientAddress("", $peer, $proxies).address, $peer);
}
