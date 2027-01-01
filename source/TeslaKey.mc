using Toybox.Application;
using Toybox.Cryptography;
using Toybox.System;
using Toybox.Time;
using Toybox.Lang;

// TeslaKey holds all persistent key material and per-domain session state, and
// turns high-level intents ("unlock") into the exact bytes to put on the wire.
//
// It is transport-agnostic: it produces request ByteArrays and consumes response
// ByteArrays. The BLE layer (TeslaBle) is responsible for actually moving bytes.
class TeslaKey {

    // Persisted storage keys.
    const STORE_PRIV = "clientPriv";
    const STORE_PUB = "clientPub";
    const STORE_VIN = "vin";
    const STORE_ADDRESS_LENGTH = "addrLen";
    const STORE_SESSION = "session";

    // Length of the routing address we ask the car to reply to. Tesla's client
    // uses 16 bytes, but the car repeats it in its reply, and an Instinct 2
    // often loses the end of that: the shorter the address, the sooner enough
    // of the integrity tag has arrived. 1 byte works on a real car. The BLE
    // test stores the length that worked.
    const DEFAULT_ADDRESS_LENGTH = 1;

    // How far in the future (vehicle seconds) a command is valid.
    const COMMAND_TTL = 30;
    // Used instead if the car answers TIME_TO_LIVE_TOO_LONG.
    const COMMAND_TTL_SHORT = 15;
    // Requests per session whose replies are still recognised.
    const MAX_CHALLENGES = 6;
    // Longest time a reply may have taken to arrive, see backdateClock().
    const MAX_BACKDATE_MS = 60000;

    // applySessionInfo() results.
    enum {
        SESSION_OK,
        SESSION_NOT_PAIRED,
        SESSION_INVALID
    }

    hidden var mPriv;        // ByteArray, 32 bytes
    hidden var mPub;         // ByteArray, 65 bytes (0x04||X||Y)
    hidden var mVin;         // String (17 chars) or null
    hidden var mEncrypt;     // Boolean: AES-GCM commands + encrypted replies

    // Per-domain session state, keyed by domain Number.
    //   { :key, :vehiclePub, :epoch, :counter, :clockTime, :timerMs, :verified,
    //     :challenges (uuids of the last requests, newest last, one of which a
    //     session info reply must be signed for),
    //     :offset (car clock minus Time.now(), set when first stored),
    //     :requestHash (binds encrypted replies to the last command),
    //     :replyCounters (counters of replies accepted for that command) }
    hidden var mSessions;

    // The routing address for the current BLE connection: random, possibly
    // empty (requests then have no from_destination).
    hidden var mRoutingAddr;
    hidden var mAddressLength;

    function initialize() {
        mSessions = {};
        loadKeyPair();
        loadVin();
        loadEncrypt();
        loadAddressLength();
        newRoutingAddress();
    }

    // --- Identity / key material -------------------------------------------

    // The private key is stored in Connect IQ's native byte order; the public
    // key is re-derived from it in Tesla's format on every load (builds before
    // this one stored a native-format public key, which the car cannot use).
    hidden function loadKeyPair() {
        mPriv = Application.Storage.getValue(STORE_PRIV);
        if (mPriv == null) {
            mPriv = TeslaCrypto.generatePrivateKey();
            Application.Storage.setValue(STORE_PRIV, mPriv);
            dropSession();
        }
        mPub = TeslaCrypto.publicKeyFromPrivate(mPriv);
        Application.Storage.deleteValue(STORE_PUB);
    }

    // Public key bytes (65-byte uncompressed point) - this is the identity the
    // vehicle whitelists.
    function publicKey() {
        return mPub;
    }

    function publicKeyHex() {
        return TeslaCrypto.toHex(mPub);
    }

    // --- VIN ----------------------------------------------------------------

