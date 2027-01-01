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

// Writing, silent logging, and the profile registration.
(:test)
module BleLinkTests {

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

    // Chunks go out one by one, each once the last one is written.
    (:test)
    function testChunksOneByOne(logger) {
        var ble = new CountingBle(new TeslaController(new TeslaKey()));
        var char = ble.useFakeCharacteristic();
        ble.send(new [25]b); // 27 bytes with the length: two chunks
        Test.assertEqual(char.writes.size(), 1);
        Test.assertEqualMessage(char.writes[0][1][:writeType], 1, "write type"); // without response
        ble.onCharacteristicWrite(null, 0);
        Test.assertEqual(char.writes.size(), 2);
        Test.assertEqual(char.writes[0][0].size(), 20);
        Test.assertEqual(char.writes[1][0].size(), 7);
        ble.dropFakeCharacteristic();
        return true;
    }

    // What earlier versions stored and nobody reads any more is deleted, and a
    // whole attempt's log leaves nothing behind in Storage.
    (:test)
    function testNoLogInStorage(logger) {
        Application.Storage.setValue("debugLog", ["old"]);
        Application.Storage.setValue("addrLen", 16);
        var key = new TeslaKey();
        Test.assert(Application.Storage.getValue("addrLen") == null);
        Test.assertEqual(key.routingAddress().size(), 1);
        var s = SlowLinkTests.lockSent(0);
        s[0].cancel();
        Test.assert(Application.Storage.getValue("debugLog") == null);
        TeslaLog.clear();
        return true;
    }
}
