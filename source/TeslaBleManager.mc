using Toybox.BluetoothLowEnergy as Ble;
using Toybox.Timer;
using Toybox.System;
using Toybox.Lang;

// Low-level BLE transport for talking to a Tesla vehicle.
//
// The watch is the BLE central. It scans for the vehicle's advertisement (see
// TeslaAdv), connects, enables notifications on the "from vehicle" characteristic, then exchanges length-prefixed protocol messages on
// the "to/from vehicle" characteristics.
//
// Connect IQ processes one GATT operation at a time, so writes are queued and
// sent one chunk at a time, each after the previous write completes. Incoming
// chunks are reassembled by TeslaFramer.
class TeslaBleManager extends Ble.BleDelegate {

    // Tesla vehicle GATT identifiers (from the protocol spec).
    const SERVICE_UUID = "00000211-b2d1-43f0-9b88-960cebf8b91e";
    const TO_VEHICLE_UUID = "00000212-b2d1-43f0-9b88-960cebf8b91e";   // write
    const FROM_VEHICLE_UUID = "00000213-b2d1-43f0-9b88-960cebf8b91e"; // notify

    // Conservative per-write chunk size. The vehicle reassembles using the
    // length prefix, so smaller chunks are always safe.
    const CHUNK_SIZE = 20;
    // Client characteristic configuration values (may be combined).
    const CCCD_NOTIFY = 0x01;
    const CCCD_INDICATE = 0x02;
    const SCAN_TIMEOUT_MS = 20000;
    // After the first Tesla beacon, listen this long for stronger ones.
    const GATHER_MS = 1500;
    const MAX_CARS = 4;
    // Includes answering the watch's "unknown BLE" prompt.
    const CONNECT_TIMEOUT_MS = 30000;
    // Seen to take 6 s on an Instinct 2.
    const SUBSCRIBE_TIMEOUT_MS = 30000;
    // Ble.CONNECTION_STATE_REJECTED, which older API levels don't define.
    const CONNECTION_REJECTED = 2;
    // How long connect() waits for the profile registration before scanning.
    const REGISTER_WAIT_MS = 3000;

    hidden var mListener;          // object receiving high-level callbacks
    hidden var mCccd;              // value written to subscribe, see setLink
    hidden var mWriteType;
    hidden var mWriteGapMs;        // pause between two chunks, 0 for none
    hidden var mGapTimer;
    hidden var mTargetName;        // expected advertisement local name
    hidden var mServiceUuid;
    hidden var mToUuid;
    hidden var mFromUuid;

    hidden var mDevice;
    hidden var mWriteChar;
    hidden var mConnected;         // mDevice reached CONNECTED
    hidden var mScanTimer;         // scan, then connect, then subscribe timeout
    hidden var mGatherTimer;

    hidden var mCars;              // [[ScanResult, rssi], ...] beacons, strongest first
    hidden var mTried;             // index in mCars of the one in use
    hidden var mByName;            // the car was identified by its name
    hidden var mHeard;             // advertisements seen in this scan

    hidden var mRxChunks;          // chunks received since connect()
    hidden var mScanPending;       // connect() waits for the profile registration
    hidden var mRegisterTimer;     // gives up waiting for it, see onRegisterWait
    hidden var mLastMsgStartMs;    // when the first chunk of the message last
                                   // handed to the listener came

    hidden var mWriteQueue;        // array of ByteArray chunks pending write
    hidden var mWriting;
    hidden var mWriteStartMs;      // when the chunk being written was handed over
    hidden var mWriteChunk;        // its bytes
    hidden var mFramer;            // reassembles incoming chunks
    hidden var mScanning;
    hidden var mRegistered;
    hidden var mRegistering;       // registerProfile called, no answer yet

    function initialize(listener) {
        BleDelegate.initialize();
        mListener = listener;
        setLink(CCCD_NOTIFY, false, 0);
        mWriteQueue = [];
        mWriting = false;
        mFramer = new TeslaFramer();
        mScanning = false;
        mRegistered = false;
        mRegistering = false;
        mScanPending = false;
        mRxChunks = 0;
        mConnected = false;
        mCars = [];
        mTried = 0;
        mByName = false;
        mHeard = 0;
        mServiceUuid = Ble.stringToUuid(SERVICE_UUID);
        mToUuid = Ble.stringToUuid(TO_VEHICLE_UUID);
        mFromUuid = Ble.stringToUuid(FROM_VEHICLE_UUID);
    }