    hidden function loadVin() {
        // Prefer the Garmin Connect app setting, fall back to anything stored.
        var v = null;
        try {
            v = Application.Properties.getValue("vin");
        } catch (e) {
            v = null;
        }
        if (v == null || !(v instanceof Lang.String) || v.length() != 17) {
            v = Application.Storage.getValue(STORE_VIN);
        }
        if (v != null && v instanceof Lang.String && v.length() == 17) {
            mVin = v.toUpper();
        } else {
            mVin = null;
        }
    }

    // Called when the user edits app settings in Garmin Connect.
    function reloadSettings() {
        var before = mVin;
        loadVin();
        if (before == null || !before.equals(mVin)) {
            dropSession();
        }
        loadEncrypt();
    }

    // --- Encryption setting -------------------------------------------------

    hidden function loadEncrypt() {
        var v = null;
        try {
            v = Application.Properties.getValue("encrypt");
        } catch (e) {
            v = null;
        }
        mEncrypt = (v == true);
    }

    function encrypts() {
        return mEncrypt;
    }

    function setVin(vin) {
        mVin = vin.toUpper();
        dropSession();
        Application.Storage.setValue(STORE_VIN, mVin);
    }

    function hasVin() {
        return mVin != null;
    }

    function vin() {
        return mVin;
    }

    hidden function vinBytes() {
        return TeslaCrypto.strBytes(mVin);
    }

    // The BLE advertisement local name the vehicle broadcasts:
    //   "S" + lower-case hex of SHA1(VIN)[:8] + "C"
    function localName() {
        var digest = TeslaCrypto.sha1(vinBytes());
        return "S" + TeslaCrypto.toHex(digest.slice(0, 8)) + "C";
    }

    // --- Connection-scoped state -------------------------------------------

    function newRoutingAddress() {
        mRoutingAddr = mAddressLength == 0 ? []b : Cryptography.randomBytes(mAddressLength);
    }

    function routingAddress() {
        return mRoutingAddr;
    }

    // Use the stored length again (after the BLE test tried others).
    function loadAddressLength() {
        var n = Application.Storage.getValue(STORE_ADDRESS_LENGTH);
        mAddressLength = (n instanceof Lang.Number && n >= 0 && n <= 16)
            ? n : DEFAULT_ADDRESS_LENGTH;
    }

    // For the next newRoutingAddress(); not stored.
    function setAddressLength(n) {
        mAddressLength = n;
    }

    function storeAddressLength() {
        Application.Storage.setValue(STORE_ADDRESS_LENGTH, mAddressLength);
    }

    function addressLength() {
        return mAddressLength;
    }

    // Drop all session state (e.g. on disconnect). The stored session stays.
    function resetSessions() {
        mSessions = {};
    }

    function hasSession(domain) {
        return mSessions.hasKey(domain) && mSessions[domain][:verified];
    }

    // True if a vehicle reply is addressed to this connection. Replies carry
    // our routing address in to_destination. Anything else (a broadcast, a
    // message to a domain, another client's reply) is not for us: Tesla's
    // client drops those too (internal/dispatcher), and taking one for our
    // reply could show a false "OK".
    //
    // A reply without an address (we may have sent none) only counts if it
    // names one of our requests, or is encrypted: openReply() then checks that
    // it answers our last command.
    function isForUs(routable) {
        if (hasAddress(routable)) {
            return TeslaCrypto.constantTimeEquals(routable[:toAddress], mRoutingAddr);
        }
        if (routable.hasKey(:toDomain)) {
            return false; // a broadcast
        }
        return routable.hasKey(:gcmResponse)
            || (routable.hasKey(:requestUuid) && isOurRequest(routable[:requestUuid]));
    }

    // The same while waiting for session info. That is only accepted with a
    // tag for one of our requests, so without an address it may be looked at
    // too, and so may a cut-off reply (its request uuid comes last).
    function isHandshakeReply(routable) {
        return isForUs(routable)
            || (!hasAddress(routable) && !routable.hasKey(:toDomain)
                && !routable.hasKey(:fault)
                && (routable.hasKey(:sessionInfo) || routable.hasKey(:truncated)));
    }

    hidden function hasAddress(routable) {
        return routable.hasKey(:toAddress) && routable[:toAddress].size() > 0;
    }

