using Toybox.Test;
using Toybox.System;
using Toybox.Lang;

// Stands in for TeslaBleManager, which needs a radio: records what is sent.
(:test)
class FakeBle {
    var sent = [];
    var startedAt = null;
    var disconnected = false;

    var connects = 0;
    var listener = null;
    var links = [];

    function initialize() {
    }
    function setup() {
    }
    function setListener(l) {
        listener = l;
    }
    function setLink(cccd, withResponse, gapMs) {
        links.add([cccd, withResponse, gapMs]);
    }
    function setReplyAddress(address) {
    }
    function handOverPartialReply() {
    }
    function partialReply() {
        return null;
    }
    function connect(name) {
        connects++;
    }
    function send(message) {
        sent.add(message);
    }
    function disconnect() {
        disconnected = true;
    }
    function tryAnother() {
        return false;
    }
    function rxChunks() {
        return 0;
    }
    function lastMessageStartedAt() {
        return startedAt;
    }
}

(:test)
class FakeSink {
    var ok = null;
    var msg = null;

    function initialize() {
    }
    function onStatus(text) {
    }
    function onResult(success, text) {
        ok = success;
        msg = text;
    }
}

// Whole exchanges with a fake car, including a very slow link (up to 5 s
// between received chunks, as seen on a real Instinct 2) and lost messages.
(:test)
module SlowLinkTests {

    const CLOCK = 1000; // the fake car's clock when it answers the handshake

    function hex(s) {
        return TeslaCrypto.fromHex(s);
    }

    // Length-prefixed 20-byte chunks, as the car sends them.
    function chunks(message) {
        var framed = []b;
        framed.add(message.size() >> 8);
        framed.add(message.size() & 0xff);
        framed.addAll(message);
        var out = [];
        for (var i = 0; i < framed.size(); i += 20) {
            out.add(framed.slice(i, i + 20 < framed.size() ? i + 20 : framed.size()));
        }
        return out;
    }

    function reply(rest) {
        var msg = []b;
        msg.addAll(Pb.fieldBytes(6, Pb.fieldBytes(2, hex(CryptoTests.ROUTING_ADDR))));
        msg.addAll(Pb.fieldBytes(7, Pb.fieldVarint(1, TeslaProto.DOMAIN_VEHICLE_SECURITY)));
        msg.addAll(rest);
        return msg;
    }

    // The car's answer to a handshake: session info signed for its uuid. Same
    // fields, order and sizes as the real car's (175 bytes for a 16-byte
    // address): address, source, session info, tag, request uuid.
    function sessionReply(handshake) {
        return sessionReplyWith(handshake, 7);
    }

    // As long as the real car's replies: 160 bytes with a 1-byte address and
    // counter 0, which protobuf leaves out, and 162 from 1 to 127.
    function sessionReplyWith(handshake, counter) {
        var info = []b;
        if (counter != 0) {
            info.addAll(Pb.fieldVarint(1, counter));
        }
        info.addAll(Pb.fieldBytes(2, hex(CryptoTests.VEHICLE_PUB)));
        info.addAll(Pb.fieldBytes(3, hex(CryptoTests.EPOCH)));
        info.addAll(Pb.fieldFixed32(4, CLOCK));
        info.addAll(Pb.fieldVarint(6, 1)); // handle: 2 bytes, as at the car
        var request = Pb.decode(handshake);
        var uuid = Pb.firstBytes(request, 51);
        var signed = TeslaCrypto.sessionInfoMetadata(TeslaCrypto.strBytes(CryptoTests.VIN), uuid);
        signed.addAll(info);
        var tag = TeslaCrypto.hmacSha256(
            TeslaCrypto.sessionInfoKey(hex(CryptoTests.SHARED_K)), signed);
        var msg = []b;
        if (request.hasKey(7)) {
            msg.addAll(Pb.fieldBytes(6, Pb.firstBytes(request, 7)));
        }
        msg.addAll(Pb.fieldBytes(7, Pb.fieldVarint(1, TeslaProto.DOMAIN_VEHICLE_SECURITY)));
        msg.addAll(Pb.fieldBytes(15, info));
        msg.addAll(Pb.fieldBytes(13, Pb.fieldBytes(6, Pb.fieldBytes(1, tag))));
        msg.addAll(Pb.fieldBytes(50, uuid));
        return msg;
    }

