using Toybox.System;
using Toybox.Time;
using Toybox.Time.Gregorian;
using Toybox.Lang;

// Log of each attempt, for finding out at a computer why something failed at
// the car. It is only printed: on a watch that goes to
// GARMIN/APPS/LOGS/<prg name>.TXT, and only if someone created that file (empty,
// over USB). The watch itself limits it: at 5 KB (64 KB from API 6.0) the file
// becomes <prg name>.BAK, replacing the last one. Nothing is kept in Storage.
//
// It records steps, sizes, times, protobuf field numbers, signal strengths,
// status codes and the first 3 bytes of each chunk: never our keys, session
// keys or the VIN.
module TeslaLog {

    // Most entries kept in memory between hold() and release(). Chunks stop
    // earlier, so that the steps and the car's answer always fit.
    const MAX_HELD = 170;
    const MAX_HELD_CHUNKS = 140;

    var gStart = 0;
    var gHeld = null;     // entries of a hold(), null when not holding

    // Starts a new attempt: "== title hh:mm".
    function begin(title) {
        gStart = System.getTimer();
        var t = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        append("== " + title + " " + t.hour.format("%02d") + ":" + t.min.format("%02d"));
    }

    // One step, prefixed with seconds since begin().
    function add(msg) {
        log(msg, null, null);
    }

    // One BLE chunk: `kind` ("rx", "w"), its bytes and an optional note.
    function chunk(kind, bytes, note) {
        if (gHeld == null || gHeld.size() < MAX_HELD_CHUNKS) {
            log(kind, bytes, note);
        }
    }

    // One complete message: `kind` ("tx", "msg") and its bytes.
    function message(kind, bytes) {
        log(kind, bytes, :fields);
    }

    // --- Silent logging -------------------------------------------------------
    //
    // Between hold() and release() entries only go to memory, unformatted: no
    // println and no protobuf decoding while the link is busy.

    // (Does nothing if already holding.)
    function hold() {
        if (gHeld == null) {
            gHeld = [];
        }
    }

    // The entries so far: [time, text or kind, bytes, note], or for a received
    // chunk only a ByteArray: 3 bytes for the time since begin(), its size and
    // its first 3 bytes. There can be over 100 of those and memory is short: as
    // arrays they crashed the Instinct 2 with "Out Of Memory".
    function held() {
        return gHeld == null ? [] : gHeld;
    }

    // Write out everything held, with the times it happened, and stop holding.
    function release() {
        var entries = held();
        gHeld = null;
        for (var i = 0; i < entries.size(); i++) {
            append(format(entries[i]));
        }
        if (entries.size() >= MAX_HELD_CHUNKS) {
            append("(log full: later chunks are missing)");
        }
    }

    function log(text, bytes, note) {
        var now = System.getTimer();
        if (gHeld == null) {
            append(format([now, text, bytes, note]));
        } else if (gHeld.size() < MAX_HELD) {
            if ("rx".equals(text)) {
                var t = now - gStart;
                var packed = []b;
                packed.add((t >> 16) & 0xff);
                packed.add((t >> 8) & 0xff);
                packed.add(t & 0xff);
                packed.add(bytes.size() & 0xff);
                packed.addAll(start(bytes));
                gHeld.add(packed);
            } else {
                gHeld.add([now, text, bytes, note]);
            }
        }
    }

    function start(bytes) {
        return bytes.size() < 3 ? bytes : bytes.slice(0, 3);
    }

    // "12.3 rx 20B 009c32" from an entry as described at held().
    function format(entry) {
        if (entry instanceof Lang.ByteArray) {
            var t = ((entry[0] & 0xff) << 16) | ((entry[1] & 0xff) << 8) | (entry[2] & 0xff);
            return seconds(t) + " rx " + (entry[3] & 0xff) + "B " + TeslaCrypto.toHex(entry.slice(4, null));
        }
        var line = seconds(entry[0] - gStart) + " " + entry[1];
        var bytes = entry[2];
        if (bytes != null) {
            line += " " + bytes.size() + "B ";
            if (entry[3] == :fields) {
                return line + fields(bytes);
            }
            line += TeslaCrypto.toHex(start(bytes));
            if (entry[3] != null) {
                line += " " + entry[3];
            }
        }
        return line;
    }

    function seconds(ms) {
        var s = ms / 100;
        return (s / 10) + "." + (s % 10);
    }

    function append(line) {
        System.println(line);
        remember(line);
    }

    // Top-level protobuf field numbers of a message, e.g. "[6,7,10,13]".
    function fields(bytes) {
        try {
            var keys = Pb.decode(bytes).keys();
            var out = "[";
            for (var i = 0; i < keys.size(); i++) {
                out += (i > 0 ? "," : "") + keys[i];
            }
            return out + "]";
        } catch (e) {
            return "[?]";
        }
    }

    // --- For the unit tests: the last lines printed ---------------------------

    (:release)
    function remember(line) {
    }

    (:debug)
    const MAX_LINES = 80;
    (:debug)
    var gLines = [];

    (:debug)
    function remember(line) {
        gLines.add(line);
        if (gLines.size() > MAX_LINES) {
            gLines = gLines.slice(1, null);
        }
    }

    (:debug)
    function lines() {
        return gLines;
    }

    (:debug)
    function clear() {
        gLines = [];
    }
}