    hidden function isOurRequest(uuid) {
        var sessions = mSessions.values();
        for (var i = 0; i < sessions.size(); i++) {
            var list = sessions[i].hasKey(:challenges) ? sessions[i][:challenges] : [];
            for (var j = 0; j < list.size(); j++) {
                if (TeslaCrypto.constantTimeEquals(uuid, list[j])) {
                    return true;
                }
            }
        }
        return false;
    }

    // The car read its clock when it started sending the session info, but on
    // a watch the last 20-byte chunk can arrive 30-45 s later (3.5-5 s per
    // chunk on an Instinct 2). Date the clock from the first chunk
    // (`startedMs`, System.getTimer() time), or every command expires that
    // much early. Capped because the BLE framing is not authenticated: a relay
    // faking an early start could stretch a command's validity by the cap.
    function backdateClock(domain, startedMs) {
        if (!hasSession(domain) || startedMs == null) {
            return 0;
        }
        var sess = mSessions[domain];
        var shift = sess[:timerMs] - startedMs;
        if (shift <= 0) {
            return 0;
        }
        if (shift > MAX_BACKDATE_MS) {
            shift = MAX_BACKDATE_MS;
        }
        sess[:timerMs] = sess[:timerMs] - shift;
        sess[:offset] = null;
        return shift;
    }

    // --- Handshake ----------------------------------------------------------

    // Build the handshake request for a domain. The request uuid doubles as
    // the challenge the vehicle binds into its session-info HMAC.
    function buildHandshake(domain) {
        var uuid = Cryptography.randomBytes(16);
        // A repeated handshake keeps the earlier uuids: the car may still be
        // answering the previous one.
        var sess = mSessions[domain];
        if (sess == null || sess[:verified]) {
            sess = { :challenges => [], :verified => false };
            mSessions[domain] = sess;
        }
        addChallenge(sess, uuid);
        return TeslaProto.handshakeRequest(domain, mPub, mRoutingAddr, uuid);
    }

    hidden function addChallenge(sess, uuid) {
        if (!sess.hasKey(:challenges)) {
            sess[:challenges] = [];
        }
        var list = sess[:challenges];
        list.add(uuid);
        if (list.size() > MAX_CHALLENGES) {
            sess[:challenges] = list.slice(1, null);
        }
    }

    // True if the session info in a reply is signed for one of our recent
    // requests. VCSEC usually doesn't say which one; if it echoes a
    // request_uuid, only that one counts. Of a reply that was cut off, the
    // part of the tag that arrived must match, at least MIN_TAG_BYTES of it.
    hidden function verifyInfo(key, sess, routable) {
        var echoed = routable.hasKey(:requestUuid) && routable[:requestUuid].size() > 0
            ? routable[:requestUuid] : null;
        var list = sess.hasKey(:challenges) ? sess[:challenges] : [];
        for (var i = list.size() - 1; i >= 0; i--) {
            if (echoed != null && !TeslaCrypto.constantTimeEquals(echoed, list[i])) {
                continue;
            }
            var ok = routable.hasKey(:truncated)
                ? TeslaCrypto.verifyTruncatedSessionInfo(key, vinBytes(), list[i],
                    routable[:sessionInfo], routable[:sessionInfoTag])
                : TeslaCrypto.verifySessionInfo(key, vinBytes(), list[i],
                    routable[:sessionInfo], routable[:sessionInfoTag]);
            if (ok) {
                return true;
            }
        }
        return false;
    }

