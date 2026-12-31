using Toybox.Lang;

// Recognising a Tesla from its Bluetooth advertisement.
//
// The advertising packet is filled by an iBeacon whose UUID is the same for
// every Tesla. The VIN-derived name ("S<hash>C") only fits in the scan
// response, and Garmin watches scan passively, so they normally never see it
// (Garmin bug report CIQQA-4731). Without a name all we know is "a Tesla":
// the handshake then tells whether it is ours, since the session info must
// verify with our VIN and our key must be on the car's whitelist.
module TeslaAdv {

    enum {
        KIND_OTHER,   // not a Tesla, or one whose name is not ours
        KIND_BEACON,  // a Tesla that did not show its name
        KIND_OURS     // shows our car's name
    }

    const APPLE_COMPANY_ID = 0x004c;

    // Start of Tesla's iBeacon: Apple company id (little-endian), iBeacon
    // type and length, then the first half of the UUID
    // 74278bda-b644-4520-8f0c-720eaf059935. Only a prefix, because some
    // watches are reported to crop the raw data.
    const BEACON_PREFIX = [0x4c, 0x00, 0x02, 0x15,
        0x74, 0x27, 0x8b, 0xda, 0xb6, 0x44, 0x45, 0x20]b;

    // True if `bytes` contains `prefix`, skipping its first `skip` bytes.
    function contains(bytes, prefix, skip) {
        if (bytes == null) {
            return false;
        }
        var n = prefix.size() - skip;
        var first = prefix[skip] & 0xff;
        for (var i = 0; i + n <= bytes.size(); i++) {
            if ((bytes[i] & 0xff) != first) {
                continue;
            }
            var j = 1;
            while (j < n && (bytes[i + j] & 0xff) == (prefix[skip + j] & 0xff)) {
                j++;
            }
            if (j == n) {
                return true;
            }
        }
        return false;
    }

    // name: ScanResult.getDeviceName() (may be null or empty)
    // raw: ScanResult.getRawData()
    // apple: getManufacturerSpecificData(APPLE_COMPANY_ID), i.e. the beacon
    //        without its two company id bytes
    function classify(name, raw, apple, ourName) {
        if (name != null && name.length() > 0) {
            return name.equals(ourName) ? KIND_OURS : KIND_OTHER;
        }
        if (contains(raw, BEACON_PREFIX, 0) || contains(apple, BEACON_PREFIX, 2)) {
            return KIND_BEACON;
        }
        return KIND_OTHER;
    }
}
