# AGENTS.md — working notes for this repo

Context for anyone (human or AI) picking this project up. This is a **Connect IQ
watch app** that makes a Garmin watch (developed on the Instinct 2; 118
models supported) act as a standalone BLE key for a Tesla, speaking Tesla's documented Vehicle Command protocol directly.

## What this project is

- Language: **Monkey C** (Garmin Connect IQ).
- Target devices: **118 watches** — every Garmin wearable whose device files
  have BLE + `Cryptography.KeyPair` etc. (`tools/devices.py`). Developed on
  the Instinct 2.
- Protocol: Tesla `vehicle-command` (BLE to the VCSEC service). See README for
  the full design.

## How to build (verified working)

The build needs the Connect IQ SDK **and** the per-device files, which the Garmin
SDK Manager normally downloads from `developer.garmin.com`.

Run `tools/ciq-setup.sh` first (SDK 9.3.0 + device files + fonts from Garmin).
The unit tests run in the simulator (see "Multi-device support" for which
watches). `tools/build-dist.sh` release-builds (`-r`) every manifest product
into `dist/` and rewrites `dist/SHA256SUMS.txt`, several at a time (`JOBS`):

```bash
monkeyc -f monkey.jungle -o bin/TeslaKey.prg -y certs/developer_key.der -d instinct2
monkeyc -f monkey.jungle -o bin/TeslaKey.prg -y certs/developer_key.der -d instinct2 --unit-test
```

Create a dev key once (gitignored, never commit):

```bash
openssl genrsa -out certs/developer_key.pem 4096
openssl pkcs8 -topk8 -inform PEM -outform DER -in certs/developer_key.pem -out certs/developer_key.der -nocrypt
```

## Monkey C gotchas learned here (these cost build cycles)

- `native` is also reserved (fails as a parameter name with a confusing
  "expecting 'function'" parse error); avoid `from` too.
- **Compiling proves little.** Before 2026-10-26 the app compiled cleanly yet
  every crypto call crashed or produced wrong bytes at runtime (byte order,
  Array vs ByteArray). Always run the unit tests in the simulator.
- **Wrong argument counts to Toybox APIs compile fine and crash at runtime**
  ("Too Many Arguments"), because `typecheck = 0` and BLE objects are untyped.
  `Descriptor.requestWrite(value)` takes ONE argument, unlike
  `Characteristic.requestWrite(value, options)`; passing `{}` crashed a real
  Instinct 2 right after connecting (2026-12-31). The simulator has no BLE, so
  the whole connect/subscribe/exchange path never runs there: check every
  Toybox call on that path against `<id>.api.debug.xml` (`<param>` count,
  `@throws`), and wrap calls that throw.
- `hidden` is only allowed inside classes, not modules. Functions take at most
  **9 arguments** (pass a dictionary instead).
- Test-only modules (`(:test) module X`) are stripped from normal builds, so
  any non-test code referring to them breaks the app build: mark the whole
  test module `(:test)` (see `GcmTests`). Test hooks in app classes use
  `(:debug)` (stripped from `-r` release builds).
- `:private` and `:public` are **reserved words** — they cannot be used as symbol
  literals / dictionary keys. Use other names (we use `:priv` / `:pub`).
- `ByteArray.add` / `addAll` mutate in place and do **not** reliably return the
  array — don't chain on their return value. Build into a `var`, then `return` it.
- Byte-array literals from a **variable** (`[someVar]b`) are fragile; build with
  `var a = []b; a.add(x);` instead (see `Pb.oneByte`).
- `monkeyc -o dir/x.prg` also writes `x.prg.debug.xml`, `*-settings.json`,
  `external-mir/`, `internal-mir/` and `gen/` into `dir/`. Never point `-o` at
  `dist/` directly; `tools/build-dist.sh` builds in a temp dir.
- The launcher icon must match the device's size (`launcherIcon` in its
  `compiler.json`; 26x26 to 70x70, one is 40x33) or you get a scaling warning.
  Icons live in `resources-icons/<WxH>[-mono]/` and each device's
  `<id>.resourcePath` in `monkey.jungle` picks one.
- The manifest validates **every** `<iq:product>` against the SDK, even when
  building for just one device. An unknown product id (e.g. `instinct2x` on an
  older SDK) fails the whole build.
