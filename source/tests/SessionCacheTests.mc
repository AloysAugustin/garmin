using Toybox.Test;
using Toybox.Application;
using Toybox.Time;
using Toybox.Lang;

// Notes what is in storage at the moment a message is sent.
(:test)
class SpyBle extends FakeBle {
    var storedCounters = [];

    function initialize() {
        FakeBle.initialize();
    }
    function send(message) {
        storedCounters.add(SessionCacheTests.storedInt(106));
        FakeBle.send(message);
    }
}

// The session kept in Storage between commands.
(:test)
module SessionCacheTests {

    const FIRST_COUNTER = 8; // the fake car's session info says 7
    const SESSION_FAULTS = [5, 6, 15, 17, 20, 3, 12];

    function stored() {
        return Application.Storage.getValue("session");
    }

    // A 32-bit number in the stored session: 106 counter, 110 clock offset.
    function storedInt(at) {
        var b = stored();
        if (b == null) {
            return null;
        }
        return ((b[at] & 0xff) << 24) | ((b[at + 1] & 0xff) << 16)
            | ((b[at + 2] & 0xff) << 8) | (b[at + 3] & 0xff);
    }

    function storeInt(at, n) {
        var b = stored();
        for (var i = 0; i < 4; i++) {
            b[at + i] = (n >> (24 - 8 * i)) & 0xff;
        }
        Application.Storage.setValue("session", b);
    }