    // Hand the callbacks to another object (TeslaBleTest borrows the link).
    function setListener(listener) {
        mListener = listener;
    }

    // How the next connections subscribe and write. On a real Instinct 2
    // notifications without write response work; indications lose chunks and
    // write with response takes ~2.3 s per chunk (see AGENTS.md).
    function setLink(cccd, withResponse, gapMs) {
        mCccd = cccd;
        mWriteType = withResponse ? Ble.WRITE_TYPE_WITH_RESPONSE : Ble.WRITE_TYPE_DEFAULT;
        mWriteGapMs = gapMs;
    }

    // Must be called once, early, with BLE available. Registers the GATT
    // profile so the SDK knows which service/characteristics to expose. Safe
    // to call again: a pending or finished registration is not repeated.
    function setup() {
        Ble.setDelegate(self);
        if (!mRegistered && !mRegistering) {
            mRegistering = true;
            try {
                registerProfile();
                // mRegistered flips true in onProfileRegister.
            } catch (e instanceof Ble.ProfileRegistrationException) {
                // The system already holds the maximum number of profiles
                // (e.g. ours, from an earlier launch). Don't crash at startup;
                // if the profile really is missing, connecting reports
                // "Tesla service not found".
                mRegistered = true;
                mRegistering = false;
            }
        }
    }

    hidden function registerProfile() {
        Ble.registerProfile({
            :uuid => mServiceUuid,
            :characteristics => [
                { :uuid => mToUuid },
                {
                    :uuid => mFromUuid,
                    :descriptors => [ Ble.cccdUuid() ]
                }
            ]
        });
    }

    // Begin connecting to the vehicle whose advertisement local name is `name`.
    function connect(name) {
        mTargetName = name;
        mCars = [];
        mTried = 0;
        mByName = false;
        mHeard = 0;
        dropDevice();
        dropLeftovers();
        mFramer.reset("new attempt");
        mWriteQueue = [];
        mWriting = false;
        mRxChunks = 0;
        // The timeout also covers waiting for the profile registration below.
        mScanTimer = new Timer.Timer();
        mScanTimer.start(method(:onScanTimeout), SCAN_TIMEOUT_MS, false);
        if (!mRegistered) {
            // Scanning before the profile is registered would connect to a car
            // whose service the SDK cannot see. Start once it is registered.
            TeslaLog.add("profile not registered yet");
            mScanPending = true;
            setup(); // registers only if the one from startup failed
            if (!mRegistered) {
                mRegisterTimer = new Timer.Timer();
                mRegisterTimer.start(method(:onRegisterWait), REGISTER_WAIT_MS, false);
                return;
            }
        }
        startScan();
    }

    // The registration answer never came (it doesn't in the simulator): scan
    // anyway, as builds before this check did. If the profile really is
    // missing, connecting then fails with a clear "service not found".
    function onRegisterWait() {
        mRegisterTimer = null;
        if (mScanPending) {
            TeslaLog.add("no profile answer, scanning anyway");
            startScan();
        }
    }

    hidden function startScan() {
        if (mRegisterTimer != null) {
            mRegisterTimer.stop();
            mRegisterTimer = null;
        }
        mScanPending = false;
        var conns = (Ble has :getAvailableConnectionCount) ? Ble.getAvailableConnectionCount() : -1;
        TeslaLog.add("scan, free conns " + conns);
        mScanning = true;
        Ble.setScanState(Ble.SCAN_STATE_SCANNING);
    }

    function onScanTimeout() {
        mScanTimer = null;
        if (mScanning) {
            TeslaLog.add("scan timeout, heard " + mHeard + ", beacons " + mCars.size());
            stopScan();
            mListener.onBleError(mHeard == 0
                ? "No Bluetooth signals heard. Restart the watch."
                : "No Tesla found (" + mHeard + " signals heard). Get closer.");
        }
    }