- `project.typecheck = 0` in `monkey.jungle`: the protobuf codec and session
  state use dynamically-typed dictionaries/byte arrays, and some SDK API type
  stubs are over-narrow (`Cryptography.createPublicKey`, BLE iterator element
  types), so gradual typing throws false positives. Syntax/semantic compilation
  is unaffected. Re-checked with SDK 9.3.0: `typecheck = 1` gives 5 errors —
  4 fixable (timer `method()` callbacks need `as Void`, the scan iterator
  element type), but the `createPublicKey` stub still declares its first
  parameter as `HashAlgorithm`, so it stays at 0.

## Connect IQ crypto capability notes (important for the protocol)

- `Toybox.Cryptography` provides: ECDH on **secp256r1**
  (`KEY_PAIR_ELLIPTIC_CURVE_SECP256R1`, `KEY_AGREEMENT_ECDH`), `HASH_SHA1`,
  `HASH_SHA256`, HMAC-SHA256, and `randomBytes`.
- **No AES-GCM** — `Cipher` only supports AES in `MODE_CBC` / `MODE_ECB`. The
  default stays Tesla's documented **HMAC-SHA256** method
  (`SIGNATURE_TYPE_HMAC_PERSONALIZED`, no `FLAG_ENCRYPT_RESPONSE`). The
  `encrypt` app setting (property, default false) switches to AES-GCM
  commands + encrypted replies, implemented in `TeslaGcm.mc` on AES-ECB.
- **Connect IQ AES-ECB `encrypt()` only processes the first 16-byte block** of
  its input; the remaining output bytes are zeros (seen in the simulator, SDK
  9.3.0). Encrypt one block per call (`TeslaGcm.aesEcb`).
- **GCM speed:** GHASH is the whole cost (AES blocks are native, ~0.02 ms).
  The first version (bit-by-bit with Long words) took 5.6 ms per GF(2^128)
  multiply / 17 ms per command in the simulator; Shoup's 4-bit table with
  32-bit Numbers (table cached per key) takes 0.34 ms / ~2 ms
  (`source/tests/GcmBench.mc`). Longs are boxed objects in Monkey C, so
  avoid them in hot loops. Watches run the VM much slower than the
  simulator. The watchdog limit is `watchdogCount` in each device's
  `simulator.json` (Instinct 2: 120,000; most recent watches: 240,000), and
  the unit-test runner does **not** enforce it, so tests can't measure that
  headroom.
- GCM replies: `TeslaKey.openReply` decrypts in place and drops replies whose
  tag fails or whose counter was already seen; the request hash is
  `sigType || tag` (17 bytes for VCSEC); response metadata always includes
  flags and the fault (protocol.md "Response metadata", Go `peer.go`).
- **Connect IQ EC keys are little-endian and have no `0x04` prefix** (see the
  `KeyAgreement` example in the SDK docs; confirmed in the simulator): private
  key = 32-byte scalar reversed; `getPublicKey().getBytes()` = reverse(X) ||
  reverse(Y) (64 bytes); `createPublicKey` expects the same; and
  `generateSecret()` returns **reverse(Sx)**. Tesla uses big-endian and 65-byte
  `0x04||X||Y`. `TeslaCrypto` converts at the boundary (`publicFromNative`,
  `publicToNative`, `reverseBytes`); private keys are stored natively.
- `String.toUtf8Array()` returns an **Array of Numbers, not a ByteArray**, and
  `Hash`/`HMAC` reject it ("Expected ByteArray, given Array"). Use
  `TeslaCrypto.strBytes`.
- Confirmed from the instinct2 device VM that it ships both `BluetoothLowEnergy`
  and the `Cryptography` classes (KeyPair/KeyAgreement/Hash/HMAC).

## Validation approach (how to be confident without a car)

- Unit tests in `source/tests/CryptoTests.mc` encode Tesla's **official
  `protocol.md` test vectors** (K derivation, sub-keys, session + command
  metadata TLV, end-to-end session-info HMAC), plus exact message bytes
  (handshake, signed unlock, closures, add-key) and reply parsing, generated by
  serializing with the official `.proto` files via protobuf-python. Run in the
  simulator: `monkeydo bin/TeslaKey-test.prg instinct2 -t`.
- The session-info HMAC challenge is the **request `uuid`** (protocol.md
  "Handshake"; Go verifies against `request_uuid`), not
  `SessionInfoRequest.challenge`. The app leaves `challenge` unset, as the
  reference client does.
