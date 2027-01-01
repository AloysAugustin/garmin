# Handoff — next session (written 2026-10-26)

Read `AGENTS.md` first: build mechanics, Monkey C / Connect IQ gotchas, and
the Docker simulator recipe. This file covers what's next.

## BLE discovery fix (merged 2026-12-31, untested on the car)

Built and tested 2026-12-31 (SDK 9.3.1): 32 unit tests pass in the simulator
on instinct2, fenix7 and venu3 (incl. the new `AdvTests`); the scan path runs
in the simulator (no radio there, so it ends with "No Bluetooth signals
heard"); `tools/make-set.py` matches the simulator's own `.SET` format byte
for byte and now also takes `encrypt=`, `allowDrive=`, `drivePin=`. README
and the *Vehicle* screen now explain `.SET` files for sideloaded apps.
`dist/` rebuilt and merged to `main`. **Next: sideload and retry pairing.**

Second pass the same day, comparing with the tested code of
jiachengzhang1/garmin and Tesla's Go client (34 tests pass on instinct2,
fenix7, venu3):
- Replies without our routing address were accepted as ours (a broadcast
  could have shown a false "OK"); now dropped, as Tesla's dispatcher does.
- The scan could start before the BLE profile was registered; it now waits
  for it (3 s, then scans anyway: the simulator never answers).
- The car's clock is dated from the first chunk of the session info (replies
  arrive ~1 s per 20-byte chunk on a watch), capped at 10 s.