    // Consume a handshake response (from parseRoutable or parseTruncated, which
    // leaves out session info that is not complete). Derives the
    // shared key, verifies the session-info HMAC, and records session state.
    // Returns SESSION_OK, SESSION_NOT_PAIRED or SESSION_INVALID.
    function applySessionInfo(domain, routable) {
        var sess = mSessions[domain];
        if (sess == null || !routable.hasKey(:sessionInfo)) {
            return SESSION_INVALID;
        }
        var encoded = routable[:sessionInfo];
        var info = TeslaProto.parseSessionInfo(encoded);
        if (info[:status] == TeslaProto.SESSION_INFO_STATUS_KEY_NOT_ON_WHITELIST) {
            return SESSION_NOT_PAIRED;
        }
        if (info[:publicKey] == null || info[:epoch] == null) {
            return SESSION_INVALID;
        }

        var key = null;
        try {
            key = TeslaCrypto.deriveSharedKey(mPriv, info[:publicKey]);
        } catch (e) {
            // Not a point on the curve, e.g. because a chunk in the middle of
            // the reply was lost.
        }
        if (key == null) {
            return SESSION_INVALID;
        }

        // The integrity tag is mandatory: session info without a valid tag
        // must be discarded (protocol.md "Session state").
        if (!routable.hasKey(:sessionInfoTag)) {
            return SESSION_INVALID;
        }
        if (!verifyInfo(key, sess, routable)) {
            return SESSION_INVALID;
        }

        mSessions[domain] = {
            :key => key,
            :vehiclePub => info[:publicKey],
            :epoch => info[:epoch],
            :counter => info[:counter],
            :clockTime => info[:clockTime],
            :timerMs => System.getTimer(),
            :verified => true,
            :challenges => sess[:challenges]
        };
        return SESSION_OK;
    }

    // Resync from session info the vehicle attached to an error reply (used to
    // recover from counter/epoch/time faults before retrying). The info is only
    // applied if its HMAC verifies against the request it answers. Following
    // protocol.md, the counter never rolls back unless the epoch changes, and
    // clock time never goes backwards within an epoch.
    function refreshFromResponse(domain, routable) {
        if (!routable.hasKey(:sessionInfo) || !routable.hasKey(:sessionInfoTag)
                || !hasSession(domain)) {
            return false;
        }
        var sess = mSessions[domain];
        var encoded = routable[:sessionInfo];
        if (!verifyInfo(sess[:key], sess, routable)) {
            return false;
        }
        var info = TeslaProto.parseSessionInfo(encoded);
        if (info[:epoch] == null
                || (info[:publicKey] != null
                    && !TeslaCrypto.constantTimeEquals(info[:publicKey], sess[:vehiclePub]))) {
            return false;
        }
        var newEpoch = !TeslaCrypto.constantTimeEquals(info[:epoch], sess[:epoch]);
        if (newEpoch) {
            sess[:epoch] = info[:epoch];
            sess[:counter] = info[:counter];
        } else if (info[:clockTime] < sess[:clockTime]) {
            return false; // stale
        } else if (info[:counter] > sess[:counter]) {
            sess[:counter] = info[:counter];
        }
        sess[:clockTime] = info[:clockTime];
        sess[:timerMs] = System.getTimer();
        sess[:offset] = null;
        return true;
    }

    // --- Stored session -----------------------------------------------------
    //
    // The verified VCSEC session is kept between uses, so that a command needs
    // no handshake (protocol.md "Caching session state"). One ByteArray:
    //   version (1) | binding (8) | K (16) | car public key (65) | epoch (16)
    //   | counter (4) | car clock minus Time.now() in seconds (4)
    // The binding is a hash of the VIN and our public key: a session made for
    // another car or key is never used. K is as secret as our private key,
    // which is stored the same way: never log it.

    const SESSION_VERSION = 1;
    const SESSION_SIZE = 114;

    // Forget the session, here and in storage.
    function dropSession() {
        mSessions = {};
        Application.Storage.deleteValue(STORE_SESSION);
    }

    // Use the stored session. Returns false if there is none for this car.
    function restoreSession() {
        var b = Application.Storage.getValue(STORE_SESSION);
        if (b == null) {
            return false;
        }
        if (!(b instanceof Lang.ByteArray) || b.size() != SESSION_SIZE || b[0] != SESSION_VERSION
                || !TeslaCrypto.constantTimeEquals(b.slice(1, 9), sessionBinding())) {
            dropSession();
            return false;
        }
        var offset = getInt32(b, 110);
        mSessions[TeslaProto.DOMAIN_VEHICLE_SECURITY] = {
            :key => b.slice(9, 25),
            :vehiclePub => b.slice(25, 90),
            :epoch => b.slice(90, 106),
            :counter => getInt32(b, 106),
            :clockTime => Time.now().value() + offset,
            :timerMs => System.getTimer(),
            :offset => offset,
            :verified => true,
            :challenges => []
        };
        return true;
    }