    function faultReply(fault) {
        var status = Pb.fieldVarint(1, TeslaProto.OPSTATUS_ERROR);
        status.addAll(Pb.fieldVarint(2, fault));
        return reply(Pb.fieldBytes(12, status));
    }

    // expires_at of an HMAC-signed command.
    function expiresAt(command) {
        var sig = Pb.decode(Pb.firstBytes(Pb.decode(command), 13));
        return Pb.firstInt(Pb.decode(Pb.firstBytes(sig, 8)), 3).toNumber();
    }

    function newFramer() {
        var f = new TeslaFramer();
        f.setAddress(hex(CryptoTests.ROUTING_ADDR));
        return f;
    }

    // Push `all` through the framer, `gapMs` apart.
    function pushAll(framer, all, startMs, gapMs) {
        var got = [];
        for (var i = 0; i < all.size(); i++) {
            got.addAll(framer.push(all[i], startMs + i * gapMs));
        }
        return got;
    }

    (:test)
    function testSlowChunksReassemble(logger) {
        var message = sessionReply(TeslaProto.handshakeRequest(2, hex(CryptoTests.CLIENT_PUB),
            hex(CryptoTests.ROUTING_ADDR), hex(CryptoTests.REQUEST_UUID)));
        var all = chunks(message);
        logger.debug("handshake reply: " + message.size() + "B, " + all.size() + " chunks");
        var gaps = [3500, 5000, 29000];
        for (var g = 0; g < gaps.size(); g++) {
            var got = pushAll(newFramer(), all, 1000, gaps[g]);
            Test.assertEqualMessage(got.size(), 1, "lost at a gap of " + gaps[g]);
            Test.assertEqual(TeslaCrypto.toHex(got[0][0]), TeslaCrypto.toHex(message));
            Test.assertEqualMessage(got[0][1], 1000, "not dated from the first chunk");
        }
        return true;
    }

    (:test)
    function testFramerResets(logger) {
        var message = reply([0x52, 0x02, 0x10, 0x01]b);
        var all = chunks(message);

        // More than 30 s of silence: the partial reply is not continued.
        var f = newFramer();
        f.push(all[0], 0);
        var got = f.push([0x55, 0x66]b, 30001);
        Test.assertEqual(got.size(), 1);
        Test.assertMessage(got[0][2], "not marked as truncated");
        Test.assertEqual(got[0][0].size(), 18);
        Test.assertEqual(got[0][1], 0);

        // A new connection drops it too.
        f = newFramer();
        f.push(all[0], 0);
        f.reset("new connection");
        Test.assert(!f.replyInProgress());
        Test.assertEqual(pushAll(f, all, 100, 100).size(), 1);

        // An impossible length is dropped, and the next message still works.
        f = newFramer();
        Test.assertEqual(f.push([0x04, 0x01, 0x32, 0x00]b, 0).size(), 0);
        Test.assertEqual(pushAll(f, all, 100, 100).size(), 1);
        return true;
    }

    // Only a reply to us counts as progress, not the car's own messages.
    (:test)
    function testReplyInProgress(logger) {
        var message = reply([0x52, 0x02, 0x10, 0x01]b);
        var all = chunks(message);
        var chatter = new [31]b;
        chatter[0] = 0x1a;
        var own = chunks(chatter);

        var f = newFramer();
        f.push(own[0], 0);
        Test.assertMessage(!f.replyInProgress(), "car's own message counted");
        Test.assertEqual(f.push(own[1], 4000).size(), 1);
        f.push(all[0], 8000);
        Test.assertMessage(f.replyInProgress(), "reply not recognised");
        Test.assertEqual(f.push(all[1], 12000).size(), 1);
        Test.assertMessage(!f.replyInProgress(), "finished reply still counted");

        // Two messages sharing a chunk.
        var joined = own[1].slice(0, null);
        joined.addAll(all[0].slice(0, 7));
        f.push(own[0], 16000);
        Test.assertEqual(f.push(joined, 20000).size(), 1);
        Test.assert(f.replyInProgress());
        var rest = all[0].slice(7, null);
        rest.addAll(all[1]);
        var got = f.push(rest, 24000);
        Test.assertEqual(got.size(), 1);
        Test.assertEqual(got[0][1], 20000);
        return true;
    }

