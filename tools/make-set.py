#!/usr/bin/env python3
"""Write a Connect IQ settings file (.SET) holding a VIN, for a sideloaded app.

Sideloaded apps get no settings page in Garmin Connect, so the VIN (and any
other setting) has to be put on the watch as a file. Settings not given keep
the .prg's defaults.

Usage: tools/make-set.py dist/TeslaKey-<device>.prg OUT.SET VIN [key=value ...]
  e.g. ... VIN encrypt=true allowDrive=true drivePin=1234
  Keys: encrypt, allowDrive (true/false), drivePin (4 digits).
Copy the result to GARMIN/APPS/SETTINGS/, with the same base name as the .prg
in GARMIN/APPS/ (TeslaKey.prg -> TeslaKey.SET). Never commit it: it has a VIN.

Format: abcdabcd, u32 size, strings (u16 length incl. NUL + bytes), da7ada7a,
u32 size, 0x0b, u32 count, then per entry 0x03 + u32 key offset + typed value
(0x01 int32, 0x03 string offset, 0x09 boolean byte). The .prg embeds its
default settings in the same format.
"""
import struct
import sys

STRINGS = bytes.fromhex("abcdabcd")
VALUES = bytes.fromhex("da7ada7a")


def u32(b, i):
    return struct.unpack_from(">I", b, i)[0]


def parse(b):
    """Return (items, size) or raise ValueError/KeyError/struct.error."""
    n = u32(b, 4)
    strings, i = {}, 0
    while i < n:
        length = struct.unpack_from(">H", b, 8 + i)[0]
        strings[i] = b[10 + i:10 + i + length - 1].decode()
        i += 2 + length
    v = 8 + n
    if b[:4] != STRINGS or b[v:v + 4] != VALUES or b[v + 8] != 0x0B:
        raise ValueError("not a settings block")
    end = v + 8 + u32(b, v + 4)
    p, items = v + 13, []
    for _ in range(u32(b, v + 9)):
        key, kind = strings[u32(b, p + 1)], b[p + 5]
        p += 6
        if kind == 9:
            items.append((key, bool(b[p])))
            p += 1
        elif kind in (1, 3):
            raw = struct.unpack_from(">i", b, p)[0]
            items.append((key, strings[raw] if kind == 3 else raw))
            p += 4
        else:
            raise ValueError("unsupported value type %d" % kind)
    if p != end:
        raise ValueError("trailing data")
    return items, end


def build(items):
    table, offsets = bytearray(), {}

    def ref(text):
        if text not in offsets:
            offsets[text] = len(table)
            raw = text.encode() + b"\0"
            table.extend(struct.pack(">H", len(raw)) + raw)
        return struct.pack(">I", offsets[text])

    d = b"\x0b" + struct.pack(">I", len(items))
    for key, value in items:
        d += b"\x03" + ref(key)
        if isinstance(value, bool):
            d += b"\x09" + bytes([value])
        elif isinstance(value, int):
            d += b"\x01" + struct.pack(">i", value)
        else:
            d += b"\x03" + ref(value)
    return (STRINGS + struct.pack(">I", len(table)) + bytes(table)
            + VALUES + struct.pack(">I", len(d)) + d)


def defaults(prg):
    i = prg.find(STRINGS)
    while i >= 0:
        try:
            items, size = parse(prg[i:])
            if build(items) == prg[i:i + size]:
                return items
        except (ValueError, KeyError, IndexError, struct.error):
            pass
        i = prg.find(STRINGS, i + 1)
    sys.exit("no settings block found in the .prg")


def convert(key, text, default):
    """Parse `text` as the type of the setting's default value."""
    if isinstance(default, bool):
        if text.lower() not in ("true", "false"):
            sys.exit("%s must be true or false" % key)
        return text.lower() == "true"
    if isinstance(default, int):
        return int(text)
    if key == "drivePin" and not (len(text) == 4 and text.isdigit()):
        sys.exit("drivePin must be 4 digits")
    return text


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    prg, out, vin = sys.argv[1], sys.argv[2], sys.argv[3].strip().upper()
    if len(vin) != 17 or not vin.isalnum() or set(vin) & set("IOQ"):
        sys.exit("not a valid VIN")
    with open(prg, "rb") as f:
        items = defaults(f.read())
    values = dict(items)
    if "vin" not in values:
        sys.exit("this app has no 'vin' setting")
    values["vin"] = vin
    for arg in sys.argv[4:]:
        key, sep, text = arg.partition("=")
        if not sep or key not in values or key == "vin":
            sys.exit("unknown setting %r (have: %s)" % (key, ", ".join(k for k, _ in items if k != "vin")))
        values[key] = convert(key, text, values[key])
    with open(out, "wb") as f:
        f.write(build([(k, values[k]) for k, _ in items]))


if __name__ == "__main__":
    main()
