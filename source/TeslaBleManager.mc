using Toybox.BluetoothLowEnergy as Ble;
using Toybox.Timer;
using Toybox.System;
using Toybox.Lang;

// Low-level BLE transport for talking to a Tesla vehicle.
//
// The watch is the BLE central. It scans for the vehicle's advertisement (see
// TeslaAdv), connects, enables indications on the "from vehicle" characteristic, then exchanges length-prefixed protocol messages on
// the "to/from vehicle" characteristics.
//
// Connect IQ processes one GATT operation at a time, so writes are queued and
// sent one chunk at a time, each after the previous write completes. Incoming
// notifications are reassembled using the 2-byte big-endian length prefix that
// frames every protocol message.
class TeslaBleManager extends Ble.BleDelegate {

    // Tesla vehicle GATT identifiers (from the protocol spec).
    const SERVICE_UUID = "00000211-b2d1-43f0-9b88-960cebf8b91e";
    const TO_VEHICLE_UUID = "00000212-b2d1-43f0-9b88-960cebf8b91e";   // write
    const FROM_VEHICLE_UUID = "00000213-b2d1-43f0-9b88-960cebf8b91e"; // notify

    // Conservative per-write chunk size. The vehicle reassembles using the
    // length prefix, so smaller chunks are always safe.
    const CHUNK_SIZE = 20;
    const SCAN_TIMEOUT_MS = 20000;
    // Same framing guards as the reference client: no message is larger than
    // this, and a partial message older than RX_TIMEOUT_MS is discarded so a
    // lost chunk cannot desynchronize the length-prefix framing.
    const MAX_MESSAGE_SIZE = 1024;
    // The reference client uses 1 s, but Garmin watches can deliver the 20-byte
    // chunks of a reply about 1 s apart.
    const RX_TIMEOUT_MS = 3000;
    // After the first Tesla beacon, listen this long for stronger ones.
    const GATHER_MS = 1500;
    const MAX_CARS = 4;
    // Includes answering the watch's "unknown BLE" prompt.
    const CONNECT_TIMEOUT_MS = 30000;
    // Ble.CONNECTION_STATE_REJECTED, which older API levels don't define.
    const CONNECTION_REJECTED = 2;
    // How long connect() waits for the profile registration before scanning.
    const REGISTER_WAIT_MS = 3000;

    hidden var mListener;          // object receiving high-level callbacks
    hidden var mTargetName;        // expected advertisement local name
    hidden var mServiceUuid;
    hidden var mToUuid;
    hidden var mFromUuid;

    hidden var mDevice;
    hidden var mWriteChar;
    hidden var mConnected;         // mDevice reached CONNECTED
    hidden var mScanTimer;         // scan timeout, then connect timeout
    hidden var mGatherTimer;

    hidden var mCars;              // [[ScanResult, rssi], ...] beacons, strongest first
    hidden var mTried;             // index in mCars of the one in use
    hidden var mByName;            // the car was identified by its name
    hidden var mHeard;             // advertisements seen in this scan

    hidden var mRxChunks;          // chunks received since connect()
    hidden var mScanPending;       // connect() waits for the profile registration
    hidden var mRegisterTimer;     // gives up waiting for it, see onRegisterWait
    hidden var mMsgStartMs;        // when the first chunk of the buffered message came
    hidden var mLastMsgStartMs;    // same, for the message last handed to the listener

    hidden var mWriteQueue;        // array of ByteArray chunks pending write
    hidden var mWriting;
    hidden var mInputBuffer;       // ByteArray accumulating notification data
    hidden var mLastRxMs;          // System.getTimer() of the last notification
    hidden var mScanning;
    hidden var mRegistered;

