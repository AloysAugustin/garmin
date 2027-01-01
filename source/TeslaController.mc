using Toybox.Timer;
using Toybox.System;
using Toybox.Lang;

// TeslaController orchestrates a complete operation (a command or a pairing
// request) over a single BLE connection, driving the handshake and command
// exchange and reporting human-readable progress to the UI.
class TeslaController {

    // High-level intents.
    enum {
        INTENT_UNLOCK,
        INTENT_LOCK,
        INTENT_TRUNK,
        INTENT_FRUNK,
        INTENT_WAKE,
        INTENT_PAIR_DRIVER,
        INTENT_PAIR_OWNER,
        INTENT_DOOR_FRONT_DRIVER,
        INTENT_DOOR_FRONT_PASSENGER,
        INTENT_DOOR_REAR_DRIVER,
        INTENT_DOOR_REAR_PASSENGER,
        INTENT_DRIVE
    }

    // Internal flow state.
    enum {
        STATE_IDLE,
        STATE_CONNECTING,
        STATE_WAIT_SESSION,
        STATE_WAIT_RESULT,
        STATE_WAIT_PAIR
    }

    // MessageFault_E codes (universal_message.proto).
    const FAULT_BUSY = 1;
    const FAULT_TIMEOUT = 2;
    const FAULT_UNKNOWN_KEY = 3;
    const FAULT_INACTIVE_KEY = 4;
    const FAULT_INVALID_SIGNATURE = 5;
    const FAULT_INVALID_TOKEN_OR_COUNTER = 6;
    const FAULT_INSUFFICIENT_PRIVILEGES = 7;
    const FAULT_INTERNAL = 11;
    const FAULT_WRONG_PERSONALIZATION = 12;
    const FAULT_INCORRECT_EPOCH = 15;
    const FAULT_TIME_EXPIRED = 17;
    const FAULT_TIME_TO_LIVE_TOO_LONG = 20;
    const FAULT_REMOTE_ACCESS_DISABLED = 21;
    const FAULT_RESPONSE_MTU_EXCEEDED = 25;
    const FAULT_REQUIRES_RESPONSE_ENCRYPTION = 28;

    // Errors.GenericError_E (VCSEC nominalError).
    const GENERIC_CLOSURES_OPEN = 2;
    const GENERIC_ALREADY_ON = 3;
    const GENERIC_DISABLED_FOR_USER_COMMAND = 4;
    const GENERIC_VEHICLE_NOT_IN_PARK = 5;
    const GENERIC_UNAUTHORIZED = 6;
    const GENERIC_NOT_ALLOWED_OVER_TRANSPORT = 7;

    // How long to wait for a reply once our message is fully written, and again
    // after each chunk of it: chunks were seen up to 5 s apart.
    const REPLY_TIMEOUT_MS = 40000;
    // Messages are written without response, so one can get lost. If no part of
    // an answer to the handshake comes within this time, ask again, at most
    // MAX_HANDSHAKE_RETRIES times. Commands are never repeated on silence: the
    // car may have acted on them.
    const HANDSHAKE_SILENCE_MS = 10000;
    // Only 5 of 13 replies logged at the car were long enough, so ask often.
    const MAX_HANDSHAKE_RETRIES = 5;
    // Once enough of the handshake reply is there to verify it, wait only this
    // long for another chunk.
    const SETTLE_MS = 1500;
    const INCOMPLETE = "Incomplete reply. Try again.";
    // When to write out the log after the end, see result().
    const LOG_DELAY_MS = 500;
    // Limit for the whole wait, counted from the end of the write.
    const REPLY_CAP_MS = 120000;
    // Longest wait for one chunk to be written (with response: ~2.3 s).
    const WRITE_STALL_MS = 30000;
    // After VCSEC says it is waiting for the NFC card tap, give the user time
    // to tap the card and confirm on the touchscreen.
    const PAIR_TAP_TIMEOUT_MS = 60000;
    // Same retry interval the reference client uses over BLE.
    const RETRY_DELAY_MS = 1000;
    // Total command transmissions per operation (first try + retries).
    const MAX_ATTEMPTS = 4;

