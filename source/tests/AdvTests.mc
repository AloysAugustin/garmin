using Toybox.Test;

// Recognising a Tesla advertisement (TeslaAdv).
(:test)
module AdvTests {
    const NAME = "S1a87a5a75f3df858C";
    // Flags, then an iBeacon with Tesla's UUID, major, minor and power.
    const BEACON = "02011a1aff4c00021574278bdab64445208f0c720eaf05993500010002c5";

    (:test)
    function testBeacon(logger) {
        var raw = TeslaCrypto.fromHex(BEACON);
        Test.assertEqual(TeslaAdv.classify(null, raw, null, NAME), TeslaAdv.KIND_BEACON);
        Test.assertEqual(TeslaAdv.classify("", raw, null, NAME), TeslaAdv.KIND_BEACON);
        // Cropped raw data, and the manufacturer data alone.
        Test.assertEqual(TeslaAdv.classify(null, raw.slice(0, 20), null, NAME), TeslaAdv.KIND_BEACON);
        Test.assertEqual(TeslaAdv.classify(null, null, raw.slice(7, null), NAME), TeslaAdv.KIND_BEACON);
        return true;
    }

    (:test)
    function testNames(logger) {
        var raw = TeslaCrypto.fromHex(BEACON);
        Test.assertEqual(TeslaAdv.classify(NAME, raw, null, NAME), TeslaAdv.KIND_OURS);
        Test.assertEqual(TeslaAdv.classify("S0f7885c2af1a6ef9C", raw, null, NAME), TeslaAdv.KIND_OTHER);
        return true;
    }

    (:test)
    function testOtherDevices(logger) {
        var other = TeslaCrypto.fromHex("02011a1aff4c000215aaaaaaaab64445208f0c720eaf05993500010002c5");
        Test.assertEqual(TeslaAdv.classify(null, other, null, NAME), TeslaAdv.KIND_OTHER);
        Test.assertEqual(TeslaAdv.classify(null, []b, null, NAME), TeslaAdv.KIND_OTHER);
        Test.assertEqual(TeslaAdv.classify(null, null, null, NAME), TeslaAdv.KIND_OTHER);
        return true;
    }
}
