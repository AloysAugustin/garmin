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
    const STORE = "debugLog";

    var gLines = null;
    var gStart = 0;
    var gSavedMs = 0;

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
        append(stamp() + " " + msg);
        save();
    }

    // A line for one BLE chunk. There are many, and each save rewrites the
    // whole log to flash while the link is busy, so save only now and then
    // (the next add() does too).
    function chunk(msg) {
        append(stamp() + " " + msg);
        if (System.getTimer() - gSavedMs > SAVE_INTERVAL_MS) {
            save();
        }
    }

    function stamp() {
        var s = (System.getTimer() - gStart) / 100;
        return (s / 10) + "." + (s % 10);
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