    hidden var mKey;        // TeslaKey
    hidden var mBle;        // TeslaBleManager
    hidden var mSink;       // UI sink with onStatus(str) / onResult(ok, str)
    hidden var mState;
    hidden var mIntent;
    hidden var mDomain;
    hidden var mAttempts;
    hidden var mTtl;        // validity of the commands we sign, in seconds
    hidden var mSentMs;     // when our last message was fully written, or null
    hidden var mHandshakes; // repeats of the handshake on this connection
    hidden var mCached;     // using a stored session, no handshake needed so far
    hidden var mRefused;    // the car refused the stored session: one resend only
    hidden var mAnswered;   // the car verified the command, but declined it
    hidden var mStartMs;
    hidden var mIncomplete; // a reply to our last request was cut off
    hidden var mPairWaiting;
    hidden var mRejectedReply; // an encrypted reply failed verification
    hidden var mReplyTimer;
    hidden var mSettling = false; // mReplyTimer runs for SETTLE_MS
    hidden var mChecking = false; // trying an unfinished handshake reply
    hidden var mRetryTimer;
    hidden var mLogTimer;

    function initialize(key) {
        mKey = key;
        mBle = new TeslaBleManager(self);
        mState = STATE_IDLE;
        mTtl = TeslaKey.COMMAND_TTL;
        mSentMs = null;
        mHandshakes = 0;
        mIncomplete = false;
        mAttempts = 0;
        mPairWaiting = false;
        mRejectedReply = false;
        mCached = false;
        mRefused = false;
        mAnswered = false;
        mStartMs = System.getTimer();
    }

    function setup() {
        mBle.setup();
    }

    function setSink(sink) {
        mSink = sink;
    }

    // The BLE link, for TeslaBleTest. Only while not busy.
    function ble() {
        return mBle;
    }

    function isBusy() {
        return mState != STATE_IDLE;
    }

    // --- Public operations --------------------------------------------------

    function start(intent) {
        if (isBusy()) {
            report("Busy, please wait");
            return;
        }
        if (!mKey.hasVin()) {
            result(false, "Set your VIN first");
            return;
        }
        mIntent = intent;
        flushLog();
        mStartMs = System.getTimer();
        mCached = false;
        mRefused = false;
        mAnswered = false;
        TeslaLog.begin(intentName() + (mKey.encrypts() ? " (GCM)" : ""));
        mDomain = TeslaProto.DOMAIN_VEHICLE_SECURITY;
        mTtl = TeslaKey.COMMAND_TTL;
        mAttempts = 0;
        mPairWaiting = false;
        mRejectedReply = false;
        mState = STATE_CONNECTING;
        mKey.resetSessions();
        mKey.newRoutingAddress();
        mBle.setReplyAddress(mKey.routingAddress());
        report("Searching for vehicle...");
        if (isPairing()) {
            // The add-key request is known to work exactly like this.
            mBle.setLink(TeslaBleManager.CCCD_INDICATE, true, 0);
        } else {
            mBle.setLink(TeslaBleManager.CCCD_NOTIFY, false, 0);
        }
        mBle.connect(mKey.localName());
    }

    function cancel() {
        clearReplyTimer();
        clearRetryTimer();
        if (mState == STATE_WAIT_RESULT && mSentMs != null) {
            mKey.dropSession(); // no answer so far: see result()
        }
        mBle.disconnect();
        mState = STATE_IDLE;
        flushLog();
    }

    // --- Intent helpers -----------------------------------------------------

    hidden function isPairing() {
        return mIntent == INTENT_PAIR_DRIVER || mIntent == INTENT_PAIR_OWNER;
    }

    hidden function payloadForIntent() {
        if (mIntent == INTENT_UNLOCK) {
            return TeslaProto.rkeAction(TeslaProto.RKE_UNLOCK);
        } else if (mIntent == INTENT_LOCK) {
            return TeslaProto.rkeAction(TeslaProto.RKE_LOCK);
        } else if (mIntent == INTENT_WAKE) {
            return TeslaProto.rkeAction(TeslaProto.RKE_WAKE);
        } else if (mIntent == INTENT_TRUNK) {
            return TeslaProto.openTrunk();
        } else if (mIntent == INTENT_FRUNK) {
            return TeslaProto.openFrunk();
        } else if (mIntent == INTENT_DRIVE) {
            return TeslaProto.rkeAction(TeslaProto.RKE_REMOTE_DRIVE);
        } else if (mIntent == INTENT_DOOR_FRONT_DRIVER) {
            return TeslaProto.openDoor(TeslaProto.DOOR_FRONT_DRIVER);
        } else if (mIntent == INTENT_DOOR_FRONT_PASSENGER) {
            return TeslaProto.openDoor(TeslaProto.DOOR_FRONT_PASSENGER);
        } else if (mIntent == INTENT_DOOR_REAR_DRIVER) {
            return TeslaProto.openDoor(TeslaProto.DOOR_REAR_DRIVER);
        } else if (mIntent == INTENT_DOOR_REAR_PASSENGER) {
            return TeslaProto.openDoor(TeslaProto.DOOR_REAR_PASSENGER);
        }
        return null;
    }