- Compare behaviour with the reference client in
  `github.com/teslamotors/vehicle-command`: `pkg/vehicle/vcsec.go` (VCSEC
  reply handling), `internal/dispatcher/` (session refresh),
  `pkg/protocol/error.go` (which faults are retryable).
- AES-GCM vectors: `tools/vectors/gcm_vectors.py` (NIST + random, checked with
  pyca/cryptography and PyCryptodome) and `tools/vectors/tesla_gcm_vectors.py`
  (Tesla's published example + encrypted command/replies from the official
  `.proto` files) write `source/tests/*Vectors.mc`.
  `tools/vectors/tesla_gcm_vectors.go` runs inside a vehicle-command checkout
  (copy to `cmd/ciqvectors/main.go`, `go run ./cmd/ciqvectors`): Tesla's
  vehicle-side `Verifier` must accept our encrypted command, and it encrypts
  replies for us to decrypt (`TeslaGoVectors.mc`; new random epoch each run).
  The owner allowed running Tesla's Go code (2026-10-26); the auto-mode
  classifier blocks it otherwise. Go serializes oneof fields last, so the
  test compares decoded fields, not raw bytes.
- If you change anything in `TeslaCrypto.mc` / `Pb.mc` / `TeslaProto.mc` / `TeslaGcm.mc`,
  re-run the tests **in the simulator** (a Python reimplementation cannot catch
  Connect IQ API quirks like the byte-order issue above).

## This cloud environment's constraints (so you don't rediscover them)

- Network policy varies by session. With full network access,
  `developer.garmin.com` works and the **SDK** downloads without login
  (`https://developer.garmin.com/downloads/connect-iq/sdks/sdks.json` lists
  them; 9.3.0 was current on 2026-10-26). **Device files do not**: the
  device catalogue (`api.gcs.garmin.com/ciq-product-onboarding/...`) needs a
  Garmin account token (401 without one), and no public Docker image ships
  `instinct2x`. Older sessions saw all `*.garmin.com` hosts blocked (403).
