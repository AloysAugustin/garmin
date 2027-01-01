using Toybox.Test;
using Toybox.Application;
using Toybox.System;
using Toybox.Lang;

// Notes how long the controller waits for the next chunk.
(:test)
class TimedController extends TeslaController {
    var waits = [];

    function initialize(key) {
        TeslaController.initialize(key);
    }
    hidden function armReplyTimerFor(ms) {
        TeslaController.armReplyTimerFor(ms);
        waits.add(ms);
    }
    function lastWait() {
        return waits[waits.size() - 1];
    }
}

// Replies whose end never arrives: on a real Instinct 2 often only 3-6 of the
// 9 chunks of the session info reply do.
(:test)
module TruncatedTests {

    const VCSEC = 2;

    function hex(s) {
        return TeslaCrypto.fromHex(s);
    }

    // A key with the given routing address, and the car's answer to its
    // handshake: [key, reply].
    function answered(address) {
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.reverseBytes(hex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, address);
        return [key, SlowLinkTests.sessionReply(key.buildHandshake(VCSEC))];
    }

    // What the first `size` bytes of a reply do to the key's session.
    function apply(key, reply, size) {
        return key.applySessionInfo(VCSEC, TeslaProto.parseTruncated(reply.slice(0, size)));
    }

    // Something the car sends on its own: 41 bytes, to a domain.
    function broadcast() {
        var msg = new [41]b;
        msg[0] = 0x32;
        msg[1] = 0x02;
        msg[2] = 0x08;
        msg[4] = 0x3a;
        msg[5] = 0x23;
        return msg;
    }

    // The layout measured at the car: where the tag starts in the framed
    // message, and how much of it is in the first 6 chunks.
    (:test)
    function testReplyLayout(logger) {
        var want = [[16, 177, 0], [2, 163, 6], [1, 162, 7], [0, 157, 12]];
        for (var i = 0; i < want.size(); i++) {
            var address = hex(CryptoTests.ROUTING_ADDR).slice(0, want[i][0]);
            var reply = answered(address)[1];
            Test.assertEqual(reply.size(), want[i][1]);
            var r = TeslaProto.parseTruncated(reply.slice(0, 118));
            // With 16 bytes not even the session info is complete.
            Test.assertEqual(r.hasKey(:sessionInfo), want[i][0] < 16);
            Test.assertEqual(r.hasKey(:sessionInfoTag) ? r[:sessionInfoTag].size() : 0, want[i][2]);
        }
        return true;
    }

    // Cut at every possible place: accepted only with the whole session info
    // and at least 6 bytes of the tag.
    (:test)
    function testEveryCut(logger) {
        var reply = answered([0x5a]b)[1];
        for (var size = 0; size <= reply.size(); size++) {
            var a = answered([0x5a]b);
            var ok = apply(a[0], a[1], size) == TeslaKey.SESSION_OK;
            Test.assertEqualMessage(ok, size >= 111 + 6, "cut at " + size);
            Test.assertEqual(a[0].hasSession(VCSEC), ok);
        }
        return true;
    }

    (:test)
    function testWrongTag(logger) {
        for (var i = 0; i < 7; i++) { // each of the 7 tag bytes that arrive
            var a = answered([0x5a]b);
            a[1][111 + i] = a[1][111 + i] ^ 0x01;
            Test.assertEqualMessage(apply(a[0], a[1], 118), TeslaKey.SESSION_INVALID, "tag byte " + i);
        }
        // Each part of the session info is covered by the tag: counter, public
        // key, epoch, clock.
        var at = [12, 50, 90, 101];
        for (var i = 0; i < at.size(); i++) {
            var a = answered([0x5a]b);
            a[1][at[i]] = a[1][at[i]] ^ 0x01;
            Test.assertEqualMessage(apply(a[0], a[1], 118), TeslaKey.SESSION_INVALID, "byte " + at[i]);
        }
        // Valid, but for a request we did not make.
        var a = answered([0x5a]b);
        var b = answered([0x5a]b);
        Test.assertEqual(apply(a[0], b[1], 118), TeslaKey.SESSION_INVALID);
        Test.assertEqual(apply(a[0], a[1], 118), TeslaKey.SESSION_OK);
        return true;
    }