    hidden function successMessage() {
        if (mIntent == INTENT_DRIVE) {
            return "Keyless driving on. Start driving within 2 minutes.";
        }
        return intentName() + " OK";
    }

    hidden function intentName() {
        if (mIntent == INTENT_UNLOCK) { return "Unlock"; }
        if (mIntent == INTENT_LOCK) { return "Lock"; }
        if (mIntent == INTENT_WAKE) { return "Wake"; }
        if (mIntent == INTENT_TRUNK) { return "Trunk"; }
        if (mIntent == INTENT_FRUNK) { return "Frunk"; }
        if (mIntent == INTENT_DRIVE) { return "Drive"; }
        if (mIntent == INTENT_DOOR_FRONT_DRIVER) { return "Front driver door"; }
        if (mIntent == INTENT_DOOR_FRONT_PASSENGER) { return "Front passenger door"; }
        if (mIntent == INTENT_DOOR_REAR_DRIVER) { return "Rear driver door"; }
        if (mIntent == INTENT_DOOR_REAR_PASSENGER) { return "Rear passenger door"; }
        if (isPairing()) { return "Pair"; }
        return "Command";
    }

    // --- BLE listener callbacks --------------------------------------------

    function onBleReady() {
        // Subscribed; begin the protocol exchange. From here to the end the log
        // stays in memory: writing it while chunks arrive could lose some.
        TeslaLog.hold();
        mHandshakes = 0;
        mIncomplete = false;
        if (isPairing()) {
            report("Tap your key card on the console, then confirm on screen.");
            var role = (mIntent == INTENT_PAIR_OWNER)
                ? TeslaProto.ROLE_OWNER : TeslaProto.ROLE_DRIVER;
            transmit(mKey.buildAddKey(role), STATE_WAIT_PAIR);
        } else if (!mRefused && mKey.restoreSession()) {
            mCached = true;
            TeslaLog.add("cached session, counter " + mKey.lastCounter(mDomain));
            report(intentName() + "...");
            sendCommand();
        } else {
            report("Authenticating...");
            sendHandshake();
        }
    }

    hidden function sendHandshake() {
        transmit(mKey.buildHandshake(mDomain), STATE_WAIT_SESSION);
    }

    // Send a message and wait for its reply in `state`. Until it is written
    // only a stalled write ends the wait; onBleSent starts the reply timer.
    hidden function transmit(message, state) {
        mSentMs = null;
        mState = state;
        clearRetryTimer(); // or it would send this a second time
        armReplyTimerFor(WRITE_STALL_MS);
        mBle.send(message);
    }

    function onBleMessage(message) {
        if (mState == STATE_IDLE || mState == STATE_CONNECTING) {
            return;
        }
        // A malformed frame must not crash the app; ignore it and keep waiting
        // (the reply timer still bounds the operation).
        try {
            if (mState == STATE_WAIT_PAIR) {
                handlePairResponse(message);
                return;
            }
            var routable = TeslaProto.parseRoutable(message);
            if (!(mState == STATE_WAIT_SESSION ? mKey.isHandshakeReply(routable) : mKey.isForUs(routable))
                    || (routable.hasKey(:fromDomain) && routable[:fromDomain] != mDomain)) {
                TeslaLog.add("rx not for us");
                return;
            }
            if (mState == STATE_WAIT_SESSION) {
                handleSessionResponse(routable);
            } else if (mState == STATE_WAIT_RESULT) {
                // Encrypted replies must verify against our last command;
                // anything else is dropped (a forged "OK" must not show).
                if (!mKey.openReply(mDomain, routable)) {
                    TeslaLog.add("reply failed verification");
                    mRejectedReply = true;
                    return;
                }
                handleCommandResponse(routable);
            }
        } catch (e) {
            // Logged, not shown: the reply timer still ends the attempt.
            TeslaLog.add("error in reply: " + e.getErrorMessage());
            return;
        }
    }

