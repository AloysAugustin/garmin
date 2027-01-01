using Toybox.Lang;

// Reassembles the vehicle's messages from BLE chunks. Every message is a
// 2-byte big-endian length followed by that many bytes. Takes the time as an
// argument so that slow links can be tested.
//
// Chunks get lost: on an Instinct 2 often only the first 3-6 of a 9-chunk
// reply arrive, then the car's next message starts. So a chunk that looks like the
// start of a message always starts one. If that (or a long silence) leaves a
// reply to us unfinished, the part we have is handed over as truncated.
class TeslaFramer {

    // Same limit as the reference client.
    const MAX_MESSAGE_SIZE = 1024;
    // A partial message is given up only after this long without a chunk. The
    // reference client uses 1 s, but chunks were seen 3.5-5 s apart on an
    // Instinct 2.
    const GAP_TIMEOUT_MS = 30000;
    const CHUNK_SIZE = 20;

    hidden var mBuffer;
    hidden var mStartMs;    // when the first chunk of the buffered message came
    hidden var mLastMs;     // when the last chunk came
    hidden var mAddress;    // our routing address, may be empty
    hidden var mSkip;       // bytes still missing from a reply already taken

    function initialize() {
        mAddress = []b;
        clear();
    }

    // The routing address replies to us carry (empty: they carry none).
    function setAddress(address) {
        mAddress = address;
    }

    hidden function clear() {
        mBuffer = []b;
        mStartMs = null;
        mLastMs = null;
        mSkip = 0;
    }

    // Drop whatever is buffered, e.g. on a new connection.
    function reset(reason) {
        if (mBuffer.size() > 0) {
            TeslaLog.add("rx reset, lost " + mBuffer.size() + "B: " + reason);
        }
        clear();
    }

    // Add a chunk received at `now` (System.getTimer() time). Returns what it
    // completes or cuts off: [[message, time of its first chunk, truncated]].
    function push(chunk, now) {
        var done = [];
        if (mSkip > 0) {
            if (!startsMessage(chunk) && chunk.size() <= mSkip) {
                mSkip -= chunk.size(); // late, we went on without it
                return done;
            }
            mSkip = 0;
        }
        if (mBuffer.size() > 0) {
            var cut = null;
            if (startsMessage(chunk)) {
                cut = "next message";
            } else if (now - mLastMs > GAP_TIMEOUT_MS) {
                cut = "gap " + (now - mLastMs) + "ms";
            }
            if (cut != null) {
                var partial = takePartial();
                if (partial != null) {
                    done.add(partial);
                }
                reset(cut);
            }
        }
        if (mBuffer.size() == 0) {
            mStartMs = now;
        }
        mLastMs = now;
        mBuffer.addAll(chunk);

        while (mBuffer.size() >= 2) {
            var len = ((mBuffer[0] & 0xff) << 8) | (mBuffer[1] & 0xff);
            if (len > MAX_MESSAGE_SIZE) {
                reset("length " + len); // garbage; resync on the next chunk
                break;
            }
            if (mBuffer.size() < 2 + len) {
                break; // wait for more chunks
            }
            done.add([mBuffer.slice(2, 2 + len), mStartMs, false]);
            mBuffer = mBuffer.slice(2 + len, mBuffer.size());
            mStartMs = now; // what follows came in this chunk
        }
        return done;
    }

    // The unfinished reply to us, as push() returns it, or null if there is
    // none. It stays in the buffer and can still be completed.
    function peekPartial() {
        return replyInProgress() ? [mBuffer.slice(2, null), mStartMs, true] : null;
    }

    // The same, but take it out of the buffer. If the rest of it still comes,
    // it is ignored.
    function takePartial() {
        var partial = peekPartial();
        if (partial != null) {
            var missing = 2 + (((mBuffer[0] & 0xff) << 8) | (mBuffer[1] & 0xff)) - mBuffer.size();
            clear();
            mSkip = missing;
        }
        return partial;
    }

    // Part of a reply to us (not of the car's own messages) is buffered.
    function replyInProgress() {
        return mBuffer.size() > 2 && isReplyStart(mBuffer.slice(2, null));
    }

    // Does this chunk start a message? Seen: 00 1f 1a and 00 29 32 (the car's
    // own messages) and 00 xx 32 (replies). 00 xx 3a is a reply without
    // to_destination. A first chunk is full unless its message is shorter, so
    // the short last chunk of a message is not mistaken for one.
    function startsMessage(chunk) {
        if (chunk.size() < 3 || chunk[0] != 0) {
            return false;
        }
        var len = chunk[1] & 0xff;
        var first = chunk[2] & 0xff;
        return (first == 0x32 || first == 0x3a || (first == 0x1a && len == 0x1f))
            && (chunk.size() >= CHUNK_SIZE || chunk.size() >= 2 + len);
    }

    // Does this (possibly unfinished) message look like a reply to us? It
    // starts with to_destination (0x32): { routing_address } for a reply,
    // { domain } for a broadcast. A reply to a request without an address has
    // an empty to_destination, or none and starts with from_destination (0x3a).
    function isReplyStart(message) {
        if (message.size() < 2) {
            return false;
        }
        var first = message[0] & 0xff;
        if (first == 0x3a || (first == 0x32 && message[1] == 0)) {
            return true;
        }
        if (first != 0x32 || message.size() < 4 || (message[2] & 0xff) != 0x12) {
            return false;
        }
        if (message[3] == 0) {
            return true;
        }
        if (message[3] != mAddress.size()) {
            return false; // addressed to someone else
        }
        for (var i = 0; i < mAddress.size() && 4 + i < message.size(); i++) {
            if ((message[4 + i] & 0xff) != (mAddress[i] & 0xff)) {
                return false;
            }
        }
        return true;
    }
}