- **Garmin login for device files/fonts:** the `CIQ_TOKEN` environment secret
  holds an OAuth `token.json` for `lindell/connect-iq-sdk-manager-cli`;
  `tools/ciq-setup.sh` installs it and downloads the SDK (into
  `~/.Garmin/ConnectIQ/Sdks/`), devices and fonts (**verified working
  2026-10-26**, ~1 min). Afterwards:
  `export PATH=$(connect-iq-sdk-manager sdk current-path --bin):$PATH`
  (the CLI is in `~/.local/bin`). The refresh token expires 2027-10-26
  (`refreshTokenExpiresIn`). Other devices:
  `connect-iq-sdk-manager device download -d a,b,c --include-fonts`. See
  HANDOFF.md for how the token was created (owner's account uses SMS 2FA).
- `api.github.com` is blocked by the proxy (403), but `github.com` release
  downloads and git clones of public repos work. That is why the setup script
  downloads a pinned CLI release instead of using upstream `install.sh`.
- **Docker works** (start the daemon with `dockerd &` if the socket is missing).
  Docker Hub blobs are reachable; **ghcr.io blobs are blocked** (403).
  Docker Hub often answers **429** (anonymous pull limit); pull through
  Google's mirror instead: `mirror.gcr.io/yulrizka/connectiq:latest`,
  `mirror.gcr.io/library/ubuntu:22.04` (works; `public.ecr.aws` did not).
- Before `CIQ_TOKEN` existed, the device files came from the Docker Hub image
  `piccobit/docker-connectiq:4.1.7-2022-11-21-562b8a195` (SDK 4.1.7). No
  longer needed. Inspect images with `docker create` + `docker export`
  (copying files out), which avoids executing image code.
- The compiler is Java: run `monkeybrains.jar` with
  `com.garmin.monkeybrains.Monkeybrains`. Device files must be at
  `$HOME/.Garmin/ConnectIQ/Devices/<device>` (the path is effectively hard-coded;
  running as root with devices under `/root/.Garmin/...` works).
- **SDK 9.3.1 changed the simulator's needs** (2026-12-31): WebKit 4.1 and glibc
  2.38, so Ubuntu 24.04, not the 22.04 image below. `tools/ciqsim.Dockerfile`
  has the SDK, Xvfb and xdotool; the compiler and simulator start in it, also on
  an Apple Silicon Mac (emulated). No app or test has been run in it yet.
  `docker build --platform linux/amd64 -t ciqsim - < tools/ciqsim.Dockerfile`,
  then mount the repo on `/proj` and device files on `/root/.Garmin/ConnectIQ`.
- **In this cloud container (Ubuntu 24.04) the 9.3.1 simulator runs on the
  host, no Docker** (verified 2026-12-31): `apt-get install -y
  libwebkit2gtk-4.1-0 libgtk-3-0t64 libusb-1.0-0 libsm6 libxxf86vm1
  libsecret-1-0 libgl1 xdotool imagemagick`, start `Xvfb :99`, run
  `./simulator` from the SDK `bin/` with `DISPLAY=:99`, then `monkeydo`.
  `tools/sim-shot.sh` targets the Docker container; on the host call
  `xdotool`/`import` directly (same coordinates). `monkeydo` wipes the
  simulator's `GARMIN/APPS/SETTINGS/*.SET` when it installs an app, so a
  `.SET` can't be tested that way.
- With SDK 9.3.0: the **GUI simulator cannot run on the host** (it links the EOL
  `webkit2gtk-4.0`; the host is Ubuntu 24.04). **It runs in Docker** (verified
  2026-10-26): `yulrizka/connectiq:latest` is Ubuntu 22.04 with the WebKit 4.0
  libs; add Xvfb and mount the SDK, `~/.Garmin` and the repo:

  ```bash
  P=$HTTPS_PROXY   # agent proxy; CONNECT only, so apt must use https mirrors
  docker run -d --name ciqsim --network host --user root -e HOME=/root \
    -e https_proxy=$P -e HTTPS_PROXY=$P \
    -v /root/.ccr/ca-bundle.crt:/usr/local/share/ca-certificates/ccr.crt:ro \
    -v /root/.Garmin:/root/.Garmin -v <sdk>:/sdk -v $PWD:/proj \
    --entrypoint sleep mirror.gcr.io/yulrizka/connectiq:latest infinity
  docker exec ciqsim sh -c 'update-ca-certificates; sed -i "s#http://#https://#" /etc/apt/sources.list; apt-get update; apt-get install -y xvfb'
  docker exec -d ciqsim sh -c "Xvfb :99 -screen 0 1280x1024x24 >/tmp/xvfb.log 2>&1"
  docker exec -d -e DISPLAY=:99 -w /sdk/bin ciqsim sh -c "./simulator >/tmp/sim.log 2>&1"
  sleep 15
  docker exec -e DISPLAY=:99 -w /proj ciqsim /sdk/bin/monkeydo bin/TeslaKey-test.prg instinct2 -t
  ```

  If it says "Unable to connect to simulator", `docker restart ciqsim` and
  start Xvfb + simulator again (a killed simulator leaves state that makes the
  next one exit 255). Docker Hub may rate-limit pulls (429).
- Device fonts come with `tools/ciq-setup.sh` (`--include-fonts`); without
  them launching the app UI fails with "Invalid Font Specified".
- **Driving the UI:** launch with
  `docker exec -d -e DISPLAY=:99 -w /proj ciqsim sh -c "/sdk/bin/monkeydo bin/app.prg instinct2 >/tmp/run.log 2>&1"`
  (wait ~12 s), then `tools/sim-shot.sh <device> out.png [enter|esc|up|down...]`
  clicks the device's buttons (positions from its `simulator.json`) and
  crops a screenshot of the display. Needs `xdotool imagemagick` installed in
  the container. Keyboard input via xdotool does **not** reach the simulator;
  mouse clicks on the button images do. Screenshots include Garmin's device
  artwork if not cropped; don't commit them.
- Running binaries extracted from a container can be gated by the auto-mode
  safety classifier ("Code from External"); the user may need to grant
  permission to run the SDK/compiler.

## Multi-device support

- `tools/devices.py` reads `~/.Garmin/ConnectIQ/Devices/*/<id>.api.debug.xml`
  (each device's exact API surface) and `compiler.json`, and lists devices
  in the "Watches/Wearables" group that have every class/function the app
  calls (BLE delegate/registerProfile/setScanState/pairDevice,
  KeyPair/KeyAgreement/Hash/HMAC, createPublicKey, randomBytes, Menu2) at
  API >= `minApiLevel`. `tools/devices.py update` regenerates the manifest
  products, the jungle block (icon folder, `excludeAnnotations = color` for
  1-bit screens), missing icons and the README table. If you add an API
  call, add it to `REQUIRED_*` there and re-run `update`.
- Needs all device files: `connect-iq-sdk-manager device download --download-all`
  (~380 MB, 179 devices, ~2 min). Fonts only for devices you run in the
  simulator: `... device download -d a,b --include-fonts`.
- `minApiLevel` is **3.1.0** (was 3.3.0 for no recorded reason): that adds
  vívoactive 3 Music/LTE, FR 645 Music and D2 Air, whose last firmware is
  API 3.1–3.2 but has every API used. Tests pass on vívoactive 3 Music.
- Unit tests: 75 (incl. `SlowLinkTests`, `TruncatedTests`, `SessionCacheTests`,
  `BleTestTests`) pass on instinct2
  (2027-01-01);
  34 on instinct2, fenix7 and venu3; 32 (incl. beacon `AdvTests`, SDK 9.3.1) pass on instinct2,
  fenix7 and venu3; 29 (incl. Drive) on instinct2, venu3 and vivoactive3m;
  25 (since AES-GCM) on instinct2, fenix7 and venu3 (23 of
  them also on instinct2x, venusq2m and vivoactive3m); the earlier 15 also on fr55, instinctcrossover,
  instincte40mm and instinct3amoled45mm. A GCM command encrypt takes ~2 ms
  in the simulator after the GHASH speedup. `tools/build-dist.sh` builds all 118 (~8 min, 3.8 MB).
- Simulator quirk: `BluetoothLowEnergy.registerProfile` fails with a fatal
  "System Error" (not the catchable `ProfileRegistrationException`) on about
  the 4th app launch in one simulator session — profiles are never released
  between runs (limit 3). **Restart the simulator every ~3 launches.**
  `docker restart` leaves a stale `/tmp/.X99-lock`; delete it before Xvfb.
- Touch watches: the simulator's Enter button doesn't select Menu2 items on
  Venu; tap them (`tools/sim-shot.sh <dev> out.png tap:X,Y`, swipe with
  `drag:...`). vívoactive 3 has no Back button in the simulator (swipe right).
- Instinct Crossover: the simulator draws the physical hands over the app;
  nothing to fix in the app. Instinct 3 AMOLED and Instinct E also report a
  subscreen, so `Layout` handles them like the Instinct 2.

## Keyless driving (Drive)

- `RKE_ACTION_REMOTE_DRIVE` (20) over VCSEC; Tesla's `tesla-control drive`
  sends it over BLE. Two-minute window (Tesla's guide). Per the Model 3
  manual it also bypasses PIN to Drive, so `DriveGuard.mc` gates it: setting
  `allowDrive` (default false) + 4-digit `drivePin` entered on the watch,
  3 wrong PINs -> 5 min lockout (Application.Storage, survives restarts).
- PIN entry is a custom `PinView` + plain `InputDelegate`:
  `WatchUi.Picker` follows the watch theme (white background on fēnix) and
  can't take a background colour; number fonts lack `*`/`-` glyphs (draw
  shapes); on a `BehaviorDelegate` a touch tap only arrives as `onSelect`,
  never `onTap`, so tap zones need `InputDelegate` (map KEY_UP/DOWN/ENTER/
  START/ESC yourself).
- Simulator: app settings persist per app and ignore changed defaults, and
  Storage (the lockout) is not under `/tmp/com.garmin.connectiq`. For
  screenshots, temporarily hard-code `DriveGuard.property` in a demo build
  and revert it (never commit that).

## The real BLE link (Instinct 2 at the car, 2027-01-01)

What works, and why the app differs from Tesla's client (which uses
indications and write with response):

- **Subscribe with CCCD 0x0001 (notifications).** With 0x0001 (and 0x0003) all
  32 chunks arrived and every message was complete. With 0x0002 (indications)
  chunks are lost and repeated.
- **Write without response.** The 112-byte handshake takes 0.1 s. With
  response it takes 14-16 s (~2.3 s per 20-byte chunk) and the car never
  answered it on any CCCD value. (Possibly it gives up on a message whose
  chunks are too far apart: Tesla's client uses a 1 s limit. Not verified.)
- **Except the add-key request**: CCCD 0x0002, write with response. Pairing
  worked that way, so it is left alone (`TeslaController.start`).
- **Works on the real car**: first with build 05775ba (Unlock OK in 26.5 s,
  with a handshake), and the owner confirmed 372ff07 (6 tag bytes, up to 6
  handshakes, stored session) on 2027-01-01. Not known from that: how often the
  stored session was used, and how many handshakes a command needs.
- **The end of a long reply is often lost, but there is no fixed limit.** In
  BLE test E/F/G only the first 3-6 of the 9 chunks of the session info reply
  came, then the car's next message started. With build 05775ba the first
  reply was cut after 5 chunks in both runs, and the second one, on the same
  connection, was complete with the full 32-byte tag. So asking again is what
  helps; why replies are cut is unknown (the signal was strong). Of 13 replies
  logged since, 5 reached 6 chunks.
  - Field order on the wire: to_destination (our address, 20 B for a 16-byte
    one), from_destination (4), session_info (94), signature_data with the tag
    (38), request_uuid (19). Sizes with the car's counter at 0; with a 16-byte
    address the tag is then at framed bytes 126-158.
  - **The reply grows with the car's counter**, which is in the session info,
    before the tag. Protobuf leaves it out at 0, so the reply (1-byte address)
    was 160 bytes before the first accepted command and is 162 since. Tag bytes
    in the first 6 chunks: **9 at counter 0, 7 at 1-127, 6 at 128-16383**, 5
    from 16384 on (then 6 chunks are no longer enough). The minimum was 8 at
    first, so after the first command most handshakes failed ("session info
    complete, tag 7B").
  - The fake car in `SlowLinkTests` has the same sizes: its session info has
    the 2-byte field 6 (`handle`, our guess for 2 bytes the real one has).
  - **We use a 1-byte routing address** (`TeslaKey.DEFAULT_ADDRESS_LENGTH`):
    shorter replies, and a tag that comes sooner. The car answers it (Tesla's
    client always sends 16 bytes). 2 bytes or no address: not tried. No
    address would make replies 5 bytes shorter: worth trying once the counter
    gets near 16384.
  - `TeslaFramer` starts a new message at every chunk that looks like one
    (`00 1f 1a`, `00 xx 32`, `00 xx 3a`) and hands over an unfinished reply as
    truncated. `TeslaProto.parseTruncated` keeps complete fields only, plus
    the part of the tag that arrived.
  - A truncated session info is accepted only if all of it is there and at
    least 6 tag bytes arrived (`MIN_TAG_BYTES`), and every one that arrived
    matches (`verifyTruncatedSessionInfo`; a complete reply needs all 32). 48
    bits are enough because they can only be guessed online: by sending replies
    to the watch while a command is running, a few tries per user action.
    **Don't go lower.** A truncated reply to a command can
    report a fault, never success.
  - Without an address a reply counts as ours only if it echoes a request uuid
    of ours or passes a tag check (`isForUs`, `isHandshakeReply`).
- The car's own messages: 31 bytes starting `1a`, 41 bytes starting `32` (so
  `0x32` alone does not mean a reply; `isReplyStart` looks at the address).
- **Stored session** (`TeslaKey` "Stored session", Storage `session`): a command
  first uses the session of the last one, without a handshake.
  - The counter is stored in `buildCommand`, before the command is sent.
  - The car's clock is stored relative to `Time.now()` (`System.getTimer()`
    resets), converted once per handshake: doing it per command adds up
    rounding errors.
  - Bound to a hash of the VIN and our public key; dropped when either changes.
  - Refused with a session, counter or time fault (or unknown key / wrong VIN,
    which another Tesla nearby would say): dropped, new handshake, **one**
    resend.
  - Silence, a cut-off or unverifiable answer, a lost connection or BACK while
    waiting: dropped, never resent, "may have worked". A refusal carries
    session info, so it is long and may well be cut off: then the user has to
    repeat the command, which starts with a handshake.
  - It holds the shared key: never log it.
- `TeslaBleManager.setLink(cccd, withResponse)` sets this per connection. Subscribing takes ~6 s; received chunks were up to 5 s apart
  with indications.
- A write without response can get lost: if nothing (more) of a reply comes for
  10 s, or the reply was cut too early, the handshake is sent again, up to 6
  handshakes per command.
  Once the session info and 6 tag bytes are there, the wait for another chunk
  is only 1.5 s (`SETTLE_MS`), then what arrived is verified. If that fails, it
  keeps listening for the rest of the 10 s; if it works, late chunks of that
  reply are ignored (`TeslaFramer.mSkip`).
  Answers to the earlier ones are still accepted (`TeslaKey.verifyInfo`).
  **Commands are never repeated on silence.**
- After a command the reply timer starts when the write is finished and
  restarts for each chunk of a reply to us (40 s, 120 s in all).
- Commands are valid 30 s (`COMMAND_TTL`), 15 s after a
  TIME_TO_LIVE_TOO_LONG fault. The car's clock is dated from the first chunk
  of the session info, up to 60 s back.
- From the subscription to the end of an attempt the log stays in memory
  (`TeslaLog.hold()`/`release()`): the clean results above were measured that
  way, and println in between could cost chunks. So a crash in that
  phase loses those lines; `CIQ_LOG.YML` still has the stack.
- The menu had a **BLE test** that tried the handshake with different link
  settings (A-G) and address lengths (H-K); its results are the ones above. It
  was removed once commands worked. If another watch model needs it, it is
  `source/TeslaBleTest.mc` in commit 372ff07.
- **Memory is tight on the Instinct 2** (94 KB; a Lock uses up to 79, with a
  full log of 170 entries). Holding every received chunk in full once crashed
  it with "Out Of Memory", which unit tests don't show. Re-check in the real
  app when holding more.
- **At most 3 timers can run at once** on instinct2 (measured in the
  simulator; a 4th is a fatal "Too Many Timers Error"). The app uses at most
  2; count them before adding one.
- Register the GATT profile once: `setup()` ignores calls while a
  registration is pending.
- `source/tests/SlowLinkTests.mc` has a fake BLE layer and a fake car that
  answers a whole Lock: use it to test the controller without a radio.

## Reading logs from a real watch

- `TeslaLog` only prints (`System.println`). On a watch that goes to
  `GARMIN/APPS/LOGS/<prg name>.TXT` **only if that file already exists**:
  create an empty `TeslaKey-instinct2.TXT` there over USB, run the app,
  reconnect USB and read it. Crashes are described in
  `GARMIN/APPS/LOGS/CIQ_LOG.YML`.
- **The log can't fill the watch.** Without that file nothing is written. With
  it, the watch renames it to `.BAK` (replacing the last one) when it passes
  5 KB, so about 10 KB at most; 64 KB from API 6.0 (SDK docs, "Debugging" and
  the 6.0 changelog). So look in the `.BAK` too: an attempt is 1-4 KB.
- The log used to be kept in Storage as well, for a menu item, which rewrote
  up to 80 lines at most steps. Both are gone; `TeslaKey` deletes what was
  stored (`STORE_OBSOLETE`). Storage now gets one small write per command (the
  session).
- An attempt's lines appear about half a second after it ends. `answer [46]
  error 2` is the car's decoded reply to a command. The last line is the time
  since the menu choice and `cached session`, `cached session refused` or `no
  cached session`.
- Lines: `w 20B 006e32 2310ms, 4 left` (a chunk written, first 3 bytes), `rx 20B 009c32` (a chunk
  received: size, first 3 bytes), `msg 156B [6,7,13,15]` (a complete message),
  `cut off 118B [6,7,15]` (a reply whose end was lost), `rx reset, lost 20B:
  reason`.

## UI / layout notes (checked in the simulator 2026-10-26)

- `source/ui/Layout.mc` does the screen-shape work: titles go in the strip
  left of the Instinct **subscreen** (`WatchUi.getSubscreen()`, with ~8 px
  extra below it for the physical ring), body text is wrapped by pixel width
  (`getTextWidthInPixels`), round screens use the chord width, and the
  largest of SMALL/TINY/XTINY that fits is chosen.
- Instinct 2/2S/2X/E/Crossover are **1-bit** displays (`bitsPerPixel: 1` in
  the device's `compiler.json`): `COLOR_RED`/`GREEN` draw as **black**, i.e.
  invisible on black. `Layout.resultColor` has `(:color)`/`(:mono)` variants;
  1-bit devices get `<id>.excludeAnnotations = color` in `monkey.jungle`
  (generated; base excludes `mono`).
- Menu2's title on Instinct only fits one short word beside the subscreen
  ("Tesla"); the subscreen shows the launcher icon in menus.

## Repo conventions

- The owner asked for commits to go straight to `main` (2026-10-26); the
  session branch is pushed to the same commit.
- `bin/` and `certs/` are gitignored — never commit build output or signing keys.
- Keep the crypto/protocol code in sync with the test vectors; they are the
  safety net for a device nobody can easily hardware-test in CI.