    // The start of a reply to us whose end was lost. It can open a session (if
    // enough of its tag arrived, see TeslaKey.verifyInfo) or tell us that the
    // car refused, but never that a command worked, and it never makes us send
    // a command again.
    function onBleTruncated(message) {
        if (!isWaiting()) {
            return;
        }
        try {
            var routable = TeslaProto.parseTruncated(message);
            if (!(mState == STATE_WAIT_SESSION ? mKey.isHandshakeReply(routable) : mKey.isForUs(routable))
                    || (routable.hasKey(:fromDomain) && routable[:fromDomain] != mDomain)) {
                TeslaLog.add("rx not for us");
                return;
            }
            if (mState == STATE_WAIT_SESSION) {
                handleSessionResponse(routable);
                return;
            }
            var fault = routable.hasKey(:fault) ? routable[:fault] : 0;
            TeslaLog.add("answer cut off, fault " + fault);
            if (fault != 0 && !routable.hasKey(:gcmResponse) && !isRetryable(fault)
                    && !needsNewSession(fault)) {
                handleCommandResponse(routable);
            } else if (mCached || fault != 0 || !routable.hasKey(:sessionInfo)) {
                // (Else it is a late answer to a handshake.)
                mIncomplete = true;
                if (mCached && mSentMs != null) {
                    // Surely the answer to our command: don't wait long for more.
                    armReplyTimerFor(HANDSHAKE_SILENCE_MS);
                }
            }
        } catch (e) {
            TeslaLog.add("error in reply: " + e.getErrorMessage());
        }
    }

    // --- Pairing ------------------------------------------------------------

    // The add-key request is a raw ToVCSECMessage, so VCSEC may answer with a
    // raw FromVCSECMessage; newer firmware may wrap it in a RoutableMessage.
    // VCSEC first reports OPERATIONSTATUS_WAIT (waiting for the NFC tap) and
    // the reply carrying whitelistOperationStatus is terminal.
    hidden function handlePairResponse(message) {
        var vc;
        if (TeslaProto.isRoutable(message)) {
            var routable = TeslaProto.parseRoutable(message);
            if (routable.hasKey(:fault) && routable[:fault] != 0) {
                result(false, faultMessage(routable[:fault]));
                return;
            }
            if (!routable.hasKey(:payload)) {
                return;
            }
            vc = TeslaProto.parseFromVcsec(routable[:payload]);
        } else {
            vc = TeslaProto.parseFromVcsec(message);
        }

        if (vc.hasKey(:whitelistInfo)) {
            var info = vc[:whitelistInfo];
            if (info == TeslaProto.WL_INFO_NONE) {
                result(true, "Watch paired!");
            } else if (info == TeslaProto.WL_INFO_ALREADY_ON_WHITELIST) {
                result(true, "This watch is already paired.");
            } else {
                result(false, whitelistMessage(info));
            }
            return;
        }
        if (vc.hasKey(:nominalError)) {
            result(false, nominalMessage(vc[:nominalError]));
            return;
        }
        if (vc.hasKey(:opStatus) && vc[:opStatus] == TeslaProto.OPSTATUS_WAIT && !mPairWaiting) {
            mPairWaiting = true;
            report("Tap your key card on the console, then confirm on screen.");
            armReplyTimerFor(PAIR_TAP_TIMEOUT_MS);
        }
        // Anything else (empty / legacy status messages) is not terminal.
    }

    // --- Commands -----------------------------------------------------------

    hidden function handleSessionResponse(routable) {
        if (routable.hasKey(:fault) && routable[:fault] != 0) {
            TeslaLog.add("handshake fault " + routable[:fault]);
            failOrRetryHandshake(routable[:fault]);
            return;
        }
        var truncated = routable.hasKey(:truncated);
        if (!routable.hasKey(:sessionInfo) && !truncated) {
            return; // not the handshake reply; keep waiting
        }
        var status = mKey.applySessionInfo(mDomain, routable);
        TeslaLog.add("session " + (status == TeslaKey.SESSION_OK ? "ok"
            : (status == TeslaKey.SESSION_NOT_PAIRED ? "key not on car" : "invalid"))
            + (truncated ? describeCut(routable) : ""));
        if (truncated && status == TeslaKey.SESSION_INVALID) {
            if (!mChecking) {
                handshakeIncomplete();
            }
            return;
        }
        if (status == TeslaKey.SESSION_OK) {
            backdateClock();
        }
        if (status != TeslaKey.SESSION_OK) {
            // Possibly another Tesla: only its beacon was visible.
            clearReplyTimer();
            mState = STATE_CONNECTING;
            if (mBle.tryAnother()) {
                mAttempts = 0;
                mKey.resetSessions();
                return;
            }
        }
        if (status == TeslaKey.SESSION_NOT_PAIRED) {
            result(false, "Watch not paired with this car. Pair it first.");
            return;
        }
        if (status != TeslaKey.SESSION_OK) {
            result(false, "Handshake failed (check VIN)");
            return;
        }
        clearReplyTimer();
        mIncomplete = false;
        report(intentName() + "...");
        sendCommand();
    }

    // What arrived of a cut-off reply, for the log.
    function describeCut(routable) {
        return ", cut off: session info " + (routable.hasKey(:sessionInfo) ? "complete" : "incomplete")
            + ", tag " + (routable.hasKey(:sessionInfoTag) ? routable[:sessionInfoTag].size() : 0) + "B";
    }

