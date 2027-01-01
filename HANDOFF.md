# Handoff — next session (updated 2027-01-01)

Read `AGENTS.md` first: build mechanics, Monkey C / Connect IQ gotchas, the
simulator recipe and how the real Bluetooth link behaves. This file covers
where things stand and what's next.

## Where things stand

- **It works on a real car** with the owner's Instinct 2: pairing, then
  commands (Unlock confirmed in the log; the owner confirmed build 372ff07).
  What it took is in AGENTS.md, "The real BLE link".
- The app builds for 118 watches (SDK 9.3.1). `dist/` is being rebuilt from the
  current source: until the commit after this one, only the Instinct 2 file
  there has the working Bluetooth code. Only the Instinct 2 has been near a car;
  which others ran the tests in the simulator: AGENTS.md, "Multi-device
  support".
- The *Debug log* and *BLE test* menu items are gone. Logs are read over USB
  (AGENTS.md, "Reading logs from a real watch").
- `dist/` is signed with a developer key that only exists in the gitignored
  `certs/` of the session that built it. No permanent key exists yet.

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

## Next tasks

1. **Permanent signing key:** create once, store outside the repo (Store
   updates must use the same key forever). Ask the owner where to keep it.
2. **Store package:** `monkeyc -e -o dist/TeslaKey.iq ...`. A Connect IQ
   Store submission needs the owner's developer account, a description,
   screenshots, a privacy statement, and a name that doesn't present the app
   as official (no Tesla logo).
3. **Speed:** ask the owner for a log: is the session of the last command used
   (`total 9.9s, cached session`), and how many handshakes are needed without
   it? Subscribing alone took ~6 s.
4. **Check that a key paired as *Driver* can drive the car** (*Drive* menu, see
   "Needs hardware"). **If it can, remove the option to pair as Owner** (owner's
   request, 2027-01-01): a lost watch should not hold a key with full access.
   Then *Pair this watch* needs no submenu: drop `PairMenu`, `:pairOwner`,
   `INTENT_PAIR_OWNER` and `ROLE_OWNER`, and update the tests that use them and
   the README. If it can't, keep both and say in the README that Drive needs
   Owner. Until then, both stay.
5. **More features (ideas, owner to choose):** VCSEC status screen (lock
   state, open closures, asleep; no wake needed) is the cheapest and most
   useful; then infotainment-domain commands (second handshake, car awake):
   climate, honk/flash, charge port/charging, windows, Sentry, HomeLink,
   battery/range via GetState. Walk-up auto-unlock is impossible (Connect IQ
   apps only use BLE while open).
6. **On-watch benchmark (suggested):** simulator timings don't reflect watch
   speed, and the test runner doesn't enforce the watchdog. Timing GCM/ECDH on
   the real Instinct 2 would show the margin under its 120,000-instruction
   watchdog. Mostly matters for the AES-GCM setting.

Decided: Approach S50/S70/S72 (golf watches) and the "Legacy Hero/Saga"
editions stay in (owner, 2026-10-26). The launcher icon is a generated key
glyph, not the Tesla logo; a designer might want to redo it.

## Needs hardware (owner)

Not known to have been tried on the car:

- **After a long pause** (hours, car asleep): a command uses the stored session
  first. If the car refuses it, that answer is long and may be cut off, which
  shows as "may have worked" although nothing happened. If this happens often,
  don't use sessions older than some limit.
- **Trunk, Frunk, Wake**, and **Doors** (experimental: `ClosureMoveRequest` with
  a door field set to OPEN, which Tesla's reference client never sends). Note
  what the car does (opens, unlatches, ignores, returns an error) and the model.
- **Drive** (keyless driving): enable *Allow keyless driving* and set a *Drive
  PIN* in the settings, pick *Drive*, enter the PIN, and see whether the car
  can be driven within 2 minutes. **Test it with the watch paired as Driver**
  (check the role in the car under Controls > Locks; if it was paired as Owner,
  remove the key there first and pair again): the answer decides task 4. Is PIN
  to Drive still asked for?
- **Encrypt commands (AES-GCM, beta)**: turn it on, check that *Vehicle* says
  "Encryption on", repeat unlock/lock. "Reply failed verification" would point
  at the GCM reply path. Tesla's documentation says that BLE clients should use
  AES-GCM; HMAC, our default, is still documented and works.
- **Any other watch model**: Bluetooth behaviour varies. The link settings and
  the 1-byte address are only proven on an Instinct 2.
- **From counter 16384 on**, 6 chunks of a handshake reply no longer hold enough
  of its tag (AGENTS.md, "The reply grows with the car's counter").
