using Toybox.Application;
using Toybox.System;
using Toybox.Time;
using Toybox.Time.Gregorian;
using Toybox.Lang;

// A short on-watch debug log of the last attempts (menu: Debug log), so a
// failure at the car can be diagnosed without a computer. Each line is also
// printed, for GARMIN/APPS/LOGS/<prg name>.TXT (see append). It records steps,
// sizes, times, protobuf field numbers, signal strengths, status codes and the
// first 3 bytes of each received chunk: never keys, session keys or the VIN.
module TeslaLog {

    const MAX_LINES = 80;
    // chunk() lines are saved at most this often.
    const SAVE_INTERVAL_MS = 5000;
    // Most entries kept in memory between hold() and release(). Chunks stop
    // earlier, so that the steps and the car's answer always fit.
    const MAX_HELD = 150;
    const MAX_HELD_CHUNKS = 120;
    const STORE = "debugLog";

    var gLines = null;
    var gStart = 0;
    var gSavedMs = 0;
    var gHeld = null;     // entries of a hold(), null when not holding

    function lines() {
        if (gLines == null) {
            var stored = null;
            try {
                stored = Application.Storage.getValue(STORE);
            } catch (e) {
                stored = null;
            }
            gLines = (stored instanceof Lang.Array) ? stored : [];
        }
        return gLines;
    }

    // Starts a new attempt: "== title hh:mm".
    function begin(title) {
        gStart = System.getTimer();
        var t = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        append("== " + title + " " + t.hour.format("%02d") + ":" + t.min.format("%02d"));
        save();
    }

    // One step, prefixed with seconds since begin(). Saved at once, so the
    // steps before a crash are still there when the app is reopened.
    function add(msg) {
        if (!keep(msg, null, null)) {
            append(format([System.getTimer(), msg, null, null]));
            save();
        }
    }

    // One BLE chunk: `kind` ("rx", "w"), its bytes and an optional note. There
    // are many, and each save rewrites the whole log to flash while the link
    // is busy, so save only now and then (the next add() does too).
    function chunk(kind, bytes, note) {
        if (gHeld != null && gHeld.size() >= MAX_HELD_CHUNKS) {
            return;
        }
        if (!keep(kind, bytes, note)) {
            append(format([System.getTimer(), kind, bytes, note]));
            if (System.getTimer() - gSavedMs > SAVE_INTERVAL_MS) {
                save();
            }
        }
    }

    // One complete message: `kind` ("tx", "msg") and its bytes.
    function message(kind, bytes) {
        if (!keep(kind, bytes, :fields)) {
            append(format([System.getTimer(), kind, bytes, :fields]));
            save();
        }
    }

    // --- Silent logging -------------------------------------------------------
    //
    // Between hold() and release() entries only go to memory, unformatted: no
    // println, no Storage and no protobuf decoding while the link is busy.

    // (Does nothing if already holding.)
    function hold() {
        if (gHeld == null) {
            gHeld = [];
        }
    }

    // The entries so far: [[time, text or kind, bytes, note], ...].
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
        save();
    }

    function keep(text, bytes, note) {
        if (gHeld == null) {
            return false;
        }
        if (gHeld.size() < MAX_HELD) {
            gHeld.add([System.getTimer(), text, bytes, note]);
        }
        return true;
    }

    // "12.3 rx 20B 009c32" from [time, kind, bytes, note].
    function format(entry) {
        var s = (entry[0] - gStart) / 100;
        var line = (s / 10) + "." + (s % 10) + " " + entry[1];
        var bytes = entry[2];
        if (bytes != null) {
            line += " " + bytes.size() + "B ";
            if (entry[3] == :fields) {
                return line + fields(bytes);
            }
            line += TeslaCrypto.toHex(bytes.slice(0, bytes.size() < 3 ? bytes.size() : 3));
            if (entry[3] != null) {
                line += " " + entry[3];
            }
        }
        return line;
    }

    function append(line) {
        // Also to the device log: on a watch, System.println goes to
        // GARMIN/APPS/LOGS/<prg name>.TXT if that file exists (create it
        // empty over USB), so the log can be read on a computer.
        System.println(line);
        var l = lines();
        l.add(line);
        if (l.size() > MAX_LINES) {
            gLines = l.slice(l.size() - MAX_LINES, null);
        }
    }

    function save() {
        gSavedMs = System.getTimer();
        try {
            Application.Storage.setValue(STORE, lines());
        } catch (e) {
        }
    }

    function clear() {
        gLines = [];
        save();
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
}