    // Too little of the session info arrived. Ask again: how much gets through
    // varies.
    hidden function handshakeIncomplete() {
        mIncomplete = true;
        if (mSentMs == null || mRetryTimer != null) {
            return; // already asking again
        }
        if (mHandshakes < MAX_HANDSHAKE_RETRIES) {
            mHandshakes++;
            TeslaLog.add("handshake again (" + mHandshakes + ")");
            scheduleRetry();
        } else {
            result(false, INCOMPLETE);
        }
    }

    hidden function backdateClock() {
        var shift = mKey.backdateClock(mDomain, mBle.lastMessageStartedAt());
        if (shift > 0) {
            TeslaLog.add("car clock from first chunk, -" + shift + "ms");
        }
    }

    hidden function failOrRetryHandshake(fault) {
        if (isTransient(fault) && mAttempts < MAX_ATTEMPTS) {
            mAttempts++;
            report("Vehicle busy, retrying...");
            scheduleRetry();
            return;
        }
        result(false, faultMessage(fault));
    }

    hidden function sendCommand() {
        var payload = payloadForIntent();
        var cmd = mKey.buildCommand(mDomain, payload, mTtl);
        if (cmd == null) {
            result(false, "No session");
            return;
        }
        mAttempts++;
        mIncomplete = false;
        mRejectedReply = false; // late replies to an earlier attempt don't count
        transmit(cmd, STATE_WAIT_RESULT);
    }

    // VCSEC can send up to three replies to one command (protocol.md
    // "VCSEC application-layer responses"). For RKE and closure commands a
    // reply without commandStatus is terminal: empty means success,
    // nominalError means the car refused. OPERATIONSTATUS_WAIT means busy.
    hidden function handleCommandResponse(routable) {
        var hasInfo = routable.hasKey(:sessionInfo);
        var fault = routable.hasKey(:fault) ? routable[:fault] : 0;
        if (needsNewSession(fault)) {
            if (mCached) {
                replaceSession(fault);
                return;
            }
            if (mRefused) {
                TeslaLog.add("command fault " + fault + " again");
                result(false, faultMessage(fault));
                return;
            }
        }
        if (hasInfo) {
            // The car attaches fresh session info when it suspects a desync.
            if (mKey.refreshFromResponse(mDomain, routable)) {
                TeslaLog.add("session refreshed");
                backdateClock();
            }
        }

        if (fault != 0) {
            TeslaLog.add("command fault " + fault);
            if (fault == FAULT_RESPONSE_MTU_EXCEEDED) {
                result(true, intentName() + " sent");
            } else if (fault == FAULT_TIME_TO_LIVE_TOO_LONG && mTtl <= TeslaKey.COMMAND_TTL_SHORT) {
                // Already shortened: the same command would be refused again.
                result(false, faultMessage(fault));
            } else if (isRetryable(fault) && mAttempts < MAX_ATTEMPTS) {
                report("Retrying...");
                if (fault == FAULT_TIME_TO_LIVE_TOO_LONG) {
                    mTtl = TeslaKey.COMMAND_TTL_SHORT;
                    TeslaLog.add("shorter ttl " + mTtl + "s");
                }
                if (isTransient(fault)) {
                    scheduleRetry();
                } else {
                    sendCommand();
                }
            } else {
                result(false, faultMessage(fault));
            }
            return;
        }

        var op = routable.hasKey(:operationStatus) ? routable[:operationStatus] : TeslaProto.OPSTATUS_OK;
        if (op == TeslaProto.OPSTATUS_WAIT) {
            retryBusy();
            return;
        }
        if (op == TeslaProto.OPSTATUS_ERROR) {
            result(false, "Vehicle reported an error");
            return;
        }

        if (!routable.hasKey(:payload)) {
            if (hasInfo) {
                return; // session-info-only message; keep waiting
            }
            result(true, successMessage());
            return;
        }

        var vc = TeslaProto.parseFromVcsec(routable[:payload]);
        TeslaLog.add("answer " + TeslaLog.fields(routable[:payload])
            + (vc.hasKey(:opStatus) ? " status " + vc[:opStatus] : "")
            + (vc.hasKey(:nominalError) ? " error " + vc[:nominalError] : ""));
        if (vc.hasKey(:nominalError)) {
            mAnswered = true;
            result(false, nominalMessage(vc[:nominalError]));
            return;
        }
        if (!vc.hasKey(:opStatus)) {
            result(true, successMessage());
            return;
        }
        var vop = vc[:opStatus];
        if (vop == TeslaProto.OPSTATUS_WAIT) {
            retryBusy();
        } else if (vop == TeslaProto.OPSTATUS_ERROR) {
            if (vc.hasKey(:whitelistInfo) && vc[:whitelistInfo] != TeslaProto.WL_INFO_NONE) {
                result(false, whitelistMessage(vc[:whitelistInfo]));
            } else if (!vc.hasKey(:signedStatus)) {
                result(false, "Vehicle reported an error");
            }
            // Otherwise a legacy error notice: wait for the specific reply.
        }
        // OPERATIONSTATUS_OK with a commandStatus is not terminal; keep waiting.
    }