    // The app just started: everything is new except Storage. Lock is
    // connected, and has sent its first message: [controller, ble, sink, key].
    function startedApp(vin) {
        var key = new TeslaKey();
        var priv = TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV));
        key.setTestIdentity(priv, vin, null);
        var c = new TeslaController(key);
        var ble = new SpyBle();
        var sink = new FakeSink();
        c.setTestBle(ble);
        c.setSink(sink);
        c.start(TeslaController.INTENT_LOCK);
        key.setTestIdentity(priv, vin, TeslaCrypto.fromHex(CryptoTests.ROUTING_ADDR));
        c.onBleReady();
        c.onBleSent();
        return [c, ble, sink, key];
    }

    // Start with a session in storage, from a Lock that worked.
    function afterLock() {
        Application.Storage.deleteValue("session");
        var s = SlowLinkTests.lockSent(0);
        s[0].onBleSent();
        s[0].onBleMessage(ok());
        Test.assertEqual(s[2].msg, "Lock OK");
        s[0].flushLog();
        Test.assertMessage(stored() != null, "session not stored");
    }

    // The app dies: only its timers stop, and Storage stays as it is.
    function crash(s) {
        var b = stored();
        s[0].cancel();
        Application.Storage.setValue("session", b);
    }

    function ok() {
        return SlowLinkTests.reply(Pb.fieldBytes(10, []b));
    }

    function isCommand(message) {
        return Pb.decode(message).hasKey(10);
    }

    function counterOf(command) {
        var sig = Pb.decode(Pb.firstBytes(Pb.decode(command), 13));
        return Pb.firstInt(Pb.decode(Pb.firstBytes(sig, 8)), 2).toNumber();
    }

    function log(s) {
        s[0].flushLog();
        return TeslaLog.lines().toString();
    }

    // After a restart the next commands need no handshake, and each has the
    // next counter.
    (:test)
    function testReuseAfterRestart(logger) {
        TeslaLog.clear();
        afterLock();
        for (var i = 1; i <= 3; i++) {
            var s = startedApp(CryptoTests.VIN);
            Test.assertEqual(s[1].sent.size(), 1);
            Test.assertMessage(isCommand(s[1].sent[0]), "not a command");
            Test.assertEqual(counterOf(s[1].sent[0]), FIRST_COUNTER + i);
            SlowLinkTests.assertNear(SlowLinkTests.expiresAt(s[1].sent[0]),
                SlowLinkTests.CLOCK + TeslaKey.COMMAND_TTL, "expiry");
            s[0].onBleMessage(ok());
            Test.assertEqual(s[2].msg, "Lock OK");
            var all = log(s);
            Test.assertMessage(all.find("s, cached session") != null, all);
            Test.assertMessage(all.find("total ") != null, all);
            Test.assertMessage(all.find(CryptoTests.SHARED_K.toLower().substring(0, 8)) == null, "key logged");
        }
        TeslaLog.clear();
        return true;
    }

    // The signature made with the restored session is the one the car expects.
    (:test)
    function testRestoredSessionSignsCorrectly(logger) {
        afterLock();
        var s = startedApp(CryptoTests.VIN);
        var m = Pb.decode(s[1].sent[0]);
        var sig = Pb.decode(Pb.firstBytes(Pb.decode(Pb.firstBytes(m, 13)), 8));
        var metadata = TeslaCrypto.commandMetadata(TeslaCrypto.SIGNATURE_TYPE_HMAC_PERSONALIZED, 2,
            TeslaCrypto.strBytes(CryptoTests.VIN), TeslaCrypto.fromHex(CryptoTests.EPOCH),
            Pb.firstInt(sig, 3).toNumber(), Pb.firstInt(sig, 2).toNumber(), 0);
        Test.assertEqual(TeslaCrypto.toHex(Pb.firstBytes(sig, 4)), TeslaCrypto.toHex(
            TeslaCrypto.commandTag(TeslaCrypto.fromHex(CryptoTests.SHARED_K), metadata, Pb.firstBytes(m, 10))));
        s[0].cancel();
        return true;
    }

    // The clock is kept relative to Time.now(), which survives a restart of
    // the watch, and does not drift however often the session is used.
    (:test)
    function testClock(logger) {
        afterLock();
        var offset = storedInt(110);
        SlowLinkTests.assertNear(Time.now().value() + offset, SlowLinkTests.CLOCK, "offset");
        for (var i = 0; i < 5; i++) {
            var s = startedApp(CryptoTests.VIN);
            s[0].onBleMessage(ok());
            s[0].flushLog();
            Test.assertEqualMessage(storedInt(110), offset, "offset drifts");
        }
        storeInt(110, offset + 3600); // as if an hour had passed
        var s = startedApp(CryptoTests.VIN);
        SlowLinkTests.assertNear(SlowLinkTests.expiresAt(s[1].sent[0]),
            SlowLinkTests.CLOCK + 3600 + TeslaKey.COMMAND_TTL, "expiry");
        s[0].cancel();
        return true;
    }

    // The counter of a command is in storage when it is sent, so a crash right
    // after can't lead to using it twice.
    (:test)
    function testCounterSavedBeforeSending(logger) {
        afterLock();
        for (var i = 1; i <= 3; i++) {
            var s = startedApp(CryptoTests.VIN);
            crash(s);
            Test.assertEqual(counterOf(s[1].sent[0]), FIRST_COUNTER + i);
            Test.assertEqualMessage(s[1].storedCounters[0], FIRST_COUNTER + i, "saved too late");
        }
        // A resend (the car is busy) has a new one, saved first as well.
        var s = startedApp(CryptoTests.VIN);
        s[0].onBleMessage(SlowLinkTests.faultReply(TeslaController.FAULT_BUSY));
        s[0].onRetryTimer();
        Test.assertEqual(counterOf(s[1].sent[1]), FIRST_COUNTER + 5);
        Test.assertEqual(s[1].storedCounters[1], FIRST_COUNTER + 5);
        s[0].cancel();
        return true;
    }

    // The car refuses the stored session: new handshake, one resend.
    (:test)
    function testExpiredSession(logger) {
        for (var i = 0; i < SESSION_FAULTS.size(); i++) {
            TeslaLog.clear();
            afterLock();
            var s = startedApp(CryptoTests.VIN);
            s[0].onBleMessage(SlowLinkTests.faultReply(SESSION_FAULTS[i]));
            Test.assertEqual(s[1].sent.size(), 2);
            Test.assertMessage(Pb.decode(s[1].sent[1]).hasKey(14), "no handshake, fault " + SESSION_FAULTS[i]);
            Test.assertMessage(s[1].storedCounters[1] == null, "stale session kept");
            s[0].onBleSent();
            s[0].onBleMessage(SlowLinkTests.sessionReply(s[1].sent[1]));
            Test.assertEqual(s[1].sent.size(), 3);
            Test.assertMessage(isCommand(s[1].sent[2]), "not sent again");
            s[0].onBleSent();
            if (i % 2 == 0) {
                s[0].onBleMessage(ok());
                Test.assertEqual(s[2].msg, "Lock OK");
                Test.assertMessage(stored() != null, "new session not stored");
                Test.assertMessage(log(s).find("s, cached session refused") != null, log(s));
            } else {
                // Refused again: that was the one resend.
                s[0].onBleMessage(SlowLinkTests.faultReply(SESSION_FAULTS[i]));
                Test.assertEqualMessage(s[1].sent.size(), 3, "sent more than once again");
                Test.assertEqual(s[2].ok, false);
                Test.assert(stored() == null);
            }
            s[0].flushLog();
        }
        TeslaLog.clear();
        return true;
    }

    // No answer, one that fails verification, one that is cut off, or a lost
    // connection: never sent again, and the next command starts with a
    // handshake.
    (:test)
    function testNoResendWithoutClearAnswer(logger) {
        var gcm = Pb.fieldBytes(1, new [12]b);
        gcm.addAll(Pb.fieldVarint(2, 1));
        gcm.addAll(Pb.fieldBytes(3, new [16]b));
        var forged = Pb.fieldBytes(10, [1, 2, 3]b);
        forged.addAll(Pb.fieldBytes(13, Pb.fieldBytes(9, gcm)));
        for (var i = 0; i < 6; i++) {
            afterLock();
            var s = startedApp(CryptoTests.VIN);
            if (i == 1) {
                s[0].onBleMessage(SlowLinkTests.reply(forged));
            } else if (i == 2) {
                s[0].onBleTruncated(SlowLinkTests.reply(Pb.fieldBytes(10, []b)));
            } else if (i == 3) {
                // Cut off, but a session fault or "busy" can be read in it.
                s[0].onBleTruncated(SlowLinkTests.faultReply(TeslaController.FAULT_TIME_EXPIRED));
            } else if (i == 4) {
                s[0].onBleTruncated(SlowLinkTests.faultReply(TeslaController.FAULT_BUSY));
            }
            Test.assertMessage(s[2].ok == null, "ended early, case " + i);
            if (i == 5) {
                s[0].onBleDisconnected();
            } else {
                s[0].onReplyTimeout();
            }
            s[0].onRetryTimer();
            s[0].onReplyTimeout();
            s[0].flushLog();
            Test.assertEqual(s[2].ok, false);
            Test.assertMessage(s[2].msg.find("Lock may have worked") != null, s[2].msg);
            Test.assertMessage(stored() == null, "session kept, case " + i);
            Test.assertEqualMessage(s[1].sent.size(), 1, "sent again, case " + i);
            s = startedApp(CryptoTests.VIN);
            Test.assertMessage(Pb.decode(s[1].sent[0]).hasKey(14), "no handshake next time");
            s[0].cancel();
        }
        // BACK while waiting for the answer.
        afterLock();
        startedApp(CryptoTests.VIN)[0].cancel();
        Test.assert(stored() == null);
        return true;
    }

    // "A door is open" is a clear answer to a valid command: session kept.
    (:test)
    function testRefusalKeepsSession(logger) {
        afterLock();
        var s = startedApp(CryptoTests.VIN);
        s[0].onBleMessage(SlowLinkTests.reply(Pb.fieldBytes(10,
            Pb.fieldBytes(46, Pb.fieldVarint(1, TeslaController.GENERIC_CLOSURES_OPEN)))));
        s[0].flushLog();
        Test.assertEqual(s[2].msg, "A door or trunk is open.");
        Test.assertEqual(storedInt(106), FIRST_COUNTER + 1);
        return true;
    }

    (:test)
    function testOtherVinOrKey(logger) {
        // Another VIN, set while the app was closed.
        afterLock();
        var s = startedApp("5YJ3E1EA7KF000000");
        Test.assertMessage(Pb.decode(s[1].sent[0]).hasKey(14), "session of another car used");
        Test.assert(stored() == null);
        s[0].cancel();

        // Another key of ours.
        afterLock();
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.generatePrivateKey(), CryptoTests.VIN, [1]b);
        Test.assertMessage(!key.restoreSession(), "session of another key used");
        Test.assert(stored() == null);

        // Changed while the app runs.
        afterLock();
        key = new TeslaKey();
        key.setVin("5YJ3E1EA7KF000000");
        Test.assert(stored() == null);
        Application.Storage.deleteValue("vin");

        // Damaged or from another version: not used.
        afterLock();
        var b = stored();
        b[0] = 9;
        Application.Storage.setValue("session", b);
        key.setTestIdentity(TeslaCrypto.reverseBytes(TeslaCrypto.fromHex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, [1]b);
        Test.assert(!key.restoreSession());
        Application.Storage.setValue("session", b.slice(0, 50));
        Test.assert(!key.restoreSession());
        Test.assert(stored() == null);
        return true;
    }
}