    // Called with the counter of a command before it is sent, so that no
    // counter is ever used twice, whatever happens next.
    hidden function storeSession(domain, sess) {
        if (domain != TeslaProto.DOMAIN_VEHICLE_SECURITY || sess[:vehiclePub] == null
                || sess[:epoch].size() != 16) {
            return;
        }
        if (sess[:offset] == null) {
            // Only once per handshake: each conversion rounds to a second, and
            // doing it for every command would add up.
            sess[:offset] = vehicleClockNow(sess) - Time.now().value();
        }
        var b = []b;
        b.add(SESSION_VERSION);
        b.addAll(sessionBinding());
        b.addAll(sess[:key]);
        b.addAll(sess[:vehiclePub]);
        b.addAll(sess[:epoch]);
        addInt32(b, sess[:counter]);
        addInt32(b, sess[:offset]);
        try {
            Application.Storage.setValue(STORE_SESSION, b);
        } catch (e) {
            // E.g. storage full. An old counter must not stay behind.
            Application.Storage.deleteValue(STORE_SESSION);
            TeslaLog.add("session not stored: " + e.getErrorMessage());
        }
    }

    hidden function sessionBinding() {
        var b = vinBytes();
        b.addAll(mPub);
        return TeslaCrypto.sha256(b).slice(0, 8);
    }

    hidden function addInt32(b, n) {
        for (var shift = 24; shift >= 0; shift -= 8) {
            b.add((n >> shift) & 0xff);
        }
    }

    hidden function getInt32(b, at) {
        return ((b[at] & 0xff) << 24) | ((b[at + 1] & 0xff) << 16)
            | ((b[at + 2] & 0xff) << 8) | (b[at + 3] & 0xff);
    }

    // The counter of the last command, for the log.
    function lastCounter(domain) {
        return hasSession(domain) ? mSessions[domain][:counter] : 0;
    }

    // --- Command construction ----------------------------------------------

    // Estimated current vehicle clock (seconds) for a domain.
    hidden function vehicleClockNow(sess) {
        var elapsedMs = System.getTimer() - sess[:timerMs];
        if (elapsedMs < 0) {
            elapsedMs = 0;
        }
        return sess[:clockTime] + (elapsedMs / 1000);
    }

    // Wrap a plaintext command payload P for `domain`, valid for `ttl` vehicle
    // seconds from now, into a signed
    // RoutableMessage. Returns the ByteArray to send, or null if no session.
    // The session is stored with the new counter before this returns.
    function buildCommand(domain, plaintext, ttl) {
        if (!hasSession(domain)) {
            return null;
        }
        var sess = mSessions[domain];
        sess[:counter] = sess[:counter] + 1;
        storeSession(domain, sess);
        var counter = sess[:counter];
        var expiresAt = vehicleClockNow(sess) + ttl;

        var uuid = Cryptography.randomBytes(16);
        addChallenge(sess, uuid);
        sess[:replyCounters] = [];

        if (mEncrypt) {
            return buildEncryptedCommand(domain, sess, plaintext, counter, expiresAt,
                Cryptography.randomBytes(TeslaGcm.NONCE_SIZE), uuid);
        }

        var metadata = TeslaCrypto.commandMetadata(
            TeslaCrypto.SIGNATURE_TYPE_HMAC_PERSONALIZED,
            domain,
            vinBytes(),
            sess[:epoch],
            expiresAt,
            counter,
            0 /* flags */);

        var tag = TeslaCrypto.commandTag(sess[:key], metadata, plaintext);
        sess[:requestHash] = TeslaCrypto.requestHash(
            TeslaCrypto.SIGNATURE_TYPE_HMAC_PERSONALIZED, tag, domain);

        return TeslaProto.signedCommand(
            domain, plaintext, mPub, mRoutingAddr,
            sess[:epoch], counter, expiresAt, tag, uuid);
    }