    (:test)
    function testTooFewTagBytes(logger) {
        for (var n = 0; n < 6; n++) {
            var a = answered([0x5a]b);
            Test.assertEqualMessage(apply(a[0], a[1], 111 + n), TeslaKey.SESSION_INVALID, n + " tag bytes");
        }
        // A complete reply must have the whole tag, and a cut-off one can't
        // claim that the tag is short.
        var a = answered([0x5a]b);
        var r = TeslaProto.parseRoutable(a[1]);
        r[:sessionInfoTag] = r[:sessionInfoTag].slice(0, 9);
        Test.assertEqual(a[0].applySessionInfo(VCSEC, r), TeslaKey.SESSION_INVALID);
        var short = a[1].slice(0, 118);
        short[110] = 20; // declared length of the tag
        Test.assert(!TeslaProto.parseTruncated(short).hasKey(:sessionInfoTag));
        return true;
    }

    (:test)
    function testIncompleteClock(logger) {
        for (var size = 98; size < 105; size++) { // clock: 98 to 102, handle: 103, 104
            var a = answered([0x5a]b);
            var r = TeslaProto.parseTruncated(a[1].slice(0, size));
            Test.assertMessage(!r.hasKey(:sessionInfo), "incomplete at " + size);
            Test.assertEqual(a[0].applySessionInfo(VCSEC, r), TeslaKey.SESSION_INVALID);
        }
        return true;
    }

    // Two messages are never joined, whichever of them is cut off.
    (:test)
    function testFramerNeverJoins(logger) {
        var reply = answered(hex(CryptoTests.ROUTING_ADDR))[1];
        var own = new [31]b;
        own[0] = 0x1a;
        var next = [own, broadcast(), reply];
        for (var i = 0; i < next.size(); i++) {
            for (var count = 1; count <= 8; count++) {
                var f = SlowLinkTests.newFramer();
                SlowLinkTests.pushAll(f, SlowLinkTests.chunks(reply).slice(0, count), 1000, 100);
                var got = SlowLinkTests.pushAll(f, SlowLinkTests.chunks(next[i]), 5000, 100);
                Test.assertEqual(got.size(), 2);
                Test.assertEqual(got[0][2], true);
                Test.assertEqual(got[0][1], 1000);
                Test.assertEqual(TeslaCrypto.toHex(got[0][0]), TeslaCrypto.toHex(reply.slice(0, count * 20 - 2)));
                Test.assertEqual(got[1][2], false);
                Test.assertEqual(TeslaCrypto.toHex(got[1][0]), TeslaCrypto.toHex(next[i]));
            }
        }
        // A cut-off message of the car's own is dropped, not handed over.
        for (var i = 0; i < 2; i++) {
            var f = SlowLinkTests.newFramer();
            f.push(SlowLinkTests.chunks(next[i])[0], 0);
            Test.assertMessage(!f.replyInProgress(), "broadcast counted as a reply");
            var got = SlowLinkTests.pushAll(f, SlowLinkTests.chunks(reply), 1000, 100);
            Test.assertEqual(got.size(), 1);
            Test.assertEqual(got[0][0].size(), reply.size());
        }
        return true;
    }

    // Replies to us with a short address or none; everything else is not.
    (:test)
    function testAddresses(logger) {
        var f = new TeslaFramer();
        f.setAddress([0x5a]b);
        Test.assert(f.isReplyStart([0x32, 0x03, 0x12, 0x01, 0x5a, 0x3a]b));
        Test.assert(!f.isReplyStart([0x32, 0x03, 0x12, 0x01, 0x5b, 0x3a]b));
        Test.assert(!f.isReplyStart([0x32, 0x12, 0x12, 0x10, 0x5a, 0x3a]b)); // a longer one
        Test.assert(!f.isReplyStart(broadcast()));
        f.setAddress([]b);
        Test.assert(f.isReplyStart([0x3a, 0x02, 0x08, 0x02]b));
        Test.assert(f.isReplyStart([0x32, 0x00, 0x3a, 0x02]b));
        Test.assert(!f.isReplyStart([0x32, 0x03, 0x12, 0x01, 0x5a, 0x3a]b));

        var a = answered([]b);
        var key = a[0];
        var r = TeslaProto.parseRoutable(a[1]);
        Test.assertMessage(key.isForUs(r), "reply naming our request");
        r.remove(:requestUuid);
        Test.assertMessage(!key.isForUs(r), "nothing says it is for us");
        Test.assertMessage(key.isHandshakeReply(r), "the tag will tell");
        r[:fault] = 5;
        Test.assertMessage(!key.isHandshakeReply(r), "a fault for anyone");
        Test.assert(!key.isForUs({ :payload => []b }));
        Test.assert(!key.isHandshakeReply({ :payload => []b }));
        Test.assert(!key.isHandshakeReply(TeslaProto.parseRoutable(broadcast())));
        Test.assert(!key.isHandshakeReply(TeslaProto.parseTruncated([0x32, 0x02, 0x08, 0x00, 0x3a]b)));
        return true;
    }