    hidden function retryBusy() {
        if (mAttempts < MAX_ATTEMPTS) {
            report("Vehicle busy, retrying...");
            scheduleRetry();
        } else {
            result(false, "Vehicle busy. Try again.");
        }
    }

    // The car refused a command made with the stored session, e.g. because it
    // restarted since: get a new session and send the command once more.
    hidden function replaceSession(fault) {
        TeslaLog.add("cached session refused, fault " + fault);
        mKey.dropSession();
        mCached = false;
        mRefused = true;
        if (fault == FAULT_TIME_TO_LIVE_TOO_LONG) {
            mTtl = TeslaKey.COMMAND_TTL_SHORT; // in case it was not the clock
        }
        mHandshakes = 0;
        mIncomplete = false;
        report("Authenticating...");
        sendHandshake();
    }

    // Faults that a new handshake can fix when the session came from storage.
    // The last two also come from another Tesla nearby; the handshake finds
    // out (see handleSessionResponse).
    hidden function needsNewSession(fault) {
        return fault == FAULT_INVALID_SIGNATURE
            || fault == FAULT_INVALID_TOKEN_OR_COUNTER
            || fault == FAULT_INCORRECT_EPOCH
            || fault == FAULT_TIME_EXPIRED
            || fault == FAULT_TIME_TO_LIVE_TOO_LONG
            || fault == FAULT_UNKNOWN_KEY
            || fault == FAULT_WRONG_PERSONALIZATION;
    }

    // Faults the reference client retries (pkg/protocol/error.go).
    hidden function isRetryable(fault) {
        return isTransient(fault)
            || fault == FAULT_INVALID_SIGNATURE
            || fault == FAULT_INVALID_TOKEN_OR_COUNTER
            || fault == FAULT_INCORRECT_EPOCH
            || fault == FAULT_TIME_EXPIRED
            || fault == FAULT_TIME_TO_LIVE_TOO_LONG;
    }

    // Faults that clear up by themselves after a short wait.
    hidden function isTransient(fault) {
        return fault == FAULT_BUSY || fault == FAULT_TIMEOUT || fault == FAULT_INTERNAL;
    }

    hidden function scheduleRetry() {
        TeslaLog.add("retry in " + RETRY_DELAY_MS + "ms");
        clearReplyTimer();
        clearRetryTimer();
        mRetryTimer = new Timer.Timer();
        mRetryTimer.start(method(:onRetryTimer), RETRY_DELAY_MS, false);
    }

    function onRetryTimer() {
        clearRetryTimer();
        if (mState == STATE_WAIT_SESSION) {
            sendHandshake();
        } else if (mState == STATE_WAIT_RESULT) {
            sendCommand();
        }
    }

    hidden function clearRetryTimer() {
        if (mRetryTimer != null) {
            mRetryTimer.stop();
            mRetryTimer = null;
        }
    }

    // --- Error text ---------------------------------------------------------

    hidden function faultMessage(fault) {
        if (fault == FAULT_UNKNOWN_KEY) { return "Key not recognized. Pair this watch first."; }
        if (fault == FAULT_INACTIVE_KEY) { return "This key has been disabled."; }
        if (fault == FAULT_INSUFFICIENT_PRIVILEGES) { return "Key role not allowed to do this."; }
        if (fault == FAULT_WRONG_PERSONALIZATION) { return "Wrong VIN for this car."; }
        if (fault == FAULT_REMOTE_ACCESS_DISABLED) { return "Mobile access is disabled in the car."; }
        if (fault == FAULT_REQUIRES_RESPONSE_ENCRYPTION) {
            return "Car requires encrypted replies (unsupported).";
        }
        if (fault == FAULT_BUSY || fault == FAULT_TIMEOUT || fault == FAULT_INTERNAL) {
            return "Vehicle busy. Try again.";
        }
        if (fault == FAULT_TIME_EXPIRED) {
            return "Bluetooth too slow: the command expired. Get closer.";
        }
        if (fault == FAULT_TIME_TO_LIVE_TOO_LONG) {
            return "Car refused how long the command is valid.";
        }
        return "Vehicle rejected command (fault " + fault + ")";
    }