    hidden function stopScan() {
        if (mScanning) {
            mScanning = false;
            Ble.setScanState(Ble.SCAN_STATE_OFF);
        }
        stopScanTimer();
        if (mGatherTimer != null) {
            mGatherTimer.stop();
            mGatherTimer = null;
        }
    }

    hidden function stopScanTimer() {
        if (mScanTimer != null) {
            mScanTimer.stop();
            mScanTimer = null;
        }
    }

    function disconnect() {
        mScanPending = false; // a late profile registration must not start a scan
        if (mRegisterTimer != null) {
            mRegisterTimer.stop();
            mRegisterTimer = null;
        }
        stopScan();
        dropDevice();
    }

    // Send a complete protocol message: prepend the 2-byte big-endian length,
    // split into chunks, and queue them.
    function send(message) {
        TeslaLog.message("tx", message);
        var framed = []b;
        var len = message.size();
        framed.add((len >> 8) & 0xff);
        framed.add(len & 0xff);
        framed.addAll(message);

        var offset = 0;
        while (offset < framed.size()) {
            var end = offset + CHUNK_SIZE;
            if (end > framed.size()) {
                end = framed.size();
            }
            mWriteQueue.add(framed.slice(offset, end));
            offset = end;
        }
        if (!mWriting) {
            writeNext();
        }
    }

    hidden function writeNext() {
        if (mWriteQueue.size() == 0) {
            mWriting = false;
            return;
        }
        if (mWriteChar == null) {
            mListener.onBleError("Not connected");
            return;
        }
        mWriting = true;
        mWriteStartMs = System.getTimer();
        var chunk = mWriteQueue[0];
        mWriteChunk = chunk;
        mWriteQueue = mWriteQueue.slice(1, mWriteQueue.size());
        try {
            mWriteChar.requestWrite(chunk, { :writeType => mWriteType });
        } catch (e) {
            mWriting = false;
            mListener.onBleError("Write failed");
        }
    }

    // --- BleDelegate callbacks ---------------------------------------------

    function onProfileRegister(uuid, status) {
        TeslaLog.add("profile status " + status);
        mRegistering = false;
        if (status == Ble.STATUS_SUCCESS) {
            mRegistered = true;
            if (mScanPending) {
                startScan();
            }
        } else if (mScanPending) {
            mScanPending = false;
            mListener.onBleError("Bluetooth setup failed. Restart the watch.");
        }
    }

    function onScanResults(scanResults) {
        if (!mScanning) {
            return;
        }
        for (var r = scanResults.next(); r != null; r = scanResults.next()) {
            mHeard++;
            var apple = null;
            try {
                apple = r.getManufacturerSpecificData(TeslaAdv.APPLE_COMPANY_ID);
            } catch (e) {
                apple = null;
            }
            var kind = TeslaAdv.classify(r.getDeviceName(), r.getRawData(), apple, mTargetName);
            if (kind == TeslaAdv.KIND_OURS) {
                TeslaLog.add("our car by name, rssi " + r.getRssi());
                stopScan();
                mByName = true;
                pairWith(r);
                return;
            } else if (kind == TeslaAdv.KIND_BEACON) {
                remember(r);
            }
        }
        if (mCars.size() > 0 && mGatherTimer == null) {
            mGatherTimer = new Timer.Timer();
            mGatherTimer.start(method(:onGathered), GATHER_MS, false);
        }
    }

    // One entry per car, strongest signal first.
    hidden function remember(result) {
        var rssi = result.getRssi();
        var cars = [];
        var placed = false;
        for (var i = 0; i < mCars.size(); i++) {
            var car = mCars[i];
            if (car[0].isSameDevice(result)) {
                if (car[1] >= rssi) {
                    return; // already listed with a better reading
                }
                continue;   // drop the weaker reading
            }
            if (!placed && rssi > car[1]) {
                cars.add([result, rssi]);
                placed = true;
            }
            cars.add(car);
        }
        if (!placed) {
            cars.add([result, rssi]);
        }
        mCars = cars.size() > MAX_CARS ? cars.slice(0, MAX_CARS) : cars;
    }

