using Toybox.Test;
using Toybox.System;

// Reply filtering and clock dating in TeslaKey.
(:test)
module KeyTests {

    function key() {
        var k = new TeslaKey();
        k.setTestIdentity(TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, TeslaCrypto.fromHex(CryptoTests.ROUTING_ADDR));
        return k;
    }

    // Like Tesla's dispatcher: only messages to our routing address count.
    (:test)
    function testIsForUs(logger) {
        var k = key();
        var ours = { :toAddress => TeslaCrypto.fromHex(CryptoTests.ROUTING_ADDR) };
        var other = { :toAddress => TeslaCrypto.fromHex("00112233445566778899aabbccddeeff") };
        Test.assertMessage(k.isForUs(ours), "reply to our address rejected");
        Test.assertMessage(!k.isForUs(other), "reply to another address accepted");
        Test.assertMessage(!k.isForUs({}), "message without an address accepted");
        // A real reply from the vectors, parsed.
        var r = TeslaProto.parseRoutable(TeslaCrypto.fromHex(TeslaGcmVectors.REPLY_REFUSED));
        Test.assertMessage(k.isForUs(r), "vector reply rejected");
        return true;
    }

    (:test)
    function testBackdateClock(logger) {
        var k = key();
        var domain = TeslaProto.DOMAIN_VEHICLE_SECURITY;
        var sess = k.setTestSession(domain, TeslaCrypto.fromHex(CryptoTests.SHARED_K),
            TeslaCrypto.fromHex(CryptoTests.EPOCH), 1, 100);
        var t = sess[:timerMs];
        Test.assertEqual(k.backdateClock(domain, t - 4000), 4000);
        Test.assertEqual(sess[:timerMs], t - 4000);
        // A reply that took 45 s; capped at 60 s; never moves forward; no start time: no change.
        sess[:timerMs] = t;
        Test.assertEqual(k.backdateClock(domain, t - 45000), 45000);
        sess[:timerMs] = t;
        Test.assertEqual(k.backdateClock(domain, t - 90000), 60000);
        sess[:timerMs] = t;
        Test.assertEqual(k.backdateClock(domain, t + 500), 0);
        Test.assertEqual(k.backdateClock(domain, null), 0);
        Test.assertEqual(sess[:timerMs], t);
        return true;
    }
}
