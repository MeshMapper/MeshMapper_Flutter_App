# Pendant display (Android)

An optional, read-only Bluetooth LE display for wardriving: a round ESP32-S3
board with a 240×240 GC9A01 screen, worn or clipped somewhere visible. The
phone stays in charge of everything; the pendant only shows what the app
already knows, so the phone can stay in a pocket or mount.

## What it shows

- A ring in the colour of the latest ping result, and the current phase with
  its countdown (`Listening`, `Sending`, `Next ping`…)
- A small map centred on the fix: recent pings, repeaters (heard this cycle
  highlighted) and the coverage grid around you, in the map overlay's colours
  and colour-vision palette
- The top heard repeaters with SNR, TX/RX/discovery counts, upload queue,
  zone, mode and whether the companion is connected

## Using it

Settings → **Pendant Display** (Android only). Turn the pendant on, tap
**Find pendant**, pick it from the list. (If the app is scanning for the
radio at that moment, it asks you to try again rather than interrupt it.) The app remembers it and reconnects
on its own whenever it is in range, including after the app restarts. **Forget
pendant** removes it.

Nothing runs until a pendant has been paired: no scanning, no connection
attempts, no tile fetches.

## Architecture

- `lib/services/pendant/pendant_protocol.dart`: wire constants, chunking and
  the message encoders. Pure Dart, unit-tested.
- `lib/services/pendant/pendant_bridge_service.dart`: pairing, the
  connection, and send scheduling.
- `lib/services/pendant/pendant_coverage_service.dart`: keeps the coverage
  cells around the fix loaded for the pendant.
- `lib/screens/settings/pendant_settings_page.dart`: pair, status, forget.
- `AppStateProvider` builds each frame from the same state the watch snapshot
  uses (`_resolveWatchPhase`, `_buildWatchGeo`, ping colour, counters) and
  calls `schedule()` on every trigger the watch gets.

### Rules the bridge keeps

- **It never scans on its own.** Scanning is process-wide state in
  flutter_blue_plus and belongs to the companion flow. It scans only from the
  pairing screen; after that it connects to the remembered address with
  Android's `autoConnect`, which also reconnects when the pendant comes back
  into range.
- **It runs beside the companion.** The phone is central to both links; the
  pendant link never touches the companion's.
- **It can't disturb a wardrive.** Every failure is caught and logged under
  `[PENDANT]`; a dead or missing pendant only means nothing is sent.
- **Sends are rate-limited.** `schedule()` is cheap to call often. A 600 ms
  debounce coalesces bursts, and while the urgency key (the watch's key:
  session, mode, phase, deadline, connection, controls; plus the TX/RX/
  discovery counters, so a new result goes at once) is unchanged, sends are
  held to one every 2 s. The countdown timers fire
  about twice a second for a whole session; the pendant draws the countdown
  itself from `phaseRemainingMs`, so those ticks don't each cost a frame.
- **Only changes are sent.** STATUS goes every send (it is also the
  keep-alive; the pendant greys its screen after 15 s of silence, so an idle
  link sends one every 5 s). PINGS, REPEATERS and COVERAGE are sent only when
  their bytes change; COVERAGE is rebuilt only when tiles changed or the fix
  moved more than 150 m.

### Coverage

`PendantCoverageService` fetches the same z13 vector tiles the coverage
overlay paints (`ApiService.fetchCoverageTile`: same zone, grid size,
recent-days window and radio filter), only while a pendant is connected and
the app isn't in offline mode. It keeps the tiles within 1.5 km of the fix,
refetches a tile at most every 5 minutes, retries a failure after 30 s,
and drops tiles far behind. That is typically 1–4 tiles per 5 minutes while
driving. The 600 nearest cells are sent.

## BLE protocol (v1)

The phone is the **central**; the pendant is a **peripheral** advertising the
name `MM-Pendant-XXXX` and this service:

| Item                          | UUID                                   |
|-------------------------------|----------------------------------------|
| Service                       | `6d6d7064-0001-4d4d-8000-6d6573686d70` |
| RX (phone → pendant), write   | `6d6d7064-0002-4d4d-8000-6d6573686d70` |
| TX (pendant → phone), notify  | `6d6d7064-0003-4d4d-8000-6d6573686d70` |

All integers are little-endian. Coordinates are signed degrees × 1e7 (`i32`).
Strings are `u8 length` + UTF-8 bytes (max 255). Colours are 3 bytes `r g b`.

### Framing

A message can be larger than one write, so every write is a chunk:

```
u8  header   bit7 = FIRST chunk of a message, bit6 = LAST chunk, bits0-5 = seq (mod 64)
... payload bytes
```

The pendant appends chunk payloads until it sees LAST, then parses the
message. A FIRST chunk always resets the buffer, so a dropped message is
simply discarded. Maximum message size is 16 KiB. Writes use write with
response, so chunks arrive in order. The app requests an MTU of 247.

### Phone → pendant (first byte of the reassembled message = type)

**0x01 STATUS**: every send.

```
u8   type = 0x01
u8   version = 1
u8   flags     bit0 companion connected, bit1 session active,
               bit2 has GPS fix, bit3 has ping colour, bit4 has heading
u8   phase     index of LiveActivityPhase
rgb  pingColor colour of the most recent result
u32  phaseRemainingMs   0 = no countdown
u32  phaseDurationMs    0 = unknown
u16  txCount, u16 rxCount, u16 discCount, u16 queueSize
i32  lat, i32 lon       (0,0 when no fix)
u16  headingDeg × 10
u16  accuracyM
str  mode               e.g. "Passive"
str  phaseTitle         e.g. "Listening"
str  zone               e.g. "YOW"
u8   heardCount (≤4), then per heard node:
     str  hexId
     i16  snr × 10      (0x7FFF = unknown)
     rgb  colour
```

**0x02 PINGS**: on change.

```
u8   type = 0x02
u8   count (≤60, newest last)
per ping:  i32 lat, i32 lon, rgb colour, u8 kind (0 tx, 1 rx, 2 disc, 3 trace, 255 other)
```

**0x03 REPEATERS**: on change.

```
u8   type = 0x03
u8   count (≤20)
per repeater: i32 lat, i32 lon, rgb colour, u8 flags (bit0 heard this cycle), str hexId
```

**0x04 COVERAGE**: on change.

```
u8   type = 0x04
rgb × 6  fill colour for st 1..6 under the active colour-vision palette
u16  count (≤600, nearest first)
per cell: i32 lat0, i32 lon0 (south-west corner), u16 latStep×1e6, u16 lonStep×1e6, u8 st
```

**0x05 HELLO**: once per connection.

```
u8 type = 0x05
u8 protocolVersion = 1
```

### Pendant → phone (TX notify)

```
u8 type = 0x81 BATTERY, u8 percent, u16 millivolts
u8 type = 0x82 REFRESH  (pendant asks for a full resend)
```

The app also resends everything on every new connection, so a pendant that
reboots and reconnects is brought up to date without sending REFRESH.

Any change an older pendant would misread bumps `version` in
`PendantWire` and here.