    // Beacons were collected for GATHER_MS without seeing our car's name.
    function onGathered() {
        if (mScanning && mCars.size() > 0) {
            var rssi = "";
            for (var i = 0; i < mCars.size(); i++) {
                rssi += (i > 0 ? "," : "") + mCars[i][1];
            }
            TeslaLog.add("beacons rssi " + rssi + " (heard " + mHeard + ")");
            stopScan();
            mTried = 0;
            pairWith(mCars[0][0]);
        }
    }

    hidden function pairWith(result) {
        TeslaLog.add("connecting, rssi " + result.getRssi());
        mConnected = false;
        try {
            mDevice = Ble.pairDevice(result);
        } catch (e) {
            mDevice = null;
        }
        if (mDevice == null) {
            mListener.onBleError("Connect failed");
            return;
        }
        mScanTimer = new Timer.Timer();
        mScanTimer.start(method(:onConnectTimeout), CONNECT_TIMEOUT_MS, false);
        mListener.onBleFound();
    }

    function onConnectTimeout() {
        TeslaLog.add("connect timeout");
        mScanTimer = null;
        mListener.onBleError("Car found but no connection. Choose Continue if the watch asks.");
    }

    // The car we reached is not ours. If it was picked by its beacon alone and
    // there are others, hang up and try the next strongest.
    function tryAnother() {
        if (mByName || mTried + 1 >= mCars.size()) {
            return false;
        }
        mTried++;
        TeslaLog.add("not our car, trying beacon " + (mTried + 1));
        dropDevice();
        mWriteQueue = [];
        mWriting = false;
        pairWith(mCars[mTried][0]);
        return true;
    }

    // A device left paired by an earlier attempt keeps a connection slot and
    // is no longer reported by scans.
    hidden function dropLeftovers() {
        var it = Ble.getPairedDevices();
        for (var d = it.next(); d != null; d = it.next()) {
            Ble.unpairDevice(d);
        }
    }

    hidden function dropDevice() {
        stopGapTimer();
        mWriteChar = null;
        mConnected = false;
        if (mDevice != null) {
            var device = mDevice;
            mDevice = null;
            Ble.unpairDevice(device);
        }
    }

    function onConnectedStateChanged(device, state) {
        // Late events about a device we already dropped are not about the
        // current attempt.
        if (mDevice == null) {
            return;
        }
        TeslaLog.add("conn state " + state);
        if (state == Ble.CONNECTION_STATE_CONNECTED) {
            stopScanTimer();
            mDevice = device;
            mConnected = true;
            mFramer.reset("new connection");
            enableNotifications();
        } else if (state == CONNECTION_REJECTED) {
            mListener.onBleError("Not allowed. Choose Continue when the watch asks.");
        } else if (mConnected) {
            mWriteChar = null;
            mConnected = false;
            mListener.onBleDisconnected();
        }
        // "Not connected" before we ever connected: the connect timer decides.
    }

    hidden function enableNotifications() {
        var service = mDevice.getService(mServiceUuid);
        if (service == null) {
            mListener.onBleError("Tesla service not found");
            return;
        }
        mWriteChar = service.getCharacteristic(mToUuid);
        var fromChar = service.getCharacteristic(mFromUuid);
        if (mWriteChar == null || fromChar == null) {
            mListener.onBleError("Characteristics not found");
            return;
        }
        var cccd = fromChar.getDescriptor(Ble.cccdUuid());
        if (cccd == null) {
            mListener.onBleError("CCCD not found");
            return;
        }
        // Normally CCCD_NOTIFY. Tesla's client uses indications, but on an
        // Instinct 2 those lose and repeat chunks.
        // Descriptor.requestWrite takes ONE argument (unlike
        // Characteristic.requestWrite): passing an options dictionary crashed
        // a real Instinct 2 with "Too Many Arguments". The simulator has no
        // BLE, so this path only runs on a watch next to a car.
        var value = []b;
        value.add(mCccd);
        value.add(0x00);
        TeslaLog.add("subscribing, cccd " + mCccd);
        try {
            cccd.requestWrite(value);
            mScanTimer = new Timer.Timer();
            mScanTimer.start(method(:onSubscribeTimeout), SUBSCRIBE_TIMEOUT_MS, false);
        } catch (e) {
            mListener.onBleError("Could not subscribe to vehicle");
        }
    }