    hidden function nominalMessage(code) {
        if (code == GENERIC_CLOSURES_OPEN) { return "A door or trunk is open."; }
        if (code == GENERIC_ALREADY_ON) { return "Already done."; }
        if (code == GENERIC_DISABLED_FOR_USER_COMMAND) { return "Disabled for this command."; }
        if (code == GENERIC_VEHICLE_NOT_IN_PARK) { return "Vehicle not in Park."; }
        if (code == GENERIC_UNAUTHORIZED) { return "Not authorized."; }
        if (code == GENERIC_NOT_ALLOWED_OVER_TRANSPORT) { return "Not allowed over Bluetooth."; }
        return intentName() + " refused (error " + code + ")";
    }

    hidden function whitelistMessage(info) {
        if (info == TeslaProto.WL_INFO_WHITELIST_FULL) { return "Car's key list is full."; }
        if (info == TeslaProto.WL_INFO_UI_DENIED) { return "Pairing denied on the car."; }
        if (info == TeslaProto.WL_INFO_TIMED_OUT_WAITING_FOR_TAP) { return "Timed out waiting for key card."; }
        if (info == TeslaProto.WL_INFO_TIMED_OUT_WAITING_FOR_UI_ACK) { return "Timed out waiting for confirmation."; }
        if (info == TeslaProto.WL_INFO_CANCELLED) { return "Pairing cancelled."; }
        return "Pairing failed (code " + info + ")";
    }

    // Every chunk of our last message was written. The add-key request gets
    // no reply we can rely on (Tesla's client and the tested Garmin app don't
    // wait for one either): the car now waits for the key card and the
    // touchscreen, so we are done.
    function onBleSent() {
        mSentMs = System.getTimer();
        if (mState == STATE_WAIT_PAIR) {
            result(true, "Request sent. Tap your key card on the console, then confirm on the car screen.");
        } else if (mState == STATE_WAIT_SESSION) {
            armReplyTimerFor(HANDSHAKE_SILENCE_MS);
        } else if (isWaiting()) {
            armReplyTimerFor(replyWaitMs(0));
        }
    }

    // One chunk of our message was written, more follow.
    function onBleChunkSent() {
        if (mState == STATE_WAIT_PAIR || isWaiting()) {
            armReplyTimerFor(WRITE_STALL_MS);
        }
    }

    // A chunk of an unfinished reply to us arrived: give the rest time.
    function onBleReplyChunk() {
        if (!isWaiting() || mSentMs == null || mReplyTimer == null) {
            return;
        }
        var ms = replyWaitMs(System.getTimer() - mSentMs);
        if (mState == STATE_WAIT_SESSION && ms > HANDSHAKE_SILENCE_MS) {
            ms = HANDSHAKE_SILENCE_MS; // the rest is probably lost: ask again
        }
        if (ms > 0) {
            var settle = mState == STATE_WAIT_SESSION && ms > SETTLE_MS && canVerifyPartial();
            armReplyTimerFor(settle ? SETTLE_MS : ms);
            mSettling = settle;
        } else {
            clearReplyTimer();
            onReplyTimeout();
        }
    }

    hidden function isWaiting() {
        return mState == STATE_WAIT_SESSION || mState == STATE_WAIT_RESULT;
    }

    // How much longer to wait for a reply, `sinceSentMs` after our message was
    // written: REPLY_TIMEOUT_MS, within REPLY_CAP_MS overall.
    function replyWaitMs(sinceSentMs) {
        var left = REPLY_CAP_MS - sinceSentMs;
        if (left < 0) {
            return 0;
        }
        return left < REPLY_TIMEOUT_MS ? left : REPLY_TIMEOUT_MS;
    }

    // A Tesla was picked and is being connected.
    function onBleFound() {
        report("Connecting...");
    }

    function onBleDisconnected() {
        if (mState != STATE_IDLE) {
            // Unexpected drop.
            clearReplyTimer();
            if (mState == STATE_WAIT_PAIR) {
                // onBleSent ends pairing, so the request was not fully written.
                result(false, "Disconnected before the request was sent. Try again.");
            } else if (mState == STATE_WAIT_RESULT && mSentMs != null) {
                result(false, "Disconnected. " + intentName() + " may have worked.");
            } else {
                result(false, "Disconnected");
            }
        }
    }

    function onBleError(msg) {
        result(false, msg);
    }