    function initialize(listener) {
        BleDelegate.initialize();
        mListener = listener;
        mWriteQueue = [];
        mWriting = false;
        mInputBuffer = []b;
        mScanning = false;
        mRegistered = false;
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

    // Must be called once, early, with BLE available. Registers the GATT
    // profile so the SDK knows which service/characteristics to expose.
    function setup() {
        Ble.setDelegate(self);
        if (!mRegistered) {
            try {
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
                // mRegistered flips true in onProfileRegister.
            } catch (e instanceof Ble.ProfileRegistrationException) {
                // The system already holds the maximum number of profiles
                // (e.g. ours, from an earlier launch). Don't crash at startup;
                // if the profile really is missing, connecting reports
                // "Tesla service not found".
                mRegistered = true;
            }
        }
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
        mInputBuffer = []b;
        mLastRxMs = null;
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
            setup();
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
        TeslaLog.add("tx " + message.size() + "B " + TeslaLog.fields(message));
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
        var chunk = mWriteQueue[0];
        mWriteQueue = mWriteQueue.slice(1, mWriteQueue.size());
        try {
            mWriteChar.requestWrite(chunk, { :writeType => Ble.WRITE_TYPE_WITH_RESPONSE });
        } catch (e) {
            mWriting = false;
            mListener.onBleError("Write failed");
        }
    }

    // --- BleDelegate callbacks ---------------------------------------------

    function onProfileRegister(uuid, status) {
        TeslaLog.add("profile status " + status);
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
        mInputBuffer = []b;
        mLastRxMs = null;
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
        // [0x02, 0x00] = enable indications, which is what Tesla's client
        // subscribes to on this characteristic (0x01 would be notifications).
        // Descriptor.requestWrite takes ONE argument (unlike
        // Characteristic.requestWrite): passing an options dictionary crashed
        // a real Instinct 2 with "Too Many Arguments". The simulator has no
        // BLE, so this path only runs on a watch next to a car.
        TeslaLog.add("subscribing");
        try {
            cccd.requestWrite([0x02, 0x00]b);
        } catch (e) {
            mListener.onBleError("Could not subscribe to vehicle");
        }
    }

    function onDescriptorWrite(descriptor, status) {
        TeslaLog.add("subscribe status " + status);
        if (status == Ble.STATUS_SUCCESS) {
            mListener.onBleReady();
        } else {
            mListener.onBleError("Could not subscribe to vehicle");
        }
    }

    function onCharacteristicWrite(characteristic, status) {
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
        writeNext();
    }

    function onCharacteristicChanged(characteristic, value) {
        var now = System.getTimer();
        mRxChunks++;
        if (mRxChunks == 1) {
            TeslaLog.add("rx first chunk " + value.size() + "B");
        }
        if (mLastRxMs != null && now - mLastRxMs > RX_TIMEOUT_MS && mInputBuffer.size() > 0) {
            TeslaLog.add("rx dropped partial " + mInputBuffer.size() + "B");
            mInputBuffer = []b;
        }
        mLastRxMs = now;
        if (mInputBuffer.size() == 0) {
            mMsgStartMs = now;
        }
        mInputBuffer.addAll(value);
        drainInput();
    }

    // Extract any complete length-prefixed messages from the input buffer.
    hidden function drainInput() {
        while (mInputBuffer.size() >= 2) {
            var len = ((mInputBuffer[0] & 0xff) << 8) | (mInputBuffer[1] & 0xff);
            if (len > MAX_MESSAGE_SIZE) {
                mInputBuffer = []b; // garbage; resync on the next message
                break;
            }
            if (mInputBuffer.size() < 2 + len) {
                break; // wait for more chunks
            }
            var message = mInputBuffer.slice(2, 2 + len);
            mInputBuffer = mInputBuffer.slice(2 + len, mInputBuffer.size());
            mLastMsgStartMs = mMsgStartMs;
            mMsgStartMs = System.getTimer(); // a following message starts now
            TeslaLog.add("rx " + len + "B " + TeslaLog.fields(message));
            mListener.onBleMessage(message);
        }
    }

    function rxChunks() {
        return mRxChunks;
    }

    // When the first chunk of the message last passed to onBleMessage arrived.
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
