using Toybox.WatchUi;
using Toybox.Graphics;
using Toybox.System;

// Scrollable view of TeslaLog, newest at the bottom. UP/DOWN (or swipe)
// scroll, SELECT (or tap) clears it, BACK returns.
class LogView extends WatchUi.View {

    hidden var mTop;      // index of the first line shown
    hidden var mPerPage;
    hidden var mRows;     // screen rows after wrapping

    function initialize() {
        View.initialize();
        mTop = -1;        // -1: scroll to the end on first draw
        mPerPage = 1;
        mRows = 0;
    }

    function scroll(delta) {
        var n = mRows;
        mTop += delta * (mPerPage - 1 > 0 ? mPerPage - 1 : 1);
        if (mTop > n - mPerPage) {
            mTop = n - mPerPage;
        }
        if (mTop < 0) {
            mTop = 0;
        }
        WatchUi.requestUpdate();
    }

    function clearLog() {
        TeslaLog.clear();
        mTop = 0;
        WatchUi.requestUpdate();
    }

    function onUpdate(dc) {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        var w = dc.getWidth();
        var h = dc.getHeight();
        var top = Layout.drawTitle(dc, "Log", Graphics.COLOR_WHITE);
        var font = Graphics.FONT_XTINY;
        var fh = dc.getFontHeight(font);
        var bottom = h * 0.9;
        mPerPage = ((bottom - top) / fh).toNumber();
        if (mPerPage < 1) {
            mPerPage = 1;
        }
        var round = System.getDeviceSettings().screenShape == System.SCREEN_SHAPE_ROUND;
        var x = round ? w * 0.12 : 6;
        var lines = wrapped(dc, TeslaLog.lines(), font, w - 2 * x);
        if (lines.size() == 0) {
            dc.setColor(Graphics.COLOR_LT_GRAY, Graphics.COLOR_TRANSPARENT);
            Layout.drawBody(dc, "Empty. Try a command, then come back here.", top, bottom);
            return;
        }
        if (mTop < 0 || mTop > lines.size() - mPerPage) {
            mTop = lines.size() - mPerPage;
            if (mTop < 0) {
                mTop = 0;
            }
        }
        for (var i = 0; i < mPerPage && mTop + i < lines.size(); i++) {
            var line = lines[mTop + i];
            dc.setColor(line.find("==") == 0 ? Graphics.COLOR_YELLOW : Graphics.COLOR_WHITE,
                Graphics.COLOR_TRANSPARENT);
            dc.drawText(x, top + i * fh, font, line, Graphics.TEXT_JUSTIFY_LEFT);
        }
    }

    // Log lines split into screen rows; continuation rows are indented.
    hidden function wrapped(dc, lines, font, width) {
        var rows = [];
        for (var i = 0; i < lines.size(); i++) {
            if (dc.getTextWidthInPixels(lines[i], font) <= width) {
                rows.add(lines[i]); // most lines; splitting words is slow
                continue;
            }
            var parts = Layout.wrap(dc, lines[i], font, width);
            for (var j = 0; j < parts.size(); j++) {
                rows.add(j == 0 ? parts[j] : "  " + parts[j]);
            }
        }
        mRows = rows.size();
        return rows;
    }
}

// Plain InputDelegate, as in PinView: taps and swipes need raw input.
class LogDelegate extends WatchUi.InputDelegate {

    hidden var mView;

    function initialize(view) {
        InputDelegate.initialize();
        mView = view;
    }

    function onKey(evt) {
        var key = evt.getKey();
        if (key == WatchUi.KEY_UP) {
            mView.scroll(-1);
        } else if (key == WatchUi.KEY_DOWN) {
            mView.scroll(1);
        } else if (key == WatchUi.KEY_ENTER || key == WatchUi.KEY_START) {
            mView.clearLog();
        } else if (key == WatchUi.KEY_ESC) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
        } else {
            return false;
        }
        return true;
    }

    function onSwipe(evt) {
        var dir = evt.getDirection();
        if (dir == WatchUi.SWIPE_DOWN) {
            mView.scroll(-1);
        } else if (dir == WatchUi.SWIPE_UP) {
            mView.scroll(1);
        } else if (dir == WatchUi.SWIPE_RIGHT) {
            WatchUi.popView(WatchUi.SLIDE_RIGHT);
        } else {
            return false;
        }
        return true;
    }
}
