using Toybox.Test;
using Toybox.System;
using Toybox.Lang;

// Counts profile registrations instead of making them.
(:test)
class CountingBle extends TeslaBleManager {
    var registrations = 0;

    function initialize(listener) {
        TeslaBleManager.initialize(listener);
    }
    hidden function registerProfile() {
        registrations++;
    }
}

// The "BLE test" menu item (TeslaBleTest), silent logging, and the profile
// registration.
(:test)
module BleTestTests {

    (:test)
    function testProfileRegisteredOnce(logger) {
        var c = new TeslaController(new TeslaKey());
        var ble = new CountingBle(c);
        ble.setup();
        ble.connect("S0000000000000000C"); // while the registration is pending
        Test.assertEqualMessage(ble.registrations, 1, "registered again while pending");
        ble.onProfileRegister(null, 0);
        ble.disconnect();
        ble.connect("S0000000000000000C");
        ble.disconnect();
        Test.assertEqualMessage(ble.registrations, 1, "registered again when done");

        // A failed registration is tried again.
        ble = new CountingBle(c);
        ble.setup();
        ble.onProfileRegister(null, 1);
        ble.connect("S0000000000000000C");
        Test.assertEqual(ble.registrations, 2);
        ble.disconnect();
        return true;
    }

    (:test)
    function testSilentLog(logger) {
        TeslaLog.clear();
        TeslaLog.begin("held");
        TeslaLog.hold();
        TeslaLog.add("conn state 1");
        TeslaLog.chunk("rx", [0x00, 0x9c, 0x32, 0x12]b, null);
        TeslaLog.chunk("w", [0x01, 0x02]b, "2310ms, 4 left");
        TeslaLog.message("tx", Pb.fieldVarint(6, 1));
        Test.assertEqualMessage(TeslaLog.lines().size(), 1, "written while holding");
        Test.assertEqual(TeslaLog.held().size(), 4);
        TeslaLog.release();
        var l = TeslaLog.lines();
        Test.assertEqual(l.size(), 5);
        Test.assertMessage(l[1].find("conn state 1") != null, l[1]);
        Test.assertMessage(l[2].find(" rx 4B 009c32") != null, l[2]);
        Test.assertMessage(l[3].find(" w 2B 0102 2310ms, 4 left") != null, l[3]);
        Test.assertMessage(l[4].find(" tx 2B [6]") != null, l[4]);
        TeslaLog.add("after");
        Test.assertEqual(TeslaLog.lines().size(), 6);
        TeslaLog.clear();
        return true;
    }

    // All four variants: a good handshake, an error, silence, a cut link.
    (:test)
    function testAllVariantsRun(logger) {
        TeslaLog.clear();
        var key = new TeslaKey();
        var priv = TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV));
        var routing = TeslaCrypto.fromHex(CryptoTests.ROUTING_ADDR);
        key.setTestIdentity(priv, CryptoTests.VIN, null);
        var c = new TeslaController(key);
        var ble = new FakeBle();
        var sink = new FakeSink();
        c.setTestBle(ble);
        var t = new TeslaBleTest(key, c);
        t.setSink(sink);

        t.start();                                          // A
        Test.assert(ble.listener == t);
        key.setTestIdentity(priv, CryptoTests.VIN, routing);
        t.onBleReady();
        t.onBleChunkSent();
        t.onBleSent();
        TeslaLog.chunk("rx", [0x00, 0x1f, 0x1a]b, null);
        TeslaLog.chunk("rx", [0x00, 0x9c, 0x32]b, null);
        t.onBleMessage([0x1a, 0x00]b);                      // the car's own message
        Test.assertEqualMessage(TeslaLog.lines().size(), 1, "logged during a variant");
        t.onBleMessage(SlowLinkTests.sessionReply(ble.sent[0]));
        t.onTimer();                                        // B
        t.onBleError("Could not subscribe to vehicle");
        t.onTimer();                                        // C
        t.onBleReady();
        t.onBleSent();
        t.onTimer();
        t.onTimer();                                        // D
        t.onBleReady();
        t.onBleDisconnected();
        t.onBleError("late");
        t.onTimer();

        Test.assertEqual(ble.connects, 4);
        Test.assertEqualMessage(ble.sent.size(), 3, "only handshakes");
        for (var i = 0; i < ble.sent.size(); i++) {
            Test.assert(Pb.decode(ble.sent[i]).hasKey(14)); // session_info_request
        }
        var want = [[2, true], [1, true], [3, true], [2, false], [2, true]];
        Test.assertEqual(ble.links.size(), 5);
        for (var i = 0; i < 5; i++) {
            Test.assertEqual(ble.links[i][0], want[i][0]);
            Test.assertEqual(ble.links[i][1], want[i][1]);
        }
        Test.assertMessage(ble.listener == c, "link not given back");
        Test.assertEqual(sink.ok, true);

        var l = TeslaLog.lines();
        var s = l.slice(l.size() - 5, null);
        for (var i = 0; i < 5; i++) {
            logger.debug(s[i]);
        }
        Test.assert(s[0].find("== BLE test summary") == 0);
        Test.assert(s[1].find("A cccd 2, write with response: SESSION VERIFIED") == 0);
        Test.assert(s[1].find("rx 2 chunks, heads 1 reply 1 car") != null);
        Test.assert(s[2].find("B cccd 1, write with response: Could not subscribe") == 0);
        Test.assert(s[3].find("C cccd 3, write with response: no session info") == 0);
        Test.assert(s[4].find("D cccd 2, write without response: disconnected") == 0);
        TeslaLog.clear();
        return true;
    }

    // BACK in the middle: what was logged is written, the link is given back.
    (:test)
    function testCancel(logger) {
        TeslaLog.clear();
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, null);
        var c = new TeslaController(key);
        var ble = new FakeBle();
        c.setTestBle(ble);
        var t = new TeslaBleTest(key, c);
        t.start();
        TeslaLog.add("conn state 1");
        t.cancel();
        Test.assert(ble.listener == c);
        Test.assertEqual(TeslaLog.held().size(), 0);
        var l = TeslaLog.lines();
        Test.assertMessage(l[1].find("conn state 1") != null, l[1]);
        Test.assertMessage(l[l.size() - 1].find("cancelled") != null, l[l.size() - 1]);
        t.cancel(); // again, e.g. leaving the finished screen: nothing happens
        Test.assertEqual(TeslaLog.lines().size(), l.size());
        TeslaLog.clear();
        return true;
    }
}