    // Test hook: replace the BLE layer (the simulator has none).
    (:debug)
    function setTestBle(ble) {
        mBle = ble;
    }

    // --- Timers / reporting -------------------------------------------------

    // Is enough of the handshake reply here to verify it?
    hidden function canVerifyPartial() {
        var part = mBle.partialReply();
        if (part == null) {
            return false;
        }
        try {
            var r = TeslaProto.parseTruncated(part);
            return r.hasKey(:sessionInfo) && r.hasKey(:sessionInfoTag)
                && r[:sessionInfoTag].size() >= TeslaCrypto.MIN_TAG_BYTES
                && !(r.hasKey(:fault) && r[:fault] != 0);
        } catch (e) {
            return false; // garbage, e.g. a chunk in the middle was lost
        }
    }

    // No chunk for SETTLE_MS: go on with what there is of the handshake reply.
    // If it does not verify, keep listening.
    hidden function checkPartial() {
        mChecking = true;
        mBle.checkPartialReply();
        mChecking = false;
        if (mState != STATE_WAIT_SESSION) {
            mBle.dropPartialReply();
        } else if (mRetryTimer == null) {
            armReplyTimerFor(HANDSHAKE_SILENCE_MS - SETTLE_MS);
        }
    }

    hidden function armReplyTimerFor(ms) {
        clearReplyTimer();
        mReplyTimer = new Timer.Timer();
        mReplyTimer.start(method(:onReplyTimeout), ms, false);
    }

    hidden function clearReplyTimer() {
        mSettling = false;
        if (mReplyTimer != null) {
            mReplyTimer.stop();
            mReplyTimer = null;
        }
    }

    function onReplyTimeout() {
        var settled = mSettling;
        clearReplyTimer();
        if (mState == STATE_IDLE) {
            return; // the attempt is over, keep its result
        }
        if (settled) {
            checkPartial();
            return;
        }
        if (isWaiting() && mSentMs != null) {
            mBle.handOverPartialReply();
            if (!isWaiting() || mReplyTimer != null || mRetryTimer != null) {
                return; // that was enough to go on with
            }
        }
        if (mState == STATE_WAIT_PAIR && mPairWaiting) {
            result(false, "Timed out waiting for key card.");
        } else if (mSentMs == null) {
            // Not fully written, so the car cannot have acted on it.
            result(false, "Bluetooth stalled while sending. Try again.");
        } else if (mState == STATE_WAIT_SESSION && mHandshakes < MAX_HANDSHAKE_RETRIES) {
            mHandshakes++;
            TeslaLog.add("no answer, handshake again (" + mHandshakes + ")");
            sendHandshake();
        } else if (mState == STATE_WAIT_RESULT) {
            // The car may have acted even though no reply arrived.
            if (mIncomplete) {
                result(false, "Incomplete reply. " + intentName() + " may have worked.");
            } else if (mRejectedReply) {
                result(false, "Reply failed verification. " + intentName() + " may have worked.");
            } else {
                result(false, "No reply. " + intentName() + " may have worked.");
            }
        } else {
            result(false, mIncomplete ? INCOMPLETE : "No response from vehicle");
        }
    }

    // Write out the log of the last attempt, if that is still to be done.
    function flushLog() {
        stopLogTimer();
        if (TeslaLog.gHeld != null) {
            TeslaLog.release();
        }
    }

    hidden function stopLogTimer() {
        if (mLogTimer != null) {
            mLogTimer.stop();
            mLogTimer = null;
        }
    }

    hidden function report(msg) {
        if (mSink != null) {
            mSink.onStatus(msg);
        }
    }

    hidden function result(ok, msg) {
        TeslaLog.add("rx chunks " + mBle.rxChunks());
        TeslaLog.add((ok ? "done: " : "failed: ") + msg);
        TeslaLog.add("total " + ((System.getTimer() - mStartMs) / 1000.0).format("%.1f") + "s, "
            + (mCached ? "cached session" : (mRefused ? "cached session refused" : "no cached session")));
        if (!ok && mState == STATE_WAIT_RESULT && mSentMs != null && !mAnswered) {
            // Sent, but refused or not clearly answered: maybe the session is
            // stale, so start the next command with a handshake.
            mKey.dropSession();
        }
        clearReplyTimer();
        clearRetryTimer();
        mBle.disconnect();
        mState = STATE_IDLE;
        // Write the log a little later: it takes a while, and the result
        // should be on the screen first.
        stopLogTimer();
        mLogTimer = new Timer.Timer();
        mLogTimer.start(method(:flushLog), LOG_DELAY_MS, false);
        if (mSink != null) {
            mSink.onResult(ok, msg);
        }
    }
}