    (:test)
    function testReplyWait(logger) {
        var c = new TeslaController(new TeslaKey());
        Test.assertEqual(c.replyWaitMs(0), 40000);
        Test.assertEqual(c.replyWaitMs(45000), 40000);
        Test.assertEqual(c.replyWaitMs(100000), 20000);
        Test.assertEqual(c.replyWaitMs(120000), 0);
        Test.assertEqual(c.replyWaitMs(150000), 0);
        return true;
    }

    // Like a command, but the fake car has not answered the handshake yet.
    // Returns [controller, ble, sink].
    function handshakeSent(intent) {
        var key = new TeslaKey();
        key.setTestIdentity(TeslaCrypto.reverseBytes(hex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, null);
        key.dropSession();
        var c = new TeslaController(key);
        var ble = new FakeBle();
        var sink = new FakeSink();
        c.setTestBle(ble);
        c.setSink(sink);
        c.start(intent);
        key.setTestIdentity(TeslaCrypto.reverseBytes(hex(CryptoTests.CLIENT_PRIV)),
            CryptoTests.VIN, hex(CryptoTests.ROUTING_ADDR));
        c.onBleReady();
        c.onBleChunkSent();
        c.onBleSent();
        return [c, ble, sink];
    }

    // A controller that has sent Lock to the fake car, whose handshake reply
    // took `slowMs` to arrive. Returns [controller, ble, sink].
    function lockSent(slowMs) {
        var s = handshakeSent(TeslaController.INTENT_LOCK);
        var c = s[0];
        var ble = s[1];
        c.onBleReplyChunk();
        ble.startedAt = System.getTimer() - slowMs;
        c.onBleMessage(sessionReply(ble.sent[0]));
        Test.assertEqualMessage(ble.sent.size(), 2, "no command after the handshake");
        return s;
    }

    function assertNear(got, want, what) {
        Test.assertMessage(got >= want && got <= want + 1, what + ": " + got + ", want " + want);
    }

    // The car's clock is right even if its answer took 40 s to arrive.
    (:test)
    function testSlowLock(logger) {
        var s = lockSent(40000);
        var command = s[1].sent[1];
        logger.debug("command: " + command.size() + "B, " + chunks(command).size() + " chunks");
        // The car's clock has moved on 40 s while its answer trickled in.
        assertNear(expiresAt(command), CLOCK + 40 + TeslaKey.COMMAND_TTL, "expiry");
        s[0].onBleSent();
        s[0].onBleMessage(reply(Pb.fieldBytes(10, []b)));
        Test.assertEqual(s[2].ok, true);
        Test.assertEqual(s[2].msg, "Lock OK");
        Test.assert(s[1].disconnected);
        return true;
    }

    // TIME_TO_LIVE_TOO_LONG: retried once with a shorter validity, then given up.
    (:test)
    function testTtlTooLong(logger) {
        var s = lockSent(0);
        assertNear(expiresAt(s[1].sent[1]), CLOCK + TeslaKey.COMMAND_TTL, "first expiry");
        s[0].onBleSent();
        s[0].onBleMessage(faultReply(TeslaController.FAULT_TIME_TO_LIVE_TOO_LONG));
        Test.assertEqualMessage(s[1].sent.size(), 3, "not retried");
        assertNear(expiresAt(s[1].sent[2]), CLOCK + TeslaKey.COMMAND_TTL_SHORT, "second expiry");
        s[0].onBleSent();
        s[0].onBleMessage(faultReply(TeslaController.FAULT_TIME_TO_LIVE_TOO_LONG));
        Test.assertEqualMessage(s[1].sent.size(), 3, "retried again");
        Test.assertEqual(s[2].ok, false);
        return true;
    }

    // A stalled write is reported as not sent; a missing reply is not.
    (:test)
    function testTimeoutTexts(logger) {
        var s = lockSent(0);
        s[0].onReplyTimeout();
        Test.assertEqual(s[2].ok, false);
        Test.assertMessage(s[2].msg.find("while sending") != null, s[2].msg);
        // Silence after a command: reported, never sent again.
        s = lockSent(0);
        s[0].onBleSent();
        s[0].onReplyTimeout();
        Test.assertEqualMessage(s[1].sent.size(), 2, "command sent again");
        Test.assertMessage(s[2].msg.find("may have worked") != null, s[2].msg);
        return true;
    }

    // No answer to the handshake: asked six times, then given up.
    (:test)
    function testHandshakeRetries(logger) {
        var s = handshakeSent(TeslaController.INTENT_LOCK);
        for (var i = 2; i <= 6; i++) {
            s[0].onReplyTimeout();
            Test.assertEqual(s[1].sent.size(), i);
            Test.assert(Pb.decode(s[1].sent[i - 1]).hasKey(14)); // session_info_request
            Test.assert(s[2].ok == null);
            s[0].onBleSent();
        }
        s[0].onReplyTimeout();
        Test.assertEqualMessage(s[1].sent.size(), 6, "more than six handshakes");
        Test.assertEqual(s[2].ok, false);
        return true;
    }

    // The car answers the first handshake after we have sent a second one, and
    // then the second one too.
    (:test)
    function testLateHandshakeReply(logger) {
        var s = handshakeSent(TeslaController.INTENT_LOCK);
        s[0].onReplyTimeout();
        s[0].onBleSent();
        s[1].startedAt = System.getTimer();
        s[0].onBleMessage(sessionReply(s[1].sent[0]));
        Test.assertEqualMessage(s[1].sent.size(), 3, "late reply not accepted");
        assertNear(expiresAt(s[1].sent[2]), CLOCK + TeslaKey.COMMAND_TTL, "expiry");
        s[0].onBleSent();
        s[0].onBleMessage(sessionReply(s[1].sent[1]));
        Test.assertMessage(s[2].ok == null, "second session info ended the wait");
        Test.assertEqual(s[1].sent.size(), 3);
        s[0].onBleMessage(reply(Pb.fieldBytes(10, []b)));
        Test.assertEqual(s[2].msg, "Lock OK");

        // Session info for a request we never made is not accepted.
        s = handshakeSent(TeslaController.INTENT_LOCK);
        s[0].onBleMessage(sessionReply(TeslaProto.handshakeRequest(2, hex(CryptoTests.CLIENT_PUB),
            hex(CryptoTests.ROUTING_ADDR), hex(CryptoTests.REQUEST_UUID))));
        Test.assertEqual(s[1].sent.size(), 1);
        Test.assertEqual(s[2].ok, false);
        return true;
    }

    // Commands use notifications without write response; the add-key request
    // keeps the settings it is known to work with.
    (:test)
    function testLinkSettings(logger) {
        var s = handshakeSent(TeslaController.INTENT_LOCK);
        Test.assertEqual(s[1].links[0].toString(), [0x01, false, 0].toString());
        s[0].cancel();
        s = handshakeSent(TeslaController.INTENT_PAIR_OWNER);
        Test.assertEqual(s[1].links[0].toString(), [0x02, true, 0].toString());
        Test.assertEqual(s[2].ok, true);
        return true;
    }

    // A whole Lock is in the log, up to the car's answer and the result, but
    // written only after the exchange.
    (:test)
    function testWholeLockIsLogged(logger) {
        TeslaLog.clear();
        var s = lockSent(0);
        s[0].onBleSent();
        for (var i = 0; i < 200; i++) {
            TeslaLog.chunk("rx", [0x00, 0x1f, 0x1a]b, null); // a flood of chatter
        }
        Test.assertEqualMessage(TeslaLog.lines().size(), 1, "written during the exchange");
        s[0].onBleMessage(reply(Pb.fieldBytes(10,
            Pb.fieldBytes(46, Pb.fieldVarint(1, TeslaController.GENERIC_CLOSURES_OPEN)))));
        s[0].flushLog();
        Test.assertEqual(TeslaLog.held().size(), 0);
        var l = TeslaLog.lines();
        var all = "";
        for (var i = l.size() - 5; i < l.size(); i++) {
            all += l[i] + "\n";
        }
        Test.assertMessage(all.find("answer [46] error 2") != null, all);
        Test.assertMessage(all.find("failed: A door or trunk is open.") != null, all);
        TeslaLog.clear();
        return true;
    }
}
