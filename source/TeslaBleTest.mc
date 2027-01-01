using Toybox.Timer;
using Toybox.System;
using Toybox.Lang;

// Diagnostic for a link that loses data: does only the handshake (never a
// command), once per way of subscribing and writing, each on a fresh
// connection. While a variant runs it logs to memory only and leaves the
// screen alone, so that neither can be what loses chunks; everything is
// written out between variants, and a summary line per variant at the end.
// Stops at the first variant whose session info verifies.
//
// Borrows the controller's TeslaBleManager and receives its callbacks.
class TeslaBleTest {

    // [name, CCCD value, ms between chunks], all write without response. A-D
    // (write with response, or indications alone) are settled, see AGENTS.md.
    const VARIANTS = [
        ["E cccd 1, no gap", 0x01, 0],
        ["F cccd 1, 100 ms gaps", 0x01, 100],
        ["G cccd 3, no gap", 0x03, 0]
    ];

    // (Until the handshake is sent TeslaBleManager has its own timeouts. No
    // timer here at the same time: too many at once crash the app.)
    const WRITE_STALL_MS = 30000;
    // How long to listen once the handshake is written.
    const LISTEN_MS = 45000;
    // Between variants: lets the car advertise again.
    const PAUSE_MS = 3000;
    const VERIFIED = "SESSION VERIFIED";

    hidden var mKey;
    hidden var mController;
    hidden var mBle;
    hidden var mSink;
    hidden var mTimer;
    hidden var mVariant;     // index in VARIANTS
    hidden var mActive;      // a variant is running (not pausing or finished)
    hidden var mSentMs;      // when the handshake was fully written, or null
    hidden var mTxStartMs;
    hidden var mOutcome;
    hidden var mSummary;

    function initialize(key, controller) {
        mKey = key;
        mController = controller;
        mBle = controller.ble();
        mVariant = 0;
        mActive = false;
        mSummary = [];
    }

    function setSink(sink) {
        mSink = sink;
    }

    function start() {
        if (!mKey.hasVin() || mController.isBusy()) {
            if (mSink != null) {
                mSink.onResult(false, mKey.hasVin() ? "Busy, please wait" : "Set your VIN first");
            }
            return;
        }
        mController.flushLog();
        mBle.setListener(self);
        startVariant();
    }

    // BACK: write out what there is and give the link back.
    function cancel() {
        if (mActive) {
            endVariant("cancelled");
        }
        if (mTimer != null) {
            stopTimer();
            writeOut();
            finish();
        }
    }

    hidden function startVariant() {
        var v = VARIANTS[mVariant];
        if (mSink != null) {
            mSink.onStatus("Test " + (mVariant + 1) + " of " + VARIANTS.size()
                + ". Stay by the car, about 1 min each.");
        }
        mSentMs = null;
        mTxStartMs = null;
        mOutcome = null;
        mKey.resetSessions();
        mKey.newRoutingAddress();
        TeslaLog.begin("BLE test " + v[0]);
        TeslaLog.hold();
        mActive = true;
        mBle.setLink(v[1], false, v[2]);
        mBle.connect(mKey.localName());
    }

    // Ends the connection at once. The log is written after the pause has
    // started, outside the BLE callback that brought us here.
    hidden function endVariant(outcome) {
        if (!mActive) {
            return;
        }
        mActive = false;
        mOutcome = outcome;
        TeslaLog.add("end: " + outcome);
        mBle.disconnect();
        arm(PAUSE_MS);
    }

    function onTimer() {
        stopTimer();
        if (mActive) {
            endVariant(mSentMs != null ? "no session info" : "write stalled");
            return;
        }
        writeOut();
        mVariant++;
        if (mVariant < VARIANTS.size() && !VERIFIED.equals(mOutcome)) {
            startVariant();
        } else {
            finish();
        }
    }

    hidden function writeOut() {
        mSummary.add(summarize(VARIANTS[mVariant][0], mOutcome, TeslaLog.held(), mTxStartMs, mSentMs));
        TeslaLog.release();
    }

    // One line from a variant's log entries. "heads": chunks that start a
    // reply to us (00 xx 32) or one of the car's own messages (00 1f 1a).
    function summarize(name, outcome, entries, txStartMs, sentMs) {
        var chunks = 0;
        var replies = 0;
        var own = 0;
        var last = null;
        for (var i = 0; i < entries.size(); i++) {
            var e = entries[i];
            if (!"rx".equals(e[1])) {
                continue;
            }
            chunks++;
            last = e[0];
            var b = e[2];
            if (b.size() >= 3 && b[0] == 0x00) {
                if (b[2] == 0x32) {
                    replies++;
                } else if (b[1] == 0x1f && b[2] == 0x1a) {
                    own++;
                }
            }
        }
        var line = name + ": " + outcome;
        if (txStartMs != null && sentMs != null) {
            line += ", tx " + seconds(sentMs - txStartMs) + "s";
        }
        line += ", rx " + chunks + " chunks, heads " + replies + " reply " + own + " car";
        if (last != null && sentMs != null) {
            line += ", last rx " + seconds(last - sentMs) + "s after tx";
        }
        return line;
    }

    hidden function seconds(ms) {
        return (ms / 1000.0).format("%.1f");
    }

    hidden function finish() {
        mBle.setListener(mController);
        mKey.resetSessions();
        TeslaLog.begin("BLE test summary");
        for (var i = 0; i < mSummary.size(); i++) {
            TeslaLog.append(mSummary[i]);
        }
        TeslaLog.save();
        if (mSink != null) {
            mSink.onResult(true, "Test done. Results are in the log.");
        }
    }

    // --- BLE listener callbacks ----------------------------------------------

    function onBleFound() {
    }

    function onBleReady() {
        if (!mActive) {
            return;
        }
        mTxStartMs = System.getTimer();
        arm(WRITE_STALL_MS);
        mBle.send(mKey.buildHandshake(TeslaProto.DOMAIN_VEHICLE_SECURITY));
    }

    function onBleChunkSent() {
        if (mActive) {
            arm(WRITE_STALL_MS);
        }
    }

    function onBleSent() {
        if (mActive) {
            mSentMs = System.getTimer();
            arm(LISTEN_MS);
        }
    }

    function onBleReplyChunk() {
    }

    function onBleMessage(message) {
        if (!mActive) {
            return;
        }
        try {
            var routable = TeslaProto.parseRoutable(message);
            if (!mKey.isForUs(routable)) {
                return; // the car's own messages
            }
            if (!routable.hasKey(:sessionInfo)) {
                TeslaLog.add("reply without session info, fault "
                    + (routable.hasKey(:fault) ? routable[:fault] : 0));
                return;
            }
            var status = mKey.applySessionInfo(TeslaProto.DOMAIN_VEHICLE_SECURITY, routable);
            endVariant(status == TeslaKey.SESSION_OK ? VERIFIED
                : (status == TeslaKey.SESSION_NOT_PAIRED ? "key not on car" : "session info invalid"));
        } catch (e) {
            TeslaLog.add("error in reply: " + e.getErrorMessage());
        }
    }

    function onBleDisconnected() {
        endVariant("disconnected");
    }

    function onBleError(msg) {
        endVariant(msg);
    }

    // --- Timer ------------------------------------------------------------------

    hidden function arm(ms) {
        stopTimer();
        mTimer = new Timer.Timer();
        mTimer.start(method(:onTimer), ms, false);
    }

    hidden function stopTimer() {
        if (mTimer != null) {
            mTimer.stop();
            mTimer = null;
        }
    }
}