    // AES-GCM variant: P is encrypted under K with AAD = SHA256(M), and the
    // vehicle is asked to encrypt its reply. `nonce` must be fresh random
    // bytes for every message (GCM breaks if a nonce is reused under K).
    function buildEncryptedCommand(domain, sess, plaintext, counter, expiresAt, nonce, uuid) {
        var flags = TeslaCrypto.FLAG_ENCRYPT_RESPONSE_MASK;
        var metadata = TeslaCrypto.commandMetadata(
            TeslaCrypto.SIGNATURE_TYPE_AES_GCM_PERSONALIZED,
            domain,
            vinBytes(),
            sess[:epoch],
            expiresAt,
            counter,
            flags);
        var sealed = TeslaGcm.encrypt(sess[:key], nonce, plaintext, TeslaCrypto.sha256(metadata));
        sess[:requestHash] = TeslaCrypto.requestHash(
            TeslaCrypto.SIGNATURE_TYPE_AES_GCM_PERSONALIZED, sealed[1], domain);
        return TeslaProto.encryptedCommand(domain, sealed[0], mPub, mRoutingAddr, {
            :epoch => sess[:epoch], :nonce => nonce, :counter => counter,
            :expiresAt => expiresAt, :tag => sealed[1]
        }, uuid, flags);
    }

    // Decrypt a reply to the last command in place. Plaintext replies pass
    // through unchanged (vehicles before firmware 2024.38 ignore
    // FLAG_ENCRYPT_RESPONSE, and the reference client accepts them too).
    // Returns false if the reply must be dropped: its tag does not verify
    // against our last request, or its counter was already used (replay).
    function openReply(domain, routable) {
        if (!routable.hasKey(:gcmResponse)) {
            return true;
        }
        if (!hasSession(domain) || mSessions[domain][:requestHash] == null) {
            return false;
        }
        var sess = mSessions[domain];
        var gcm = routable[:gcmResponse];
        var counter = gcm[:counter];
        if (sess[:replyCounters].indexOf(counter) >= 0) {
            return false;
        }
        var metadata = TeslaCrypto.responseMetadata(
            routable.hasKey(:fromDomain) ? routable[:fromDomain] : domain,
            vinBytes(),
            counter,
            routable.hasKey(:flags) ? routable[:flags] : 0,
            sess[:requestHash],
            routable.hasKey(:fault) ? routable[:fault] : 0);
        var ciphertext = routable.hasKey(:payload) ? routable[:payload] : []b;
        var plaintext = TeslaGcm.decrypt(sess[:key], gcm[:nonce], ciphertext,
            TeslaCrypto.sha256(metadata), gcm[:tag]);
        if (plaintext == null) {
            return false;
        }
        sess[:replyCounters].add(counter);
        if (routable.hasKey(:payload)) {
            routable[:payload] = plaintext;
        }
        return true;
    }

    // Test hook: install a verified session without a handshake.
    (:debug)
    function setTestSession(domain, key, epoch, counter, clockTime) {
        mSessions[domain] = {
            :key => key, :epoch => epoch, :counter => counter,
            :clockTime => clockTime, :timerMs => System.getTimer(),
            :verified => true, :replyCounters => []
        };
        return mSessions[domain];
    }

    (:debug)
    function setTestIdentity(priv, vin, routingAddr) {
        mPriv = priv;
        mPub = TeslaCrypto.publicKeyFromPrivate(priv);
        mVin = vin;
        mRoutingAddr = routingAddr;
    }

    // Build the unsigned add-key (pairing) envelope.
    function buildAddKey(role) {
        return TeslaProto.addKeyEnvelope(mPub, role, TeslaProto.FORM_FACTOR_ANDROID);
    }
}
