using Toybox.Test;
using Toybox.Application;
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

// The real BLE layer on a fake connection, for whole exchanges.
(:test)
class WiredBle extends CountingBle {
    hidden var mSeen = 0;

    function initialize(listener) {
        CountingBle.initialize(listener);
    }
    function connect(name) {
        useFakeCharacteristic();
        mFramer.reset("new attempt");
        mListener.onBleReady();
    }
    function disconnect() {
        dropFakeCharacteristic();
    }
    // Let the message being sent go out, and return it.
    function sentMessage() {
        var writes = mWriteChar.writes;
        while (mWriting) {
            onCharacteristicWrite(null, 0);
        }
        var framed = []b;
        for (; mSeen < writes.size(); mSeen++) {
            framed.addAll(writes[mSeen][0]);
        }
        return framed.size() == 0 ? null : framed.slice(2, null);
    }
    // The car sends `message`, of which only the first `count` chunks arrive.
    function receive(message, count) {
        var all = SlowLinkTests.chunks(message);
        for (var i = 0; i < count && i < all.size(); i++) {
            onCharacteristicChanged(null, all[i]);
        }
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

    // The address length is stored by the test: start and leave without one.
    function forgetAddressLength() {
        Application.Storage.deleteValue("addrLen");
    }

    // Nothing verifies: all four variants run, whatever goes wrong.
    (:test)
    function testAllVariantsRun(logger) {
        forgetAddressLength();
        var s = started();
        var t = s[0];
        var ble = s[1];
        t.onBleReady();                                     // H: cut-off replies
        for (var i = 1; i <= 6; i++) {
            Test.assertEqual(ble.sent.size(), i);
            t.onBleChunkSent();
            t.onBleSent();
            TeslaLog.chunk("rx", [0x00, 0x1f, 0x1a]b, null);
            t.onBleMessage([0x1a, 0x00]b);                  // the car's own message
            t.onBleTruncated(SlowLinkTests.sessionReply(ble.sent[i - 1]).slice(0, 58));
            t.onBleTruncated(SlowLinkTests.sessionReply(ble.sent[i - 1]).slice(0, 78));
            Test.assertEqualMessage(TeslaLog.lines().size(), 1, "logged during a variant");
            t.onTimer();
        }
        t.onBleReady();                                     // I: silence
        for (var i = 7; i <= 12; i++) {
            t.onBleSent();
            t.onTimer();
            t.onTimer();
        }
        t.onBleError("Could not subscribe to vehicle");     // J: an error
        t.onTimer();
        t.onBleReady();                                     // K: a cut link
        t.onBleDisconnected();
        t.onBleError("late");
        t.onTimer();

        Test.assertEqual(ble.connects, 4);
        Test.assertEqualMessage(ble.sent.size(), 13, "six handshakes per variant");
        var uuids = [];
        for (var i = 0; i < ble.sent.size(); i++) {
            var m = Pb.decode(ble.sent[i]);
            Test.assertMessage(m.hasKey(14), "only handshakes"); // session_info_request
            var uuid = TeslaCrypto.toHex(Pb.firstBytes(m, 51));
            Test.assertMessage(uuids.indexOf(uuid) < 0, "uuid used twice");
            uuids.add(uuid);
            Test.assertEqual(Pb.firstBytes(Pb.decode(Pb.firstBytes(m, 7)), 2).size(),
                i < 6 ? 1 : (i < 12 ? 2 : 16));
        }
        Test.assertEqual(ble.links.toString(),
            [[1, false, 0], [1, false, 0], [1, false, 0], [1, false, 0]].toString());
        Test.assertMessage(ble.listener == s[3], "link not given back");
        Test.assertEqual(s[2].ok, false);
        Test.assertEqualMessage(s[4].addressLength(), 1, "address length not restored");
        Test.assertEqual(new TeslaKey().addressLength(), 1);
        var l = summary(logger, 4);
        Test.assertEqual(l[1], "H address 1B: incomplete replies, 6 handshakes, 11 replies, "
            + "longest 78B, tag 0B, rx 6 chunks");
        Test.assert(l[2].find("I address 2B: no reply, 6 handshakes, 0 replies") == 0);
        Test.assert(l[3].find("J no address: Could not subscribe") == 0);
        Test.assert(l[4].find("K address 16B: disconnected, 1 handshakes") == 0);
        TeslaLog.clear();
        return true;
    }

    // Variant J gets its session from a cut-off reply: stop, and use no
    // address from then on.
    (:test)
    function testStopsWhenVerified(logger) {
        forgetAddressLength();
        var s = started();
        s[0].onBleError("Car found but no connection.");    // H
        s[0].onTimer();
        s[0].onBleError("Car found but no connection.");    // I
        s[0].onTimer();
        s[0].onBleReady();                                  // J
        s[0].onBleSent();
        Test.assert(!Pb.decode(s[1].sent[0]).hasKey(7));
        var chunk = SlowLinkTests.chunks(SlowLinkTests.sessionReply(s[1].sent[0]))[1];
        TeslaLog.chunk("rx", chunk, null);
        var held = TeslaLog.held();
        Test.assertMessage(TeslaLog.format(held[held.size() - 1], true).find(
            " rx 20B " + TeslaCrypto.toHex(chunk)) != null, "no full hex");
        s[0].onBleTruncated(SlowLinkTests.sessionReply(s[1].sent[0]).slice(0, 118));
        s[0].onTimer();
        Test.assertEqualMessage(s[1].connects, 3, "went on after success");
        Test.assert(s[1].listener == s[3]);
        Test.assertEqual(s[2].ok, true);
        Test.assertEqual(s[4].addressLength(), 0);
        Test.assertEqualMessage(new TeslaKey().addressLength(), 0, "not stored");
        Test.assertMessage(!TeslaLog.gFullRx, "full hex left on");
        var l = summary(logger, 3);
        Test.assertEqual(l[3], "J no address: SESSION VERIFIED, 1 handshakes, 1 replies, "
            + "longest 118B, tag 14B, rx 1 chunks");
        TeslaLog.clear();
        forgetAddressLength();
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