- **Crash right after connecting** on the real Instinct 2 ("Too Many
  Arguments"): `Descriptor.requestWrite` was given two arguments. Fixed (one
  argument, exception caught). Every other BLE call was checked against the
  device API (argument count and what it throws). The debug log is now saved
  at every step, so it survives a crash. **Only `dist/TeslaKey-instinct2.prg`
  was rebuilt for this fix** (owner's request): the other 117 `.prg` in
  `dist/` are older and still have the crash; run `tools/build-dist.sh`
  before publishing them.
- **First car test after the crash fix:** pairing worked (key listed in the
  car) but the watch kept waiting for a pairing reply that never comes
  (Tesla's client doesn't wait for one): it now finishes once the request is
  written. Lock then ended with "No response from vehicle" after
  "Authenticating...": no handshake reply was accepted. Unknown yet whether
  nothing arrived or replies were dropped; errors while handling a reply were
  swallowed silently and are now logged, with chunk counts.
- **Cause found in the next log (2027-01-01): the link is very slow** (see
  AGENTS.md). The reply was being cut up by the 3 s gap rule and the 40 s
  timer started before the write. Fixed; a Lock should now take about 1.5-2
  minutes.
- **Third log: chunks of replies are lost**, no start of the handshake reply
  (0x32) was ever seen. The profile was also registered twice (fixed).
- **BLE test result: notifications and write without response are the way**
  (details in AGENTS.md). Handshake and commands now use them; pairing is
  unchanged.
- **Next log: the end of the session info reply was lost**, with the integrity
  tag in it. Requests now use a 1-byte routing address, and a cut-off reply is
  accepted if enough of the tag arrived (now 6 bytes, see below) and matches.
- **It works on the real car (build 05775ba):** BLE test H verified, then
  Unlock OK in 26.5 s. The first handshake reply was cut after 5 chunks both
  times, the second one was complete: there is no fixed 6-chunk limit, as we
  first thought.
- The verified session is now kept between uses, so a command needs no
  handshake (AGENTS.md, "Stored session"). **Next: at the car, send two
  commands in a row, then one after some hours**, and read the last log line of
  each (`total 9.9s, cached session`). Watch for "may have worked" after a
  long pause: then the car's refusal was cut off.
- **After the first accepted command most handshakes failed**: the car's
  counter was no longer 0, which made its reply 2 bytes longer, and 6 chunks
  then hold 7 tag bytes instead of 9 (6 from counter 128 to 16383). We required
  8; now 6. Also new: 1.5 s instead of 10 s of waiting once that much is there,
  and up to 6 handshakes per command. **Next: check at the car** that `tag 7B`
  is now followed by `session ok`, and how many handshakes a command needs.
  From counter 16384 on, 6 chunks hold only 5 tag bytes and a longer reply is
  needed; if that ever comes near, try the BLE test variant without an address
  (5 bytes shorter).
- New **Debug log** menu item: last ~80 steps (scan, rssi, connection state,
  tx/rx sizes and protobuf fields, faults, result), kept across restarts.
  No keys or VIN. Ask the owner for a photo of it after a failed try.
- Still differs from the tested code: we default to HMAC (they use AES-GCM,
  as Tesla's client does over BLE): if HMAC commands fail on the car, retry
  with `encrypt=true` in the `.SET`. Pairing picks the strongest beacon with
  no signal threshold (they require better than -60 dBm).

Original notes (from the session that wrote it):

First try on a real Instinct 2 and a real car. The `dist/` build installs, runs,
reads the VIN from a `.SET` file (`tools/make-set.py`) and generates its key,
but pairing failed with "Vehicle not found". This branch changes, from
reading code and other people's findings, **not compiled and not tested**:

- **Discovery:** Teslas send their name in the scan response, which Garmin
  watches reportedly never read (CIQQA-789, CIQQA-4731). `TeslaAdv.mc` now also
  recognises Tesla's iBeacon; the strongest is tried first, then the next one
  if the handshake shows it is another car.
- **Subscription:** the CCCD write is now 0x0002 (indications), as in Tesla's
  Go client, instead of 0x0001 (notifications).
- **Timing:** longer chunk gap, reply and connect timeouts. Replies were seen
  arriving about 1 s per 20-byte chunk on a Forerunner 970.
- Leftover paired devices are dropped before a scan, and a rejected
  "Unknown BLE will use an open connection" prompt has its own message.

Beacon layout, timings and the last point come from the notes and code of
https://github.com/jiachengzhang1/garmin (tested on a Model 3).

Done since: build, unit tests, `dist/`, merge, README / *Vehicle* screen.
Left: sideload and retry pairing on the car.

Tesla's spec was rechecked on 2026-12-31: it adds detached AES-GCM, for
infotainment only, and says BLE clients should use AES-GCM. HMAC (our default)
is still documented.

## Where things stand

- App in `source/` builds for 118 watches with SDK **9.3.0** and Garmin's
  current device files (`tools/ciq-setup.sh`). **All 29 unit tests pass in
  the simulator** (Docker recipe in AGENTS.md; which watches: AGENTS.md
  "Multi-device support").
- Features added 2026-10-26, all untested on a car: experimental **Doors**
  menu, optional **AES-GCM** encryption (setting, default off; 8x GHASH
  speedup), opt-in **Drive** (keyless driving behind an on-watch PIN).
- Protocol code was checked against the current `teslamotors/vehicle-command`
  and fixed: handshake challenge = request uuid, mandatory session-info tag,
  verified/monotonic session refresh, VCSEC multi-reply handling with
  retries, pairing status, BLE framing guards, safer advert matching.
- Running the tests for the first time showed the original crypto never
  worked on Connect IQ (EC keys/secret are little-endian; `toUtf8Array()` is
  not a ByteArray). Fixed and covered by tests.
- `dist/` holds release builds (`tools/build-dist.sh`) for every manifest
  product from the fixed source, signed
  with a throwaway developer key (the original key was never committed; no
  permanent key exists yet).
- **118 watches** supported (was Instinct 2 family only); UI checked in the
  simulator on Instinct 2/2S/E/Crossover/3 AMOLED, fēnix 7, FR 55, Venu 3,
  Venu Sq 2 and vívoactive 3 Music.
- **Not verified:** anything on real hardware or a real car.

## Garmin access: the `CIQ_TOKEN` secret

Device files and fonts need a Garmin account. The owner (whose account has
SMS 2FA) created an OAuth token with `lindell/connect-iq-sdk-manager-cli`
via its browser login flow, and stored the **contents of `token.json`** as
the environment secret **`CIQ_TOKEN`**. It works (tested 2026-10-26; refresh
token valid until 2027-10-26).

```bash
tools/ciq-setup.sh            # writes the token, installs the CLI, accepts the
                              # agreement, sets SDK >=9, downloads the manifest's
                              # devices + fonts into ~/.Garmin/ConnectIQ
```

If the token has expired (`refreshTokenExpiresIn` in the JSON), ask the
owner to redo the login; don't ask for the password. The 2FA-compatible
procedure is: run the CLI's `login` in a container, `curl` its
`/login` URL from inside the container to get the Garmin SSO link, sign in in
a browser, then `curl` the resulting `http://localhost:<port>/done?ticket=…`
URL from inside the container. (Password login can't do 2FA. The installer
also needs `touch <bindir>/connect-iq-sdk-manager` first, or it refuses to
install without sudo.)

Device files and fonts are Garmin-licensed: keep them out of git.

## Next tasks, in order

1. ~~Run `tools/ciq-setup.sh`~~ — done 2026-10-26 (fixed the CLI install).
2. ~~Re-enable the Instinct 2X~~ — done 2026-10-26; tests pass on it.
3. ~~Check the UI in the simulator~~ — done 2026-10-26. Fixed: invisible
   status title on the 1-bit Instinct display, titles under the subscreen,
   clipped/overflowing text. See AGENTS.md "UI / layout notes".
4. ~~Multi-device support~~ — done 2026-10-26: 118 watches (all wearables
   with the needed APIs, per `tools/devices.py`), icons per size, layouts
   checked on round / rectangular / Instinct screens, tests pass on 8
   representative devices. See AGENTS.md "Multi-device support".
   Follow-ups:
   - Only the Instinct 2 family and the 8 devices above were run in the
     simulator; the rest are build-checked only.
   - The launcher icon is a generated key glyph (not the Tesla logo); a
     designer might want to redo it.
   - Approach S50/S70/S72 (golf watches) and the "Legacy Hero/Saga" editions
     stay in: the owner decided to keep them (2026-10-26).
5. **Permanent signing key:** create once, store outside the repo (store
   updates must use the same key forever). Ask the owner where to keep it.
6. ~~AES-GCM~~ — done 2026-10-26 as an opt-in app setting ("Encrypt
   commands (AES-GCM, beta)", default off = HMAC as before). 25 tests pass in
   the simulator (NIST, two Python libraries, Tesla's published example,
   protocol vectors from the official .proto files, and Tesla's Go Verifier
   accepting our command and producing replies we decrypt). Follow-up: try
   the setting on the car (see "Needs hardware").
7. ~~Keyless driving~~ — done 2026-10-26 (Drive menu, setting + on-watch
   PIN + lockout). See AGENTS.md "Keyless driving".
8. **On-watch benchmark (suggested):** simulator timings don't reflect
   watch speed, and the test runner doesn't enforce the watchdog. A hidden
   menu item timing GCM/ECDH on the real Instinct 2 would show the margin
   under its 120,000-instruction watchdog. Offered to the owner, not built.
9. **More features (ideas, owner to choose):** VCSEC status screen (lock
   state, open closures, asleep; no wake needed) is the cheapest and most
   useful; then infotainment-domain commands (second handshake, car awake):
   climate, honk/flash, charge port/charging, windows, Sentry, HomeLink,
   battery/range via GetState. Walk-up auto-unlock is impossible (Connect IQ
   apps only use BLE while open).
10. **Store package:** `monkeyc -e -o dist/TeslaKey.iq ...`. A Connect IQ
   Store submission needs the owner's developer account, a description,
   screenshots, a privacy statement, and a name that doesn't present the app
   as official (no Tesla logo).

## Needs hardware (owner)

Sideload, set the VIN in Garmin Connect, pair with an NFC key-card tap, then
test unlock/lock/trunk/frunk/wake on the car. Also try **Doors**
(experimental, added 2026-10-26): it sends `ClosureMoveRequest` with a door
field set to OPEN, which Tesla's reference client never does. Note what the
car does (opens, unlatches, ignores, or returns an error) and on which model.
Try **Drive** (keyless driving, added 2026-10-26): enable *Allow keyless
driving* and set a *Drive PIN* in the app settings, pick *Drive*, enter the
PIN, and see whether the car can be driven within 2 minutes. Note: whether it
works with a Driver-role key or only Owner; whether PIN to Drive (if enabled
on the car) is still asked for.
Then turn on **Encrypt commands (AES-GCM, beta)** in the app settings, check
*Vehicle* on the watch says "Encryption on", and repeat unlock/lock. A
"Reply failed verification" result would point at the GCM reply path.
Bluetooth behaviour varies by watch model, so test on several.