    function onSubscribeTimeout() {
        stopScanTimer();
        TeslaLog.add("subscribe timeout");
        mListener.onBleError("Could not subscribe to vehicle");
    }

    function onDescriptorWrite(descriptor, status) {
        if (mDevice == null) {
            return; // cancelled meanwhile (subscribing can take 6 s)
        }
        stopScanTimer();
        TeslaLog.add("subscribe status " + status);
        if (status == Ble.STATUS_SUCCESS) {
            mListener.onBleReady();
        } else {
            mListener.onBleError("Could not subscribe to vehicle");
        }
    }

    function onCharacteristicWrite(characteristic, status) {
        if (mDevice == null || !mWriting) {
            return; // late, from an attempt that is over
        }
        TeslaLog.chunk("w", mWriteChunk, (System.getTimer() - mWriteStartMs) + "ms, "
            + mWriteQueue.size() + " left");
        if (status != Ble.STATUS_SUCCESS) {
            mWriting = false;
            TeslaLog.add("write status " + status);
            mListener.onBleError("Write rejected by vehicle");
            return;
        }
        if (mWriteQueue.size() == 0) {
            mWriting = false;
            TeslaLog.add("tx done");
            mListener.onBleSent();
            return;
        }
        mListener.onBleChunkSent();
        if (mWriteGapMs > 0) {
            stopGapTimer();
            mGapTimer = new Timer.Timer();
            mGapTimer.start(method(:onWriteGap), mWriteGapMs, false);
        } else {
            writeNext();
        }
    }

    function onWriteGap() {
        stopGapTimer();
        if (mDevice != null && mWriting) {
            writeNext();
        }
    }

    hidden function stopGapTimer() {
        if (mGapTimer != null) {
            mGapTimer.stop();
            mGapTimer = null;
        }
    }

    // The routing address that replies to us carry.
    function setReplyAddress(address) {
        mFramer.setAddress(address);
    }

    // The rest of a reply is not coming: pass on what there is, if anything.
    function handOverPartialReply() {
        var partial = mFramer.takePartial();
        if (partial != null && mDevice != null) {
            deliver(partial);
        }
    }

    // What has arrived so far of a reply to us that is not complete, or null.
    function partialReply() {
        var partial = mFramer.peekPartial();
        return partial == null ? null : partial[0];
    }

    // Like handOverPartialReply, but the rest may still come.
    function checkPartialReply() {
        var partial = mFramer.peekPartial();
        if (partial != null && mDevice != null) {
            deliver(partial);
        }
    }

    // checkPartialReply was enough: ignore the rest.
    function dropPartialReply() {
        mFramer.takePartial();
    }

    hidden function deliver(entry) {
        mLastMsgStartMs = entry[1];
        if (entry[2]) {
            TeslaLog.message("cut off", entry[0]);
            mListener.onBleTruncated(entry[0]);
        } else {
            TeslaLog.message("msg", entry[0]);
            mListener.onBleMessage(entry[0]);
        }
    }

    function onCharacteristicChanged(characteristic, value) {
        if (mDevice == null) {
            return; // late, from an attempt that is over
        }
        mRxChunks++;
        TeslaLog.chunk("rx", value, null);
        var messages = mFramer.push(value, System.getTimer());
        if (mFramer.replyInProgress()) {
            mListener.onBleReplyChunk();
        }
        for (var i = 0; i < messages.size() && mDevice != null; i++) {
            deliver(messages[i]);
        }
    }

    function rxChunks() {
        return mRxChunks;
    }

    // When the first chunk of the message last passed on arrived.
    function lastMessageStartedAt() {
        return mLastMsgStartMs;
    }

    function onCharacteristicRead(characteristic, status, value) {
    }

    function onDescriptorRead(descriptor, status, value) {
    }

    function onScanStateChange(scanState, status) {
    }
}
