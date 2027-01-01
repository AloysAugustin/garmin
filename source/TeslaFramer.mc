using Toybox.Lang;

// Reassembles the vehicle's messages from BLE chunks. Every message is a
// 2-byte big-endian length followed by that many bytes. Takes the time as an
// argument so that slow links can be tested.
class TeslaFramer {

    // Same limit as the reference client.
    const MAX_MESSAGE_SIZE = 1024;
    // A partial message is given up only after this long without a chunk. The
    // reference client uses 1 s, but chunks were seen 3.5-5 s apart on an
    // Instinct 2, and dropping the start of a message also misreads the rest.
    const GAP_TIMEOUT_MS = 30000;
    // First byte of a message addressed to us (to_destination, field 6). The
    // messages the car sends on its own start with something else (0x1a).
    const REPLY_FIRST_BYTE = 0x32;

    hidden var mBuffer;
    hidden var mStartMs;    // when the first chunk of the buffered message came
    hidden var mLastMs;     // when the last chunk came

    function initialize() {
        mBuffer = []b;
        mStartMs = null;
        mLastMs = null;
    }

    // Drop whatever is buffered, e.g. on a new connection.
    function reset(reason) {
        if (mBuffer.size() > 0) {
            TeslaLog.add("rx reset, lost " + mBuffer.size() + "B: " + reason);
        }
        mBuffer = []b;
        mStartMs = null;
        mLastMs = null;
    }

    // Add a chunk received at `now` (System.getTimer() time). Returns the
    // messages it completes: [[message, time of its first chunk], ...].
    function push(chunk, now) {
        if (mLastMs != null && now - mLastMs > GAP_TIMEOUT_MS) {
            reset("gap " + (now - mLastMs) + "ms");
        }
        if (mBuffer.size() == 0) {
            mStartMs = now;
        }
        mLastMs = now;
        mBuffer.addAll(chunk);

        var done = [];
        while (mBuffer.size() >= 2) {
            var len = ((mBuffer[0] & 0xff) << 8) | (mBuffer[1] & 0xff);
            if (len > MAX_MESSAGE_SIZE) {
                reset("length " + len); // garbage; resync on the next chunk
                break;
            }
            if (mBuffer.size() < 2 + len) {
                break; // wait for more chunks
            }
            done.add([mBuffer.slice(2, 2 + len), mStartMs]);
            mBuffer = mBuffer.slice(2 + len, mBuffer.size());
            mStartMs = now; // what follows came in this chunk
        }
        return done;
    }

    // Part of a reply to us (not of the car's own messages) is buffered.
    function replyInProgress() {
        return mBuffer.size() >= 3 && (mBuffer[2] & 0xff) == REPLY_FIRST_BYTE;
    }
}
