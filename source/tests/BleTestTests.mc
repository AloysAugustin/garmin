using Toybox.Test;
using Toybox.System;
using Toybox.Lang;

// The real BLE layer without a radio: counts profile registrations instead of
// making them, and can write to a fake characteristic.
(:test)
class CountingBle extends TeslaBleManager {
    var registrations = 0;

    function initialize(listener) {
        TeslaBleManager.initialize(listener);
    }
    hidden function registerProfile() {
        registrations++;
    }
    function useFakeCharacteristic() {
        mDevice = "device";
        mWriteChar = new FakeCharacteristic();
        return mWriteChar;
    }
    function dropFakeCharacteristic() {
        mDevice = null;
        mWriteChar = null;
    }
}

(:test)
class FakeCharacteristic {
    var writes = [];

    function initialize() {
    }
    function requestWrite(value, options) {
        writes.add([value, options]);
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

    // [test, ble, sink, controller, key], started.
    function started() {
        TeslaLog.clear();
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, null);
        var c = new TeslaController(key);
        var ble = new FakeBle();
        var sink = new FakeSink();
        c.setTestBle(ble);
        var t = new TeslaBleTest(key, c);
        t.setSink(sink);
        t.start();
        Test.assert(ble.listener == t);
        return [t, ble, sink, c, key];
    }

    function summary(logger, count) {
        var l = TeslaLog.lines();
        var s = l.slice(l.size() - count - 1, null);
        for (var i = 0; i < s.size(); i++) {
            logger.debug(s[i]);
        }
        Test.assert(s[0].find("== BLE test summary") == 0);
        return s;
    }

    // Nothing verifies: all three variants run, whatever goes wrong.
    (:test)
    function testAllVariantsRun(logger) {
        var s = started();
        var t = s[0];
        var ble = s[1];
        t.onBleReady();                                     // E: silence
        t.onBleChunkSent();
        t.onBleSent();
        TeslaLog.chunk("rx", [0x00, 0x1f, 0x1a]b, null);
        TeslaLog.chunk("rx", [0x00, 0x9c, 0x32]b, null);
        t.onBleMessage([0x1a, 0x00]b);                      // the car's own message
        Test.assertEqualMessage(TeslaLog.lines().size(), 1, "logged during a variant");
        t.onTimer();
        t.onTimer();                                        // F: an error
        t.onBleError("Could not subscribe to vehicle");
        t.onTimer();                                        // G: a cut link
        t.onBleReady();
        t.onBleDisconnected();
        t.onBleError("late");
        t.onTimer();

        Test.assertEqual(ble.connects, 3);
        Test.assertEqualMessage(ble.sent.size(), 2, "only handshakes");
        for (var i = 0; i < ble.sent.size(); i++) {
            Test.assert(Pb.decode(ble.sent[i]).hasKey(14)); // session_info_request
        }
        Test.assertEqual(ble.links.toString(), [[1, false, 0], [1, false, 100], [3, false, 0]].toString());
        Test.assertMessage(ble.listener == s[3], "link not given back");
        Test.assertEqual(s[2].ok, true);
        var l = summary(logger, 3);
        Test.assert(l[1].find("E cccd 1, no gap: no session info") == 0);
        Test.assert(l[1].find("rx 2 chunks, heads 1 reply 1 car") != null);
        Test.assert(l[2].find("F cccd 1, 100 ms gaps: Could not subscribe") == 0);
        Test.assert(l[3].find("G cccd 3, no gap: disconnected") == 0);
        TeslaLog.clear();
        return true;
    }

    (:test)
    function testStopsWhenVerified(logger) {
        var s = started();
        s[0].onBleError("Car found but no connection.");    // E
        s[0].onTimer();                                     // F
        s[4].setTestIdentity(TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, TeslaCrypto.fromHex(CryptoTests.ROUTING_ADDR));
        s[0].onBleReady();
        s[0].onBleSent();
        s[0].onBleMessage(SlowLinkTests.sessionReply(s[1].sent[0]));
        s[0].onTimer();
        Test.assertEqualMessage(s[1].connects, 2, "went on after success");
        Test.assert(s[1].listener == s[3]);
        Test.assertEqual(s[2].ok, true);
        var l = summary(logger, 2);
        Test.assert(l[2].find("F cccd 1, 100 ms gaps: SESSION VERIFIED") == 0);
        TeslaLog.clear();
        return true;
    }

    // Chunks go out one by one, with the configured pause in between.
    (:test)
    function testChunkGap(logger) {
        var gaps = [0, 100];
        for (var g = 0; g < 2; g++) {
            var ble = new CountingBle(new TeslaController(new TeslaKey()));
            var char = ble.useFakeCharacteristic();
            ble.setLink(TeslaBleManager.CCCD_NOTIFY, false, gaps[g]);
            ble.send(new [25]b); // 27 bytes with the length: two chunks
            Test.assertEqual(char.writes.size(), 1);
            Test.assertEqualMessage(char.writes[0][1][:writeType], 1, "write type"); // without response
            ble.onCharacteristicWrite(null, 0);
            Test.assertEqual(char.writes.size(), gaps[g] == 0 ? 2 : 1);
            if (gaps[g] > 0) {
                ble.onWriteGap();
            }
            Test.assertEqual(char.writes.size(), 2);
            Test.assertEqual(char.writes[0][0].size(), 20);
            Test.assertEqual(char.writes[1][0].size(), 7);
            ble.dropFakeCharacteristic();
        }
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