    // Starts Lock on a fake connection: [controller, ble, sink].
    function startLock() {
        Application.Storage.deleteValue("addrLen");
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.reverseBytes(hex(CryptoTests.CLIENT_PRIV)), CryptoTests.VIN, null);
        key.dropSession();
        var c = new TimedController(key);
        var ble = new WiredBle(c);
        var sink = new FakeSink();
        c.setTestBle(ble);
        c.setSink(sink);
        c.start(TeslaController.INTENT_LOCK);
        return [c, ble, sink];
    }

    function lockReply(command) {
        var msg = Pb.fieldBytes(6, Pb.firstBytes(Pb.decode(command), 7));
        msg.addAll(Pb.fieldBytes(7, Pb.fieldVarint(1, VCSEC)));
        msg.addAll(Pb.fieldBytes(10, []b));
        return msg;
    }

    // A whole Lock through the real BLE layer, as seen at the car: the first
    // reply stops after 3 chunks, the second after 6, each followed by one of
    // the car's own messages.
    (:test)
    function testLockWithCutReplies(logger) {
        var s = startLock();
        var ble = s[1];
        var first = ble.sentMessage();
        Test.assertEqualMessage(Pb.firstBytes(Pb.decode(Pb.firstBytes(Pb.decode(first), 7)), 2).size(), 1,
            "default address length");
        ble.receive(SlowLinkTests.sessionReply(first), 3);
        Test.assert(s[2].ok == null);
        ble.receive(broadcast(), 3);
        s[0].onRetryTimer();
        var second = ble.sentMessage();
        Test.assertMessage(second != null && Pb.decode(second).hasKey(14), "no second handshake");
        ble.receive(SlowLinkTests.sessionReply(second), 6);
        ble.receive(broadcast(), 1);
        var command = ble.sentMessage();
        Test.assertMessage(command != null && Pb.decode(command).hasKey(10), "no command");
        SlowLinkTests.assertNear(SlowLinkTests.expiresAt(command),
            SlowLinkTests.CLOCK + TeslaKey.COMMAND_TTL, "expiry");
        s[0].onRetryTimer(); // late: must not send the command again
        ble.receive(lockReply(command), 2);
        Test.assertEqual(s[2].msg, "Lock OK");
        s[0].flushLog();
        TeslaLog.clear();
        return true;
    }

    // Nothing follows a cut-off reply: used once the silence is long enough.
    (:test)
    function testCutReplyThenSilence(logger) {
        var s = startLock();
        s[1].receive(SlowLinkTests.sessionReply(s[1].sentMessage()), 6);
        Test.assertMessage(s[1].sentMessage() == null, "did not wait for the rest");
        s[0].onReplyTimeout();
        var command = s[1].sentMessage();
        Test.assertMessage(command != null && Pb.decode(command).hasKey(10), "no command");
        s[0].cancel();
        TeslaLog.clear();
        return true;
    }

    // A chunk is lost in the middle, so the rest moves up and the public key is
    // garbage: rejected, and the next handshake works.
    (:test)
    function testLostMiddleChunk(logger) {
        var s = startLock();
        var all = SlowLinkTests.chunks(SlowLinkTests.sessionReply(s[1].sentMessage()));
        for (var i = 0; i < 9; i++) {
            if (i != 2) {
                s[1].onCharacteristicChanged(null, all[i]);
            }
        }
        s[1].receive(broadcast(), 3);
        Test.assert(s[2].ok == null);
        s[0].onRetryTimer();
        s[1].receive(SlowLinkTests.sessionReply(s[1].sentMessage()), 9);
        Test.assert(Pb.decode(s[1].sentMessage()).hasKey(10));
        s[0].cancel();
        TeslaLog.clear();
        return true;
    }

    // Always cut too early: six handshakes, then the right message.
    (:test)
    function testIncompleteReplyText(logger) {
        var s = startLock();
        for (var i = 1; i <= 6; i++) {
            var handshake = s[1].sentMessage();
            Test.assertMessage(Pb.decode(handshake).hasKey(14), "handshake " + i);
            Test.assert(s[2].ok == null);
            s[1].receive(SlowLinkTests.sessionReply(handshake), 5);
            s[1].receive(broadcast(), 1);
            if (i < 6) {
                s[0].onRetryTimer();
            }
        }
        Test.assertEqual(s[2].ok, false);
        Test.assertEqual(s[2].msg, "Incomplete reply. Try again.");
        s[0].flushLog();
        TeslaLog.clear();
        return true;
    }

    // The car's counter is part of the session info, before the tag: the higher
    // it is, the less of the tag is in the first 6 chunks. [counter, tag bytes].
    const COUNTERS = [[0, 9], [1, 7], [127, 7], [128, 6], [16383, 6]];

    (:test)
    function testCounters(logger) {
        for (var i = 0; i < COUNTERS.size(); i++) {
            var counter = COUNTERS[i][0];
            var n = COUNTERS[i][1];
            var key = answered([0x5a]b)[0];
            var reply = SlowLinkTests.sessionReplyWith(key.buildHandshake(VCSEC), counter);
            Test.assertEqual(reply.size(), 160 + 9 - n);
            Test.assertEqual(TeslaProto.parseTruncated(reply.slice(0, 118))[:sessionInfoTag].size(), n);
            for (var j = 0; j < n; j++) {
                var bad = reply.slice(0, null);
                bad[118 - n + j] = bad[118 - n + j] ^ 0x80;
                Test.assertEqualMessage(apply(key, bad, 118), TeslaKey.SESSION_INVALID,
                    "counter " + counter + ", wrong tag byte " + j);
            }
            Test.assertEqualMessage(apply(key, reply, 118 - n + 5), TeslaKey.SESSION_INVALID,
                "counter " + counter + ", 5 tag bytes");
            Test.assertEqualMessage(apply(key, reply, 118), TeslaKey.SESSION_OK, "counter " + counter);

            // The same in a whole Lock: the command has the next counter.
            var s = startLock();
            s[1].receive(SlowLinkTests.sessionReplyWith(s[1].sentMessage(), counter), 6);
            s[0].onReplyTimeout();
            var command = s[1].sentMessage();
            Test.assertMessage(command != null && Pb.decode(command).hasKey(10), "no command, counter " + counter);
            Test.assertEqual(SessionCacheTests.counterOf(command), counter + 1);
            s[0].cancel();
        }
        TeslaLog.clear();
        return true;
    }

    // Enough of the tag is there after 6 chunks: wait only 1.5 s more.
    (:test)
    function testEarlyCheck(logger) {
        var s = startLock();
        var all = SlowLinkTests.chunks(SlowLinkTests.sessionReply(s[1].sentMessage()));
        for (var i = 0; i < 5; i++) {
            s[1].onCharacteristicChanged(null, all[i]);
            Test.assertEqualMessage(s[0].lastWait(), 10000, "chunk " + (i + 1));
        }
        s[1].onCharacteristicChanged(null, all[5]);
        Test.assertEqual(s[0].lastWait(), 1500);
        Test.assertMessage(s[1].sentMessage() == null, "did not wait for the rest");
        s[0].onReplyTimeout();
        var command = s[1].sentMessage();
        Test.assertMessage(command != null && Pb.decode(command).hasKey(10), "no command");

        // The rest comes after all: ignored, and the answer still counts.
        for (var i = 6; i < 9; i++) {
            s[1].onCharacteristicChanged(null, all[i]);
        }
        Test.assertMessage(s[1].sentMessage() == null, "late chunks caused a message");
        Test.assert(s[2].ok == null);
        s[1].receive(lockReply(command), 2);
        Test.assertEqual(s[2].msg, "Lock OK");
        s[0].flushLog();
        TeslaLog.clear();
        return true;
    }

    // A 7th chunk within the 1.5 s: wait 1.5 s again, and use it too. With the
    // 9th the reply is complete and needs no waiting.
    (:test)
    function testSeventhChunk(logger) {
        for (var last = 7; last <= 9; last += 2) {
            var s = startLock();
            var all = SlowLinkTests.chunks(SlowLinkTests.sessionReply(s[1].sentMessage()));
            for (var i = 0; i < last; i++) {
                s[1].onCharacteristicChanged(null, all[i]);
            }
            if (last < 9) {
                Test.assertEqual(s[0].lastWait(), 1500);
                Test.assert(s[1].sentMessage() == null);
                s[0].onReplyTimeout();
            }
            var command = s[1].sentMessage();
            Test.assertMessage(command != null && Pb.decode(command).hasKey(10), "no command");
            s[0].cancel();
        }
        // A wrong byte in the 7th chunk counts, though the first 7 tag bytes
        // are right.
        var s = startLock();
        var all = SlowLinkTests.chunks(SlowLinkTests.sessionReply(s[1].sentMessage()));
        all[6][10] = all[6][10] ^ 0x01;
        for (var i = 0; i < 7; i++) {
            s[1].onCharacteristicChanged(null, all[i]);
        }
        s[0].onReplyTimeout();
        Test.assertMessage(s[1].sentMessage() == null, "wrong tag byte accepted");
        s[0].cancel();
        TeslaLog.clear();
        return true;
    }

    // The early check fails: no new handshake yet, listen for the rest of the
    // 10 s, then ask again.
    (:test)
    function testEarlyCheckFails(logger) {
        for (var i = 0; i < 2; i++) {
            var s = startLock();
            var bad = SlowLinkTests.sessionReply(s[1].sentMessage());
            bad[112] = bad[112] ^ 0x01;
            s[1].receive(bad, 6);
            Test.assertEqual(s[0].lastWait(), 1500);
            s[0].onReplyTimeout();
            Test.assertEqual(s[0].lastWait(), 8500);
            Test.assertMessage(s[1].sentMessage() == null, "did not keep listening");
            Test.assert(s[2].ok == null);
            if (i == 0) {
                s[0].onReplyTimeout();       // silence
            } else {
                s[1].receive(broadcast(), 3); // the car's next message
            }
            s[0].onRetryTimer();
            var second = s[1].sentMessage();
            Test.assertMessage(second != null && Pb.decode(second).hasKey(14), "no second handshake");
            s[1].receive(SlowLinkTests.sessionReply(second), 6);
            s[0].onReplyTimeout();
            Test.assert(Pb.decode(s[1].sentMessage()).hasKey(10));
            s[0].cancel();
        }
        TeslaLog.clear();
        return true;
    }

    // A cut-off answer to the command is never "Lock OK", and the command is
    // not sent again.
    (:test)
    function testCutCommandReply(logger) {
        var s = startLock();
        s[1].receive(SlowLinkTests.sessionReply(s[1].sentMessage()), 9);
        var command = s[1].sentMessage();
        var answer = Pb.fieldBytes(6, Pb.firstBytes(Pb.decode(command), 7));
        answer.addAll(Pb.fieldBytes(7, Pb.fieldVarint(1, VCSEC)));
        answer.addAll(Pb.fieldBytes(10, Pb.fieldBytes(46, new [30]b)));
        s[1].receive(answer, 1);
        s[1].receive(broadcast(), 3);
        Test.assertMessage(s[2].ok == null, "ended by a cut-off reply");
        s[0].onReplyTimeout();
        Test.assertEqual(s[2].ok, false);
        Test.assertEqual(s[2].msg, "Incomplete reply. Lock may have worked.");
        s[0].flushLog();
        TeslaLog.clear();
        return true;
    }
}
