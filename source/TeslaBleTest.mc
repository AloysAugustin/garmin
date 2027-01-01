using Toybox.Timer;
using Toybox.System;
using Toybox.Lang;

// Diagnostic for a link that loses the end of the car's replies: does only the
// handshake (never a command), with routing addresses of different lengths.
// The shorter the address, the more of the integrity tag is in the part that
// arrives. Each variant gets a fresh connection and up to MAX_HANDSHAKES
// tries. The first length that gives a verified session is stored and used by
// the commands.
//
// While a variant runs it logs to memory only and leaves the screen alone, so
// that neither can be what loses chunks; everything is written out between
// variants, and a summary line per variant at the end.
//
// Borrows the controller's TeslaBleManager and receives its callbacks.
class TeslaBleTest {

    // [name, routing address length], all with notifications (CCCD 1) and
    // write without response. A-G are settled, see AGENTS.md.
    const VARIANTS = [
        ["H address 1B", 1],
        ["I address 2B", 2],
        ["J no address", 0],
        ["K address 16B", 16]
    ];
    const MAX_HANDSHAKES = 6;

    // (Until the handshake is sent TeslaBleManager has its own timeouts. No
    // timer here at the same time: too many at once crash the app.)
    const WRITE_STALL_MS = 30000;
    // Ask again after this long without a chunk of a reply...
    const SILENCE_MS = 10000;
    // ...or after a reply that was not enough, and then wait this long first.
    const RESEND_MS = 1000;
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
    hidden var mResend;      // the timer is for the next handshake
    hidden var mSentMs;      // when the handshake was fully written, or null
    hidden var mHandshakes;  // sent in this variant
    hidden var mReplies;     // replies to us, whole or cut off
    hidden var mLongest;     // most bytes of one
    hidden var mLongestTag;  // most bytes of its tag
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
        mResend = false;
        mHandshakes = 0;
        mReplies = 0;
        mLongest = 0;
        mLongestTag = 0;
        mOutcome = null;
        mKey.resetSessions();
        mKey.setAddressLength(v[1]);
        mKey.newRoutingAddress();
        mBle.setReplyAddress(mKey.routingAddress());
        TeslaLog.begin("BLE test " + v[0]);
        TeslaLog.hold();
        TeslaLog.gFullRx = true;
        mActive = true;
        mBle.setLink(TeslaBleManager.CCCD_NOTIFY, false, 0);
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
            if (mResend) {
                sendHandshake();
            } else if (mSentMs == null) {
                endVariant("write stalled");
            } else {
                mBle.handOverPartialReply();
                if (mActive && !mResend) {
                    TeslaLog.add("silence");
                    askAgain();
                }
            }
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
        mSummary.add(summarize(TeslaLog.held()));
        TeslaLog.release();
        TeslaLog.gFullRx = false;
    }

    // One line for the variant that just ended, from its log entries.
    hidden function summarize(entries) {
        var chunks = 0;
        for (var i = 0; i < entries.size(); i++) {
            if (entries[i] instanceof Lang.ByteArray) { // received
                chunks++;
            }
        }
        return VARIANTS[mVariant][0] + ": " + mOutcome + ", " + mHandshakes + " handshakes, "
            + mReplies + " replies, longest " + mLongest + "B, tag " + mLongestTag + "B, rx "
            + chunks + " chunks";
    }

    hidden function finish() {
        mBle.setListener(mController);
        mKey.resetSessions();
        mKey.loadAddressLength(); // what worked, or what was used before
        TeslaLog.begin("BLE test summary");
        for (var i = 0; i < mSummary.size(); i++) {
            TeslaLog.append(mSummary[i]);
        }
        TeslaLog.save();
        if (mSink != null) {
            var found = VERIFIED.equals(mOutcome);
            mSink.onResult(found, found ? "It works! Saved. Now try Lock."
                : "Nothing worked. Details are in the log.");
        }
    }

    // --- BLE listener callbacks ----------------------------------------------

    function onBleFound() {
    }

    function onBleReady() {
        if (mActive) {
            sendHandshake();
        }
    }

    hidden function sendHandshake() {
        mResend = false;
        mSentMs = null;
        mHandshakes++;
        arm(WRITE_STALL_MS);
        mBle.send(mKey.buildHandshake(TeslaProto.DOMAIN_VEHICLE_SECURITY));
    }

    // The last handshake did not get us a session: another one soon, or the end
    // of the variant.
    hidden function askAgain() {
        if (mSentMs == null || mResend) {
            return; // already being asked
        }
        if (mHandshakes < MAX_HANDSHAKES) {
            mResend = true;
            arm(RESEND_MS);
        } else {
            endVariant(mReplies > 0 ? "incomplete replies" : "no reply");
        }
    }

    function onBleChunkSent() {
        if (mActive) {
            arm(WRITE_STALL_MS);
        }
    }

    function onBleSent() {
        if (mActive) {
            mSentMs = System.getTimer();
            arm(SILENCE_MS);
        }
    }

    function onBleReplyChunk() {
        if (mActive && mSentMs != null && !mResend) {
            arm(SILENCE_MS);
        }
    }

    function onBleMessage(message) {
        handle(message, false);
    }

    function onBleTruncated(message) {
        handle(message, true);
    }

    hidden function handle(message, truncated) {
        if (!mActive) {
            return;
        }
        try {
            var routable = truncated
                ? TeslaProto.parseTruncated(message) : TeslaProto.parseRoutable(message);
            if (!mKey.isHandshakeReply(routable)) {
                return; // the car's own messages
            }
            mReplies++;
            if (message.size() > mLongest) {
                mLongest = message.size();
            }
            if (routable.hasKey(:sessionInfoTag) && routable[:sessionInfoTag].size() > mLongestTag) {
                mLongestTag = routable[:sessionInfoTag].size();
            }
            if (!routable.hasKey(:sessionInfo) && !truncated) {
                TeslaLog.add("reply without session info, fault "
                    + (routable.hasKey(:fault) ? routable[:fault] : 0));
                return;
            }
            var status = mKey.applySessionInfo(TeslaProto.DOMAIN_VEHICLE_SECURITY, routable);
            if (status == TeslaKey.SESSION_OK) {
                mKey.storeAddressLength();
                endVariant(VERIFIED);
            } else if (status == TeslaKey.SESSION_NOT_PAIRED) {
                endVariant("key not on car");
            } else {
                TeslaLog.add("session invalid" + (truncated ? mController.describeCut(routable) : ""));
                askAgain();
            }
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
