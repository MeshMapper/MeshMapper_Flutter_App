# Development Guide

This document provides comprehensive architecture documentation and development guidance for the MeshMapper Flutter App.

## Project Overview

MeshMapper Flutter App is a cross-platform wardriving application for MeshCore mesh network devices. It's a Flutter port of the [MeshMapper WebClient](https://github.com/MeshMapper/MeshMapper_WebClient), supporting Android and iOS. The web (Chrome/Edge) target's code is retained in the codebase but the web app is no longer built or published.

**Purpose**: Connect to MeshCore devices via Bluetooth Low Energy, send slot-free GRP_DATA mapping pings, track repeater echoes, and post coverage data to the MeshMapper API for community mesh mapping.

**Tech Stack**: Flutter 3.47.5 (Dart 3.13.4), Hive for local storage, Provider for state management

## 1.6 Alpha drive behaviour

Only the Dev Alpha selects DriveAutomation's fixed rules. Older preference values remain readable for standard builds. An existing mapper gets the one-time Wardriving note after startup prompts. New installs see the guide instead.

- Direct Discovery has a 30-second schedule. Automatic Discovery and scoped floods defer on eligible recent coverage in the selected grid for seven days. Recent Only controls display separately. Reception, manual sends and Trace keep their own checks.
- A complete Discovery with no eligible response records one failure. Aborts, deferred checks and unanswered scope requests do not. Automatic scope checks use spare time between transmissions, prefer the strongest replies and respect a 14-day refresh and backoff.
- The idle clock stops mapping after 30 minutes, including offline. Three different fixes beyond 150 metres move its anchor. The separate connection timeout stays independent.
- Personal CARpeaters filter online and offline. Only online admissions share full keys. Forgetting a saved radio and withdrawing a signed regional report are independent actions.
- Scoped floods require permission for the current member, a confirmed named scope and a valid slot. Never infer permission from a received scope. Alpha radio mapping payloads omit coordinates. Coverage uploads still need location.

## Common Commands

### Development
```bash
# Install dependencies
flutter pub get

# Run code generation (for Hive models)
flutter pub run build_runner build --delete-conflicting-outputs

# Run the app. Android and iOS take no key; only the retained browser client
# reads the released Live API key from a define
flutter run                                                   # Android/iOS
flutter run -d chrome --dart-define=API_KEY=<your-key>          # Web (Chrome required)
flutter run -d chrome --dart-define=API_KEY=<your-key> --web-browser-flag="--disable-web-security"  # Web + CORS

# Analyze code
flutter analyze

# Run tests
flutter test

# Run a single test file
flutter test test/services/gps_service_test.dart

# Watch wire rules — snapshot ordering, cue presentation, staleness.
# Plain SwiftPM over Foundation-only sources: no Xcode project, no simulator,
# no signing. macOS only.
(cd ios/WatchLogicTests && swift test)

# Type-check every watch source against the watchOS SDK, without building
xcrun --sdk watchos swiftc -typecheck -target arm64_32-apple-watchos11.0 \
  ios/MeshMapperWatch/*.swift ios/Shared/MeshMapperWatchPayload.swift
```

**What the watch is and is not covered by.** `WatchWireRules` in
`ios/Shared/MeshMapperWatchPayload.swift` holds the decisions that pick what the
wearer sees, deliberately kept Foundation-only and free of `WCSession` so they
can be tested at all — `WatchSessionClient` is `@Observable`, `@MainActor`, and
reaches `WCSession.default` through a computed property with no injection point.
Logic that belongs to the wire goes there; the client keeps observable state and
timers. `ios/WatchLogicTests` compiles the shipping file through a symlink, so
there is no copy to drift.

That covers the rules and, via the type-check, a Swift compile break. It does
**not** cover WatchConnectivity delivery, SwiftUI, MapKit, or anything about
target membership: a file added to `ios/MeshMapperWatch/` but never added to the
target type-checks here and still fails to build in Xcode, as do embed-phase,
entitlement and signing mistakes. Those still need a real build, and the
delivery races still need a wrist.

**The app verification walk.** `integration_test/app_verification_test.dart` is an
on-device script for the project owner. It starts the real app on a phone and watches it
while the owner and a server operator go through enrollment, portal sign-out, account
approval, revoke and restore, a second phone on the same radio, offline upload, an
in-place update and a late retry. It presses nothing and sends nothing itself. It is a
second entry point for the ordinary debug app, not a test suite, and it runs with
`flutter run`:

```bash
flutter run -d <device> -t integration_test/app_verification_test.dart \
  --dart-define=MM_VERIFICATION_DEV_SERVER=<the dev server's domain>
```

It is off by default: without the define set to the dev server's domain
(`ServerConfig.devDomain`) it prints one notice and does nothing, any other value is
refused, and the app is started only when the phone is already set to the dev server.
`flutter run` leaves the app and its data on the phone when it stops, so a later run
(some stages are their own run, chosen with `MM_VERIFICATION_STAGES`) carries on from
there. Do not start the file with the test command: on a phone that command removes
the app and its saved drives when it ends. It refuses to start here because the
`integration_test` package is deliberately not a dependency: iOS release builds would
link it, and it would rewrite the tracked Android plugin registrant on every build.

Before running it:

- Use a phone kept for testing, or upload its saved drives first. If the phone already
  holds the app signed with a different key (a store build, the official APK, a debug
  build from another computer), the install fails on Android and the tool then removes
  that app with its saved drives, installation key and server selection. iOS has not
  been checked: assume the same.
- Do every run from the same computer, so each one has the same debug key and installs
  over the last one.
- It is always a debug build, never an official one. The `verified` role needs the dev
  server set up to accept it: this computer's debug signing certificate and build number
  in its Android release records, and the App Attest development environment on its
  verifier for iOS.
- The `personal` role on a phone that could be verified needs
  `--dart-define=PERSONAL_CLIENT=true`.
- `upgrade_migration` runs alone, after installing a debug build of the last version
  that used the App key from the same computer, selecting the dev server in it and
  saving a drive. That is an update between two debug builds, not between store builds.
- For `late_retry`, interrupt a saved drive upload after it starts. Stay offline
  until the walk sees an incomplete delivery checkpoint and finishes its two-minute
  wait. Then reconnect and retry the same recording. Check the server for a single
  credit. A finished upload or a failure before the first checkpoint needs another
  run. Keep a way to restore connectivity that works without launching a new app.

The header of the file has the full list, the stages and the optional defines.
`test/app_verification_walk_test.dart` checks the rules on the host (off by default,
dev server only, no identifier in any result, nothing added to a release build) and
never runs the walk, so a pass there says nothing about a phone.

### Building for Release
```bash
# Build.sh regenerates the Hive adapters (build_runner) with the Flutter SDK on PATH
# before building, and stops if that fails or rewrites pubspec.lock.
# It also refuses to build unless the flutter on PATH is REQUIRED_FLUTTER_VERSION
# (top of Build.sh). Bump it together with flutter-version in ci.yml.
# Use Build.sh. It prompts for the Android signing passwords only: mobile
# builds carry no App key
./Build.sh

# Non-interactive (signing passwords from ~/.meshmapper_release.env or env vars)
./Build.sh --type dev --version 1.3.1                 # Dev only
./Build.sh --type alpha --version 1.3.1               # Alpha testers, Dev only
./Build.sh --type beta --version 1.3.1                # Beta testers, Live only
./Build.sh --type prod --version 1.3.1                # Stable, Live only
./Build.sh --type prod --version 1.3.1 --dry-run      # print resolved plan and build commands, build nothing

# Upload the built iOS archive to App Store Connect (needs ASC API key, see upload_ios.sh)
./upload_ios.sh

# Set the TestFlight "What to Test" text on the uploaded build (same ASC API key).
# This cannot ride along with the upload, so it is a separate leg that waits for
# App Store Connect to register the build.
./set_whats_new.sh --notes-file notes.txt
```

Release checks (the "Release records" section below has the details):

```bash
python3 tool/check_app_artifacts.py --self-test        # the scanner's own checks
python3 tool/check_app_artifacts.py scan --official MeshMapper-1.3.1.apk
python3 -m unittest discover -s tool/tests -t .       # release tool tests
flutter test test/app_release_guard_test.dart          # build and release guards
```

The upload export uses explicit App Store profiles from
`ios/ExportOptionsUpload.plist`. The Runner profile must include the App Group
entitlement, and the App Intents extension needs its own profile with the same
group. When either target's capabilities change, regenerate and reinstall the
named profiles before exporting; an existing profile is not automatically
updated by adding the developer-portal capability.

### Release records

Phones never hold a shared App key: every protected request is signed by the
installation (see "Signed request transport"). Build.sh therefore reads no key,
drops `MESHMAPPER_API_KEY` if an old release environment still sets it, and
passes exactly one define, `APP_VERSION`, to the APK, AAB and IPA builds. It
refuses to run when `PERSONAL_CLIENT` or `DART_DEFINES` is set: the personal
signing switch is for builds you sign yourself and never ships in a store
build. The two capture scripts in `tool/store_screenshots/` need no secrets for
the same reason.

Before building, `tool/check_app_artifacts.py project` checks that the Runner's
Release and Profile configurations set `APP_ATTEST_ENVIRONMENT = production`
and that `Info.plist` and the entitlements take it. Without it an official iOS
build cannot attest and would offer account approval to every user, so the
build stops instead. `upload_ios.sh` runs the same artifact check on the
archive before it reads any App Store Connect credential, taking
`MESHMAPPER_SCAN_SECRETS_FILE` from the environment or, that setting alone,
from `~/.meshmapper_release.env`.

After each build, `tool/check_app_artifacts.py scan --official` inspects the
artifact offline in the build output, opening nested archives (APK, AAB, IPA,
xcarchive or a plain folder). Build.sh copies an artifact to the release
folder only after it passes. Define names do not survive compilation, so the
compiled app carries its build flavour as text instead
(`lib/utils/build_flavor.dart`, logged at startup): every compiled Dart
library (`libapp.so` per Android ABI, `App.framework` on iOS) of an official
artifact must contain `MM-BUILD-FLAVOR:official`, and no artifact may contain
`MM-BUILD-FLAVOR:personal`, so a `PERSONAL_CLIENT=true` build fails. The scan
also fails on the retired radio tag encoder, an iOS app whose
`AppAttestEnvironment` is not `production`, an iOS app whose executable does
not carry the signed App Attest environment entitlement as `production`, an `API_KEY` or `PERSONAL_CLIENT` define left in packaged
configuration (raw, or in the base64 form Flutter hands to native builds),
and any value listed in the file named by `--secrets-file` or
`MESHMAPPER_SCAN_SECRETS_FILE` (raw, UTF-16, base64 at any alignment, hex).
A key compiled into code is found only by that value check, so the scan
prints how many values it checked, or a note that it checked none, and the
record stores the count. Keeping the retired key in such a file on the build
machine is the owner's choice; the check stays optional. A match is reported
by rule and archive member only; the matched bytes are never printed.
`--self-test` builds synthetic artifacts, including a marked non-secret
fixture that must fail, and checks that no match is ever echoed.

An unsigned local iOS test build (for example `flutter build ios
--no-codesign`) has no entitlement, so `scan --official` fails it. Add
`--unsigned-test-build` to check such a build anyway: it passes only when the
app has no `_CodeSignature`, no provisioning profile and an executable that
provably carries no code signature, and the scan then prints `PASS-UNSIGNED`
and that the build is never to be released or uploaded. Build.sh, `record`
and `upload_ios.sh` never take this mark, so an unsigned build is refused for
a release and at upload.

Build.sh then writes a release record (`format` `meshmapper.app-release.v1`)
to `~/Documents/MeshMapper_Apps/records/MeshMapper-<tag>.release.json` and names
it in `.last_build` as `RELEASE_RECORD`. It holds the build type, channel,
version (build name), API epoch in Unix seconds, verification environment
(`dev` or `live`), commit,
`secret_values_checked` (how many values the scan looked for), and per
artifact its SHA-256, scan verdict, platform, publisher and signer:

| Artifact | Publisher | Signer in the record |
|---|---|---|
| APK | `net.meshmapper.app` | sorted SHA-256 digests of the APK's own v3/v2 signing certificates, which is what an installed phone reports |
| AAB | `net.meshmapper.app` | none: Play re-signs what it delivers, so the upload key is not the delivered signer. Taken from Play Console app signing when the manifest is written |
| IPA | `<team>.net.meshmapper.app` (from the provisioning profile, else the project's team) | `appattest:production`, from the built `AppAttestEnvironment` |

`EPOCH` (the API epoch, `APP-<epoch>` on beta builds) and `NATIVE_BUILD` (the
store build ID: versionCode and CFBundleVersion) are separate lines in
`.last_build`. They start equal; the release tools read the store ID from
`NATIVE_BUILD` (`EPOCH` in older files) and the server reads the epoch.

#### Automatic registration

| Build option | Channel | Registration targets |
| --- | --- | --- |
| `--type dev` | Beta | Dev only |
| `--type alpha` | Beta | Dev only |
| `--type beta` | Beta | Live only |
| `--type prod` or `--type stable` | Stable | Live only |

Use the explicit build type for registration and distribution. Dev, Alpha and
Beta share a prerelease channel. Each new build writes one record for its
intended environment. The scanner checks the compiled build marker in every
architecture against that type. A dry run builds and registers nothing.
Before distribution verify the exact signed artifacts and server acceptance.
Keep Alpha out of the wider Beta distribution workflow.

Registration is optional on a developer machine. To enable it, the release
operator installs a private executable at `~/.config/meshmapper/register-release`.
Keep this executable, its authentication and its trusted signer settings
outside the checkout. After all builds and scans succeed and the output
files and metadata are saved, the script calls the executable once with the
absolute path of the primary record. It runs from the app checkout with only
`HOME`, a system `PATH` and `SSH_AUTH_SOCK`. A dry run never calls it.

The executable should validate the build type, record, actual files
and approved signers, then register and verify the expected identities on
the selected server. Include the Play
app signing fingerprint for Play distribution. Return zero only after all
requested registrations are verified. Repeated imports must preserve
withdrawals and reject conflicts. Registration does not upload to a store,
change minimum versions or modify installation access.

Without the executable the build reports a skipped registration. On hook
failure the script exits nonzero and prints a retry command. Run
`./Build.sh --register-only "/absolute/path/to/primary.release.json"`
while the original artifacts are still in place. This skips the build,
signing prompts and release environment file. Use a new build if the
artifacts have changed.

#### Manual registration

The server admits a signed build through its reviewed release mapping
(`bin/app_release_import.php releases FILE`). Once the delivery certificates
are confirmed, generate the manifest for the matching environment.

```bash
python3 tool/check_app_artifacts.py manifest --environment live \
  --confirm apk --confirm aab=<Play app signing SHA-256> --confirm ipa \
  ~/Documents/MeshMapper_Apps/records/MeshMapper-<tag>.release.json > releases.json
```

Only confirmed kinds are included; the rest are listed as not included, and
a record that checked no secret values is named in a note. A record marked
`synthetic` (test-signed) is refused, and so is a record whose
artifact failed the scan or that names another environment. One build
identity (platform, publisher, signer, native build) maps to exactly one
channel, version and epoch, and one artifact digest to one channel. A beta
build therefore never becomes the stable release by being delivered again:
build a separate stable release. On Google Play, `play_store.py` looks up the
record of the bundle itself in `~/Documents/MeshMapper_Apps/records` (by its
SHA-256, or by versionCode when assigning or promoting), not just the newest
build. Production takes a bundle only when a stable, non-synthetic record
whose scan passed covers it, so a bundle recorded as beta is refused there,
and promoting to production needs `--version-code` naming the exact build. A
bundle built before release records existed needs `--predates-records`,
which never overrules a record that exists. No track takes a bundle whose
record is synthetic or failed the scan. On iOS a TestFlight install
(beta) of a build mapped as stable is refused by the server, so test with
beta builds and ship a separate stable build.

### Debug Logging
- Web: Add `?debug=1` to URL to enable debug logging in browser console
- Mobile: Debug logging is enabled in every build, release included (`DebugLogger.initialize` in `lib/utils/debug_logger_stub.dart`), and is also written to rotating files (see Bug Report / Debug File System)

## Architecture

### Renderer Compatibility and Production Diagnostics

The 1.4.1 beta uses Flutter 3.47.5, including its Vulkan image-allocation
recovery for exhausted compression resources. Impeller and automatic backend
selection remain enabled. The app retains the 1.4.0 rendering behavior, without
the diagnostic probes, native log capture, forced OpenGLES or marker retries.

Debug log headers include the Flutter version and engine revision supplied by
the build tool, and Android's OS build ID and security patch. No device serial
or fingerprint is collected. Marker registration failures name the image and
whether rendering or registration failed, with coverage registration reported
as a group. These are lightweight diagnostics, not additional rendering work.

Use Flutter 3.47.5 for release builds, matching the version pinned in CI. A
successful build and tests do not replace confirmation on the affected Pixel.

### First-Run Quick Guide

The iOS and Android apps show a versioned Quick Guide after the required
first-run permission flow. `AppStateProvider` owns the seen-version state and
stores it as a separate key in the `user_preferences` Hive box
(`onboarding_guide_version_seen`, read into `OnboardingGuideProgress`), so a
missing key makes the current guide due for both new installs and existing
upgrades: `shouldShowOnboardingGuide` is `isLoaded && seenVersion <
currentVersion`. EVERY way out persists the seen version, including the X, the
Android back gesture out of the guide and the back gesture out of the welcome
prompt, or the welcome prompt came back on every launch. The two kinds of exit
differ only in what a FAILED persist does: Skip Guide and Finish Guide are
deliberate answers, so a failure keeps the surface up and re-enables the button
for another try; a dismiss may never be a dead end, so it closes anyway, logs
under `[APP]`, and the guide is simply due again next launch. Both keep the
in-flight guard, so a second tap or gesture during a persist is a no-op.
`MainScaffold` serializes the welcome prompt with other global
dialogs through `OnboardingGuideCoordinator.shared`, a one-slot reservation held
for the whole automatic presentation (welcome prompt plus guide route) and for a
manual replay. The link-offer dialog, the CARpeater re-entry prompt, the
CARpeater cap toast and the portal sign-in error toast all gate on that
reservation plus `OnboardingPromptGate.reservesModalLane` (which also holds the
lane while the seen state is still loading) and the open-guide flag. The sign-in
error is HELD, not cleared, while the lane is busy: a toast raised under the
welcome dialog or the fullscreen guide is never seen, and clearing it there would
lose the report entirely. Scheduling additionally waits for the first-run
permission disclosure flow to settle. About & Support offers manual replay on
mobile and links directly to the Privacy Policy without requiring sign-in.
Both feedback attachments and standalone log uploads require confirmation
before sharing files that may include precise locations. The guide is a
self-contained Flutter PageView and never changes connection, wardriving, or
upload state. Its 12 pages cover connection, online/offline storage, privacy,
antenna setup, CARpeater setup, background operation, modes, Smart Pinging,
map controls, results, accounts, and a final recap. Optional explanations
expand within a page so the main setup steps stay easy to scan. Shared guide
components adapt accent brightness for dark mode; coverage swatches keep the
map's exact colors. The CARpeater and background-location setup actions use
the existing provider-backed flows.

### Cluster Tap Device Experiment

Cluster badges have a transparent circle hit layer above their symbol layers
and below spider markers and annotation symbols. Its radius follows half the
existing badge image canvas (24 logical pixels at the current scale); it does
not change marker artwork or the single `_clusterRadiusPx` merge radius.
The circle uses the same cluster source and filter, count lookup, resolver,
GPS fall-through and style-reload teardown as the badge. Detailed mode leaves
it inert because that source does not cluster.

This is a device experiment, not a verified reliability fix. `[MAP] tap dispatch:`
logs distinguish feature-layer hits from empty-map taps and include whether a
spider was open. Cluster re-taps now log `-> collapse` before returning, closing
a gap in the previous decision logging. Confirm repeated single taps on a real
iPhone before treating the symbol hit-test hypothesis as resolved.

### Uniform Repeater Corners

Single-repeater chips use `RepeaterMarkerStyle.chipCornerRadius` (8 logical
pixels) for every ID length and state, on both map modes and in the detail
popup header. Cluster badges remain circular. The matching server change is
implemented in the server repository.

### GPS Marker Color

Settings > Map > Markers > GPS Marker Color (`UserPreferences.gpsMarkerColor`,
JSON key `gpsMarkerColor`: `default` or `green`; anything else reads as
`default`). It applies to every GPS marker style. `default` keeps each style's
own colour (blue, cyan for Chomper). The colours live in `GpsMarkerColors`
(`lib/utils/gps_marker_colors.dart`) and the painters in `map_widget.dart` take
them as a parameter. `_registerMapImages` bakes every style in every colour
(`gps_car`, `gps_car_green`, ...) in its one existing pass, so a colour change
only swaps the puck's `iconImage`, through the same version-gated GPS sync a
style change uses. The marker colour does not follow Color Vision, the same as
the blue never did: it is the user's own pick and carries no meaning, and every
style's white outline is what separates it from the coverage under any palette.
The green is a dark one, so it also stands apart from the pale green
bidirectional squares of the default palette.

### Repeater Identity and Collision Handling

Repeater identity is the cleaned full public key. The server's short `id`
can collide and must never select a device by first match. Marker taps,
spider groups, focus, isolation and coverage fading use full keys. The shared
`RepeaterLookup.resolveByHex` accepts an exact key or a unique prefix/legacy
id and rejects ambiguous matches, including for devices without coordinates.

At zone load, `repeater_collision.dart` mirrors the web's ordered twin and
fragment collapse, resets server exclusions, and recomputes exclusions at each
repeater's effective address width. The provider also caches full keys with a
conflict warning, since a wider-addressable device may still share two bytes.
These use the existing duplicate marker style. No collision pass runs on a
position tick or map rebuild. Load completion uses `_notifyMapNow()`.

A heard hop id carries the width its sender chose, so a 3-byte region can
still hear repeater `A81EA4` as `A8`. Top Heard (and through it the watch,
Live Activity and CarPlay rows) shows and groups such an id as the one
repeater it can mean: `ShortHopIds` (`lib/utils/short_hop_ids.dart`) follows
the server's `rc_resolve_token` rule (key = hex id, else legacy id; matches
whose keys form one prefix chain are one device; anything else stays the
short id) and widens a match to the wider of its advertised width and the
device/region hop width. The provider builds it once per repeater list
(prefix map for 1-3 byte ids). Logs, RX pins and uploads keep the raw hop id,
and the server resolves it again itself.

Stored coverage is read with the same rule. `RepeaterLookup`
(`coverage_summary.dart`) matches each stored hop id through `ShortHopIds`:
the exact full key, else the repeaters whose key starts with the whole id,
else the legacy id key. The cell summary uses a single match, repeater stats
and the tile lines take every match and settle an ambiguous id with the
coordinates stamped on the hop. An id that no key starts with matches
nothing. The region's `/auth` `hop_bytes` only sets the radio's path width
and never takes part in a lookup, so a stored ping reads the same in a 1, 2
or 3 byte region.

Labels and detail/Manage sheets use each repeater's `advert_bytes`, falling
back to `hop_bytes`, independently of regional TX path-width enforcement.
Coverage requests use up to 40 characters of the full key to meet the API's
prefix limit. Legacy narrow coverage tokens can remain inherently ambiguous.

### Repeater Nicknames

A user can give a repeater a short personal nickname ("Mell" for the repeater
whose key starts 5007) that is shown where a heard repeater is named. It stays
on the phone: no account sync and no server involvement. Nicknames are kept in
the Hive `user_preferences` box under `repeater_nicknames`, a map of full
64-hex public key to `{nickname, name, hex}`, and read back through
`RepeaterNicknames.sanitize` (`lib/utils/repeater_nicknames.dart`), which drops
a bad entry instead of throwing. `name` and `hex` are snapshots of the server
name and display hex taken at save time, so the Settings list can describe a
repeater outside the current zone's catalogue; they are display-only and never
used to match. A nickname is capped at 8 characters
(`RepeaterNicknames.maxLength`), and only a repeater with a full public key can
take one.

Nicknames are global to the phone and never scoped to a zone or IATA, so they
survive leaving a region and coming back. Nothing clears them on a zone change,
catalogue reload, disconnect, log clear or session end, and resolving against
whatever catalogue is loaded brings one back when its repeater is in view
again. The only thing that drops them is the existing corrupt-box recovery
(`_openBoxSafely`) that deletes the whole `user_preferences` box, like every
other preference.

Matching is by full key. A heard ID shows a nickname only when it resolves to
exactly one catalogue repeater, trying the fullest identity the row arrived
with first and the display hash second; an ambiguous ID keeps its hex, because
a confidently wrong name is worse than none. Top Heard
(`AppStateProvider.topHeardLabel`, via `RepeaterNicknames.labelFor`), the Live
Activity and Siri all resolve through `ExternalSurfaceGeoBuilder.resolveOverlayRow`;
the watch's heard rows use `resolveOverlayRepeaters`, which applies the same
identity-first, unique-only rule to the whole set of rows at once.

The nickname replaces the hex on the Top Heard overlay. On the Live Activity and
CarPlay heard rows (`_resolveRepeaterDisplayName`) it wins over the server name
in the existing name slot beside the hex, still behind "Repeater Names on Live
Activity". It also appears on the Apple Watch heard rows
(`buildHeard(nicknames:)`) and in Siri's heard observations
(`buildRecentHeard(nicknames:)`). `_resolveRepeaterDisplayName` also feeds
`_targetRepeaterDisplayName`, so in Trace mode the nickname names the target in
the session phase text on the Live Activity and watch ("Tracing <name>",
"Waiting for <name> to reply", "To <name>"). That text was never behind the
"Repeater Names on Live Activity" toggle; only the heard rows are. It is not
used in log chips, ping popups, map markers or the Siri/Shortcuts repeater
catalogue, which keep server names. A change goes through
`setRepeaterNickname` or `setRepeaterNicknameByKey`, which bump
`_siriRepeaterCatalogRevision`, call `_notifyMapNow()` (the overlay rebuilds on
`mapRevision`) and schedule the Live Activity, watch and Siri sync.

The "Repeater Names in Top Heard" setting (`UserPreferences.topHeardShowNames`,
Settings > Map, off by default and phone-local like the nicknames) lets a Top
Heard row with no nickname show the repeater's server name in place of the hex.
`RepeaterNicknames.labelFor(useServerName:)` cuts the name to
`RepeaterNicknames.maxLength` (8) grapheme clusters plus "…". A name of
'Unknown' or a hidden 🚫 name keeps the hex. It uses the same unique-match rule
as a nickname, and a nickname always wins. It affects only the in-app Top Heard
box; the Live Activity and watch have their own name rules above.

On the map, the minimized repeater pill shows the nickname as a small tag after
the name. The expanded repeater sheet has a Nickname button beside Manage, the
same height and shape, reading "Nickname" until one is set and then the
nickname itself, for repeaters with a full public key only (without one, Manage
keeps the full width). The tag, the button and the hex badge are the shared
`RepeaterNicknameTag`, `RepeaterNicknameButton` and `RepeaterHexBadge` in
`lib/widgets/repeater_nickname_widgets.dart`. The
other entry point is Settings > Map > Repeater Nicknames
(`RepeaterNicknameList` in `lib/screens/settings/repeater_nicknames_page.dart`):
list, add through the repeater picker (which offers only repeaters with a full
key), edit and remove. A removal offers Undo, and removals made while that bar
is up share it (`NicknameRemovalBatch`), so one Undo brings them all back. The
sheet and the list's add share one ask-then-save flow, `editRepeaterNickname`
in `lib/widgets/repeater_nickname_dialog.dart`, and nicknames made only of
invisible characters are treated as blank.

### Service-Oriented Architecture

The app uses a layered service architecture with clear separation of concerns:

**Bluetooth Abstraction Layer** (`lib/services/bluetooth/`):
- `BluetoothService`: Abstract interface for BLE operations, implements `CompanionTransport`
- `MobileBluetoothService`: Android/iOS implementation using `flutter_blue_plus`
- `WebBluetoothService`: Web implementation using `flutter_web_bluetooth`
- Platform selection happens at runtime in `main.dart` using `kIsWeb`

**Transport Layer** (`lib/services/transport/`):
- `CompanionTransport`: Transport-agnostic interface for MeshCore companion connections (BLE, TCP, USB Serial)
- `StreamFrameCodec`: Framing codec for TCP/USB Serial (`[0x3C][len_lo][len_hi][payload]` out, `[0x3E][len_lo][len_hi][payload]` in)
- `StreamTransportBase`: Abstract base for TCP and USB Serial transports, owns codec and connection lifecycle
- `TcpService`: TCP socket transport with saved connections persistence (Android/iOS)
- `AndroidSerialService`: USB Serial via USB OTG on Android, through the app's own `net.meshmapper.app/usb_serial` method and event channels (native side `MeshMapperUsbService.kt`)
- `WebSerialService`: USB Serial via Web Serial API (Chrome/Edge) using `dart:js_interop`
- Platform matrix: BLE (all platforms), TCP (Android/iOS), USB Serial (Android/Web)

**MeshCore Protocol Layer** (`lib/services/meshcore/`):
- `MeshCoreConnection`: Implements the 9-step connection workflow and MeshCore companion protocol
- `PacketParser`: Binary packet parsing with BufferReader/Writer utilities
- `UnifiedRxHandler`: Routes ALL incoming BLE packets to TX tracking or RX logging
- `TxTracker`: Detects repeater echoes during 5-second window after TX ping
- `DiscTracker`: Detects discovery responses during 7-second window after discovery request
- `RxLogger`: Logs passive mesh observations, buffers by repeater ID
- `ChannelService`: Channel hash computation and management
- `CryptoService`: SHA-256 channel key derivation, AES-ECB message decryption

**Application Services** (`lib/services/`):
- `GpsService`: GPS tracking with server-side zone validation; resolves each fix's altitude reference through `FixAltitudeResolver`
- `PingService`: TX/RX/Discovery ping orchestration, coordinates with TxTracker/DiscTracker/RxLogger
- `ApiQueueService`: Hive-based persistent upload queue with batch POST and retry logic
- `ApiService`: HTTP client for MeshMapper API endpoints
- `NetworkStateService`: Android constrained and satellite network monitoring; routine uploads use 60-second pacing and auth uses a 30-second timeout on constrained links
- `DeviceModelService`: Loads a validated cached device catalog, refreshes it once per launch, and serializes advisory unknown-device reports

**State Management** (`lib/providers/`):
- `AppStateProvider`: Single ChangeNotifier for all app state using Provider pattern
- All UI updates happen via `notifyListeners()` after state mutations

### Map Rebuild Isolation

The MapLibre `MapWidget` is by far the most expensive subtree. It is therefore
**not** subscribed to the whole provider — that previously made it rebuild on
every `notifyListeners()` (including noise-floor/battery/stats every few seconds
and the dense-mesh passive-RX pin storm at 10–20×/sec), which pinned the CPU/GPU
and overheated the device during wardriving.

Instead the map is isolated:
- `AppStateProvider` exposes `mapRevision`, an integer bumped only when
  **map-rendered** state changes (TX/RX/disc/trace markers, echoes, zone
  repeater load, region border updates, history view, marker/log clears, marker-style prefs).
- Two helpers drive it: `_notifyMapNow()` (bump + immediate notify, for
  low-frequency changes) and `_notifyMapThrottled()` (bump + ~250 ms
  leading+trailing coalescing, for the high-frequency RX/echo storm — caps map
  rebuilds at ~4/sec while pin data updates immediately).
- `MapWidget` is wrapped in a `Selector` (`home_screen.dart` `_buildMapSelector`)
  keyed on `(mapRevision, focus, history, padding, controls)` and uses
  `context.read` internally, so it is cached across all UI-only notifies.
- UI-only state (noise floor, battery, live stats) calls plain
  `notifyListeners()` and leaves `mapRevision` untouched, so the status bar
  updates without rebuilding the map.

**The GPS chip has its own Selector.** `GpsInfoChip` (`lib/widgets/gps_info_chip.dart`) is wrapped in a `Selector` on `GpsChipReadings` (accuracy, altitude, distance since last ping, units), so it refreshes on every fix while the map around it stays cached. Without it the chip only refreshed on a `mapRevision` bump and sat frozen between pings while disconnected.

**GPS position does NOT bump `mapRevision`.** Position updates ~1–2×/sec while
driving; rebuilding the map that often relayouts the iOS platform view (~24 ms
each) — a dominant heat source. Instead, the GPS listener calls plain
`notifyListeners()`, and `MapWidget` drives camera-follow, derived heading, and
the GPS puck from a **direct provider listener** (`_onPositionNotify` →
`_handleGpsPosition`) that calls the native controller (`animateCamera` /
`updateSymbol`) every tick — real-time nav, no widget rebuild. The GPS-info
overlay rebuilds only when the map itself does.

**Coverage overlay opacity does NOT bump `mapRevision`.** It is UI-only state,
so bumping the revision would relayout the platform view once per slider step.
`MapWidget` applies it through a **direct provider listener**
(`_onCoverageOpacityNotify`) that pushes the value into the live fill layers via
`setLayerProperties`. A `build()` watcher cannot serve this: the map is behind
the `mapRevision` Selector and never rebuilds on an opacity change, so the value
only reached MapLibre on the next full overlay rebuild.

**The Selector MUST be memoized (identity-stable).** `HomeScreen.build()` uses
`context.watch`, so it rebuilds on every notify (incl. the 2 Hz GPS one).
provider's `Selector` invalidates its cache whenever `oldWidget != widget`
(`selector.dart:77`), so a fresh inline `Selector(...)` instance each build
forces `MapWidget` to rebuild **before** the value comparison ever runs —
silently defeating the isolation. `_buildMapSelector` therefore caches the
`Selector` instance, keyed only on the State fields its closures capture
(`isLandscape` / `_isControlsMinimized` / `_mapControlsExpanded`), so its
identity survives parent rebuilds and the value comparison actually gates the
map.

**A style reload re-pushes everything, and on Android a second time.** Handing
`MapLibreMap` a new `styleString` makes the plugin fire a native `setStyle`, and
every source, layer and registered image is gone from that moment, so `_buildMap`
sets `_styleLoaded = false` right there instead of waiting for `onStyleLoaded`.
Nothing may push into a style being torn down, and every reader gates on the flag
before it latches anything, so an update dropped during a reload is re-detected
by the restore. `_buildMap` also bumps `_androidStyleResyncGen` so a callback
armed by the previous load bails rather than pushing into the incoming style, and
`_restoreStyle` bumps it again at the top for a programmatic swap that never
routes through `_buildMap`. On Android a style RELOAD (the user cycling the
basemap) can have its first push silently dropped: the native style object is
valid and every method-channel call succeeds, but the GL render thread has not
committed the new style yet, so the data is accepted and never drawn. 250 ms
later `_runAndroidStyleResync` re-pushes it all, push for push: coverage overlay
and its cell-highlight layers, region borders (revision reset to `-1` first so
the build-driven watcher repaints them if this push is the one that gets
dropped), then the full annotation sync (repeaters, coverage ping symbols
including the deferred pins, GPS puck source, focus lines, distance labels),
followed by `_repushCoverageSymbols`, because the annotation manager only
rewrites its GeoJSON source on an add or update and a sync that finds nothing
changed pushes nothing at all. `_androidResyncStillValid(gen)` is re-read before
every leg, and `_lastMarkerDataVersion` is stamped ONLY once the resync's own
push has landed: the style-loaded pass hands the stamp over rather than claiming
it, and every bail goes through `_abandonAndroidResync`, which resets it to `-1`
and calls `setState` so the next build re-syncs. Leaving the old value would not
do, since when nothing about the marker data changed across the reload it still
matches what `build()` computes and the build-driven sync never fires. First load,
iOS and web skip the resync. The history view answers
`preferences.showDeferredMarkers` exactly as the live view does, so toggling it
re-syncs (the marker data version reads it) and the cleanup loop takes the
now-unwanted pins off the map.

### Remembered Map View

The map comes back the way the user left it (#470). `MapViewState`
(`lib/models/map_view_state.dart`) holds the last camera zoom and the panel fold
state: the control panel minimised (both orientations), the landscape control
panel closed, the landscape map control column open, and the portrait map control
column open. It is its own key, `map_view_state`, in the `user_preferences` Hive
box, NOT a `UserPreferences` field: it changes during a pinch, so a write must not
run the settings save path or notify anything keyed on the preferences. A missing
or malformed entry reads as today's defaults (no zoom, panel expanded, portrait
column open), so a first launch is unchanged. `AppStateProvider` reads it in
`_loadPreferences` (which now ends with `_notifyMapNow()` so the cached map
applies its saved toggles on the next build) and owns it; `HomeScreen`'s
`_isControlsMinimized` / `_showControlPanel` / `_mapControlsExpanded` are getters
and setters over it. Store capture mode keeps its fold state local and never
writes. Writes go through a 1.5 s `Debouncer` (`lib/utils/debouncer.dart`),
flushed when the app is paused.

Zoom: `_onCameraIdle` calls `_rememberCameraZoom`, which skips a focus camera
(`_cameraFocusActive`: tapped ping, cell or repeater) and the history session fit,
and the provider drops a zoom within 0.01 of the stored one (auto-follow ends
every GPS tick in a camera idle at the same zoom). `MapViewState.clampZoom` clamps
to the map's 3..17 range and nudges an integer zoom off the integer. The restored
zoom replaces the first-launch zooms only: `initialCameraPosition` (15), the
one-time zoom to the last known position (15) and the one-time zoom to the first
GPS fix (16). With auto-follow on, that GPS zoom also seeds
`_autoFollowDesiredZoom`, so a follow tick landing mid-animation aims at it, and
the next camera idle hands zoom back to the camera as before. Until a startup
zoom has run, a camera idle at the creation zoom is not recorded (the map may
have been created before preferences loaded and would overwrite the zoom about
to be restored); a user zoom off the creation zoom is. Tap-to-follow still jumps
to max zoom, and that zoom is then remembered like any other.

### 8-Step Connection Workflow

Critical safety: The connection sequence MUST complete in order.

1. **Transport Connect**: Platform-specific transport connection (BLE GATT, TCP socket, or USB Serial port). On mobile BLE this is the one step the user can cancel (`AppStateProvider.cancelConnect`, the Cancel button on the progress screen): it bumps `_connectGeneration` so the in-flight attempt fails silently, and `MobileBluetoothService.cancelConnect` stops the retry loop and drops the pending GATT connect with `disconnect(queue: false)`, which also stops iOS completing it later. Past this step the handshake is not cancellable. Starting a scan also resets a failed connect's `error` step to `disconnected`, or the bottom Scan button stays disabled.
2. **Protocol Handshake**: `deviceQuery()` with protocol version
3. **Device Info**: `deviceQuery()` returns manufacturer string, then `getSelfInfo()` acquires device public key (required for geo-auth API authentication). If `getSelfInfo()` fails, the entire connection fails.
4. **Device Identification**: Resolve the queried manufacturer against the current server-managed catalog. With nothing cached, this connect may arm one more refresh and waits at most 3 s for it. Recognition is advisory and never modifies radio settings.
5. **Time Sync**: `sendTime()` syncs device clock
6. **Session Acquisition**: POST to `/wardrive-api.php/auth` for geo-auth session. Two-stage flow: first attempt with device public key, fallback to registration with signed contact URI if device not registered. Returns `session_id`, `tx_allowed`, `rx_allowed`, `expires_at`, and regional channels.
7. **GPS Init**: Acquire GPS lock
8. **Connected State**: Ready for wardriving — Unified RX Handler starts processing ALL incoming packets, noise floor polling begins (5s interval)

**Important**: The app does NOT modify the radio's TX power settings. It only identifies the device model to determine what power level to report in API calls. Users configure their radio's actual TX power through the device firmware.

### Unified RX Handler Architecture

**Key Principle**: Accept ALL incoming BLE packets, parse metadata ONCE at entry point, then route to specialized handlers. Never filter by header at entry.

**Flow**:
```
BLE LogRxData Event
        ↓
UnifiedRxHandler._handleLogRxData()
        ↓
Parse PacketMetadata (ONCE)
        ↓
   ┌────┴────┐
   ↓         ↓
TX Track   RX Log
(echoes)  (passive)
   ↓         ↓
5s window  Buffer by repeater
   ↓         ↓
Update UI  Flush to API queue
```

**TX Tracking** (during 5-second window after ping):
- Validates: GRP_DATA flood header, RSSI < -30dBm, exact group payload, path length > 0
- Deduplicates by first hop (repeater ID), keeps best SNR
- Updates UI with repeater counts

**RX Logging** (continuous passive monitoring):
- Validates: path length > 0, valid GPS, RSSI < -30dBm, and the format-specific checks for adverts, legacy channel text or mapping datagrams
- Buffers per repeater with GPS coordinates
- Flushes to API queue on 25m movement OR 30s timeout
- Maintains in-memory log (max 100 entries) for UI

### Discovery Pings

Discovery pings use the MeshCore control data protocol to directly query nearby repeaters and rooms, while mapping pings broadcast a group datagram and listen for echoes.

**BLE Command**: `sendControlData()` (cmd 0x37) with `DISCOVER_REQ` flag (0x80), type filter for REPEATER|ROOM, and a random 4-byte tag.

**Response**: ControlData packets (0x8E) with `DISCOVER_RESP` flag (0x90), containing node type, remote SNR, and full 32-byte public key.

**Tracking**: `DiscTracker` manages a 7-second listening window (`TxTracker`'s is 5 seconds), validates responses, deduplicates by public key, and applies carpeater filtering (RSSI too strong = too close).

**API Payload**: Type `"DISC"` with fields: `lat`, `lon`, `repeater_id`, `node_type`, `local_snr`, `local_rssi`, `remote_snr`, `public_key`, `timestamp`, `external_antenna`, `noisefloor`.

### Stage 3 admission and timing

`UserPreferences.includeScopedFloods` starts off, including on upgrade. `personalFloodScopes` stores only names explicitly chosen for each member. The older Flood and Hybrid settings never opt a driver in.

`ApiService.requestAuth` accepts optional `requestFlood` and `floodScope` on live admission. Omitting both preserves the existing protocol. Pass the intended member as `iataCode` with a personal name. A missing `wardriving_scope` means unknown policy. Explicit null permits a personal name when the effective preset allows floods, including for a saved regional `#*`. Never apply the legacy `scopes` list as a 1.6 grant. Require `txAllowed`, a validated `floodScope` and a successful radio configuration before a flood. Activity may withdraw permission. It cannot acquire a new slot. In Alpha, Start Wardriving uses Discovery. Include Scoped Floods requests a fresh grant. Saving a name alone never enables floods. The radio must acknowledge programming that scope on the current connection before a flood can go out. A late acknowledgement after a member change or reconnect cannot enable sends. When a grant is lost or configuration fails, Discovery continues and the driver can retry explicitly. Trace stays separate.

`lib/services/wardriving_schedule.dart` models a drive with a monotonic clock. Discovery runs every 30 seconds. Optional scheduled floods use the longer of the mapper's preference and the current member's minimum. Supply that minimum only after the server grants a slot and the radio accepts the scope. Call `beginDispatch` immediately before a radio write, then report success or failure. A pending write blocks overlapping sends even across a transfer. Alpha uses this schedule in PingService. The first scheduled flood is offset by 15 seconds. Manual sends share the cooldown. Recheck the current member, grant and radio state at dispatch.

During an Alpha session refresh, cancel the optional background scope lookup and prevent a closing Discovery window from starting a new lookup. A repeater answer wait can hold the radio for seven seconds, longer than the three seconds available to begin programming the named scope. Leave the reply ledger, outstanding command cleanup and acknowledgement checks intact.

After admission, Alpha allows six seconds for the named scope write and its own OK. A TCP companion took 5.17 seconds to confirm a scope during testing. Keep other writers out for that same window and release early on success. A timeout keeps floods paused. An overdue OK can only settle the previous command. Background scope discovery retains its four-second hold.

### Alpha settings and drive controls

General offers System, Light and Dark themes, Color Vision, units, independent sounds and platform controls. Color Vision previews the palette at the saved coverage opacity. Apply updates the palette across the app. Back discards the preview. The first sound enabled after a muted upgrade leaves the other two silent. System follows device appearance at launch and while the app is open.

Map groups offline tiles, coverage and markers. The previews draw a local sample neighbourhood using the map's repeater chips, GPS shapes and ping symbols. They need no location or tile requests. The Coverage Opacity slider updates the overlay directly in 10% steps from 30% to 100%. The live map, History, Legend & Info and the preview use six fixed Alpha symbols and ignore any saved ping shape. Show Coverage Lines lives under the selected repeater's coverage totals. Offline Maps holds the downloaded-only switch and Manage Storage. Recent Only shows the last seven days of coverage even with Auto Skip off or a drive in progress.

Wardriving groups mapping help, Auto Skip, Trace Mode, CARpeaters and Advanced. Advanced contains scoped floods, minimum distance, Path Bytes and Strong Signal Filter. Trace Mode holds Trace interval and Trace Bytes. Connection and the map header share the per-radio antenna choice. First-use setup never starts a drive by itself.

The connected Alpha tab keeps regional capacity in the status strip and receive filters in the regional card. Expand Radio details for LoRa settings, public key copy and registration help. Direct mapping can work without a flood slot. Only actual radio or session holds warrant a warning.

A connected companion without a saved antenna position opens the picker once on Map or Connection after startup and earlier dialogs settle. Dismissing it leaves a red setup row. Choosing a position uses the same per-radio preference as the map and never starts wardriving. The drive bar still requires antenna setup before Start.

Account & Access lists Profile Visibility between MeshMapper Account and Installation Status.
The portal verifies the account or issues a radio challenge for the selected full key
and intent. Only a confirmed response supplies the displayed Public or Private value,
owner totals and personal standings. Those responses stay in memory and are discarded
when the identity changes. Linked radios share one account setting.

`ProfileRequests` reads the old Anonymous Mode preference only to initiate migration.
Settings, connection and disconnect never change the companion name. A radio still
named Anonymous gets manual recovery guidance. The scoped request record in Hive
keeps migration decisions per radio and tracks explicit pending requests separately.
Pending Private holds live uploads, retries and saved drives for the recorded key.
Without verification the mapper can record locally. Declining the automatic request
requires confirmation and cannot override another Private request. Pending Public
keeps the last confirmed state and requires an explicit retry. Existing recordings
retain their original names. No profile state is written into a drive.

Data contains API Endpoints, Upload Queue, Clear Ping Markers and Offline Sessions. Clear Ping Markers hides the current observations by timestamp on the live map. Preserve stats, logs, History, Top Heard and pending uploads. Dev keeps custom forwarding suspended. Changing the custom destination clears consent to include the radio ID in Alpha.

Debug Logs sits under About & Support. Deleting files while logging starts a new log. On iPhone, Apple Watch shows pairing and sync status with the existing bridge details under Advanced Diagnostics. Last Successful Send means the phone accepted the update, without confirming receipt on the watch.

Show Send Ping only with a current scope grant and disable it during temporary waits. The minimized drive bar keeps Stop and the activity visible. Use the resolved session activity for a recent coverage deferral. When disconnected, a saved preference alone must not display a paused flood notice. A paused drive can open Advanced for scope setup or explicitly request renewed access.

### Auto-Ping Modes

Outside Alpha, four auto-ping modes are available after connecting:

- **Active Mode**: Sends TX pings at user-configured interval (15s, 30s, or 60s). Each ping sends one GRP_DATA flood with a server-issued tag and optional public coordinates, then listens 5s for repeater echoes via `TxTracker`.
- **Discovery Mode**: Sends direct discovery requests every 30s. Responses are tracked via `DiscTracker`. The app sends `auto_mode=discovery`. The local mode and watch command remain `passive`. The server accepts both spellings, including older saved uploads.
- **Hybrid Mode**: Alternates between discovery and TX pings at the user-configured interval. Discovery, TX, Discovery, TX...
- **Trace Mode**: Sends zero-hop trace path (CMD_SEND_TRACE_PATH, 0x24) to a specific repeater by ID at user-configured interval. Listens 7s for trace response (PUSH_CODE_TRACE_DATA, 0x89) via `TraceTracker`. Only successful traces are posted to API; failures are logged locally and shown as red markers on noise floor graph.

**Session slots.** Connect and register assign a TX slot when available.
The server's `tx_allowed` is the session grant. Manual pings, Active and
Hybrid use that same grant and require Flood enabled. Manual pings retain
their 15 second cooldown. Starting, stopping or switching modes and sending
a ping leave the reservation unchanged. Disconnect or expiry releases it.
A signed drive with `rx_allowed` can use Discovery, scope requests
and Trace with no slot or with Flood disabled. Live sends still require
a current drive and deadline. Explicit Offline Mode permits Discovery and Trace.

All modes also passively listen for RX packets via `RxLogger`, adding additional free coverage data to MeshMapper from nearby mesh traffic.

Stopping any mode arms a 5 second shared cooldown before another can start
(`AppStateProvider.toggleAutoPing`), and every button, Siri and the watch respect it. Discovery
sends a direct request immediately, so the cooldown applies to it too. A
user-initiated Discovery or Hybrid stop also KEEPS the 25 m discovery anchor
(`PingService._stopDiscoveryMode(keepDistanceAnchor: true)`), so restarting on the same spot
is held by the distance rule instead of transmitting at once, which is how the TX side has
always behaved (its anchor lives on `GpsService` and no stop clears it). A genuine teardown
(force disable, disconnect, dispose) still clears the anchor, so a reconnect always opens with
a discovery. The Offline Mode hot switch keeps it, since it stops through the same
user-stop path and the phone has not moved.

The two user stop paths (the inline teardown in `toggleAutoPing`, taken when no ping is in
flight, and the drain that `PingService._executePendingDisable` hands to
`onPendingDisableComplete` after the window closes) finish the same way: heartbeat kept, idle
disconnect timer restarted, top-heard overlay cleared, 5 second cooldown started. A start that
is refused after its session check (`toggleAutoPing`'s start branch) restarts the idle
disconnect timer it cancelled, in its `finally`.

That finish is one method, `AppStateProvider._finishAutoPingStop`, and the Offline Mode hot
switch (`_stopAutoPingGracefully`) ends through it too, with `keepHeartbeat: false`: the
session is being left behind either way and the switch releases or re-mints it straight after,
which is the one documented difference. Each of the three used to carry its own copy of the
tail, so what a stop left behind depended on which one ran. The hot switch stopped the 5 second
cooldown the drain had just armed (the cooldown is now armed and LEFT RUNNING, so a mode cannot
be restarted into the switch), and it wrote the offline session file a second time. The switch
now owns that save for the length of the call (`_modeSwitchOwnsOfflineSave`), so the shared
finish holds its own back and the file is written once, after everything the stop flushed has
landed in the queue. The discovery countdown is the one timer the user stop paths leave alone
and the hot switch stops, because a discovery window still open belongs to the session being
torn down.

Scope discovery (see below) rides Discovery and Hybrid's own discovery results and never changes
either mode's own schedule: no ping is ever skipped or rescheduled because of it, and the timer
that decides when the next TX or discovery is due keeps running untouched. What CAN happen is a
delay at the write itself: a TX, discovery, trace send, or a banked-ping release that is written
while the short radio lease (see below) is held waits at the lease's own write gate until it
releases, normally a few hundred milliseconds and at most about 4 seconds. It has nothing to do
with Active or Trace mode in practice, since only Discovery and Hybrid ever hold that lease.

### GPS & Zone Validation

- Uses `geolocator` package with high accuracy and continuous tracking
- **First fix**. Subscribe before starting location tracking. When the phone is
  stationary, the initial one-time read can arrive before the first stream
  update. Deliver it to the zone check and ignore a matching first stream
  event. If the stream wins, discard the late read. Connect shows Retry GPS
  while waiting for a first position.
- **Stream cadence**: a 10 m distance filter on every platform, and on Android a 1 s interval for both location providers (`gpsStreamSettings` in `lib/services/gps_service.dart`). Left unset, the Android plugin asks every 5 s, and pings while driving reused the previous fix.
- **Zone Validation**: Server-side — client sends GPS coordinates to the API, server returns zone status (in-zone, nearest zone, or error)
- **Min Distance Filter**: 25m between pings prevents spam
- **Airborne block** (`GpsService.positionLooksAirborne`): a fix counts as in the air when its altitude, less its own vertical accuracy, is above 6,000 m (higher than any road on Earth, below airliner cruise) OR its ground speed is above 250 km/h (catches take-off, approach and most small aircraft; a high-speed train trips it too, by design). The altitude test only counts when the same fix's speed is unknown (`speedOrNull`) or at least 150 km/h (`airborneAltitudeMinSpeedMetersPerSecond`): nothing above 6,000 m flies slower, so a known slow speed marks the altitude as the bad reading (an iOS fix once read 18,490 m in a car at 8 km/h). One helper decides it for both the test and the recorded `airborneGate`; a fast car with a bogus altitude would still latch. Three consecutive airborne fixes set `GpsService.isAirborne`, three consecutive ground fixes clear it, and one fix of the other kind restarts the count. The latch records which test fired (`airborneGate`) and BOTH readings of the fix that set it (`airborneAltitude`, `airborneSpeed`, each null when unknown; `speedOrNull` mirrors `altitudeOrNull`), and reports every flip once through `onAirborneChanged`. Unknown altitude and speed arrive from geolocator as 0.0 and never qualify (fail open). Every accepted fix feeds the latch (`trackAirborne`): the position stream, the simulator and `getFreshPosition()`, which TX, discovery and trace sends all take. A fix handed over twice (stream plus fresh read, same platform timestamp) counts once, so the streak really is three distinct fixes. The latch resets whenever the fix source restarts (`startWatching`, `enableSimulator`), because the stream only fires on movement and a phone left on a desk after a simulated flight would otherwise stay locked out. `GpsService.altitudeOrNull` is the shared "does this fix know its altitude" test (only the 0.0/0.0 pair means unknown; Android omits the accuracy on fixes that do carry an altitude).
- **What the block does**: `AppStateProvider._checkAirborne()` is level-triggered from the position listener and from the auto-ping scheduling hook (on iOS the position stream is quiet in the background, so the fresh fix each ping takes is the only sample then). With a live session it calls `_endSessionForAirborne()`: disconnect alert, error-log entry with the altitude or speed in the user's units, then `disconnect(closeApp: false, releaseExtras: ...)`, the normal user-disconnect path (auto-ping off, RX logging off, queue cleared, offline session kept in Offline Mode, API session released, no auto-reconnect). It defers while a zone transfer is in progress, since that flow re-acquires a session after its awaits with no cancellation check. The listener returns early on that tick so it cannot run a zone check on the way out, and the 100 m zone recheck while disconnected is skipped while airborne (a flight would otherwise POST once a second for hours). The four connect entry points refuse via `_refuseConnectIfAirborne()` (which sets no `connectionError`: the Connection screen's Airborne panel outranks the error card, and a message set there would survive the landing until the next attempt), the Connection screen disables Connect and shows "Airborne" with the reading that set the latch (`airborneCause`, "Your altitude is 10000m." or "You are moving at 300 km/h."), the map's GPS chip shows the fix's altitude when known, `PingValidation.airborne` blocks all three validators, the discovery and trace send lanes read the latch again after their own fresh fix and bow out without transmitting (a TX is already covered by `canPing()`, which re-reads it after the same suspension; on iOS in the background that fresh fix is the sample that sets the latch, so without the re-read each of those lanes put one more packet on the air after the block engaged, and neither reschedules, since the provider's handler is ending the session), Siri and the watch get `ExternalCommandReasonCode.airborne`, and auto-reconnect abandons instead of retrying into a flight (same alert, error-log entry and release telemetry, preserved queue dropped; the check sits below the reconnect prep so the foreground service and RX-side objects are torn down first). The check skips while `_isConnecting`, because the step flips to connected before `_postConnectionSetup` finishes and a disconnect inside that window would null objects the setup still uses; the next fix catches it. The release call carries `disconnect_cause: airborne`, `airborne_gate` (the test that fired) and `airborne_value` (its reading, raw meters or km/h), plus `airborne_alt_m` and `airborne_speed_kmh`, BOTH readings of the fix that set the latch (each omitted when the platform did not know it, metric ints regardless of the unit setting), so a speed-gate fire can be told apart from a high-speed train; built by the pure `airborneReleaseInfo` in `lib/services/airborne_release.dart` and logged by the server. In Offline Mode the offline recording is paused for as long as the latch is set (`ApiQueueService.setOfflineRecordingPaused`, driven by `GpsService.onAirborneChanged`, logged once on pause and once on resume), so the RX flush at disconnect and any straggler row cannot land in the offline file; the server owner chose the app as the only control on that path. Known gaps: a small aircraft below both limits passes. Thresholds are compiled in (server-delivered limits and a server-side guard were considered and left out). Logged under `[GPS]`, `[APP]`, `[CONN]`.

### Precise Location at Connect

With iOS "Precise Location" off, or Android 12+ granting only approximate location, fixes are off by hundreds of metres to kilometres, and the server refuses every fix worse than 50 m (`gps_inaccurate`), so such a session maps nothing. The four connect front doors (`connectToDevice`, `connectViaTcp`, `connectViaUsb`, `connectWithTransport`) therefore run `_refuseConnectIfImprecise()` right after the airborne refusal. That covers the Connection screen's BLE, TCP and USB buttons, the remembered-companion button and the Siri/App Intent "connect last companion" path (it goes through `reconnectToRememberedDevice`). It is checked only at Connect, never at launch or in onboarding.

- **Decision**: the pure `decidePreciseLocationStep` in `lib/services/precise_location_gate.dart`, run by `PreciseLocationGate.allowsConnect`. Web and the GPS simulator skip (the same cases `_gpsPolicyApplies` leaves out); no location permission skips too, leaving the existing denied path unchanged; `Geolocator.getLocationAccuracy()` precise, or an unreadable answer (fail open), connects; reduced asks once, then blocks.
- **iOS ask**: `Geolocator.requestTemporaryFullAccuracy(purposeKey: 'CoverageMapping')`, the key in `NSLocationTemporaryUsageDescriptionDictionary` (`ios/Runner/Info.plist`). Allowed continues the connect. A prompt that throws counts as declined.
- **Android ask**: `AppStateProvider.preciseLocationUpgradeRequester`, registered by `MainScaffold` on Android only. It shows the usual location disclosure (Google Play wants it before every system location prompt; there is no new disclosure), then `Permission.locationWhenInUse.request()`, which Android 12+ answers with its "precise" upgrade dialog while only COARSE is granted. Skipped when the permission is permanently denied. permission_handler reports this group `denied` while FINE is missing, so the plain request reaches the system.
- **Prompts only on screen**: with the app not resumed (a background Siri run) or no requester registered, reduced blocks without asking.
- **Block**: no connect, no `connectionError` (as with airborne); `preciseLocationPromptDue` makes `MainScaffold` show "Precise Location needed" with Cancel and Open settings (`Geolocator.openAppSettings()`), after the onboarding lane like its sibling prompts. Siri answers `preciseLocationVoiceMessage`.
- **Auto-reconnect** does not prompt: `_attemptReconnect` re-reads the accuracy before each attempt (`canPrompt: false`) and, if it is now reduced, ends through `_abandonAutoReconnectForImpreciseLocation()` (alert, error-log entry, same dialog), instead of mapping rough fixes.
- **GPS**: the check never starts GPS or sends a location, so the 1.4.2 background-location policy is untouched. The one GPS call is after an Android upgrade with a stream already running: `restartGpsAfterPermission(keepTracking: true)`, because a running Android request keeps the permission level it was registered with.
- A tap during the check is ignored as a duplicate (`_preciseLocationCheckInFlight`). Logged under `[GPS]`.

### Smart Pinging

Auto mode defers pings in a grid square that already has a recent bidir (green) or disc (cyan)
result. By default ("Delay only flood pings", `smartPingFloodOnly`) only a green square holds a
TX ping and a discovery request is never held; with it off, a green or cyan square holds both.
A deferred ping is held rather than dropped: it waits in a
one-slot bank and goes out at the first fix in a square with no recent coverage. RX logging is
never deferred (it is free). Manual pings, Trace mode and the auto-mode start check are
untouched. On by default with a 14 day window.

- **Settings** (Settings → Wardriving → Auto-Ping): `smartPingEnabled` (default true) and `smartPingDays`
  (any whole number of days from 1 to 365, typed into a number field; default 14; bounds in
  `SmartPingDays`). A stored value outside the range falls back to 14. The window tile is
  hidden while the switch is off. An (i) button beside the switch opens `_showSmartPingInfo`,
  a dialog explaining the deferral in user-facing words. A second switch, `smartPingFloodOnly`
  ("Delay only flood pings", default true), sits under the window tile while Smart Pinging is
  on. It is locked in auto mode, like the main switch, so it never changes mid-session, and
  locked (amber "Set by Regional Admin.") while the region enforces Smart Pinging.
- **Map trail**: a deferral adds a hollow yellow marker (`PingColors.deferred`, with
  color-vision palette variants) whenever the phone has moved the configured minimum ping
  distance since the last deferred marker, the same rule a real ping answers to, so a drive
  through mapped ground leaves the whole trail of rings. `AppStateProvider`'s `onPingDeferred`
  handler keeps its own anchor for that (`_lastDeferredMarkerLat` / `_lastDeferredMarkerLon`,
  cleared with the markers) and gates the marker and the noise-floor event on it; the `DEFER`
  enqueue below keeps its separate per-square-per-session check, so the two no longer share one
  gate. The distance gate is needed because the coverage check runs before the 25 m rule, so a
  phone parked on already mapped ground defers on every interval tick; a marker per tick grew
  the noise floor session's Hive record and the map's deferred list without bound and bumped
  `mapRevision` (Critical Rule 9) for a marker already on the map. The countdown still reads
  "Deferred" on every tick, because that comes from the skip reason, which `PingService` sets
  whether or not a marker is dropped. `AppStateProvider.deferredPingMarkers` follows the
  normal log limit and clears with map markers or logs, with a `mapRevision` bump.
  Deferred events are also recorded in noise-floor sessions when a reading is available,
  so saved-session maps and the graph preserve them. Startup deferrals are held until
  the recording session opens, with failed starts clearing that buffer. `PingEventType.deferred` appends
  Hive field 8 to the existing enum (type ID 11); earlier values keep their indices.
  Both the map and graph legends use the hollow Deferred swatch.
- **Optional recent-coverage view**: `smartPingRecentCoverageOnly` defaults to false.
  Alpha keeps the saved key and uses a fixed seven-day window under Map → Coverage
  Overlay. Its display switch bypasses the radio preference update path. Other builds
  retain the Smart Pinging window, including regional overrides, while enabled.
  An unfiltered overlay uses a null `coverageOverlayDays` in every build.
  A direct map listener observes the effective window even on UI-only auth/release
  notifications. The overlay and live fresh-tile requests use `f_days` with all coverage
  types, so recent grey, purple, orange and red results remain visible alongside green
  and cyan. Only the Smart Pinging lookup uses `f_types=green,cyan` to decide whether
  to defer a ping. Old or never-mapped places remain gaps. Filter changes rebuild the overlay and
  clear its patch; patch bodies belong to a region/grid/radio/window context, and an
  in-flight fetch from an old context is discarded. This changes the coverage squares,
  not the session's ping markers or the Smart Pinging send rules.
- **Enforcement**: `/auth` carries `smart_ping` (bool) and `smart_ping_days` (int) and
  `smart_ping_flood_only` (bool). When `smart_ping` is true the switch is locked on and the
  window and the flood only setting are the server's; otherwise the user's own values apply. The preference is never overwritten: `AppStateProvider`
  exposes effective getters (`smartPingEnabled`, `smartPingDays`, `smartPingFloodOnly`,
  `enforceSmartPing`), the `discDropEnabled` pattern. A missing or invalid field means not
  enforced, 14 days, flood only on (`ApiService.enforceSmartPing`, `apiSmartPingDays`,
  `apiSmartPingFloodOnly`: only `false` or `0` reads off).
- **Data source**: `vector_tile.php?z=13&gsize=<grid>&f_days=<days>&f_types=green,cyan`
  (`ApiService.fetchRecentCoverageTile`, read from the coverage host: the group's own site when
  the zone is grouped, see Multi-region groups), decoded by `decodeCoverageCells`. The square
  is the cell of the user's Coverage Grid setting (300 m or 100 m), so what is deferred matches
  what is painted, including the Detailed 3 by 3 smear. The tap API (`app_coverage.php`) is not
  used.
  The tile keeps each cell's colour: its `st` is read as green (1) or cyan (2), and the filter
  stays `f_types=green,cyan` so one tile serves both settings.
  The fetch also carries the radio preset filter (`f_freq`, `f_bw`, `f_sf`, see Coverage
  Overlay), and `RecentCoverageService.configure(radioKey:)` drops every loaded tile when the
  preset changes, since a tile fetched under the old preset answers for the wrong layer.
- **Lookup** (`RecentCoverageService`, `lib/services/recent_coverage_service.dart`): keeps
  every z13 tile within 500 m of the phone loaded (one tile mid-tile, up to four at a corner),
  re-evaluated after 100 m of movement, refetched after 5 minutes at the next 100 m of movement
  (a stationary phone does not refresh), one fetch in flight at a
  time, an exception from the fetch or the decoder is caught and treated as a failed fetch,
  failed fetches retried no sooner than 30 s and never clearing a loaded tile. A tile that comes
  back carrying any cell other than green or cyan is treated as unfiltered (a region server
  without the `f_*` filter support) and ignored, so the lookup stays `unknown` there. Cells this
  session covered itself (a heard TX, an answered discovery) are marked covered at once
  (`markCovered(lat, lon, CoverageColor)`: a heard TX echo is `CoverageColor.green`, an answered
  discovery `CoverageColor.cyan`, and green wins, so a later cyan never downgrades a green
  mark). `isCovered(lat, lon, {required forTx})` is synchronous and returns `covered`, `clear`
  or `unknown`. With `floodOnly` (set through `configure(..., floodOnly:)`) a discovery
  (`forTx` false) always reads `clear` and only a green cell holds a TX; with it off either
  colour holds both. Tiles keep both colours, so flipping `floodOnly` keeps them and only
  changes how they are read.
- **Fail open**: `unknown` (no tile yet), a fetch failure, Offline Mode, no zone, or the
  feature off all let the ping go out.
- **The deferral**: `PingService.checkRecentCoverage(lat, lon, BankedPingType kind)` (wired to
  `isCovered(forTx: kind == tx)`) asks per ping kind. It is consulted by `canPing()` (as `tx`) before the distance check (covered wins: a fix that is both reads Deferred, not
  Skipped, so parked on already mapped ground is held rather than rate limited, and both Hybrid
  legs agree) and by the auto discovery path (as `discovery`) alongside its distance check. It yields
  `PingValidation.recentlyCovered` and the skip reason
  `'recently covered'` (`PingService.skipReasonRecentlyCovered`), which rides the existing
  `onAutoPingScheduled` hook, and it banks the ping instead of dropping it. The interval timer
  is untouched: the next attempt is still scheduled at the normal interval, so the timer stays
  the backstop for a phone that never reaches a clear square. In Hybrid the discovery leg also
  asks about TX: a square that is clear for discovery but still covered for TX (flood only,
  green square) sends the discovery and keeps the banked TX waiting, instead of handing the leg
  to the TX.
- **The bank**: one slot. `PingService._bankedPing` holds a `BankedPingType`, either `tx`
  (Active or Hybrid) or `discovery` (Discovery or Hybrid), readable through `bankedPing`. A
  later deferral overwrites an earlier one, except that in Hybrid a held TX ping is never
  replaced by a discovery: a deferred discovery leaves the TX held (and its DEFER names the
  TX), and a discovery leg whose fresh fix is not covered (`clear` or `unknown`) and passes
  the TX distance rule sends the held TX in its place (when the square is still covered for TX
  the discovery goes out and the TX stays banked). That leg clears the bank and the
  in-progress latch, sets `_nextPingIsDiscovery` back to true and dispatches the TX from the
  attempt's `finally`, so the next leg is a discovery and the TX re-arms the lane itself. The
  release check alone cannot cover this: it is refused while the discovery holds the latch
  across its fresh fix, that fix bypasses the position stream, and it only releases on
  `clear`. `maybeSendBankedPing(position)` releases it and returns true when it
  dispatched one. Dispatched rather than delivered: both send paths take their own fresh fix
  and re-validate, so a released ping can still be stopped inside the send. The GPS position
  listener in `AppStateProvider` calls it on every fix, placed after the airborne early return,
  and on a true it also clears the countdown's skip reason so the label does not keep reading
  "Deferred" while the released ping is going out.
- **What lets a banked ping go**: the fix must answer `RecentCoverage.clear` when asked with the
  banked kind (`unknown` is not enough, and the interval tick already fails open there) and must satisfy the same 25 m
  minimum-distance rule the send path enforces, measured against the last TX or the last
  discovery to match the banked type. The release is refused while auto mode is off, in
  targeted (Trace) mode, with a disable pending, with a ping already in progress, with the
  radio not connected, during the 5 second auto-ping cooldown that follows a TX
  (`isInCooldown()`, not the separate 15 second manual-tap cooldown), and while the airborne
  latch is set (checked here as well as by the caller, because the discovery send path has no
  airborne check of its own the way a TX send does through `canPing()`). On release it cancels
  the pending auto and discovery timers and sets `_nextPingIsDiscovery` explicitly rather than
  toggling it, so Hybrid's alternation stays correct however many deferrals came first.
- **Clearing the bank**: a ping that proceeds to send clears it (a discovery leg with a TX
  held sends that TX instead, see above), and so do auto-mode start,
  stop, mode switch and `dispose()`. `clearBankedPing()` clears it from `_syncRecentCoverage`
  when the lookup goes inactive, because with the lookup off `isCovered` answers `clear` for
  every fix and would otherwise release the hold on the next GPS tick. Every other skip of a
  scheduled attempt leaves the bank alone, the 25 m `'too close'` skip included: that ping is
  still owed. A released ping is the exception, because it leaves the bank before it is
  dispatched: if its own fresh fix then fails the 25 m check it skips as `'too close'` and is
  not re-banked, so that one deferral is lost (pre-branch behaviour, and not worth the extra
  state to recover).
- **"Deferred", not "Skipped"**: the word applies only to this hold. The countdown labels pick
  it from the skip reason (`lib/services/status/ping_control_labels.dart`), so the 25 m
  distance skip still reads "Skipped". The shared phase title is the bare word `Deferred` with
  the detail "Waiting for a square with no recent mapping", carried by
  `LiveActivityPhase.deferred` (wire value `deferred`) and labelled natively in
  `ios/MeshMapperLiveActivity/MeshMapperLiveActivity.swift`, which reuses the skipped phase's
  icon and colour.
- **Lifecycle**: `_syncRecentCoverage()` runs at connect, on zone transfer, on every
  preference change (switch, window, coverage grid), on the Offline Mode switch in either
  direction, and on every zone check, and switched off on every terminal
  disconnect path (`_syncRecentCoverage(sessionEnded: true)` in the user-disconnect reset and
  in `_fullDisconnectCleanupImpl`), which also empties the cache. The sync gates on
  `hasApiSession` rather than `isConnected`, because the connected step is mirrored
  asynchronously from the connection's step stream and may not have landed when the
  post-connection setup runs. The GPS position stream never stops, so a lookup left active
  after disconnect would keep fetching tiles with no session. Auto-reconnect keeps the session
  and re-syncs through `_postConnectionSetup`, so the cache survives a BLE flap. Positions come
  from the GPS listener and from the auto-ping hook (iOS background).
- **Credit**: a deferred ping never posts a coverage row, so smart pinging used to cost the
  user a leaderboard point on every mapped road. The app now reports three things it already
  knows and keeps no tally or score. (1) The running auto mode,
  as `auto_mode` (`active`, `hybrid`, `discovery`, `trace`, `none`) on the batch post, the
  heartbeat and the `/auth` release, read at the moment of each call through
  `ApiService.currentAutoMode`, wired to `AppStateProvider.wireAutoMode` (a pure read of the
  enabled flag and `AutoMode.wireName`; `none` when nothing is running, and NOT gated on the
  pending stop, since a draining mode is still that mode). Never on connect, register, an
  offline-mode auth, the offline upload, or the release of an offline upload's own session.
  Every disconnect path stops the mode before it releases, so the release reads `none` in
  practice; the server credits the final gap from the mode it last stored and never reads the
  release's value, so that field is sent for contract completeness. (2) The mode that produced
  each queued item, as an optional `auto_mode` on the item (`ApiQueueItem` Hive field 19, read
  at enqueue time through `ApiQueueService.autoModeGetter`; `none` for a manual ping or an RX
  row heard with no mode running, absent only when no getter is wired, which the server reads
  as unknown, and never on a `DEFER`, which the factory cannot stamp). (3) One `DEFER` item
  per fixed 300 m square per API session, `{type, lat, lon, timestamp, held}` with `held`
  `tx` or `disc` and nothing else (`disc` only appears with Delay only flood pings off, since a
  discovery is never held otherwise) (no antenna, noise floor, power or altitude: the server pays
  for the square, not the reading). `PingService.onPingDeferred` fires at the two deferral
  sites (the TX auto branch and the discovery send) with the validated fix; the provider
  dedupes it through `RecentCoverageService.markDeferred` (always the 300 m grid, whatever the
  Coverage Grid setting, so a Detailed-grid user reports one per real square and a parked car
  reports one; the map marker is gated on distance instead, see Map trail above) and queues it
  with `ApiQueueService.enqueueDefer`, which rides the normal batch,
  the offline recording (honouring the airborne pause) and the pre-disconnect snapshot, and is
  never dropped on a session change (no wire tag). A new session id under a kept queue resets
  the dedupe set (`clearDeferred` on `onSessionIdChanged`), matching the server's per-session
  credit. A released banked ping does not cancel its `DEFER`: the user crossed the covered
  square without transmitting. The server verifies each square against its own coverage,
  dedupes again per session, credits it at 1.5 points and grants the three Airtime awards on
  the lifetime count; a drop is silent and the app has no constant for the weight, the
  thresholds or the names. The custom third-party endpoint gets `DEFER` items (documented as
  unverified in `docs/CUSTOM_API_ENDPOINT.md`) but never the stamp
  (`CustomApiService.forwardPings` strips it). **Server first, not optional**: an old server
  routes an unknown item type into its TX path and inserts a dead TX row, so no build carrying
  this may reach a phone pointed at a server without the other half
  (`MeshMapper_Server/docs/APP_API.md`).
- Logged under `[COVERAGE]` (tiles, session marks, deferral reports), `[API QUEUE]` (the
  `DEFER` enqueue) and `[PING]` / `[DISC]` (deferrals, releases and drops). The batch and
  heartbeat request summaries under `[API]` / `[HEARTBEAT]` show `auto_mode`.

### Scope Discovery

After a discovery sweep finds repeaters, the app can ask up to 3 of the strongest ones which
scopes (the channels or contacts a repeater passes) they carry, and upload each answer as its
own `SCOPES` item. It never runs on its own: it only follows a discovery that a Discovery or
Hybrid session already made, and it never changes when a TX or discovery ping is due, or
replaces one. A ping, trace send or banked-ping release that is written while the short radio
lease is held does wait for it to release first, normally a few hundred milliseconds and at
most about 4 seconds (see the short radio lease below); the schedule itself is never touched.
Off by default until a region turns it on.

- **The gate**: `/auth` carries `scope_discovery` (bool) and `scope_refresh_days` (int) on every
  live and offline-mode auth. **Server first is built into the gate itself**: an old server
  that never adds the key is read as key absent, and the app then never asks and never uploads
  a `SCOPES` item, whatever the user's own switch says, with no separate version check needed
  anywhere else. Key present with `true` (or `1`) locks the user's switch on and enforces the
  server's own interval regardless of the user's own setting: `scope_refresh_days` missing or
  non-numeric reads as 14 days, and any numeric value below 7 reads as 7 (floored at 7, no
  ceiling otherwise). Key present with anything else leaves the user's own switch and interval
  in force (default off, 14 days, minimum 7, clamped rather than falling back to the default the
  way Smart Ping's interval does). `AppStateProvider.scopeDiscoveryActive`
  (`scopeDiscoveryGateOpen` in `lib/services/scope_discovery/scope_lifecycle.dart`) is the one
  predicate every send site reads: offered, (enforced OR the user switch), never in Offline
  Mode, and the connected companion's firmware at or above the floor below. Settings (Settings
  -> Wardriving -> Auto-Ping, beneath Smart Pinging): a `Scope Discovery` switch, an (i) button
  explaining it in plain words, an amber "Set by Regional Admin" subtitle, and a locked switch
  and interval tile while enforced.

- **Firmware floor**: companion firmware code 13 (`kScopeDiscoveryFirmwareFloor`, shipped as
  v1.16.0) or newer. Below it `scopeDiscoveryActive` reads false no matter what the switch
  says, and the switch's subtitle shows `ScopeDiscoveryFirmwareNote`, "Your radio needs
  firmware v1.16.0 or newer for this." The setting still saves: nothing is asked and nothing
  extra goes on the air until the radio is updated, so a user does not lose their own choice by
  upgrading later.

- **The due rule and the phone cache** (`lib/services/scope_discovery/scope_discovery_rules.dart`,
  `isScopeQueryDue`): a repeater is due only when it is not currently held (below), and BOTH the
  server's own `scopes_checked_at` for it (missing, or older than the interval in force, counts
  as due) AND the phone's own cached answer for it (the same rule) call for a fresh ask, and no
  earlier answer for it is still being written (`pendingPersist`). The phone cache
  (`ScopeQueryCache`) only ever remembers an ANSWER as a durable stamp: a flood, an unreadable
  reply or a radio error is logged and leaves no entry behind, so that repeater reads as due
  again at the very next discovery on those outcomes. It is JSON in `user_preferences`
  (`scope_query_cache`), pruned at load to the interval in force and capped at 20,000 entries
  (oldest evicted first past the cap), so a stamp written just before a crash still suppresses
  the ask afterward.

- **The no-answer hold**: a repeater that got no answer at all (`ScopeNoAnswer`) is different
  from the other non-answer outcomes above, because the repeater firmware answers at most 4
  anonymous scope requests per 3 minutes, shared across every phone asking it, not just this
  one. Re-asking a silent repeater on the very next sweep keeps it silent and starves every
  other phone's turn at the same budget, so this one outcome starts a per-phone hold instead of
  leaving the repeater due again at once. Consecutive misses (no answer landing in between)
  hold it for 1, 5, 10 and 20 minutes (`ScopeQueryCache.noAnswerHoldSteps`), then 30 minutes
  each (`ScopeQueryCache.noAnswerHoldMax`). The first step is short because a first miss is
  usually a car at the edge of the repeater's range, and a longer hold (it used to start at 15
  minutes and double to 2 hours) meant the car had left that range for good before the retry.
  Once a hold runs out the retry also needs a stronger signal: until 30 minutes after the miss,
  the repeater must be heard by the sweep's own discovery at least 1 dB above the RSSI it had at
  the miss (`strongerSignalMarginDb`, `ScopeQueryCache.awaitingStrongerSignal`), since asking
  again at the same signal would most likely go unanswered and spend the shared budget for
  nothing. A parked phone therefore waits the full 30 minutes, and a car closing on the
  repeater gets another try within about a minute. An answer that PARSES clears its hold and its miss count
  at once (`ScopeQueryCache.clearHold`, called the moment `parseRegionsReply` succeeds), whatever
  happens to it afterward: a failed hourly-budget reservation write or a refused enqueue still
  proved the repeater reachable right then, so neither may leave the miss count in place for the
  next ask to step up from. The durable answer stamp (`recordAnswer`, which clears the hold too,
  redundant by that point) still waits on a successful persist, since that stamp feeds the OTHER
  cache rule (the due rule above), not this one. Only `ScopeNoAnswer` starts or extends a hold: a
  flood, a radio error, an unreadable reply (never parsed, so never cleared either), a local
  failure, an abort or a cancel never does, so those outcomes keep re-asking on the very next
  sweep as before. The hold is memory only, exactly like
  `pendingPersist`: never written to `toJson`, never read back by `fromJson`, so it does not
  survive a relaunch, only this phone's own no-server-coordination choice for the run it is in.
  `isScopeQueryDue` takes the hold as a plain `heldUntil`/`nowSec` pair so the rule itself stays
  pure; the runner reads it off the cache before choosing candidates and logs one `[SCOPES]` line
  when a hold starts or extends, and the sweep summary line reports how many candidates were
  held and how many were waiting on a stronger signal (`weak`).

- **The repeater list refresh cadence**: the due rule reads the server's own `scopes_checked_at`
  off the repeater list (`AppStateProvider._repeaters`), which the app itself must keep fetching
  or another phone's answers never reach this one. Three triggers share the same refresh
  (`AppStateProvider._refreshRepeatersForScopes`, `ScopeLifecycle.resultIfStillCurrent`'s discard
  when the zone or radio preset moved while it was in flight, and `scopeRefreshChangesMap`'s "did
  this change anything the map draws" check, all unchanged): at connect, a list missing or older
  than 1 hour (`kScopeRepeaterListMaxAge`); when Discovery or Hybrid mode starts, a list older than
  5 minutes (`scopeListRefreshOnStartAge`), refreshed at once rather than waiting on the other
  two triggers; and, for as long as Discovery or Hybrid keeps running, every 15 minutes
  (`scopeListRefreshPeriod`), unconditionally, since a phone driving for an hour needs more than
  the connect-time refresh caught at the start of the drive. All three are gated on
  `scopeDiscoveryActive` (offered, the effective switch on, not Offline Mode, firmware at or
  above the floor) and a known zone, so a user without scope discovery, or before a zone check
  has landed, sees no change in traffic; `scopeModeStartRefreshPlan`
  (`lib/services/scope_discovery/scope_provider_support.dart`) is the pure decision for the
  mode-start trigger (whether to refresh at once, and whether to arm the periodic timer at all),
  kept separate from the network call so it is unit-testable with a fake clock. Only one refresh
  runs at a time across all three triggers (`AppStateProvider._scopeRepeaterRefreshInFlight`); a
  trigger that lands while one is already in flight is a no-op, not a queued retry, since the
  next connect, mode-start or periodic tick asks again anyway.
  The periodic timer (`ScopeLifecycle.startRepeaterRefreshTimer`/`stopRepeaterRefreshTimer`) is
  a dumb repeating scheduler with no memory of the gate itself; every tick re-checks
  `scopePeriodicRefreshShouldRun` (scope discovery active, Discovery or Hybrid still the mode
  running, a known zone), the same three facts the mode-start check reads, so a tick that lands
  after some OTHER path changed one of them without going through the timer's own stop still
  does nothing rather than refresh for a mode or a gate state that no longer holds.

  It stops on whichever ends first: the mode itself stopping (`AppStateProvider._finishAutoPingStop`,
  the mode-switch teardown inside `toggleAutoPing`'s start branch since switching between two
  running modes never passes through `_finishAutoPingStop`, and `_startZoneGracePeriod`'s own
  ad hoc disable, which bypasses the normal stop the same way), or any `ScopeLifecycle` stop
  event (disconnect in both flows, an Offline Mode switch in either direction, a zone transfer,
  the gate closing under a live session, and dispose), all of which stop the timer inside
  `ScopeLifecycle.onEvent` itself; `onGateChanged` stops it even with no scope request currently
  running (a gate closing between sweeps must not leave the timer ticking on into a session that
  can no longer ask anything).

  **Reopening the gate re-arms it.** A gate that closes and reopens while Discovery or Hybrid never
  stopped (a live `/auth` answer withdrawing and then restoring `scope_discovery`, or the user
  flipping their own switch back on) must not leave the refresh stopped for the rest of the
  session: `onGateChanged` takes `passiveOrHybridRunning` and a `startRepeaterRefresh` callback
  (`AppStateProvider._startScopeRepeaterRefreshForRunningMode`, the exact mode-start sequence,
  5-minute stale check included) and calls it when the gate is open again, the mode is still
  running, and nothing is already scheduled; already running, or the mode not running at all, is
  a no-op, so an unrelated preference change does not keep rescheduling it. The three paths that
  RESTORE a stopped mode (auto-reconnect success, zone-grace re-entry, a completed zone transfer)
  all resume it through `toggleAutoPing`, so they already re-arm through the ordinary mode-start
  hook and need no separate wiring here. The Offline Mode hot switch back to online is the one
  path that does not resume any auto-ping mode at all today, by design (the user restarts it),
  so there is nothing for this gate to re-arm on that path.

- **Why requests run one at a time, and why pings may run alongside them**: the companion keeps
  one pending request outstanding, the same reason Repeater Administrators' own commands never
  overlap, so the runner asks its chosen repeaters strictly in sequence, one lease per repeater,
  never in parallel. A TX or discovery ping is a different matter: while the short-lived radio
  lease actually holds the radio (below), another write simply waits its turn at the same gate
  a sign write parks other writers behind, so nothing is lost, only delayed by at most the
  lease's own hold. A TX that waits there arms its echo tracking, creates its log record and
  takes its send time only once its frame is past the gate, just before the transport write
  (`MeshCoreConnection.sendPing`'s `onWire`), so the wait never eats into its listening window
  and an echo is still never missed. Once the lease releases and the runner is only listening for the tagged
  answer, a ping can go out and come back without touching that listen at all, since only a
  frame carrying the answer's own tag ends it early: nothing else in flight ever clears it.

- **The short radio lease** (`lib/services/meshcore/scope_lease.dart`, `ScopeLease`): exists so
  a scope ask can never indefinitely delay a ping or a repeater-admin command, or the reverse.
  **Admission** is granted only in one synchronous step, with nothing else already holding the
  radio: no sign in progress or waiting, no admin session open, the contact stream idle, and
  the connection's reply ledger completely clear, meaning every reply an earlier command owes
  has come back. Most commands owe exactly one reply frame. `getContacts` owes its initial
  reply (`CONTACTS_START`, or an ERR) like any other command and then opens a stream tracked on
  its own, which must also have ended. A self telemetry request owes one reply too, but that
  reply is the telemetry push 0x8B rather than a frame below 0x80. A reboot, factory reset or
  CLI reboot owes none, since the radio goes away. So a lease is never granted while anything
  is still owed an answer. An owed reply that expires unanswered (10 seconds after its write,
  `kReplyOwedExpiry`) may still arrive later, and from then on nothing tells which reply answers
  which command: a stale `ERR_NOT_FOUND` or `CONTACT` could be taken as a new lookup's answer
  and skip the zero-hop borrow. So the first expiry suspends scope discovery for the rest of
  that connection (logged once under `[SCOPES]`), exactly as a contact stream silent for 60
  seconds does; wardriving is untouched, and a reconnect (a new connection object) clears it. **The write gate**: exactly as a `CMD_SIGN_DATA`
  write queues every other write behind `_signGate` (see MyMeshMapper Account), a granted lease
  opens its own gate the same way: every OTHER write queues behind it and goes out once the
  lease releases, while the lease's own commands skip that queue and go straight to the
  transport. **The hold cap**: at most 4 seconds from grant (`kScopeLeaseHold`), long enough for
  a lookup, a route borrow, the send and the restore, never longer; a new command (or a queued
  restore) is only written with the ledger clear and at least 500 ms left on the clock.
  Reaching the cap while a send has already gone out still lets that request's own answer wait
  continue outside the lease; reaching it before the send goes out ends the request at once
  (`hold_cap`) rather than wait for a reply that may never come. **Manage waits for it**:
  `MeshCoreConnection.isScopeRadioBusy` is true while a lease is held or a reply to a command
  a lease wrote is still owed (`hasScopeReplyDebt` counts only those entries, so the pollers'
  and other ordinary replies never hold Manage). The connection fires `onScopeRadioBusyChanged`
  only when that flag actually flips (grant, release, the last scope reply retiring, expiring
  or being cleared), and the provider answers with a plain `notifyListeners()`, never a
  `mapRevision` bump; the Trace row's Selector record carries the flag, so Manage re-enables the
  moment the radio frees up instead of waiting for an unrelated control change.

- **The zero-hop route borrow and its byte-exact restore**: a repeater already known as a
  multi-hop contact would otherwise route a scope request the long way and answer late, so the
  lease rewrites its route to zero-hop (`out_path_len 0`) for the one send, using the contact
  record exactly as read (`ContactRecord.withOutPathLen(0)`), then writes the SAME record back
  byte for byte afterward, its raw 32-byte name field and whatever `lastmod` it carried
  included, so nothing about the contact changes except the trip this one request takes. A
  restore that cannot be written before the lease's own deadline is kept (`unrestored`) and
  held (`ScopeLifecycle.restoresFor`) across runner sweeps on the same connection until it
  succeeds, ahead of anything else that connection's next lease writes; a repeater that is not
  yet a contact skips the borrow entirely, since firmware sends the request direct with
  nothing to restore.

  **An accepted residual**: the lookup and the send are not atomic. Firmware can auto-add or
  refresh a contact from an advert that happens to arrive in the gap between them, and when it
  does the send goes out as a flood instead of direct. `SENT`'s own flood byte catches this
  after the fact (`ScopeFlooded`, logged and moved past), but nothing on the app side can
  prevent it; documented here rather than chased as a bug.

- **The full contact table (a companion firmware bug)**: companion firmware v1.16.0 needs a
  contact-table slot to ask a repeater that is not already a saved contact (the send auto-adds
  one for the one request), and when the user's own contact table is already full the radio
  refuses with `ERR_CODE_TABLE_FULL` (3) instead of sending. MeshCore fixed this in v1.17.0 with
  8 reserved transient slots, but both versions report the same firmware code (13), so the app
  cannot tell them apart from `DEVICE_INFO` alone.

  **ERR 3 is ambiguous, and the app confirms it before believing it.** The same error code also
  answers a transient, unrelated failure: `BaseChatMesh::sendAnonReq` returns `MSG_SEND_FAILED`,
  which the companion also writes as `ERR_CODE_TABLE_FULL`, whenever its own packet allocation
  fails (an empty packet pool), whatever the recipient was, contact table full or not. So an ERR
  3 on a non-contact's send does not by itself prove the table is full: the anon contact may have
  been allocated fine and the send itself failed for an unrelated, transient reason. Before
  latching anything, `ScopeLease` asks once more, inside the same lease
  (`_confirmContactNotAllocated`, `CMD_GET_CONTACT_BY_KEY` for the same key, obeying the lease's
  own deadline and reply-ledger rules): `CMD_GET_CONTACT_BY_KEY` reads the very table `addContact`
  just inserted into, so finding the contact now means the slot exists and the failure was the
  packet pool, not the table (verified against both `companion-v1.16.0` and current `dev`: both
  read `lookupContactByPubKey` off the same table `addContact` writes, so a transient anon contact
  is found by a follow-up lookup in either firmware). Only a re-lookup that answers
  `ERR_CODE_NOT_FOUND` (the contact really could not be allocated) latches the flag; a re-lookup
  that finds the contact, answers anything else, or has no time left in the lease to even run,
  does not latch, and the ask is logged as an ordinary radio error instead.

  Once latched, `MeshCoreConnection.scopeCannotAskNonContacts` stays true for the rest of that
  connection (a saved contact's own ERR 3 never reaches the confirmation step at all, so it never
  sets it, and a reconnect builds a new connection object and clears it). From then on the runner
  remembers every key its own lookup already proved is not a contact (`ScopeRunner`'s
  per-connection `knownNonContacts`, held the same way as `pendingRestores`) and filters those keys
  out before choosing the sweep's top 3, not after: a known non-contact stealing a top-3 slot only
  to be skipped there would starve a weaker, askable repeater (a saved contact, or one not yet
  proven a non-contact) out of every sweep for the rest of the connection. A repeater of unknown
  status is still looked up (a local BLE read, no airtime) and, if the lookup says not-a-contact,
  the lease ends right there without writing the send (`ScopeNonContactRefused`, a debug log line
  only, never a log tab entry). A saved contact is asked exactly as before, flag or no flag. The
  log tab shows the ERR 3 that sets the flag as "Radio contact list full"
  (`ScopeLogOutcome.radioContactsFull`) rather than the generic "Radio error", and the first time a
  connection sees the flag set, `AppStateProvider` drops a warning into the Errors list naming the
  fix (companion firmware v1.17 or newer, or removing some contacts) instead of the generic error,
  since users rarely reopen Settings mid-drive to see a note there. Fired only on the transition
  through `MeshCoreConnection.onScopeCannotAskNonContactsChanged`, latched to once per connection,
  and logged with `severity: ErrorSeverity.warning, autoSwitch: false` so it never pulls the user to
  the Errors tab on its own (a plain `notifyListeners()` still follows, never a `mapRevision` bump,
  per Rule 9).

- **Choosing repeaters and the distance gate**: strongest local RSSI first, local SNR to break
  a tie, then the repeater's key for a stable order past that; at most 3 per sweep
  (`ScopeRunner.maxAsksPerSweep`). The gate measures how far the PHONE has moved (straight
  line, against its latest fix) from the discovery position, never the distance to the
  repeater itself: the app has no other fix on where a repeater actually is, only where the
  phone stood when it heard it. Moving more than 300 m from that point ends the rest of the
  sweep outright (`scope_runner.dart`, `_mayAsk`), not just a skip of the one repeater over the
  line, since a car that has moved on should not spend airtime on any of what it left behind. A
  phone with no current fix skips the check rather than block on it. A stationary phone can
  therefore still ask a repeater that is, in reality, well over 300 m away: the gate only ever
  measures how far the phone itself has travelled.

- **The answer wait**: each repeater's own measured discovery reply time (`DiscTracker`'s
  `discoveryReplyAfter` for THIS sweep's own tag, never a foreign one) plus a 2 second margin
  (`discoveryReplyMargin`), capped at 7 seconds total (`kScopeAnswerWaitCap`); a repeater with
  no measured reply time (its discovery answered before the runner started, or under a foreign
  tag) gets the full 7 second cap reserved instead, since the radio's own timing estimate is
  only known after `SENT`. The margin exists because the discovery reply time only measures how
  long a much shorter frame took to come back over that route; the scope answer is a longer
  push over the same path, so a fixed pad is added rather than assuming an identical round
  trip. Every ask is checked against the next scheduled discovery twice: before it starts
  (admission wait, the lease's own hold and the answer wait must all still fit before the next
  discovery is due) and again right after the lease is granted (just the hold and the wait,
  since the admission time is already spent); either check failing stops the whole runner
  rather than let an ask begin that cannot finish.

- **The hard stop and cancellation**: a runner never outlives 30 seconds (`maxRunnerLifetime`)
  or the next scheduled discovery send, whichever comes first, and a Timer enforces it even
  mid-ask. Cancellation reaches the same runner from many places: the next discovery send
  (about to reuse the radio), a newer sweep superseding an older one, Stop (parked behind an
  in-flight TX, or immediate), force disable, the airborne block, an Offline Mode switch in
  either direction, a zone transfer, user disconnect, the full disconnect cleanup,
  auto-reconnect, provider disposal, and the gate closing while a request runs (a live `/auth`
  answer, a session recovery's included, that drops or disables `scope_discovery`, applied
  before anything in that answer's handling is awaited, the stale wire-tag queue cleanup of a
  new session id included, or the user switching the feature off; `ApiService.onScopeDiscoveryChanged` and
  `ScopeLifecycle.onGateChanged`) (`ScopeStopEvent` in
  `lib/services/scope_discovery/scope_lifecycle.dart`). Every one of these cancels the
  runner's token at once (no further frame goes out for it), releases a held lease
  synchronously, and clears the badge. An Offline Mode switch also blocks new runners for as long as it
  runs (`ScopeLifecycle.beginModeSwitch` on its first line, before anything is awaited, and
  `endModeSwitch` when it ends, success or not), because the gate still reads open until
  Offline Mode is set at the end of the switch and a discovery window closing during its waits
  would otherwise start a fresh runner. A connection actually going away also drops its list of
  routes still owed a restore (the per-connection `pendingRestores`), and nothing restores them
  on reconnect. **An accepted residual**: a disconnect between the borrow and its restore can
  leave the borrowed zero-hop route on the radio until firmware relearns a path to that
  repeater.

- **The "Scopes" badge**: a small pill on the Discovery and Hybrid ping buttons only (never
  Active or Trace, neither of which runs a discovery) while a request is out
  (`AppStateProvider.isScopeRequestActive`, a plain `notifyListeners()`, never a `mapRevision`
  bump, per Rule 9). It never changes a button's label or its countdown text, only adds the
  pill, and it never blocks a tap.

- **The Scopes log entry**: only a request that actually reached a repeater and got an answer
  or a refusal is logged (`ScopeLogEntry` / `ScopeLogOutcome` in
  `lib/models/scope_log_entry.dart`): answered (with the scope names exactly as received, case
  kept), no response, flooded, unreadable answer, radio error, radio contact list full, or
  withheld by the hourly cap. A
  local failure, an abort, a cancel or the distance gate never reached a repeater and stay
  debug log lines only. Entries live in their own `ScopeLogStore` (newest first, capped at 500,
  cleared by both Clear Pings and Clear All Logs), merge into the unified log tab under an
  `SCP` filter, and export to CSV with the same `SCOPES,` prefix in both the filtered and the
  full export.

- **Accepted non-atomic risks, besides the lookup-versus-send one above**: persisting an
  accepted answer is three separate steps run one after another, an hourly-budget reservation,
  the queue enqueue, then the cache stamp, each independently loggable. A crash between the
  first two loses the answer with its hour slot already spent; a crash between the last two
  leaves the answer queued (it still uploads) but not yet remembered as answered, so the same
  repeater can be asked again before its own earlier answer has even left the phone. Both are
  rare and self-correcting (the repeater is simply asked again), so neither is treated as a bug
  to chase. Separately, a lease reply that arrives after the lease has already released (a slow
  restore `OK`, past the 4 second hold) can be claimed by an unrelated pending TX or discovery
  reply instead of being ignored, the same limitation an unrelated poll error already had
  before this feature existed; not fixed here.

- **The 60 per device-hour budget** (`ScopeHourlyBudget`, same file as the due rule): at most 60
  `SCOPES` uploads per connected device (its radio public key, or the session id with no key)
  per hour of the ANSWER's own timestamp, mirroring the server's own cap exactly. The runner
  checks the budget before every ask and stops the WHOLE sweep, not just that one repeater,
  once the hour is full, since asking further would only produce more answers the budget
  cannot accept.

- **DISC before SCOPES, every upload, and the cross-zone residual**: the server only accepts a
  `SCOPES` item for a device that also uploaded a DISC for the same repeater with a timestamp
  within 1800 seconds, in the same batch or an earlier one. `orderDiscBeforeScopes` (a stable
  partition) enforces this ordering everywhere pings leave the phone: the normal batch queue,
  the pre-disconnect snapshot, and the offline-session export; `selectBatchWithScopesDependency`
  additionally keeps a `SCOPES` out of a batch entirely while its DISC is still queued anywhere
  (Hive or memory, regardless of retry backoff), so a DISC still waiting out a retry holds its
  own SCOPES back rather than let it upload alone. **A residual the server accepts**: DISC-heard
  is stored against the zone that processed that batch. A zone transfer clears the online queue
  and bumps its own generation, and the transfer's own selection keeps a `SCOPES` with its DISC
  while that DISC is still queued, but a `SCOPES` that reaches the server in a different zone's
  batch than its own DISC is still dropped there, since the two were processed by different
  zones. Documented as accepted, not fixed on the app side
  (`MeshMapper_Server/docs/APP_API.md`).

- **The upload-door strip, and Offline Mode never asking**: a `SCOPES` item is dropped, never
  uploaded and never forwarded to the custom third-party endpoint, the moment the live
  `scope_discovery` key goes missing from a later `/auth` (the region turned the feature off,
  or the app reconnected to a region that never had it), whether or not the item survives the
  drop attempt in Hive. Offline Mode strips every `SCOPES` row from a stored offline session
  before it uploads when that session's own auth answer carries no `scope_discovery` key at
  all (key absence, not the value `false`, is the strip's own gate), rewriting the stored file
  before any chunk goes out so a partial upload's retained rows are exactly the ones never
  sent. Offline Mode itself never asks in the first place: the app's own asking gate excludes
  Offline Mode outright, so no `SCOPES` item is ever created while offline; the strip exists
  only for a session recorded before a switch was flipped, or a stray file from an older build.

- **The SCOPES item** (`ApiQueueItem.fromScopes`, Hive field 21 `scopes`): `{type: "SCOPES",
  public_key, scopes, timestamp, lat, lon}` plus `radio_freq` when the radio reported one.
  `public_key` is the answering repeater's full key, normalized to 64 upper-case hex (a key
  that will not normalize throws rather than queuing a broken item; `enqueueScopes` validates
  first and never reaches that throw). `scopes` is the names exactly as the repeater sent them,
  case kept, `*` kept, at most 33, empty valid. `lat`/`lon` are where the DISCOVERY that found
  the repeater was made, not where the answer arrived; `timestamp` is when the answer arrived.
  Never `external_antenna`, `noisefloor`, `altitude` or `power`, and never stamped with the
  running auto mode, the same shape as `DEFER`. Logged under `[SCOPES]`.

- **The status bar's Scopes chip**: `PingStats.scopeCount` counts the repeaters that answered a
  scope request this session (log outcomes `answered` and `withheldHourlyCap`, one per answer,
  the same rows the Log tab lists under SCP minus the ones nobody answered). It is counted by
  `PingService.recordScopeAnswer`, called from `AppStateProvider._addScopeLogEntry`, so it
  resets with TX/DISC/Trace (`resetStats`, a new `PingService` at connect) and is not cut by
  Clear logs or the log's 500-entry cap. Trace and Scope share one chip
  (`statusBarSharedSlot` in `lib/widgets/status_bar.dart`): Trace while `autoMode` is
  `targeted`, else Scope while `scopeDiscoveryActive` or once `scopeCount > 0`, else no chip.

### Alpha drive results

The Alpha radar, Android notification, Live Activity, Watch and Siri count
successful Discovery sends. The radar panel and Drive Results use completed
listening windows for the response rate. Each completed sweep gets one
random `discovery_request_id` on every DISC row, including the single
no-reply row when the sweep heard nothing. A ROOM row is kept but cannot count
as a repeater reply. Only a completed sweep with at least one eligible repeater
counts as answered. Repeater replies count distinct full keys per sweep and
unique responders count them across the drive. History keeps the counts and
the recorded replies. Older replies may lack a node type or remote SNR.

Radio spacing belongs to the radio's full key for the life of the process.
A replacement connection retains the deadlines and the drive's Discovery
phase. A manual flood replaces one scheduled slot, even if the radio
reconnects before that slot. A new drive or region clears that replacement.
Transmission still requires fresh permission. A link interruption or a
repeated GPS sample does not reset the idle clock.

The existing History session stores the actual scoped sends, Auto Skip holds,
distinct eligible adverts, distance, and shared map winners known during the
drive. A missing map result never counts as a missed ping. The comparison
reads the visited squares on demand with the recorded grid, time filter and
matching preset. Later map changes do not replace the saved values. Activity
checkpoints include changes since the last marker or noise sample.
Legacy sessions without a summary keep their existing map and chart actions.

An Alpha ADVERT row carries the originating History session's random
`drive_ref`. Both identifiers survive queue moves and signed offline replay.
Custom API forwarding excludes them. The optional `regional_discoveries`
response supplies a cumulative count for each matching drive and region.
The app keeps the greatest confirmed count, independently of the mandatory
advert acknowledgement. No first report is inferred from a local cache miss.

### Repeater advert collection

In every automatic mode, `UnifiedRxHandler` passes adverts to the provider before
TX echo processing can yield or normal RX logging can drop a zero-hop packet.
The normal RX path continues unchanged. Automatic mapping collects repeater
adverts in both live and offline sessions.
Collection pauses during handoff, recovery, reconnect, mode changes and airborne
lockout. The current GPS fix must pass `validatePositionForPing`.

`AdvertCollector` accepts named repeater adverts in floods (including scoped,
multi-byte paths) and zero-hop direct packets. It rejects contact shares, other
node types, malformed paths and CARpeater origins. A CARpeater relay still
carries a useful discovery. The server verifies the signature and handles path
attribution. Each drive remembers up to 512 signed payloads independent of route.
A direct copy can follow a relayed copy once. The collector accepts at most 50
observations per rolling minute and the online queue holds up to 512 adverts.

`ApiQueueItem.fromAdvert` stores the whole packet in `heardRepeats` and emits
`type: ADVERT`, `packet` (uppercase hex), the phone's `lat`, `lon` and
`timestamp` (Unix seconds), and `radio_freq` when reported at reception.
The queue checks generation and session around storage writes. It sends adverts
in separate batches so transient ingest errors can retry without duplicating
coverage. Adverts never reach custom endpoints, increment successful ping
counts or refresh tiles.

Live adverts retry with backoff until the server accounts for every advert
as accepted, duplicate or rejected. The queue retains batches on processing
errors or incomplete receipts. Legacy offline uploads save adverts after
the ping chunks so a failed chunk leaves the remaining rows on disk. Signed
recordings retry the original immutable chunks on the next upload.

Repeater marker age and the 30-day visibility filter use `last_activity` with a
`last_heard` fallback. A supplied `stale_time` still controls active colour.
Details show both clocks and the discovery source. Siri uses the same activity time as the map.

### Top Status Bar

`lib/widgets/status_bar.dart`: region chip, then TX, RX, DISC, the shared Trace/Scope slot
(above) and Uploaded. Counts from 1000 are shortened by `formatCompactCount`
(`lib/utils/compact_count.dart`: "1.4k", "12k", "1.2M", truncated, never rounded up). The
stats group sits in an `Expanded` + `FittedBox(scaleDown)`, so with large Accessibility text it
shrinks instead of overflowing. `test/widgets/status_bar_fit_test.dart` renders the real bar
with the SDK's Roboto and Material Icons fonts at 320/375/393 px and requires 4-digit counts to
fit a 375 pt phone at normal text without any shrinking; it skips the width cases when
`$FLUTTER_ROOT/bin/cache/artifacts/material_fonts` is missing.

### API Queue System

Ping observations and repeater adverts share one persistent upload queue per owner.
Signed mobile sessions open `live_<digest>` after admission. The digest covers
the server audience, installation, provider, approval and complete companion
public key. An account change or server switch cannot redirect the old box.
An older queue without a destination or radio stays isolated in its
original Hive box. Mobile never adopts it. After admission,
`drive_openings_v1` pins the signing alias, original radio settings,
capture version and signed opening. A replacement account using the same
radio moves the previous owner's eligible pending observations into Offline
Sessions, except a batch that may already be on the server (see below). A
replacement session with the same owner keeps eligible RX and
drops stale tagged TX. The signed RX path writes directly to the owner box.

`drive_batches_v1` pins the selected Hive keys, operation, destination,
owner, session, digest and logical request bytes before dispatch. A reply
lost before acknowledgement leaves the same batch ahead of later arrivals.
Record success durably before source deletion and verify the source rows
when finishing it after a restart. Reusing a session preserves the original
tags and refill. A batch that never left the phone becomes a new operation
on a different session. One that may have left is never sent again on its
own (see below).
A signed disconnect clears saved rows only
after upload or successful preservation. A failed save keeps the original
records and reports the problem. See TX Wire-Tag for the send journal.

A successful batch records `accepted` and the exact keys and row digests
to remove, in memory and in the flushed journal, before deleting them. A
failed deletion keeps that decision. The next upload, disconnect snapshot
and transfer finish the removal first. Those rows are never sent again and
never enter a saved recording.

A signed `409 operation_conflict` marks the batch `conflict` and holds its
rows. The next pass reconciles it with the server's own record: the exact
saved text goes out again under the original operation ID with a new
request proof. A recorded success is acknowledged and credited once, with
the same `rejected` count the first answer would have carried. A second
conflict means the server wrote nothing for those bytes, so the journal
entry is released and the rows travel as a new operation that embeds no tag
refill (`ApiService.omitEmbeddedRefill`). After two such releases on one
drive the batch stays held and the driver is told. A held batch never
enters Offline Sessions. It ends with a recorded success, a release, Clear
Queue or a terminal discard. When its drive ends first it is kept back like
any other batch that may be on the server. Nothing in this path deletes a
row.

The journal also records whether a request for the frozen batch may have
left the phone. `LiveBatchJournal.leaving` flushes a `sent` mark, with the
time, the key generation and a digest of the installation identity
(server, installation, method and approval), before each request is handed
to the network (`ApiService.batchLeaving`, called from the transport right
before the send). The mark is taken back only when that one request could
not open a connection at all (`requestNeverLeft`) and no earlier request
left. That is decided by the phase of the failure, not by its text: the
signed transport's default client (`openingClient`,
`lib/services/app_auth/opening_client_io.dart`) wraps the one call that
opens the connection and turns a socket error raised there into
`ConnectionNotOpened`. `requestNeverLeft` accepts only that type, and then
only for a failed host lookup, a refused connection or an unreachable
network or host. The same operating system text on a connection that was
already open (a reused keep-alive socket, a failure while writing or
reading) is a plain error and counts as possibly sent, as do a timeout and
a lost connection. A browser build has no such client and counts every
failure as possibly sent. A session refusal that answers the first request
that could have reached the server releases the batch
(`ApiService.batchRefused`): the server holds nothing for it. A refusal of
a later retry leaves it marked.

A frozen batch without the mark never left, so a disconnect, an offline
switch or a session error saves its rows to Offline Sessions with the rest,
and a new drive sends them as a new operation. No connectivity therefore
never keeps anything out of Offline Sessions.

A marked batch with no answer may be on the server. `transferForDisconnect`
retries it once under its operation ID while the drive is still open,
because only a live retry can finish an interrupted batch exactly once. A
recorded success removes the rows. Without an answer the batch is kept
back: `EndedBatches` (`lib/services/app_auth/ended_batches.dart`) moves its
rows into `ended_<owner>` and its exact text, session, operation ID, time,
key generation and installation identity into `drive_ended_v1`, then clears
the journal slot.
Only that batch's rows are kept back. Every other row is saved as usual.
The same move happens at the next bind for a journal a killed app left
behind under an earlier session, and when another owner binds the same
radio, so a possibly sent batch is never sent as a new operation, staged
for a manual upload or handed to another owner unasked.
`ApiQueueService.onUploadHeld` reports the count, the error log tells the
driver that the records are kept outside Offline Sessions and checked when
that radio and account connect again, and Settings > Data shows
`heldRecordCount` as Unconfirmed Uploads.

Kept-back batches are settled at the start of an upload pass after their
owner binds again (`_settleEnded`). `ApiService.replayEndedBatch` posts the
saved text under its original session and operation ID with a new proof
from the current grant, even though another session is open. A 200 with
`success` is the server's recorded result: the rows are forgotten first and
then credited once with the recorded `rejected` count. Nothing from that
reply reaches the open session: not `expires_at`, not `tx_allowed`, and no
tags, even when the batch embedded a refill. A `403 proof_invalid` or
`401 session_expired` counts as "nothing was committed" only when all of
these hold: another signed request under the same grant was accepted within
the last two minutes (`MappingAuthorization.acceptedRecently`), the key
generation is the one the batch was sent under (the owner digest already
pins installation, approval and account), the batch is less than 90 days
old, no admission or release of this app's own is on the wire, and a second
replay gets the same refusal. Then the untagged rows return to the owner
queue for a new operation. A transmission tagged under the ended session is
dropped, never re-sent. Every other answer
(timeout, 503, 429, a conflict, a hold on the installation) keeps the
batch and is retried with backoff, at most eight rounds per drive and never
sooner than the server's `Retry-After`. A refusal on such a replay stays
with that batch and does not touch the write grant. Clear Queue discards
the connected owner's kept-back batches, and a stationary discard drops
those of its session.

A kept-back batch whose result can no longer be learned is dropped, so
nothing shows as stuck. That is the case when the key generation changed
(a rotation), when the installation identity changed (another account,
approval or installation), or 90 days after the batch was first sent, which
is never later than the end of its session
(`EndedBatches.recordLifetime`). `EndedBatches.dropUnknowable` marks the
entry `dropped`, deletes exactly that operation's rows from `ended_<owner>`
and then the entry, so an interrupted drop finishes on the next run and
touches nothing else: not the queue, not another kept batch, not Offline
Sessions. An entry without a readable send time or identity is treated the
same way. `ApiQueueService.sweepHeld` runs it at start, when a bind loads
the owner's batches, before each settling pass and when the enrollment
changes (`enrollmentChanged`, called from the grant listener). It compares
with the enrollment only while one is known: a signed-out or unenrolled
phone drops by age alone. The log line carries counts only,
`onUploadDropped` tells the driver how many records were removed and why,
and `heldRecordCount` never includes a dropped batch, so Settings > Data >
Unconfirmed Uploads shows only batches that can still be settled. Nothing
tries to settle a batch before a rotation. A rotation that lands while a
read is out is caught by the generation check on the reply, and the next
sweep drops the batch.

`ApiService.requestAuth` waits for a batch request that is still out, first
attempt or replay, before it sends a release or a new admission, and a
replay is not started while such a call is in flight.

Clear Queue on a signed queue first waits for writes that began before the
tap, including a tag row still being written and a memory fallback.
Captures that arrive later wait for the clear and survive it. The clear
flushes a `cancelled` decision that lists each key and row digest, deletes
those rows, then retires the journal entry. A restart between those steps
replays the decision at the next bind. It replaces a frozen or conflicting
batch, so no deleted row can be selected again. A transmitted tag still
waiting for its row is settled without one. Captures waiting in the RX
batching buffer are dropped with the rest and put back if the clear fails.
Clear refuses during a bind, a
transfer or a terminal discard. `AppStateProvider.clearQueue` returns false
for a refusal, logs it and the Data page tells the driver that nothing was
cleared.

For a signed disconnect or offline switch, `LiveQueueTransfers` flushes an
owner-scoped marker in `drive_transfers_v1` before saving a recording. It
pins the source keys and row digests, original metadata, server and one
random transfer ID. Only untagged observations enter the saved recording.
The local transfer ID stays outside its upload data. A pending transfer
prevents automatic uploads from that box and hides the manual copy until
the matching source rows have been removed and flushed. Startup, a server
change and Retry Save reconcile that same ID, including a crash between
saving and acknowledging. Later rows survive the acknowledgement. Storage
errors fail the handoff. A stationary refusal stops the writers before
discarding the terminal drive, including buffered RX. If that refusal
arrives during a disconnect transfer, persist a separate `discard:<owner>`
entry in the same journal. Stop publication immediately. Serialize the
discard after any pending save and remove only that drive's transfer IDs.
Keep the terminal entry until both the live and manual stores are durable.
On startup hide transferred recordings until the active server's journal
has been reconciled. Process terminal entries before ordinary transfers.

Source rows are deleted only after both copies of the recording journal
hold the manual copy. The first signed launch notes the digest of every
older transfer marker that has no saved opening, in the same commit as the
recording format fence. Only that exact marker and owner, with every source
row still present and verified, can create its first manual copy. That copy
is a legacy recording with `UNKNOWN` for a missing capture version, and
saving it consumes the exception. A later marker without a signed
reservation keeps its source rows and stays pending.

A successful signed batch can include a positive `rejected` count for
invalid tags. Subtract that count from upload credit. With no per-row
verdict, omit tagged rows from forwarding and local map refresh for that
batch. Keep skipped counts in diagnostics only.

Forwarding to a custom third-party endpoint removes every credential, proof
and server side identifier from each item (`CustomApiService.privateFields`:
keys, tokens, grants, proofs, signatures, session, operation, transfer,
recording and installation identifiers, key aliases and scope tokens),
whatever a queue row or a saved recording carries. It also removes
`wire_tag` and `ping_counter` (`CustomApiService.transmissionFields`): both
are proof of a MeshMapper transmission and mean nothing to anyone else.
Every forwarding path, live answers, rows credited from the server's
record, the upload of a saved recording and offline forwarding, goes
through `CustomApiService.forwardPings`, so no item carries either. Its
logs name an error type only, never a reply body or a URL. The Dev server
still forwards nothing. A success that arrives through reconciliation is
credited and forwarded once, like the answer it replaces.

- **Storage**: Hive-based persistent queue survives app restarts
- **Batch Size**: Max 50 messages per batch. A periodic batch timer uploads every 15 seconds (60 seconds on a constrained link), and a ping flush runs 5 seconds after a ping is enqueued (60 seconds constrained)
- **Payload Format** uses `[{type:"TX"|"RX"|"DISC"|"TRACE"|"SCOPES"|"DEFER"|"ADVERT", ...}]`. TX/RX include `heard_repeats`. DISC includes `repeater_id`, `node_type`, `local_snr`, `local_rssi`, `remote_snr`, `public_key`. TRACE includes `repeater_id`, `local_snr`, `local_rssi`, `remote_snr`. SCOPES carries only `public_key` and `scopes` (see Scope Discovery), none of `external_antenna`, `noisefloor`, `altitude` or `power`. DEFER carries the held ping type and ADVERT carries the raw packet. TX, RX, DISC and TRACE also carry `altitude` (whole meters) together with `altitude_ref` (`msl` above mean sea level, or `ellipsoid` above the WGS84 ellipsoid) and `altitude_acc` (vertical accuracy in whole meters, about one sigma, omitted when unknown). The altitude and its reference travel together or not at all, with accuracy only beside them. New capture omits altitudes without a proven reference. Browser uploads strip bare altitudes (`withoutUnlabelledAltitude`). Signed offline chunks retain the original bytes for server validation. iOS is always `msl`. Android below 14 is always `ellipsoid` (the app never enables the plugin's NMEA sea level option). On Android 14 and later the plugin swaps in a sea level value whenever the fix object carries one, so `GpsService` asks a native handler (`MeshMapperAltitudeService.kt`, channel `meshmapper/altitude`) to describe the provider's last fix and `resolveFixAltitude` (`lib/services/fix_altitude.dart`) proves identity by exact timestamp, coordinates and altitude value before labelling. Nearness is never accepted. The GPS simulator and mocked fixes resolve unknown. Resolution runs in the background per fix (`FixAltitudeResolver`, keyed by exact fix plus a source generation, 128 entries) so no send path waits. It never notifies or bumps `mapRevision`. Logged under `[GPS]`, one line on first resolution, a once-a-minute warning when an Android fix cannot be proved, and one summary line per 50 Android resolutions (`AltitudeResolutionStats`). See `MeshMapper_Server/docs/APP_API.md`.
- **Radio preset stamp**: every item (TX, RX, DISC, TRACE and DEFER) carries `radio_freq`, the
  radio's configuration tag `freqMHz,bwKHz,SF,CR` as reported at connect (`ApiQueueItem` Hive
  field 20, read at enqueue time through `ApiQueueService.radioConfigGetter`, wired to the live
  radio only). The server reads the preset off the row instead of joining the session, and an item
  queued before a preset change keeps the preset it was heard on. Absent when the radio reported
  no configuration or the queue has no getter wired; the server then uses the session's value.
  The third-party endpoint keeps it. Contract:
  `MeshMapper_Server/docs/APP_API.md`.
- **Authentication**: The released JSON request format carries the App key in `key`.
  Mobile builds exclude that credential and sign every protected request
  with the installation instead. See Signed request transport.
- **Retry Logic**: Exponential backoff on failures. A 429 storm-brake answer holds the whole queue for the server's `Retry-After` without spending a retry (see Session Heartbeat)
- **Scheduled uploads can be paused**: `ApiQueueService.pauseScheduledUploads()` cancels the periodic batch timer and the post-enqueue ping flush without touching the queue, remembering which of the two was running (or asked for while the pause held), and `resumeScheduledUploads()` puts back exactly that, plus a flush when anything was enqueued meanwhile. Explicit uploads (`forceUploadWithHoldWait`, `flushQueue`) still run while paused, which is how a group handoff drains the queue under a session it is about to release without a timer starting a batch that would land after the close and answer `bad_session`. `clearOnDisconnect` drops the pause with the timers, so a resume from a handoff that a disconnect superseded restarts nothing. `waitForUploadToFinish()` awaits an upload already on the wire (a `Completer` claimed with `_isUploading`) for at most 15 s: true when idle or once it lands, false at the bound. Both calls are idempotent; logged under `[API QUEUE]`. See Multi-region groups.
- **Closed keep-alive sockets**. Browser requests using `_send` retry once when
  a pooled socket closes before the full response header arrives. Each attempt
  gets the timeout at its call site. A signed request gets the same single
  replay inside `SignedTransport.deliver`: the body bytes and operation ID
  are unchanged and the request proof is new.

### Switching between Live and Dev

On mobile the compiled `MESH_MAPPER_BUILD` selects the server before startup.
Alpha uses Dev only. Beta and Stable use Live only. These builds ignore saved
server choices and hide the selector. Developer Mode cannot change the server.
Run `tool/test_build_upgrade.sh` for the simulated persistent phone replay
across Stable, Alpha and Beta. Each step starts a new Flutter test process.

Alpha checks `https://dev.meshmapper.net/alpha/latest.json` on startup, resume,
connection and return to online mode, at most once every five minutes. The
request runs in the background without credentials. Omit unpublished platforms.
Each published `android` or `ios` entry contains only `version` (such as
`1.6.0`), `build_epoch` (integer seconds) and `url`. A newer epoch offers
**Update ↑** in the existing Dev banner, even for the same version. A failed
check leaves mapping available.

Only Dev can require an update by refusing a build. The app checks again for
a compatible download and keeps saved drives for retry after updating. Both
paths accept only the permanent Dev Alpha APK or the dedicated Alpha TestFlight
invitation. With no usable link, the refusal stays visible without a download
button. Publishing a build leaves the minimum unchanged.

Internal builds start on Live. Developer Mode allows selecting the Dev server
without entering a key. Startup first resolves the previous effective selection
from the existing flags and old Dev key, then durably writes a versioned
environment before deleting that key. The selection survives an interruption
after deletion. The native storage channel confirms whether the retired key
exists and acknowledges deletion after durable commit. An unresolved startup shows Retry before creating services that
make requests. Portal accounts, repeater passwords and custom forwarding
settings use their existing storage. Forwarding is suspended on Dev.

Each request and device catalog refresh belongs to the server revision that
started it. A change cancels a pending socket replay and prevents stale
responses, catalog pointers and report acknowledgements from updating the new
server. The provider reserves the change before awaiting storage, and blocks
it while connecting, driving, uploading, holding pending observations or
saving a drive. Connection attempts keep their original server revision across
location preflight and a BLE workflow retry. Portal cache writes take a copy
of the initiating server's data before waiting for storage. Saved drive uploads retain their original server revision
through registration, retries, batches and release. A missing or null legacy
destination means Live. Only the exact stored Dev destination selects Dev.
Unrecognized destinations stay local. Disabling Developer Mode stores both
flags in one Hive write.

### Installation credentials

`AuthStore` reads one versioned secure record per fixed audience. Opening a
store never generates credentials. The native storage channel explicitly reports
absence and makes atomic, durable replacements. A locked, unreadable or invalid
record raises an error, and a failed write invalidates its handle. On a server change
the provider invalidates the previous handle and opens the selected record.
Short-lived grants are held separately in memory. The portal token keeps its
existing account and companion-linking scope.

`NativeKeys` defines the installation method channel for Android and iOS.
Native keys use separate namespaces per environment and purpose for request
signing, Apple App Attest and local recording. The channel exchanges public
JWKs, evidence and signatures. It sends the protocol's exact bytes for each
declared signature purpose. Private keys stay with the platform.

On iOS 17.4 and later the installation bridge asks MarketplaceKit for the
distributor once per launch. Only App Attest enrollment and grant requests
can carry the optional `X-MM-IOS-Distribution` header (`testflight` or
`app_store`). Unknown sources, errors and timeouts omit it. The hint stays
outside the signed envelope and saved credentials. It is for display only.
Signed App Attest distribution evidence always takes priority.

#### Online verification and personal uploads

`GrantCoordinator` owns one selected server revision and secure store. BLE,
TCP, USB and serial connections check access before an online start. Switching
online and manually uploading a saved drive check it separately. Offline Mode
can start without the enrollment service. Dismissing a verification prompt
stops that attempt. A late answer can update credentials but cannot start a
drive, change modes, drain a queue or submit a recording. The same outage
and installer actions apply during admission, including registration. Only
an explicit choice on a new connection can continue as a local recording.
Go Online stays offline after a refusal. A saved upload keeps its snapshot
and never starts a new recording. Recheck the connection generation and
grant authority before publishing Connected and enabling the heartbeat.

`EnrollmentClient` exchanges challenges only with the selected main origin.
A supported installation proves its key silently. Portal sign-in and linking
have no effect on verified grants. The driver can request personal uploads after
an authenticated unsupported verdict, on a personal build selected with
`--dart-define=PERSONAL_CLIENT=true`, when the platform reports that it cannot
attest, or after the repeated Android generation failure described below.
A new application after withdrawal needs fresh consent. Never ship a verified
distribution with the personal build override.

During first Android enrollment only, the app remembers a provider failure
generating a challenged request key. Android Keystore error 16 with retry
policy 2 (a temporary shortage of attestation keys) counts separately.
A second failure of the same kind before any enrollment is sent offers
**Sign in with MeshMapper** or, for a signed-in account,
**Request personal uploads**. **Retry verification** stays available in
**Settings > Installation Status**. **Learn more** opens the public wiki
without sending any installation or account details.

The guided route closes the original attempt. For a new installation the
driver signs in and confirms personal uploads in one browser visit. A signed-out
phone prepares a separate upload PKCE pair and a plain request key. Only a
digest binding the upload state, challenge and key thumbprint accompanies the
usual portal sign-in URL. The token exchange returns one-time consent details
after an explicit combined decision. The phone checks the originating installation
and signs the usual enrollment request. A signed-in phone uses the existing
upload consent page. Cancellation leaves the manual controls available.
The phone keeps the originating tab with the pending consent. When the OS
reclaims the app during the browser visit, a validated return opens the result
once over Connect or Settings. It never automatically reopens the browser or
starts a connection. If the combined exchange returns `code_invalid`, discard
the prepared key reference so the next explicit sign-in proposes a fresh key.
Never replace a registered key as part of this retry.

The checkpoint survives a restart or an expired challenge. An intervening
different native error clears the first failure. The local `androidKeyFailed`
status never claims the device lacks attestation. Only the explicit
`portal_consent` exchange sends the report in `X-MM-Portal-Fallback`.
Provider failures use `android_key_failed`. Two consecutive shortages need
no minimum interval and use `android_keys.16.2.<boot>.<locked>`. The final
two fields come from the second attempt's Verified Boot and flash lock
properties, each defaulting to `unknown`. These are unverified diagnostics.
Never use them to decide eligibility or claim a verified boot state.
The driver must opt in, sign in, authorize in the browser and receive approval
for a separate key. Other transient Android errors, outages, locks, refused
proofs, lost responses and rotations never qualify.

"Cannot attest" is the native peer's `unsupported` code and nothing else.
iOS reports it when `DCAppAttestService.isSupported` is false or the build
identity is not the official one (simulator, another bundle ID, no App Attest
environment). Android has no capability flag, so it reports it only when
both hold for the freshly created, challenged request key: Keystore itself
says the key is software backed, and the key came with no chain that could
be sent (not 4 to 5 certificates). A chain that can be sent is verified as
usual, whatever Keystore says about the key. On API 31 and later
`KeyInfo.securityLevel` names the software level and one such key is the
statement. Before that `isInsideSecureHardware` only says "not inside", which
may also describe one key made in software after a hardware error. So there
the first such key only fails the attempt (`unavailable`), and the code is
reported when a later call makes a new key that says the same, with no key
in between that could attest. The bridge remembers only the thumbprint of the
last such key for this (`software.seen` in the vault), and that note alone
never produces the code. `InstallationKeys.judge` decides this once per key,
before the key is confirmed and before any caller has seen it, and removes
the useless software key so a retry starts with a new one. A confirmed key,
the key of an installation or of a request under review, and recording keys
are never removed. A missing peer, malformed evidence, a generic
`unavailable` error or an App Attest error, including
`DCError.featureUnsupported`, never qualifies. When the peer reports
`unsupported` on an unsent first enrollment, `GrantCoordinator` drops the
pending enrollment and keeps
`AuthStatus.deviceUnsupported` in the checkpoint. The prompt explains the
limit and points to **Settings > Installation Status**, where the driver can sign in and ask
for personal uploads, or use **Try again** to verify the usual way. The
server still decides eligibility and approves each installation. On an
enrolled installation the same code is only a failed attempt.

On mobile, **Account & Access** groups **MeshMapper Account** and
**Installation Status** as separate Settings rows. Both are available when
signed out or when Developer Tools is locked. Opening Installation Status
reads the selected server’s local state without starting verification.

Android enrollment and rotation opt in with `X-MM-Explain-Verification: 1`.
Installation Status can explain a confirmed unsupported decision using an
allowlisted `X-MM-Verification-Detail` code. A separate secure display cache
per server ties the code to the current fallback reference. Missing or unknown
codes leave the general message in place. Never use this cache for access.

Only the explicit portal consent exchange can carry an optional fallback
header. It reports a personal build, a device without attestation, repeated
Android key creation failures, or a one-time digest of the Android challenge
ID for an unsupported decision.
The diagnostic never determines access or changes the signed request.

For personal uploads, confirm the intended account and complete the separate
browser authorization. The portal token authenticates `upload_start` only on
the portal origin. A fresh PKCE pair, consent ID and any proposed request ID
go into the installation checkpoint before opening the browser. Only the exact
callback with matching state can redeem the code. Keep the pending or approved
reference through logout. A personal sign-out immediately invalidates permission
to submit. A password change or restoration requires a fresh same-account
browser flow. Changing accounts requires explicit replacement confirmation.
A pending application can be checked with the same key. No sign-in or approval
automatically submits a saved drive. A rejected browser code leaves the
confirmed account intact. Only a token exchange or a successful `me` response
for the current login identifies the signed-in account. Treat a missing
profile and earlier cached owner IDs as unknown. In that case offer both
same-account authorization and a separate, confirmed replacement when
eligible. The server checks ownership and consent in both cases. A suspended
owner can retry same-account authorization after review.

The v1 record's optional `journal` saves the in-flight challenge, bounded exact
exchange envelope, retry deadline and application metadata alongside both key
roles. Never copy it to preferences, diagnostics, a backup or a forwarding body.
Recover a lost outcome with a new challenge for the original operation. Only
an uncommitted exchange can retry its original envelope within the challenge
lifetime. Keep the confirmed generation until the result commits. Both platforms
support read-only `readRequestKey`. A confirmed missing registered key requires
fresh enrollment. Locking the device or losing a network response cannot
replace a key. An exact replay can race a commit and receive a refusal
because the first request consumed its challenge. Probe again with a fresh
signed recovery before resolving ownership. Keep both aliases through a
changed generation or an unavailable lookup. An unsent optional upgrade
can be dropped. Discard a tentative App Attest key after a confirmed
rejection. Retrying invalid platform proof must use that same method.
An optional upgrade also checks the current account and installation.
If the server requires sign-in, suspends the account or revokes the
installation, keep the original key and approval. Installation Status can
request fresh browser authorization from the same owner after review.
Keep uploads, replacement and key rotation paused until the server
accepts that proof. Read the saved refusal alongside `retryUpgrade`
when reopening an existing checkpoint.

Always call `requireGrant` for the requested scope. Heartbeat and batch sends
share a renewal with manual retry for the same server, authority epoch and
credential generation. Check each requested scope separately. Both grant
expiry and evidence expiry bound the result. Renewal leaves the live session,
counter and transmit expiry unchanged. If a recovery challenge reports a
newer generation for an interrupted ordinary renewal, invalidate the old
authority and discard only that renewal. Require explicit fresh proof with
the retained key. Personal access needs fresh browser authorization from
the same owner even if the portal login has not changed. Keep any earlier
update, build or proof refusal visible while offering that action in Account.
Only a successful exchange can restore uploads. Never apply this shortcut
to a key change or an account replacement. Pass the exact grant
to `handleStatus` so a late refusal cannot evict its successor. Respect retry
delays. A revoked installation stays paused until explicit retry after review.
Hard denials invalidate the authority epoch immediately. A radio refusal
carries only the affected session for the duration of its notification. A
separate saved upload cannot stop the live heartbeat.

`MappingAuthorization` checks session ownership and retries an expired
grant once with the same operation ID. It serializes a body once, or takes
the saved text of a frozen batch or recording request as written, and hands
that operation to the signed transport. Without a transport it holds
protected sends locally. The browser continues on its released transport.

#### Signed request transport

`SignedTransport` (`lib/services/app_auth/signed_transport.dart`) is the one
way a protected mobile request leaves the app. A caller builds a
`PreparedOperation`, which fixes the method, audience, path, raw query, body
bytes, permission and operation ID before any attempt. Every HTTP attempt
then gets its own request proof: `Authorization: DPoP <grant>` and a `DPoP`
header holding a compact ES256 signature over the canonical protected
header and claims (`htm`, `htu`, `iat`, `jti`, `ath`, `body_hash`,
`query_hash`, `op_id`). The `jti` and `iat` are new per attempt. The
operation ID and the bytes are not. `RequestProof.build` writes the header
and claims with `json_canonicalizer`, has the native request key sign the
exact input, assembles the compact form with `jose` and refuses to send
unless that form equals what was signed and verifies under the published
key with ES256. Dart never holds an installation private key and never
loads an external key. Protocol: `docs/APP_AUTH_PROTOCOL.md` in the Server
repository. The shared vectors in `test/fixtures/app_auth/v1.json` are
reproduced byte for byte by `test/services/app_signed_transport_test.dart`.

The transport signs only for a fixed route table on the selected server:
`/wardrive-api.php/{devices,auth,wardrive,repeater}` and the four
`/debug/submitdebug.php` actions on the main site, each under its own
permission, and `/app_coverage.php` (POST) and `/get_repeaters.php` (GET) on
a region site. Anything else, another origin, a changed server revision, a
body with a `key` member or body bytes that no longer match their digest is
refused before signing. Redirects are never followed and a 3xx reply is an
error. The catalog refresh, zone status and border requests stay public, and
map tiles keep their own public route.

`send` renews an expired grant at most once. A 429 or 503 delay, a typed
denial and a 409 are returned to the caller, which keeps its work. On the
mapping routes the delay or denial is also reported to the grant
coordinator. On the report, device and repeater routes only a verdict on
the installation is: the server answers content it will not take with the
generic `proof_invalid`, so that reason, a 429 and a 503 stay with the
request that met them (`refusalStaysWithRequest`) and never pause a live
drive. `MappingAuthorization.post` applies the same rule. There is no fallback
to a key anywhere on the mobile path. `SignedResponse`, `PreparedOperation`
and `ProofCredential` print no contents, and library or socket errors are
replaced by a plain unavailable failure so request bytes cannot reach a log.

Two things can explain a `403 proof_invalid` on a mapping route without the
installation being at fault, and `MappingAuthorization` checks both before
the hold.

- The phone clock. A proof is valid for 60 seconds either side of server
  time. When the refusal's Date header differs from the phone's time at
  sending by more than that (`clockOutsideProofWindow`), the hold is marked
  `GrantCoordinator.clockOff` and the prompt, the Account page and the error
  log say "Check the phone's date and time" in place of the generic text.
  The mark lives in memory and ends with the next accepted grant. A reply
  without a readable Date gives the generic text.
- The drive binding. The server gives the same answer for an open drive it
  no longer binds to this key, which a key rotation leaves behind when the
  session was timed out at that moment. The live `/wardrive` door posts with
  `openDrive`, so such a refusal arrives as `DriveProofRefused` and nothing
  is held yet. `ApiService._admittedAfresh` then runs the usual expired
  session recovery once. If that admits a new drive, the batch stays queued
  and is sent under it. If the admission is refused, cannot be tried or
  leaves the old drive in place, the refusal becomes the hold on the
  installation as before. Only an accepted live request allows another such
  attempt, so a refusal on the freshly admitted drive holds at once. A
  refusal explained by the clock skips the admission.

Regional reads use `ReadGrants`: a short lived read grant per region site,
requested from the main site's public `/app-auth/read` with a new P-256 key
that exists only in memory for that grant. The server refuses an
installation key there, so the write grant and the installation key never
reach a region site. A read grant is reused until it nears expiry or is
refused, and a 429 or 503 on the grant request is respected.

`InstallationAuthority` connects the transport to the grant coordinator and
the native request key. Tests inject a `ProofAuthority`, a clock, a client
and a random source, with keys derived the way the shared vectors are.

#### Android installation keys

The installation channel runs on one background executor across Flutter
engines. The Android minimum is API 24. After first unlock the bridge can
sign without a user prompt. Android Keystore generates P-256 signing keys
and an AES-GCM wrapping key. Each atomic file in `noBackupFilesDir` is
bound to its storage name. The channel compares the exact previous record
and syncs each replacement before acknowledging it. First open allocates
no key. A missing or changed private key cannot replace a confirmed alias.

The retired Dev lookup checks the original AndroidX encrypted preference
and the older prefixed ciphertext independently. It consults the existing
keysets and wrapped key only, checks the disk file against cached reads
and removes just the retired item with a synchronous commit. An unreadable
store, conflicting values or a failed deletion blocks migration.

Reserve the request alias and save the operation before preparing a proof.
`AndroidProof` creates the key after the server challenge, using SHA-256
of canonical C. The Android bridge receives both the raw digest and the
exact C bytes in `challenge_context`. It checks the pending operation, key
roles, audience, expiration and generation before creating a key. It
returns the leaf-first DER chain and signs E with the certified key.
If the challenge expires before the first Android enrollment envelope is
saved, the next attempt reserves a fresh operation and alias in the same
retry. A saved envelope still requires recovery, even after expiry.

Android key errors never switch the verification method automatically.
Installation Status and the verification dialog show device advice separately
from network failures. Android 13 and later can supply public Keystore error
and retry codes. Log only those numbers, fixed categories and the channel
method. Keep the advice in memory for the current failure only.

The server verifies the chain, signer and boot state. On an update or
evidence expiry, `stageRotation` preserves the current alias
and reserves a proposed alias. Sign E with the proposed key first and
the current key second. Save the exact envelope before sending it.
A restored installation may receive a higher generation on a fresh
challenge. The bridge saves the generation used to sign that exchange.
Recovery checks against that generation, including the single increment
allowed for a committed rotation or consent change.
Renewal and recovery use `readRequestKey`, which returns an existing public
key without generating one. Keep both aliases through an uncertain result.
Use the proposed key to recover a committed rotation, even if the previous
key was lost. Only a lost unsupported decision can be recovered with the
previous key. A platform or network error never authorizes portal fallback.
The peer's `unsupported` code is a statement about the device, not an error
(see Online verification above).
When an advanced generation and stale trust context prevent recovery of
that decision, honor the retry delay. The newer generation invalidates the
old challenge. An explicit retry from the outage prompt or Account can sign
fresh evidence with the retained current key and a new proposal. Keep the
prior operation, alias and native signing witness until the outcome is known.
A fresh authenticated unsupported decision resolves both proposals and
permits a separate personal application. An outage alone never permits one.

Commit the new current alias and generation only after server confirmation.
Retired aliases may resume a saved opening and finalize that recording.
An enrolled installation must use the current request key for new captures.
A local opening signed before enrollment can still resume and finish after
enrollment. Its local key signs first binding against the saved final digest
and pending bind operation. Keep that statement with the recording for
future manual admission after a restore.

#### iOS installation keys

Runner registers the installation channel through the Flutter plugin registry.
One Swift actor owns the Keychain comparisons and key creation. A separate
FIFO serializes App Attest operations through asynchronous completion. The
Keychain query for the retired Dev credential is limited to the original app
access group, service and account. Reads expose only presence and whether
the value is nonblank. An inaccessible item never counts as absent.

A random marker in Application Support is excluded from backup and stays
readable after first unlock. A missing marker starts a new namespace.
Unreadable or corrupt markers stop credential access. Request and recording
keys are device-only P-256 keys, generated in Secure Enclave where available.
A stored fingerprint prevents regeneration under an existing alias. The
opening digest is saved against the signing alias and recording ID so the
final signature remains bound to that recording across restarts. A new
registered opening needs the current enrolled request key. After rotation
the old key can resume its exact saved opening and finish that recording.
New local openings require an installation without an enrolled key. An
existing opening can finish after enrollment. Native storage pins the final
digest for the alias and recording ID before signing.

Create the request key first. Keep the separate App Attest alias and key ID
and the original `pending_operation` in the selected installation record
before calling `AppleProof.prepare`. Each evidence call includes the expected
Apple key ID. Native code checks it against the alias and stored record.
The request key signs the canonical enrollment context first. Rotation also
requires the previous key over those same bytes. Only then can App Attest
use the SHA-256 digest of that context. Initial issue needs attestation and
an assertion. Reuse the initial attestation only for the same valid context.
Renewal and lost-result recovery use fresh assertions from the same Apple
key. The server owns its counter across request key rotations. Keep pending
work queued on lock or outage and recheck the challenge before retrying.

Two optional key and operation fields accompany the exchange journal.
For rotation, keep `request_key_alias` current and save the new request alias
as `proposed_request_key_alias`. For recovery, retain the original operation
and add `recovery_operation` with its own ID and the matching `original_op_id`.
Recover a lost rotation with the proposed key and a fresh Apple assertion.
Only the original rotation needs the previous private key. A lost initial
enrollment or renewal uses the current key. Clear both fields when committing
the result.
Rewriting this record while a proof is in progress invalidates the native
signing context, including during an asynchronous Apple call.

The Runner entitlement and app metadata share `APP_ATTEST_ENVIRONMENT`.
Debug uses development evidence on Dev only. Profile and Release use
production App Attest, including TestFlight. The selected server remains
independent of the distribution channel. Verified builds require the App
Attest capability, a matching profile and the original app identifier prefix.
The server verifies the app identity and attestation environment. Storage
eligibility is independent of App Attest. Personally signed apps use their
own matching default Keychain group. An unsigned simulator can use its
implicit group, but an ambiguous retired credential blocks migration.

### Update Required Panel

The app never checks its own version: it sends `APP-<x.y.z>` (store) or `APP-<epoch>` (TestFlight) and the server refuses an old build at `/auth` with reason `outofdate`, comparing against the zone's `min_version` or `min_dev_version`. When that happens the Connection screen shows `UpdateRequiredPanel` (`lib/widgets/update_required_panel.dart`) instead of the error card: "Update MeshMapper to continue", one line of copy, the installed and required versions in small grey ("Your build: N" for TestFlight builds, which the server compares by build number; the required version is parsed from the server's "Required: v1.4.0" message and left off when it names none), an update button and Back.

- **iOS** uses the MarketplaceKit distributor to open TestFlight or the App Store. If unavailable, the installer value `com.apple.testflight` opens TestFlight. All other values open the App Store.
- **Android** opens Google Play for `com.android.vending` and `com.google.android.feedback`. Sideloaded stable builds open the latest GitHub release. Sideloaded betas open the full release list so testers can see prereleases.
- `StoreLinks.resolve` in `lib/utils/store_links.dart` selects the destination. The installer lookup uses `package_info_plus` with a two-second timeout when the server refuses a build.
- **`appUpdateRequirement`** is tied to the connection error text, so every path that clears or replaces the error drops the panel too. Logged under `[APP]` and `[UI]`.

### Offline Mode

Switching offline while connected drains the live queue within the same time limit as Disconnect. It saves replayable records before releasing the session. A failed save leaves the original queue online. Session-bound tagged TX records cannot be replayed offline. The existing forced-drop rules still apply.

Session writes run in order. The list shows only committed drives. A failed periodic save leaves the recording buffer intact. If a final save or upload acknowledgement fails, a retry snapshot stays in memory. Keep the app open and choose **Settings > Data > Retry save**. Automatic exit and server changes are blocked until the save succeeds. Killing the process can still lose unsaved changes.

A drive being recorded is visible in Settings > Data. Upload and delete stay disabled for that drive until its final save succeeds. Each upload edit checks the exact session it read inside the serialized write. A filename can be reused after deletion, so the filename alone cannot authorize a replacement or acknowledgement.

Mobile keeps saved drives in `RecordingJournal`
(`lib/services/app_auth/recording_journal.dart`), not in preferences, whose
writes can return before they reach storage. The journal is two files,
`recordings` and `mirror`, in `offline-drives` under Application Support,
which device backups include. Keys and grants never enter it. Each write
stages one complete snapshot with its digest and generation, flushes it,
renames it over a copy and reads it back, first `recordings`, then
`mirror`. A write counts only when both copies verify. Until then nothing is
dispatched, no statement is used and no live source row is deleted. An
interruption between the two renames leaves the newer snapshot in
`recordings` and the previous one in `mirror`. Startup takes the newest
valid copy and repairs the other before use, so a write reported as failed
can still be the committed state after a restart. If neither copy can be
read, or the container format is newer, the store stays closed to writes,
the files are left untouched and the rest of startup continues with an
error entry. The browser keeps the `offline_sessions` preferences list.

The first mobile launch imports the `offline_sessions` list once. The
format marker, every eligible old drive and the eligible older transfer
markers commit in one journal write. Only then is the preferences list
replaced by the marker alone, and only while it still equals the imported
list byte for byte. A preferences list that appears after the journal
exists is never imported and never erased. Only recognized unsigned
entries present during this upgrade can receive a legacy manifest. Migrate
the remaining rows of a partial drive and keep prior placement totals.
An absent capture version becomes `UNKNOWN`. Missing and null destinations
mean Live, the exact Dev tag means Dev, and other destinations stay local.
An entry with an unfamiliar `offline_format`, including a duplicate or
escaped name, is kept verbatim and fences the migration. It never blocks
the other drives or startup. Unrelated saves retain original strings,
including unreadable records.

`RecordingManifest` keeps exact array text, positions, ordered chunk
hashes and canonical opening and final controls in `recordingV1`. The first
offline row reserves an ID and signing alias. Each row checkpoints the tail.
Save the controls before invoking the native signer, so an interruption can
resume under the same alias. A sealed drive never changes its bytes. A local
key is distinct from the installation key. On first Upload the coordinator
requests mapping alone, stages the bind operation in installation storage
and uses the original local key to sign. Save the statement alongside the
file before sending admission. Preserve it through uncertain replies,
rotation and restore. A rejected expired challenge can need a new signature.
Keep the drive for local export if a required statement or key is lost.
The JSON export contains observation data only and cannot restore proofs.

The server accepts a new statement only with its own operation. `deliveryV1`
therefore keeps the exact body of a first admission that carries one. Until
that challenge expires, another Upload from the same installation uses the
same operation, including after a stop just before dispatch. The server
refuses coordinates more than 60 seconds behind its clock before it reads
the request, so the exact bytes are replayed, with a new request proof,
only while their coordinates are at most 45 seconds old. After that the
same operation carries current coordinates: the first arrival if the
original was lost, and a 409 if it had committed, in which case the saved
statement goes out under a new operation to find the committed receipt.
After expiry the saved statement goes out with fresh coordinates to find a
committed receipt, and a refusal allows a new signature on a later manual
attempt. A 429 or 503
on the binding challenge stores the server delay with the installation, so
neither a second tap nor a restart can ask again early.

A first enrollment can still be pending after a timeout when the driver
chooses Record offline. That drive reserves its own local recording key and
leaves the pending exchange untouched. The native check for a new local
opening reads the enrolled state when it signs.

`RecordingUpload` uses current authorization, a current location, the running
uploader version and the original radio metadata. A companion need not be
connected. Reconnect never starts an upload. Each explicit attempt uses
a separate offline upload session or a terminal whole-file receipt. The upload
passes the saved UTF-8 chunk text unchanged, including DISC and SCOPES
ordering. A missing advert capability holds the whole affected chunk.
`deliveryV1` records operation IDs, pending request digests and verified
chunk results outside the signed source. Skip acknowledged chunks and keep
the entire drive until an authorized completion. Neither a count nor HTTP
success alone is a receipt. The browser keeps its own prefix-based retry
path. See `docs/APP_API.md` in the Server repository.

An accepted chunk or terminal reply can also carry the maintenance notice
(`maintenance`, `maintenance_message`, `maintenance_url`). `RecordingUpload`
checks its types, reports it through the `maintenance` callback, which sets
the same maintenance state as any other reply, and removes it before the
receipt counts are checked. A verification refusal during a saved upload
returns `OfflineUploadResult.verificationRefused`: the verification prompt
has already given the reason, and the Data page does not follow it with the
advert advice that belongs to an unknown radio.

`OfflineSessionService` enables wardriving when the API is unavailable (no network, maintenance mode, etc.). Data accumulates locally and can be uploaded later.

- **Storage**: mobile uses the flushed `RecordingJournal` files described above. The browser uses SharedPreferences with key `offline_sessions`, a JSON-encoded list of session objects
- **Session Format**: Each session has a filename (`YYYY-MM-DD.json`), creation timestamp, ping count, device info, and the wardrive data payload
- **Upload**: Sessions can be uploaded from Settings → Data when connectivity is restored
- **Export**: each session's download button writes its data payload as pretty JSON (`offlineSessionJson`, `lib/services/offline_session_export.dart`) to a temp file named after the session and opens the share sheet (`shareOfflineSession`); web downloads it instead. **Export all**, the last row of the Offline Sessions card (hidden when there are none), shares every session in one sheet, a file each with the same name and JSON (`shareAllOfflineSessions` through the pure `writeOfflineSessionExports`, which encodes off the UI isolate and suffixes a repeated name ` (2)` rather than overwrite it); web downloads each. The row shows a spinner and is disabled while the files are built and the sheet is open. Both pass the tapped row's rect as `sharePositionOrigin` (iPad). Exporting only reads: no session is deleted or marked uploaded, a dismissed sheet is not an error, and a failure shows `Error exporting: ...`. Logged under `[OFFLINE]`.
- **Non-persistent**: Offline mode is never persisted — always off on app restart. Users must re-enable if needed.
- **Saving pings**. Mobile checkpoints each arrival from the `ApiQueueService` buffer. Both platforms save every 60 seconds during Offline Mode and when the app enters the background. A final save closes the drive on mode stop, mode switch, user disconnect or Bluetooth cleanup after reconnect fails. The same events save the noise floor session.
- **Maintenance integration**: When maintenance mode is detected while disconnected, the UI suggests using Offline Mode
- **Airborne pause**: while the airborne latch is set, no fix is appended to the offline recording (`ApiQueueService.setOfflineRecordingPaused`); the session itself ends through the normal airborne block. See GPS & Zone Validation.
- **File**: `lib/services/offline_session_service.dart`

### Background Service

Keeps BLE and GPS active while the app is in the background: for the whole radio session on Android, per mode on iOS.

- **Android**: the app's own `MeshMapperSessionService` (`android/app/src/main/kotlin/net/meshmapper/app/`, in `MainActivity`'s package), a foreground service of types `location + connectedDevice`. `BackgroundServiceManager` drives it over the `meshmapper/session_service` channel (`start`, `update`, `stop`, `status`; the handler is `SessionServiceChannel`, in the same Kotlin file). The `flutter_background_service` plugin's Android service and receivers are removed from the manifest, so the plugin never runs there. Because the service keeps the app's GPS stream running in the background, Android needs only "While in use" location: the manifest removes `ACCESS_BACKGROUND_LOCATION`, and the Background Location setting is iOS-only.
  - **Runs for the whole radio session, not per mode.** It starts on screen at the Connect tap (`AppStateProvider._syncConnectionService`, on the notify that follows the tap's state change, with no `await` between them) and keeps running through reconnects, zone grace periods and mode switches. Its low-importance notification (no sound/vibration) reads `MeshMapper - Connected` between modes, the mode's stats while one runs (`TX: N | RX: M | Queue: P` for Active/Hybrid, `Trace: N | RX: M | Queue: P` for Trace, `RX: M | Queue: P` for Discovery), `MeshMapper - Reconnecting`, or `MeshMapper - Outside zone` (`_serviceNotificationNow`, `lib/services/status/android_notification.dart`). On Android 13+ with notifications denied, Android drops the post.
  - **A start needs the app on screen.** Android grants a foreground service while-in-use location only if the app is on screen when it starts, so `shouldStartConnectionService` (`lib/services/background_location_policy.dart`) requires the lifecycle to be resumed, a live session that is not disconnecting, and location permission granted with the disclosure agreed. `mayStart` is asked again right before the channel call. A start the service refuses (`startForeground` throws) is logged under `[BACKGROUND]` and not retried until the app is back on screen, where `healAfterResume` also reconciles the service with the session. `_checkStartStatus` asks the service 1.5 s after a start whether it came up, because the channel answers the start before the service tries `startForeground`.
  - **It holds a wake lock only while a mode runs** (a partial lock, `MeshMapper:session`), including a reconnect or a zone grace period that has paused one that will resume (`_keepServiceAwake`), so their own timers (the reconnect's 30 s give-up, the grace period's 5 s polling) do not drift with the screen off. Between modes the service stays up without a wake lock.
  - **It stops when the radio session is over**: at the end of the disconnect cleanup, after the queue upload and the session release, so the backgrounded process cannot freeze halfway through them (`shouldStopServiceAtCleanupEnd`; a cleanup followed by a reconnect or a connect re-run leaves it up). Also on a failed connect that nothing carries on, on swipe-away (`android:stopWithTask`), when `MainActivity` is destroyed (not for a configuration change), on Exit app, and at a cold start (`cleanupOrphanedService`). `_syncConnectionService` itself never stops it. There is no boot start, no watchdog and no restart: `onStartCommand` answers `START_NOT_STICKY`.
  - **A stop sent before the service has promoted itself is deferred natively.** The channel answers `start` before `onStartCommand` runs, and stopping a service started with `startForegroundService` before it has called `startForeground` crashes the app. While a start is pending, `stop` only sets a flag, and the service stops itself right after `startForeground`. A `start` that arrives while one is pending clears the flag, and a `start` while the service is running only takes the new content.
- **iOS**: per mode, through the plugin, unchanged. `startService()` runs when a mode starts and `stopService()` when it stops, switches or the radio disconnects. Uses declared background modes (`bluetooth-central`, `location`). Users can enable "Background Location" in Settings to upgrade to "Always" location permission, which prevents iOS throttling during extended sessions. This must be manually enabled — a disclosure dialog explains the feature, then the system permission prompt appears.
- **Web**: No-op (Web Bluetooth requires active tab)
- **Lifecycle**: Android: as above; `initialize()` returns at once there, and the plugin's `configure()` never runs. iOS: lazy-initialized on the first `startService()` call (a mode starting), stopped on mode stop, mode switch and disconnect.
- **It MUST outlive the auto-reconnect window.** On Android the foreground service is the only thing holding the process alive, so `_startAutoReconnect` only re-titles it ("Reconnecting", with the wake lock kept if a mode was running) and never stops it. Stopping it there froze the app within about three seconds and every Dart timer stalled with it, the 30 second reconnect timeout included: one user's reconnect gave up 18 to 21 minutes late, when they picked the phone back up, which is why the disconnect alert beeped on their return to the car instead of when the radio went out of range (the GPS stream, the 15 second batch timer and the reconnect timeout all resumed in the same millisecond). The service is stopped on the abandon path through `_fullDisconnectCleanup`. `_onReconnectSuccess` leaves it running on Android, and the notification goes back to Connected or to the restored mode's stats. On iOS, where `_startAutoReconnect` also leaves the per-mode service running, `_onReconnectSuccess` stops it when there is no auto-ping to restore, and a success that does restore auto-ping re-uses it, since `startService` folds into `updateNotification` when it is already up.
- **The disconnect alert is dated to its cause, not to when it plays.** `AppStateProvider._playDisconnectAlert(occurredAt)` refuses to beep once the event is older than `maxDisconnectAlertAge` (`lib/services/disconnect_alert_decision.dart`, 2 minutes) and writes an error-log entry naming the real delay instead. The reconnect abandon passes `_reconnectStartedAt` (the BLE drop); every other caller is event-driven and passes the current moment. This is the backstop for phones that freeze anyway, not the fix. `_logStuckTimers` also reports a reconnect window still open past twice its budget, under `[CONN]`.
- **A stop must not be overtaken by a start, or the reverse.** Android: every `stopService()` bumps a stop generation, even with nothing counted as running, and always sends the channel `stop`, since a start may still be on its way. A start that finds the generation moved when the channel answers does not count the service as running, because its stop is already queued natively (see the deferred stop above). If `_checkStartStatus` finds the service gone while the session still wants it, the provider marks the start failed and does not retry until the app is back on screen. iOS: `'stop'` is fire-and-forget (the plugin's isolate answers it with `stopSelf()` a few milliseconds later), so `initialize()`, finding a service left running after `configure()`, sends it and polls `isRunning()` every 100 ms, for at most 2 s, until it is gone (`waitUntilStopped`, logged under `[BACKGROUND]` with how long it took, a warning at the bound), so that late stop cannot take down the start that follows. A start waiting on `initialize()` abandons itself when a `stopService()` came in meanwhile.
- **Orphan cleanup**: `cleanupOrphanedService()` runs from a cold `main()`. Android stops the session service, since the notification of a foreground service can only be stopped, not cancelled, and one can outlive the engine that started it. iOS cancels the old notification (id 888) after initializing the local-notifications plugin, because `cancel()` is a silent no-op before that.
- **Files**: `lib/services/background_service.dart`, `android/app/src/main/kotlin/net/meshmapper/app/MeshMapperSessionService.kt`

### Noise Floor Measurement

Continuous RSSI measurement of the idle channel, providing ambient noise data for coverage analysis.

- **Polling**: 5-second interval via `MeshCoreConnection.getNoiseFloor()` (MeshCore stats request for radio stats, parses int16LE). After 3 consecutive failures it backs off to a 30-second interval instead of stopping, and returns to 5 seconds on the next success. On Android a write refused with `ERROR_GATT_WRITE_REQUEST_BUSY` (usually a second app talking to the same radio) is retried up to 3 times, 50 to 150 ms apart, in its place in the write queue (`writeRetryingGattBusy` in `lib/services/bluetooth/mobile_bluetooth.dart`).
- **Sessions**: `NoiseFloorSession` (HiveType 13) records samples + ping event markers over time. Each sample has a timestamp and noise floor value (dBm).
- **Scope Discovery on the History map**: Alpha saves completed direct scope requests with a GPS fix in optional field 6 of the same drive. Each entry uses Hive primitives so older readers can skip the field. Replies, replies withheld by the upload cap and unanswered requests reuse the live symbols and details at the original send position. Interrupted requests leave no marker. These local records follow the scope marker visibility setting and stay separate from noise floor events, coverage and uploads. Older drives open without scope pins.
- **Storage** (`lib/services/noise_floor_session_store.dart`, box `noise_floor_sessions`): History keeps the last 10 ended sessions. The running session is checkpointed into the same box under its own id every 3 minutes and when the app is paused (`NoiseFloorCheckpoint`; a write with no new sample or marker is skipped, since each write rewrites the whole session). A launch closes any session left without an `endTime` by a kill, at its last sample or marker (`loadStoredNoiseFloorSessions`), then trims to 10. The normal end overwrites the checkpoint, so a session is never counted twice.
- **Event Markers**: `PingEventMarker` records ping events overlaid on the noise floor graph:
  - `txSuccess` (Green) — TX heard by repeater
  - `txFail` (Red) — TX not heard
  - `rx` (Blue) — Passive RX received
  - `discSuccess` (Purple) — Discovery got response
  - `discFail` (Grey) — Discovery no response
  - Each marker includes repeater info (ID, SNR, RSSI, optional public key for discovery)
- **Visualization**: Interactive chart (`NoiseFloorChart` widget) with:
  - Color-coded noise floor line: green (-120 to -100 dBm), orange (-100 to -90 dBm), red (-90+ dBm)
  - Pinch-to-zoom with focal point tracking, pan support, 10s minimum visible window
  - Tap markers to show detail sheet with event type, timestamp, interpolated noise floor, and repeater table
- **API Integration**: `noisefloor` field included in every TX/RX/DISC API payload
- **Files**: `lib/models/noise_floor_session.dart`, `lib/widgets/noise_floor_chart.dart`

### Carpeater Filtering

In Alpha, `UserPreferences.savedCarpeaters` stores up to 16 normalized full keys and local names. An enabled legacy key migrates on load. A disabled key stays available to restore. Live connect and register requests send all saved keys as `carpeaters`, including on transfer. The regional cap still applies. Each saved key gets personal pass-through online and offline. Neither a second personal hop nor a regional CARpeater can receive credit behind a saved car. Discovery compares full keys and displays six uppercase hex characters for each responder, independent of packet path width. Forgetting a key changes only this phone. The single-key controls below remain in earlier builds.

Signed online Alpha admissions send an empty list when no radios are saved so the server can return `my_carpeater_reports` for this installation, including withdrawn contributions. These stay in memory for this session. A confirmed change uses the serialized live refresh with one `carpeater_change` scoped to the original region and key, omitting the automatic report list. A stale account, session or region invalidates the action. The returned report must confirm the requested state. An independent contributor or administrator can keep the key filtered in that region.

"Carpeater" = co-located repeater with very strong signal, indicating the device is too close for meaningful coverage data. Three layers, checked in `TxTracker` and `RxLogger` in this order, and in `DiscTracker` with the regional check first:

- **The user's own CARpeater** (`UserPreferences.carpeaterPublicKey`, a full upper-case 64-hex public key, on while `ignoreCarpeater` is set; entered in Settings by the trace repeater picker or a validated text field). Pass-through: a TX echo or RX packet whose hop matches is stripped and the repeater behind it is credited with null SNR/RSSI; a single-hop packet via it is dropped; a discovery response from it is dropped. The hop is compared at its own width (2 to 8 hex) via `PacketValidator.isCarpeaterIdMatch`. The pre-share 6-hex prefix is wiped at load (`UserPreferences.stripLegacyCarpeater`), never migrated, and a persisted `carpeater_reentry_pending` flag makes `MainScaffold` prompt for the full key after the next connect (with a button to the Wardriving settings page; "Not now" repeats after the next connect, "I don't use a CARpeater" clears it, so does setting a key). Saving the setup dialog with the field EMPTY clears the flag too (`carpeater_setup_dialog.dart` calls `dismissCarpeaterReentry()` on that path): it is the same answer as "I don't use a CARpeater" and takes the same provider path, and the provider only dismisses the prompt when a key is SET, so without it the prompt came back after every connect.
- **Regional CARpeaters** (`RegionalCarpeaterFilter`, `lib/services/meshcore/regional_carpeater_filter.dart`): the region's shared list. The app sends its own key as `carpeater` on connect and register auths (never on an offline-mode auth), and a LIVE auth answer carries `carpeaters`, which replaces the Hive cache (`user_preferences` box, key `regional_carpeaters`) in full, so an entry an admin deleted or retention aged out leaves the phone at the next auth and Offline Mode keeps the last copy. A missing field on a live answer is an empty list. The replace runs only on a live connect or register auth: an offline-mode or `skipSessionStore` auth is not one (the offline upload authenticates only to close out its own isolated session and never sends the user's `carpeater`), and a server that answered it without the field would wipe the very cache Offline Mode exists to keep. The filter excludes the user's own key while their switch is on; every other key is a plain drop, always, even with the user's filter off: someone else's CARpeater is in someone else's car, so neither it nor the repeater behind it may be credited. TX checks the first hop and the credited hop, RX the credited hop, both AFTER the own-CARpeater strip; discovery matches the full key. Regional drops are debug-log only (`[TX LOG]`, `[RX LOG]`, `[DISC]`), never error-log entries. A raw `/auth` body is never logged verbatim, because the answer carries the region's whole key list and a debug log file ships with bug reports: `ApiService._redactBodyForLog` puts a body that parses as a JSON object through the same `_sanitizePayload` redaction the request and response summaries get, and cuts anything else (an HTML error page, a truncated stream) to 200 characters. Both the non-200 and the non-JSON `/auth` log lines go through it. Settings shows "Filtering N regional CARpeaters" with a list. The server caps one radio at 5 live tags per zone; `carpeater_error: max_reached` becomes an error-log entry plus a toast and never affects the connection. Contract: `MeshMapper_Server/docs/APP_API.md`.
- **RSSI threshold**: Packets with RSSI >= -30 dBm are dropped as carpeater (constant `maxRssiThreshold`), skipped for an own-CARpeater pass-through; logged to the error log without auto-switching tabs under `[RX FILTER]`.
- **Validation pipeline**: RSSI check → packet type (GROUP_TEXT/GRP_DATA/ADVERT) → channel hash match → AES-ECB decryption → printable character ratio (60% minimum)
- **Files**: `lib/services/meshcore/packet_validator.dart`, `lib/services/meshcore/regional_carpeater_filter.dart`, `lib/utils/public_key.dart`

### Bug Report / Debug File System

Alpha feedback goes to Discord. Ticket creation and attachments are disabled.
A tester can still explicitly submit standalone Dev logs. Upload pickers
only list files from the selected server. Older logs without a server prefix
remain available locally for deletion.

**DebugFileLogger**:
- About & Support sorts by the timestamp in each filename across both naming schemes. Dev and Live labels identify the selected environment. Older unmarked files remain local. The time shown is when logging started, which can precede a drive.
- Writes timestamped log files (`{server}-meshmapper-debug-{unix_timestamp}.txt`) to app documents directory
- Auto-rotation: max 10 files per server, max 4.5 MB per chunk (0.5 MB safety margin under 5 MB server limit)
- 5-second flush timer (critical for iOS background suspension)
- On by default. The stored preference (`user_preferences` box, `debug_logs_enabled`) is
  read in `main.dart` before the first file is created; startup lines are held in memory
  (`DebugFileLogger.beginCapture`, capped at 500) until then and land under the header, or
  are dropped when the preference reads off. The provider's `_initDebugLogs` reconciles the
  logger's real state with the preference rather than mirroring it, and deletes the stub
  files an older build left behind (one per launch with logging off, matched by the exact
  line that build wrote before closing). The file list is shown whether or not logging is on.
- A log is rotated exactly once per upload, at submit (`prepareDebugLogsForUpload`), never on
  opening the Upload sheet or the Contact Support dialog (`listDebugLogFiles`); the current
  file is listed and labelled, and a cancel leaves nothing behind.
- Log format: `[ISO8601_timestamp] LEVEL: message`
- Every file opens with a two-line header: the start time, then the app build,
  OS version and hardware model (`=== App APP-1.4.0 | iOS 18.5 | iPhone 15 Pro
  (iPhone16,1) ===`). Resolved once per launch via `device_info_plus` and
  repeated on the rotated file, because a submission carries several files and
  the one worth reading is rarely the first. It names the model and OS only:
  no serial, no fingerprint, no device name, no vendor id. A report that blames
  the app is often an OEM battery manager or an OS quirk instead, and this is
  the only way to tell that from the log alone. A plugin that cannot answer
  degrades to a note in the same line and never stops the log.

**DebugSubmitService** — 4-step bug report workflow:
1. **Contact Support** submits a private Bug, Feature or Question through signed
   `/debug/submitdebug.php/support-ticket`. Reuse the draft's random submission ID
   on a lost reply. Show the returned `ticket_number` as MM-123. A Question needs
   a reply address and omits the title. Attach a portal proof in the signed body
   only for explicit account choices. Never include contact information or that
   proof in attachment metadata, logs or URLs. Feature reports omit all files.
2. **Request Upload** (per file, 20-90%): POST `/request-upload` → returns `upload_url`, `session_id`. A dropped connection or timeout is retried twice (1 s, 2 s backoff); a server refusal is not.
3. **Upload File**: POST multipart to `upload_url`. Splits large files at newline boundaries, uploads chunks sequentially with retry (3 attempts, exponential backoff). An HTTP 400 `Session Closed` after an earlier attempt lost its answer means the file most likely landed, so the upload goes on to step 4 and lets the server's hash check decide; if upload-complete then does not confirm, the upload is reported as failed. A `Session Closed` with no earlier lost answer fails at once, without the retries, since the closed session takes no more uploads.
4. **Complete Upload** (90-100%): POST `/upload-complete` with the ticket number or standalone user notes. A dropped connection or timeout is retried twice (1 s, 2 s backoff); the server gives the same answer when asked again. The upload counts as done only when the server confirms it and its hash matches (`hash_match` not false): without that the file was never hash-checked and its notes were not stored, so it is reported as failed.

For ticket attachments only, pass `support_submission` when requesting an upload.
An already verified chunk counts as complete. The open confirmation retains the
original file paths and digests of retryable failures only. Retry checks each file
again and never rotates the active log or recreates the ticket. Dismissal forgets
the retry list. Standalone uploads remain separate on both servers.

On mobile all four calls are signed by the installation under the `debug.upload` permission and
carry no key. One operation ID covers each logical action and its retries. The file upload is a
frozen two part body (`upload_token`, then `debug_file`): the file is read into memory, must
still have the SHA-256 that was declared at `request-upload`, and is otherwise not sent. The
proof covers a manifest of the route, session, token, field name, size and file digest. The
upload address must be this server's own `/upload/?session_id=` route. A report belongs to
the server revision that was selected when it started, and every upload session to the revision
it was opened under: after a server change nothing more is sent for them, neither a token nor a
later file nor an upload-complete. A signed refusal
(401, 403, 409 or 429) is final and shows a fixed sentence, because a typed refusal has no prose.
A `403 proof_invalid` or a 409 reads "The server did not accept this request.", since the server
uses that reason for content it will not take and verifying again cannot help. A 429 asks to try
again later. Only another 401 or 403 asks the driver to verify the app again.

In the browser build every one of the four calls carries the app's API key as `key` (a JSON body field, a form field on
the multipart upload), the same key the wardrive API takes. `request-upload` answers with an
`upload_token` for that session; the app sends it back as a form field with the file and in the
`upload-complete` body. Each piece of a split file opens its own session, so each has its own
token. The key and the token never go in an address and are never written to the debug log. An
HTTP 401 means the server refused the key or the token: the app shows the server's `message` as it
is, does not retry, and skips the remaining pieces and files. Contract:
`MeshMapper_Server/docs/APP_API.md`, appendix A.

- **Accessible via**: Settings → About & Support
- **Files**: `lib/services/debug_file_logger.dart`, `lib/services/debug_submit_service.dart`

### Audio Service

Sound notifications for TX pings and RX observations, configurable on/off.

- **Sounds**: `assets/transmitted_packet.mp3` (TX/Discovery sent), `assets/received_packet.mp3` (repeater echo/RX received)
- **Storage**: Hive box `audio_preferences` with key `sound_enabled`
- **Audio focus**: Android uses transient focus with ducking (Android Auto compatible). iOS uses ambient category (plays alongside other audio).
- **Resilience**: 3-second timeout protection prevents indefinite hangs from audio session corruption. On timeout, resets session and reloads assets.
- **iOS background sounds**: `SoundNotificationService` routes TX, RX and disconnect sounds through standard local notifications whenever the app is not resumed. Bundled WAV files preserve the existing sounds. Each type reuses its own ID (891 disconnect, 892 TX, 893 RX), replacing earlier notifications of that type. Silent mode, Focus and notification settings control delivery and sound; no critical alerts or background media playback are used. The master and per-sound toggles gate playback. Enabling sounds requests notification permission, including at startup for existing enabled preferences. Foreground and Android audio playback remain unchanged. Disconnect automatic-mode and stale-alert gates remain in the provider. The app must still execute each event callback before the system can deliver a notification; system notification throttling can limit rapid RX sounds.
- **File**: `lib/services/audio_service.dart`

### Session Heartbeat

The mobile session clock starts with a successful live admission. Only a
successful current batch or heartbeat can move it forward. Each signed
heartbeat includes `action=heartbeat`, `heartbeat=true` and the current fix.
A standalone refill, credential renewal, evidence check or network event
cannot refresh the drive.

`DriveDeadline` uses the trusted HTTP Date and the session's `expires_at`.
The elapsed anchor is the original request start, charging the whole round
trip and rounding the server's second conservatively. Darwin uses
`CLOCK_MONOTONIC_RAW` and Android uses `CLOCK_BOOTTIME`. Both include sleep.
No wall-clock comparison or persisted anchor grants transmission permission.
An unavailable or regressing clock needs fresh confirmation. A duplicate or
older expiry cannot move the deadline.

The server stamps Date when the request arrives and grants 300 seconds from
the second in which it handles the request, so `expires_at` minus Date can
read 301 or more when a second boundary falls in between. Both instants lie
inside the round trip the phone measured. `DriveDeadline.confirm` therefore
accepts an excess of one second for every whole second of that round trip,
plus one, and counts it as 300 from the send time, which is never later
than the real grant. A larger excess, a difference below one second and an
unreadable Date are refused as before.

- Schedule the next heartbeat about one minute before expiry. Enforce the
  30-second spacing floor, one in-flight request, the six-per-minute circuit
  breaker and the shared `wardriveBackoff` hold. Upload success can postpone
  heartbeats indefinitely. The browser retains its legacy heartbeat schedule.
- At five minutes without accepted activity, or on loss of permission for the running mode, show
  **Listening only**. Keep the companion, receive processing, existing echo
  windows, requested mode and unsent observations. Do not start mapping radio
  commands. A current RX grant without a flood slot still permits Discovery
  and Trace, as does intentional Offline Mode. When flood actions are hidden,
  Discovery fills the action row unless it shares the compact row with Trace.
  Both modes also record incoming traffic.
- Refresh status on wake. Recheck capacity while driving or use Retry while
  idle. A temporarily unavailable admission keeps the queue. After 30 minutes
  from the same activity require admission before submitting further data.
  Expiry alone creates no offline file. A stationary revoke remains final.
- `_recoverExpiredLiveSession` serializes replacement with the group handoff,
  waits for the TX window and rechecks the connection, installation authority,
  zone and full radio identity before installing settings. Respect Stop, the
  current mode, the new slot decision and the tag supply. Superseded replies
  cannot close or restart a newer drive. A replacement stays receive-only
  until the radio configuration for that generation succeeds. A heartbeat
  cannot satisfy that condition. A current session's terminal refusal takes
  precedence over the order in which activity replies arrived.
- `RadioPermit` follows each mapping command through asynchronous waits and
  enforces its original deadline even across a newer heartbeat. The companion
  command gate requires it for raw mapping packets, channel, discovery, trace and scope writes.
  BLE checks it again at platform dispatch, after the plugin's invocation
  and GATT locks. Keep the forwarding adapter aligned with the pinned
  platform interface on an upgrade. Stream transports check at dispatch
  and Android USB checks elapsed realtime in the native executor. Stop
  immediately cancels outstanding automatic sends and prevents a reconnect
  restore, while a submitted command can finish listening. Contact
  restoration and reception remain available.

A stream transport that is no longer connected refuses a mapping command
under a permit with `TransmissionPaused` before `writeRawBytes`: nothing was
handed to the link, so the ping is certainly not sent and no `None`
observation is recorded. Only a write that started can leave its outcome
open.

Live sends go through the signed transport. Mobile network operations
remain closed without it. Exercise the independent timers and queue with
`app_transmit_deadline_test.dart`, `app_grant_coordinator_test.dart`,
`api_service_heartbeat_test.dart`, `api_service_session_recovery_test.dart`
and `api_service_rate_limit_test.dart`.

### External Antenna Flag

Two-flag system ensuring users explicitly declare their antenna configuration before wardriving.

- **`externalAntenna`** (bool): Whether an external antenna is connected
- **`externalAntennaSet`** (bool): Whether the user has explicitly configured this preference
- **Enforcement**: UI requires user to set this before first ping (`PingValidation.externalAntennaRequired`). Cannot be skipped.
- **API integration**: `external_antenna` field included in every TX/RX/DISC API payload
- **Persistence**: Stored per-device, restored on reconnect with same device, reset on reconnect failure

### Persistent Power Override

User-selected TX power overrides are saved per device and restored automatically on reconnect.

- **Storage**: Hive box key `device_power_overrides`, mapping a device name to `{powerLevel, txPower}`
- **Restore**: On reconnect, a saved override for the device replaces the power values from the device catalog
- **Reset**: "Reset to Auto" clears the saved override and restores the catalog values for the device model
- **Visual indicator**: `powerRestoredFromDevice` shows when power was restored from a saved override
- **Important**: This only changes what the app *reports* to the API. The app never sends TX power commands to the radio.

### Wake Lock Service

Keeps the screen on during auto-ping to prevent device sleep during wardriving sessions.

- **Enable**: Called when auto-ping starts
- **Disable**: Called when auto-ping stops or on disconnect
- **Package**: `wakelock_plus`
- **Platform**: Android and iOS only (Web N/A — always requires active tab)
- **File**: `lib/services/wakelock_service.dart`

### MyMeshMapper Account + Companion Linking

Signs the user in to their portal account and offers to bind each connected
radio's Ed25519 pubkey to it, so their wardriving counts toward that account.
**Linking is strictly non-fatal — no failure may surface as an error or affect
a connection.** Mobile only (`!kIsWeb`). Server contract:
`MeshMapper_Server/docs/SPEC-app-portal-link.md`.

- **Sign-in**: system-browser PKCE (S256 only). `PkcePair` (`lib/utils/pkce.dart`)
  mints a 43-char verifier + challenge + independent `state`; the app opens
  `portal.php?app_authorize=1&…` with `LaunchMode.externalApplication` (an in-app
  WebView would see the user's password) and the portal deep-links back
  `meshmapper-auth://callback?code=…&state=…`. The exchange answers with the
  identity but NOT the linked pubkeys, so it is followed by one `me` call:
  without it the Settings account page lists no companions and no overview
  until the next radio connect happens to refresh it. That call runs AFTER
  `onSignInComplete`, so a device list that fails never colours the sign-in.
- **Scheme**: `meshmapper-auth` (host `callback`), registered in
  `ios/Runner/Info.plist` `CFBundleURLTypes` and the `MainActivity`
  VIEW/BROWSABLE intent-filter. Deliberately NOT the bare `meshmapper` scheme —
  that is a paste-only clipboard format (`docs/CUSTOM_API_ENDPOINT.md`,
  `meshmapper://custom-api?…`) and registering it would hijack those links.
- **Token**: 64-hex bearer in `flutter_secure_storage`
  (`SecureTokenStore`, keys `portal_app_token` / `portal_pending_pkce`;
  iOS `first_unlock_this_device`, Android EncryptedSharedPreferences in
  `MeshMapperSecure`). Reads NEVER throw — a restored Android backup carries
  ciphertext without the Keystore key, so the store wipes itself and reports
  signed-out. The secure-prefs file is excluded from backup in
  `res/xml/backup_rules.xml` and `res/xml/data_extraction_rules.xml`.
- **The PKCE pair is PERSISTED**, not held in memory: iOS routinely kills the
  backgrounded app while the user types their password in Safari. 10-minute TTL,
  burned after one exchange attempt, and the `code` is deduped because
  `app_links` 6.x delivers the cold-start URI on both `getInitialLink()` and
  `uriLinkStream`. That dedupe is a **claim/release pair**: `Set.add` is the
  atomic test-and-set at the guard (it must sit ahead of the first `await`), and
  the claim is released again on every path that declines to exchange — no
  pending pair, expired pair, state mismatch — so the genuine callback carrying
  that same code is never locked out. Startup also checks the latest link in
  case it arrived before subscription. For a matching sign-in callback the app
  waits for the foreground, then exchanges the code once on a fresh connection.
  An invalid saved bearer can expire during this flow. Its cleanup finishes
  before saving the new token. Only explicit logout cancels the pending login.
- **An `error=` callback is honoured only when it answers a live attempt**: a
  pending pair must exist and its `state` must match, and the code is allowlisted
  (`^[a-z_]{1,32}$`, anything else collapses to `denied`). A deep link is
  unauthenticated — any app on the device can fire
  `meshmapper-auth://callback?error=x`, which would otherwise destroy a
  legitimate in-flight pair and push an arbitrary string into the UI.
- **A failed sign-in is reported by `MainScaffold`, not by the call site**: the
  browser round trip outlives the Settings tap that started it, so
  `onSignInComplete` lands with no live caller left to answer. The provider
  parks the sanitized code in `portalSignInError`; the scaffold drains it on the
  next frame, maps it to user-facing copy and calls `clearPortalSignInError()`.
  A network failure during exchange also leaves retry guidance on the Account
  page until the next attempt.
  Only failures attributable to an attempt THIS app started get that far — an
  unsolicited callback (no pending pair, state mismatch) still returns silently
  by design, for the same reason the `error=` rule above exists.
- **Linking**: `requestNonce(pubkey)` → the app validates the answer is exactly
  64 hex / 32 bytes → `MeshCoreConnection.sign()` has the radio Ed25519-sign the
  **raw 32 bytes** → `linkDevice(pubkey, nonce, signature, label)` binds it. A
  key held by a placeholder group (a region admin's grouping from before
  accounts existed) is adopted by the server on this lane exactly as in the
  browser: every radio in the group moves to the account and the answer
  carries `adopted: N` (this radio included), which the success toast reports
  when N is above 1. An OLD server still answers `adoption_required` instead;
  that dialog explains the group and says to link this same radio from the
  portal's Link a companion button, which is what triggers adoption there.
- **The sign write gate**: `CMD_SIGN_DATA` is acked by a bare `OK (0x00)`, and so
  are `setFloodScope`, `setChannel`, `setPathHashMode`, `setAdvertName` and
  `setTxPower`. Every outbound frame in `connection.dart` therefore funnels
  through one private `_write(bytes, {isSignFrame})`, which queues non-sign
  frames behind `_signGate` for the few hundred ms a sign takes. `getChannel()`
  used to bypass `_sendToRadio` with a direct `_transport.write` — it now goes
  through the gate too. `disconnect()` and
  `dispose()` all call `_abortPendingSign()`, and the provider's user-initiated
  `disconnect()` calls the public `abortPendingSign()` **first**, before any
  teardown write, so a live sign can never park the advert-name/path-hash
  restore behind its timeout.
- **When the prompt appears**: pure `decideLinkFlow()`
  (`lib/services/link_decision.dart`) — signed in, online,
  not auto-pinging, not auto-reconnecting, a pubkey exists, not declined, not
  already linked, firmware can sign, and not already asked **this app session**
  (per pubkey, so a BLE flap mid-drive cannot re-ask). Time-dependent backoff
  and the 5-attempt cap live in `AppStateProvider` just before that call; the
  dialog additionally gates on `isConnected`, since a pending prompt survives a
  disconnect but the handshake needs a radio to sign. `isPortalLoggedIn` means
  the app holds a token. Settings requests a throttled profile refresh on entry.
  `portalAccount` exposes only the identity confirmed for this session by the
  token exchange or `me`. A cached name alone cannot identify the user.
- **Two strikes before a radio is written off**: an `unsupported` SignException
  bumps an in-memory strike and is persisted to `portal_sign_unsupported_devices`
  only on the SECOND one, because a stats/battery poller ERR already in flight
  when the sign starts is misattributed as `unsupported`. A server
  `bad_signature` has its own dedicated 2-strike counter (the generic attempt
  counter also holds nonce and network failures, so it cannot stand in). A local
  sign that succeeds clears the unsupported strike; a `LinkSuccess` clears BOTH
  counters and the persisted verdict.
- **A 429 is terminal and always carries `Retry-After`**: the portal's buckets
  slide and a blocked request does NOT reset the count, it re-arms a FRESH
  penalty (`me` is 12/hour with a 600s penalty, so a user who keeps tapping
  extends their own lockout). `_postWithToken` parses the header (delta-seconds,
  clamped to 1 hour, `PortalApi.defaultRetryAfter` = 5 min when it is missing or
  unparseable) into a per-route block, readable as `rateLimitBackoff(route)` and
  `linkLaneBackoff` (the longer of nonce/link). Three consumers:
  `refreshMe(force: true)` skips the LOCAL hourly throttle but NEVER a server
  block, and the Settings refresh button says how long to wait instead of
  claiming a refresh that never happened; `logout` does not retry into a 429
  and accepts the orphaned server token; `_recordLinkFailure` takes the longer
  of its own 30s..8m ladder and the server's value. A 429 is never a sign-out:
  401 + `token_invalid` stays the only signed-out signal.
- **Account page overview**: `me` also answers `overview: {points, weekly, grid,
  awards:[{name, description}]}`, the portal Overview tab's numbers. Each
  linked radio keeps its own points (`pubkeys[].points`); the overview is the
  server's sum of them plus any credit tied to no radio, and grid squares are a
  union, not a sum. The app never adds up the per-companion points itself. The
  block is absent on a server that predates it; the app reads that as unknown (`PortalOverview`
  null) and hides the Overview card rather than show zeros. The Account page
  lists every linked companion from `portalCompanions` (name, else label, else
  "Companion"; the key; a points pill above zero), runs the throttled `refreshMe`
  when opened, and forces one after a successful link so the totals catch up.
  `AppStateProvider.refreshPortalAccount` returns true only when the portal
  answered and the cache was replaced, so the app bar refresh says "Account
  refreshed" on true and "Could not refresh right now" otherwise, with the
  rate-limit toast still taking precedence. Widgets:
  `lib/screens/settings/account_overview_widgets.dart`.
- **Persistence** (Hive `user_preferences`): `portal_account_info`,
  `portal_linked_pubkeys` (UPPER hex), `portal_companions` (the same radios with
  label, name and points), `portal_overview`, `portal_link_declined_devices`,
  `portal_sign_unsupported_devices`. Sign-out clears the first four and keeps the
  last two, which are device preferences, not account data. On the first launch
  after the update only `portal_linked_pubkeys` exists; the load falls back to
  it and the next `me` fills the rest.
- **Logging**: everything is `[ACCOUNT]`, routed through a redactor that strips
  any live token / verifier / state / code, and `DebugFileLogger.scrubSecrets()`
  strips credential shapes from every line written to a log FILE (debug logging
  is on in release builds and those files ship with bug reports). Public keys
  appear as an 8-char prefix only.
- **Files**: `lib/utils/pkce.dart`, `lib/services/portal_token_store.dart`,
  `lib/services/portal_account_service.dart`, `lib/services/link_decision.dart`,
  `lib/services/meshcore/connection.dart` (`sign()`, `_write()`),
  `lib/providers/app_state_provider.dart`, `lib/screens/main_scaffold.dart`,
  `lib/screens/settings/account_settings_page.dart`.

### Repeater Administrators

The Alpha map bar keeps Start and Stop in the centre. Trace and Admin open
a shared picker. Trace accepts a hex ID at the configured Trace width. Changing
a running target updates the next scheduled attempt without resetting the
timer or distance check. The tracker retains the original target for each
in-flight reply. Admin requires the selected repeater's full key. Recent
selection is held in memory and filtered against the loaded list.

A connected user picks a repeater (Admin in Alpha, the legacy Trace row's Manage button, the repeater detail sheet,
or My Repeaters in Settings > MeshMapper Account), opens the Manage sheet and logs in with the
repeater's admin or guest password over the mesh. Either login can fetch the repeater's
neighbour table a page per tap and upload it without a MeshMapper claim. Only an admin login
can claim the repeater on MeshMapper: the app proves admin with the login reply's admin flag,
then a `GET_ACCESS_LIST`
binary request that a guest never gets answered. The user can also see and reset the route the
radio learned. Everything is a request with a pushed response. **Never:**
a CLI command (its reply is a direct message), a read of the radio's message queue
(`CMD_SYNC_NEXT_MESSAGE` stays unsent, `MSG_WAITING` unhandled), or an export of the radio's
private key. Server contract: `MeshMapper_Server/docs/APP_API.md`.
**Server first:** an old server answers the `/repeater` leg with 400 `invalid_request`, which
the app shows as "This region does not support claiming yet."

- **The mesh conversation** (`lib/services/repeater_admin/repeater_admin_session.dart`,
  `RepeaterAdminSession`, a `ChangeNotifier` the sheet listens to, depends on
  `MeshCoreConnection` only). Step 1 makes sure the radio has the repeater as a contact
  (`getContacts`, then `addContact` as a flood repeater with the MeshMapper name and position
  only when absent, because an add wipes a learned route; the contact list is read in full
  once per BLE connection and cached on the `MeshCoreConnection`, and every later
  `getContacts` sends the firmware's `since` filter (the newest `lastmod` from the
  END_OF_CONTACTS frame) and merges what changed, so the 52 KB stream happens once, not per
  login; the read times out on 5 s of silence (120 s overall), never a fixed total, because
  a 350-contact list takes about 21 s and a fixed 20 s timeout cut it off on every try, and that
  timeout reads "Your radio didn't finish sending its contact list", never the password
  sentence; a learned route bumps `lastmod` so it syncs, `resetPath` does not so the cached
  record is patched, `addContact` inserts its record, and the cache dies with the connection
  object (auto-reconnect builds a new one); `ERR 3` there is "Your radio's
  contact list is full."). Step 2 logs in (`login`, `CMD_SEND_LOGIN` with the raw UTF-8
  password, no NUL; the firmware terminates the frame). The 14-byte `LOGIN_SUCCESS` carries
  an explicit admin flag, the ACL perms byte and the firmware level. **Firmware floor, no
  legacy support:** companion `FIRMWARE_VER_CODE >= 7` is required (the capability code
  introduced with MeshCore v1.9.0). It comes from byte 1 of `RESP_CODE_DEVICE_INFO`, already
  parsed as `DeviceQueryResponse.protocolVersion` and exposed by the provider as
  `companionFirmwareVersionCode`. Both Manage gates use `companionSupportsRepeaterAdmin`;
  unknown or lower codes disable Manage with "Update companion firmware to use Manage".
  The display version string is not a capability check, so forks can use their own release
  numbering. Repeater firmware v1.9.0 or newer is
  required and detected at login (that release added `GET_ACCESS_LIST`, `GET_NEIGHBOURS` and
  the firmware-level byte; an older repeater's 12-byte reply has no such byte, the companion
  forwards the cipher's zero pad in its place, so a level of 0 stops the session with "This
  repeater seems to be running firmware older than v1.9.0. Manage needs repeater firmware
  v1.9.0 or newer." and sends it nothing further). A shorter `LOGIN_SUCCESS` is a protocol
  error, not a state. **A wrong password gets no reply from the repeater** (firmware `handleLoginReq` returns without answering), so it
  presents as the login timeout "No reply from the repeater. Check the password and try
  again." Step 3 proves admin: `sendBinaryRequest` with `[0x05, 0, 0]`; the reply's entries
  are read for the count and discarded (never shown, uploaded or logged); silence within the
  timeout refuses the claim with "The repeater did not confirm admin access." Step 4 renders
  the contact's `out_path` as hops at the width its `out_path_len` byte encodes (the packet
  path_len encoding: top two bits hash size less one, low six the hop count; it is NOT a byte
  count, so 0x81 is one 3-byte hop; `ContactRecord.routeHopBytes`) (names resolved by unique
  prefix against the zone list, else hex; `0xFF` is "Flood (no route learned yet)"; a zero hop
  count, 0x80 on a 3-byte mesh, is "Direct (no hops)", a LEARNED route the radio sends along
  with an empty path, which is what a repeater in range answers with),
  re-read on every `PATH_UPDATED` push, and `resetPath` floods the next send. The route line sits
  under the header at all times (hop hashes only, a Details dialog lists the hops by name), with
  Reset route beside it once the contact has been read and until a login succeeds: the
  radio sends the login DIRECT along a learned route and never falls back to flood, so a
  stale route is silent exactly like a wrong password, and the timeout sentence names the
  route when one is learned. After 3 unanswered logins in a row along a learned route the
  session resets the route itself (`kLoginTimeoutsBeforeRouteReset`, the official client's
  habit) and says so; it never resends, the next tap floods. Any login reply, a manual reset
  or a flood-route timeout clears the count. Once logged in the route cannot change for the session, so it
  shows as a read-only fact row under the header. Step 5 reads
  the neighbour table one page per tap: `[0x06][0][10][offset:u16][0][8][random:4]`, ten
  entries per page at an 8-byte prefix, newest first. A binary reply's body starts at its
  first field (`[total:u16][returned:u16]`, or the first 7-byte ACL entry): the repeater
  prefixes every reply with its 4-byte timestamp, but the companion lifts that into the push
  frame's tag and `sendBinaryRequest` drops it, so the parsers must NOT skip one (they did,
  and every entry landed 4 bytes late: prefixes ending in three zero bytes, perms bytes out
  of the middle of a key). "Fetch neighbours" is the first page,
  "Load more" is the next (`hasMoreNeighbours` is false once the table is complete, a page
  comes back empty, or the 30-page brake trips); nothing pages on its own, and Upload sends
  the pages held with the repeater's own `total` beside them. SNR is the firmware's
  `int8 / 4` dB. Timeouts are the radio's `est_timeout_ms` from
  the `SENT` reply plus 5 s, clamped to [8 s, 60 s]. Commands never overlap: the companion
  keeps one pending request and a login clears it. The noise floor and battery pollers skip
  their tick while an admin command holds the link: a 350-contact stream is 52 KB through the
  companion's BLE queue, and both times a poll landed inside one the radio dropped the link.
- **Connection layer** (`lib/services/meshcore/connection.dart`): `getContacts`,
  `addContact`, `login`, `sendBinaryRequest`, `resetPath`, `pathUpdatedStream`, each a
  completer plus timeout in the `sign()` style, one at a time (`StateError` otherwise),
  all through `_write` so the sign gate still parks them. `SENT` is parsed for its tag and
  estimate. `ERR` completes them with `RadioErrorException(code)`; `abortPendingAdmin()`
  completes them with `RadioAbortedException` and is called from `disconnect()`,
  `dispose()` and the provider's disconnect, the
  `abortPendingSign` pattern. The login frame is logged by length only, and
  `DebugFileLogger.scrubSecrets` redacts any `password=` shape as a backstop.
  An ERR frame carries no correlation, so it is claimed for the admin lane only when no
  poller or query completer is pending (stats, channel info, device query, export contact,
  get time). Holding the pollers is not enough to make that rule hold, because `_pollsHeld`
  only stops ticks that START after the slot is claimed: a `getNoiseFloor()` already awaiting
  its answer keeps the stats completer set for up to 5 s, and its ERR would be eaten there
  while the admin command timed out still holding the slot. Every admin command therefore
  calls `_drainPollsForAdminCommand` before its frame is written, waiting out any stats or
  battery request already on the wire (each bounded by the poll's own timeout, and their
  errors stay with the poll). That drain also keeps a poll reply out of the 52 KB contact
  stream, the collision the poll hold was added for. The claim is atomic against a poll
  starting, because both the poll's guards and `getStats`' claim of its settle slot are
  synchronous. `getStats` clears its own completer on its own timeout, or a request the radio
  never answered would keep the stats poll reading as pending for the life of the connection
  and go on deciding where every ERR went.
  A command that times out with its bare `OK` still owed keeps the slot and waits for the late
  reply, bounded by a 10 s `lateResponseBackstop`: when it fires, the slot is released and the
  late state cleared. It arms nothing on the way out, because an `OK` carries no correlation
  and the lane cannot tell the owed one from the next command's real one, so ignoring "the next
  OK" would cascade. At worst a late `OK` completes the following command early. Without the
  backstop the slot stayed owned until the sheet closed: every later tap refused and both
  pollers held.
- **Modules** (`repeater_admin_module.dart`): `RepeaterAdminModule { name, needsAdmin,
  run(session) }` produces one payload for one server action. `ClaimModule` needs admin,
  runs the ACL proof and returns `{login, acl, perms, fw_level}`; `NeighboursModule` allows
  admin or guest access and returns
  `{fetched_at, total, entries}` for the pages the user loaded, capped at 300, with `total`
  the repeater's own count so the server knows the table may be partial. Each page
  has its own fetch time. The session expresses all ages relative to the latest page
  timestamp so `fetched_at - heard_secs_ago` survives Load more and upload retries.
  A later module is one class here and one
  server action.
- **API** (`repeater_admin_api.dart`, `RepeaterAdminApi`): `claim`, `unclaim`, `mine`,
  `neighbours`, all `POST /wardrive-api.php/repeater` with `session_id`, `action`,
  `app_ver`. The mobile app signs each action under its own permission
  (`repeater.mine`, `repeater.neighbours`, `repeater.claim`, `repeater.unclaim`) and sends no
  key; a typed refusal maps to `verification`, the generic `proof_invalid` to `invalid` (the server uses it for a table it will not take, so verifying again is not suggested), a delay to `rateLimited`. The browser build adds `key`. **The body never carries a top-level `data`, `public_key`, `heartbeat`, `lat`,
  `lng` or `lon`** (the old router keys on them; asserted in `_post`). Every body carries a top-level `radio_freq` (the full configuration tag) when the radio reported
  one, so a claim and a neighbour table are tied to the preset they were made on. Refusals map to
  `RepeaterAdminFailureKind` with one sentence each (`userMessage`); a 429 carries
  `Retry-After`; `sessionExpired` is reported, never acted on (the sheet never touches the
  connection). Offline Mode or no session refuses claim, unclaim and upload locally.
- **Provider**: one live session at most (`openRepeaterAdminSession` /
  `closeRepeaterAdminSession`). While open, `sendPing` and `toggleAutoPing` refuse and every
  ping button is disabled (`isRepeaterAdminActive` in the controls deps); every exit path
  (sheet close, error, disconnect in both flows, the auto-reconnect teardown, dispose) closes
  the session (Rule 7). A
  session may open only when `repeaterAdminBlockReason` is null (connected, no mode running,
  no ping in flight, no other session; `manageBlockReason` in `manage_target.dart`, shared
  by every entry point so the surfaces give the same answer). Claims are cached in Hive
  (`user_preferences`, key `repeater_claims`, a JSON map keyed by companion pubkey) and
  reconciled from the server's `mine` action after every connect (non-fatal, skipped on an
  old server). A successful claim awaits a fresh `mine` response instead of creating a
  local row with the phone's zone. If that refresh fails, the existing cache is kept.
  Passwords go through `SecureTokenStore` under `repeater_admin_pw_<HEX>`,
  are sent to the repeater over the mesh, but are never logged or sent to the MeshMapper
  server. Only a login that PROVED admin is persisted (`shouldRememberAdminPassword` in
  `repeater_admin_sheet.dart`: `remember && state == RepeaterAdminState.admin`). A guest
  login is a login too, and the Remember switch defaults on whenever an admin password is
  already stored, so persisting on any login let a guest password overwrite the remembered
  admin one; a guest login now writes nothing and deletes nothing, and Forget password stays
  the only way to clear a stored password. Nothing here bumps `mapRevision`.
- **Entry points**: the Trace row is three pieces, `[list + ID]` (one neutral group), `[Trace]`
  and `[Manage]` (each its own tinted box); Manage needs
  the full key, so a picked repeater carries it and a typed ID counts only when it prefixes
  exactly one loaded repeater (`resolveManageTarget`), else the tooltip reads "Choose from
  the list". The compact (landscape) controls are unchanged. The detail sheet gets an
  Administrators row and a Manage button (disabled with the block reason while it cannot
  open). A repeater's neighbours appear ONLY in the Manage sheet, at the moment they are
  fetched off the radio for upload. The detail sheet used to echo the server's own
  `proven_neighbours` back as a "Proven neighbours (via app)" list; that was both unwanted
  and dead, since the parser read `hex`/`prefix` and the server has always sent `key`, so
  every row failed to parse and the section never rendered. The app ignores the field.
  My Repeaters shows claims from radios linked to the confirmed portal account.
  While disconnected it combines only those radios' cached results.
  Signing out preserves the radio cache. A row opens the sheet when a radio is
  connected. Labels prefer the server's nonempty `group_code` (such as BALTIC), otherwise
  `iata`. Both fields persist in the JSON claim cache; older rows without `group_code`
  retain their IATA label until a successful refresh supplies a group.
- **Repeater list fields**: `Repeater.admins` (display names; an old list has none). The
  server also sends `proven_neighbours`, which the app does not read.
- **Admin-entered site details** (`hardware`, `antenna`, `heightMeters`, `power`,
  `powerSource`, `siteNotes`) and the preset the repeater is heard on (`presetCurrent`,
  the server's three-slot `freq,bw,sf` tag, not the app's own four-slot radio tag). Free
  text the server does not validate, so a blank reads as absent and a non-string is
  ignored rather than stringified. Null on most repeaters and on any older server, which
  is the expected state and is never logged. The detail sheet renders each as its own row
  only when set, with the antenna and its height on one row and the power and its source
  on another, and the height following the imperial preference. Three getters do the
  tidying the server does not: `displayPower` normalises a hand-typed column where `0.3`,
  `0.3w` and `1.0W` are all real stored values, `displayPowerSource` cases `solar`/`poe`/
  `mains`, and `displayPreset` renders the tag as `910.525 MHz · 62.5 kHz · SF7`, falling
  back to the raw string when it is not three numeric slots. Covered by
  `test/models/repeater_site_details_test.dart`.
- **Scopes** (`Repeater.scopes`, `RepeaterScope` in `lib/models/repeater_scope.dart`): the
  list's `scopes` array, one entry per scope name with when each source last confirmed it
  (seen forwarding, reported to an observer, uploaded by a wardriver's app), plus the four
  `default_scope*` fields read together. All optional: an older server sends none and the
  row is left out. The detail sheet's Scopes row (`RepeaterScopeChips`,
  `lib/widgets/repeater_scope_chips.dart`) shows one chip per scope, ordered by the pure
  `repeaterScopeChips` (the default first with a gold star, then more sources, then name),
  folded after 4 behind "+N more". Tapping a chip shows its sources. The row also shows
  the age of `scopes_checked_at`, even for an empty reply. `*` means no
  scope set and reads "Not set", never "all". A default state of `unknown` shows a starred
  `?`. Ported from the web popup's chip strip so both answer alike. The web's "never
  replied" row is left out: the list carries no probe counts. Display only, no
  `mapRevision` bump. Covered by `test/models/repeater_scopes_test.dart`.
- **The detail sheet's facts card scrolls inside a cap** (`_repeaterCardMaxHeightFraction`,
  32% of screen height) so a fully populated repeater cannot grow the sheet past its normal
  opening height and scroll the close button away. Its ID chip is drawn by the map's own
  painter (`_RepeaterChip` over `paintRepeaterChip`), scaled to the header by
  `_sheetChipBoxHeight`, so the chip and the marker that was tapped can never drift apart.
- Logged under `[RADMIN]` (session, modules, API, sheet, provider) and `[CONN]` (frames).

### Repeater Markers

A repeater marker's large area is NEUTRAL and its state rides the edge. That is
the one rule the whole design rests on, and it is not a preference: the old
state-coloured fills were darker siblings of the coverage colours drawn
underneath them (OKLab dE 6.2 for `new` against the no-coverage red, 7.6 for
`stale` against the dead-zone grey), so every marker competed with the data it
sat on. The constant body is dE 25.7 from the nearest coverage colour.

- **Single repeater**: a `#22303A` body in every state and every colour-vision
  palette, an 8 px state-coloured bar down the left clipped to the rounded
  rect, a 1.5 px state line just outside the body and a 1 px `#0d1114`
  hairline outside that. The body is inset 2.5 px (1.5 + 1) so the edge is
  added INWARD and the footprint is unchanged. Width follows the id length
  (`<= 2` chars: 24, else `10 + len * 7`, plus 8 for the bar), and the label is
  centred in the space RIGHT of the bar, not in the whole box. A newly
  discovered repeater is taller (28 vs 24), with a larger label and a wider
  glow. Corners use one radius for every id length and state
  (`RepeaterMarkerStyle.chipCornerRadius`, 8 px; see Uniform Repeater Corners).
- **Group marker**: a `#22303A` disc of radius 19 with the count across it, a
  2.5 px ring at radius 17.75 in the DOMINANT state's colour, a 1 px hairline
  at 19.5, and one uniform 2.6 px dot per state PRESENT, pitch 4.2, centred at
  `cy + 9.5`. The dots say WHICH states are in the cluster and the ring says
  which one DOMINATES: two different facts, which is why both are drawn.
  Sizing the dots by share instead was considered and rejected. It stays a
  circle rather than a pill because hex ids like `41`, `CC` and `FD` are real,
  so a pill reading `23` would be ambiguous with a single repeater.
- **Five states**, `RepeaterMarkerStatus` in
  `lib/utils/repeater_marker_style.dart`. Declaration order is load-bearing
  twice: it is the dot-row order and the tie-break order for the dominant
  state. `wireKey` keeps the names already baked into image ids and GeoJSON
  properties (`dead` for stale, `dup` for excluded).
  Priority for a single repeater is `dup > dead > new > backbone > active`.
  One registry, one lookup: a status with no entry draws in the active colour
  and logs a single `[MAP]` warning, because a silent wrong colour is worse
  than a loud one.
- **Three measured constraints that must not be optimised away.** The state
  colour never goes in the fill (above). The label ink is DERIVED from the body
  by `RepeaterMarkerStyle.labelInkFor` at the 0.179129 luminance threshold
  where white and black contrast equally, never hardcoded, so a future palette
  cannot ship an unreadable label. Backbone gold `#E8B923` stays light: it is
  the same hue as the brown it replaced and only reads as gold above roughly
  L* 75, so darkening it for a dark theme turns it back into brown.
- **Cluster aggregation.** Clustering happens natively inside MapLibre, so
  there is no Dart-side view of a cluster's members. The source declares one
  `clusterProperties` running count per state, accumulated with `+` only (the
  operator both native bridges are exercised with); the badge layer picks its
  disc with nested binary `case` expressions comparing each count to the
  maximum (plurality, ties to the earlier status). Binary cases avoid the iOS
  MLN_IF icon-image parsing crash; maximum comparisons avoid its BETWEEN
  predicate folding. The native regression check in
  `test/native/check_repeater_expressions.py` exercises the production JSON
  against the pinned simulator SDK. The layer picks its dot strip with a `step`
  over a presence bitmask. This needed
  the MapLibre upgrade: `clusterProperties` was unimplemented on iOS and absent
  on Android before it.
- **Bitmaps.** Simplified (clustered) bakes 15 chip BODIES (5 states x 3 hop
  widths) and lets MapLibre place the hex as a shared-glyph label nudged right
  by half the bar; Detailed (un-clustered) bakes the label INTO the chip, one
  image per `(status, hop, hex)`, because an overlapping un-clustered chip can
  otherwise have its label detach onto a neighbour's box (the MapLibre symbol
  two-pass overlap bug). Badge discs are 5 images; presence-dot strips are
  baked lazily for the masks the states on screen can actually produce (a zone
  showing three states needs 8, not 32), read back off the pushed
  FeatureCollection so the registered set cannot drift from what the layer
  asks for. Both caches are cleared on style reload, because a native style
  teardown drops every registered image.
- **A Colour Vision change re-bakes every marker bitmap.** They are baked with
  whatever palette was active when the style loaded, so without this the
  repeater markers, cluster badges and coverage pins kept the old palette until
  the user happened to cycle the basemap.
- **Tapping a group: one press, one useful outcome.** One rule,
  `_resolveClusterTap`, shared by the direct tap and the GPS-marker
  fall-through so the two can never answer differently. The group's own
  geography decides, not the zoom level. `clusterExpansionZoom`
  (`lib/utils/cluster_spread.dart`) inverts `metersPerPixelAtZoom` to find the
  zoom at which the group's span finally exceeds MapLibre's merge radius, and
  the tap jumps STRAIGHT there instead of crawling two levels at a time. When
  no reachable zoom separates it, because the markers share a rooftop, the tap
  spreads it immediately at whatever zoom the user is on. Before this the rule
  was "zoom two levels, spread only at max zoom", which cost three or four
  presses and swallowed the ones at the end.
  - The answer is a WHOLE zoom level, because clustering is recomputed at
    integer zooms and the camera stops just short of 17, so the deepest
    clustering level a user can reach is 16. Judging the span at the fractional
    maximum instead promises a separation that never arrives, and the tap then
    zooms to the end and sits there.
  - The span is the bounding box diagonal, which can only over-state the widest
    pair, so the answer errs towards zooming and only tight clusters changed.
    Points under half a metre apart are one mast by definition; that floor also
    stops a pole, where the span and the scale are both floating-point noise,
    dividing one near-zero by another and claiming a spread of 900,000 px.
  - The merge radius is ONE constant, `_clusterRadiusPx`, read by the cluster
    source, by this rule, and by the spider grouping. A drift between them
    makes the rule describe a map that does not exist. MapLibre documents its
    own radius against tile width rather than screen pixels, so the model can
    still be off; `_zoomInOnCluster` therefore never zooms LESS than the old
    two-level step, and a tap that lands short simply recomputes from wherever
    the camera ended up. It also reports whether the camera had anywhere to go
    at all, so a tap at max zoom is never spent on a move nobody can see.
  - **A tap that routes here must not then fail to find what it hit.** The
    native tap dispatcher is more forgiving than an exact-point feature query,
    so the `point_count` lookup falls back to a `_clusterTapTolerancePx` box
    around the finger before giving up. Losing the count is not harmless: the
    resolver then falls back to a BFS group, which can be WIDER than the
    cluster actually tapped and so answers "zoom" where the real group would
    have answered "spread". That is what made one tight group of three spread
    on some taps and zoom on others.
  - Every cluster tap logs its count, group size, zoom, computed expansion zoom
    and the action taken under `[MAP]`, because "sometimes" is not a thing that
    can be reasoned about from the source.
- **Backbone comes from the server and is NEVER computed locally.** Scoring is
  whole-pool: every repeater in a region ranked by its share of the region's
  summed link counts, smallest set reaching 50% of the traffic. The app fetches
  a zone's repeaters, not a region's traffic, so a local score would disagree
  with the web for the same area, and no app-facing endpoint carries link data.
  `Repeater.backbone` and `backboneShare` are additive and **absent, not null**,
  in three ordinary cases: a server predating the fields, a region whose
  background job has not run, and a region too quiet to score. Absent means
  "not backbone", it is the expected state, and nothing is logged or surfaced.
  Gold REPLACES active and never stacks, so a stale or ambiguous repeater keeps
  its own colour even when the server marks it (`Repeater.isBackbone` folds the
  active requirement in). The values refresh on the order of hours, so they are
  never polled. The repeater detail sheet shows the share as a rounded percent
  when the server sent one.
- **Tests**: `test/utils/repeater_marker_style_test.dart` pins the derived ink,
  the dominant/presence resolvers against a small evaluator for the MapLibre
  expressions (the only way to check those agree without a device), the chip
  and badge geometry, and a guard that all five accents clear 3:1 on the body
  and differ from one another in every palette.
  `test/utils/repeater_marker_painter_test.dart` rasterises the real painters
  and probes pixels, because "the body is neutral and the state is on the edge"
  is a claim about pixels that no amount of clean analysis speaks to.
  `test/models/repeater_backbone_test.dart` covers the absent and present
  paths against a faked response.
- **Files**: `lib/utils/repeater_marker_style.dart` (geometry, registry,
  cluster expressions), `lib/utils/repeater_marker_painter.dart` (the drawing),
  `lib/widgets/map_widget.dart` (`_MapImages`, `_registerMapImages`,
  `_ensureRepeaterChipImages`, `_ensureRepeaterDotImages`,
  `_setupRepeaterClusterLayers`), `lib/utils/ping_colors.dart` (the five
  accents per colour-vision palette).

### Coverage Overlay (vector tiles)

The MeshMapper coverage layer is rendered from the coverage host's vector tiles
(`vector_tile.php`, z2–14, overzoom beyond) as a MapLibre source+layer pair. The host is
`AppStateProvider.coverageHostCode`: the zone's own site, or the group's site when the zone
belongs to a multi-region group (see Multi-region groups). The app is
vector-only — every region server must serve `vector_tile.php` (the legacy raster
`tiles.php` overlay was removed from the app 2026-06). Contract reference:
`MeshMapper_Server/docs/VECTOR_TILES.md`.

- **Styling is client-side**: each cell carries an integer status category `st`; colours
  come from `match` expressions built by `lib/utils/coverage_tile_palette.dart` (kept in
  sync with the server's `dev/cvd_palettes.php`, including all colour-vision palettes).
- **Dynamic Coverage** requires both `MESH_MAPPER_BUILD=alpha` and
  `DYNAMIC_COVERAGE=true`. The signed regional `app_coverage.php` read grant carries
  `dynamic_status`, `dynamic_square` and `dynamic_repeater`. While the overlay is active,
  it checks status at startup, on host change, on resume and every five minutes in the
  foreground. A new hourly revision invalidates both the overlay and post-upload patches.
  Their URLs include `dc=1&dcr=<revision>`. Server-disabled or unavailable status restores
  legacy styling. With the capability enabled, raw `st=2` and `st=5` show Direct contact
  unless the server sends `dc=1` for Connected. An unavailable graph leaves those cells
  direct. The signed details supply explanations and per-preset measurements. The phone
  never infers connectivity locally. Auto Skip, recorded results and points use raw data.
  When that host advertises `no_location_pings: true` in `dynamic_status`,
  signed `map_data` and `repeater_coverage` send `dc=1`
  and the overlay time filter so sightings stay out of the chart and connection lines.
  Auto Skip also sends `dc=1` to exclude sightings on that host. It checks
  recorded coverage types independently of the hourly graph revision.
  The server groups public sightings by ping in `square.no_location_pings`. A square
  with only sightings has no `st` or fill. Press and hold to inspect it. The sheet
  lists the server's display labels under No Repeater Location without looking up
  current coordinates or inferring coverage from the catalogue.
  Recorded observations keep six counts, including separate Discovery/Trace
  and flood echo counts. The shared result uses five labels. An open square
  refreshes its chart and lines with the signed evidence, even if the colour
  stays the same. An unavailable preview chart must never report zero pings.
- **Ping and History details** in this preview keep the recorded event above
  the current shared square. `PingCoverageSection` reuses the active signed
  overlay host, grid, preset and time filter. It checks the marker coordinates
  against loaded member boundaries before sending the cell indices. Without
  matching boundaries, in Offline Mode or without a supported overlay it shows
  Coverage unavailable. Only a successful empty result confirms no coverage.
  The chart requests points only when opened. Back returns to the same event.
  These reads do not alter the saved drive or trigger radio traffic.
- **Tile format 2 (`cf=2`)**: every tile request (overlay, fresh refetch, Smart Pinging)
  sends `cf=2` (`kCoverageTileFormat` in `lib/utils/mvt_cells.dart`), a promise that the app
  handles a feature carrying `k` at any zoom. Such a feature is a BLOCK of k by k 300 m cells,
  whatever gsize was asked for: its rectangle is the 300 m steps times k, and its i/j are block
  indices (`CoverageCell.bounds`, never the raw grid steps). The server serves blocks at z2 to
  z6 to every client and, to a `cf=2` client, at z7 to z9 too (Detailed's 100 m cells start at
  z10). The app never assumes the zoom-to-k table; it reads `k` off each feature. Blocks
  and cells use the same fill expression. The session patch filter is
  `coveragePatchBaseFilter`, "show if it has `k` OR its `i_j` is not patched", so a block whose
  index happens to equal a patched cell's is never hidden. The patch extraction and Smart
  Pinging skip blocks (their i/j are not cells of the fine grid; Smart Pinging fails open).
  Only send a newer `cf` once every reader handles that format.
- **Coverage Grid preference (`prefs.coverageGridSize`)**: Simplified (300 m, default) or
  Detailed (100 m + blob), mirroring the web's Grid Mode; baked into the tile URL. The
  grid is locked to the chosen preset at every zoom — cells never resize.
- **Radio preset filter**: the tile URL, the post-wardrive fresh refetch, both coverage tap
  requests and the repeater list carry `f_freq`, `f_bw` and `f_sf` (never `f_cr`, so a channel
  matches every coding rate), built by `radioFilterFromTag` in `lib/utils/radio_filter.dart` from
  the radio's tag. Connected: the live radio's. Disconnected: the last connect's, persisted in
  `user_preferences` under `last_radio_config` (deleted when a radio that reports no
  configuration connects). No configuration means no parameters. `ApiService.radioFilterGetter`
  feeds the readers; `MapWidget` bakes the same suffix into its tile template and rebuilds the
  overlay when `AppStateProvider.radioFilterKey` differs from the key it last applied (session
  patch and open community view dropped, like a grid change). Server first: a region door that
  answers an unknown `f_` with 400 would blank the overlay.
- **Post-wardrive live refresh**. With the overlay active, an upload that can
  change coverage arms a seven-second timer. `CoverageTileRefresh` requests only
  z14 with unconditional `fresh=1` GETs, using the overlay's region or group,
  grid, radio preset, recent-day window and `cf=2`. The patch only needs z14
  bodies. Lower zooms use normal MapLibre requests and cache revalidation.
  Smart Pinging keeps its separate z13 lookup.
  - Queue up to 16 fixes. Reserve their containing tiles first, then include
    spill within 0.005 degrees on each side, including intermediate rows at
    high latitudes. Deduplicate, cap at 56 tiles and fetch four at a time.
  - Decode the current sweep's fine cells using `kCoverageGridSteps`. Apply
    server statuses immediately, even on an unchanged verdict. Simplified
    takes the centre cell and Detailed takes its 3 by 3 neighbourhood.
    `AppStateProvider` keeps the newest 5,000 cells. The map updates its
    GeoJSON patch in place and hides matching base cells with `setFilter`.
    The base source stays in place.
  - Retry a fix once, three seconds after the sweep, if its centre is missing
    or its containing tile explicitly reports unchanged. Include its attempted
    spill tiles in that retry. Otherwise retry only failed requests. A filtered
    hit with no verdict is complete. An old patch, a blob neighbour or a change
    elsewhere in the batch cannot satisfy a missing centre.
  - Each sweep takes a snapshot. New uploads keep their own seven-second timer,
    share work with pending retries and take priority at the queue limit.
    Sweeps run serially. Disabling the overlay, switching servers or changing
    the coverage context invalidates stale work before it can patch or retry.
    Moving within the same group keeps the coverage host.
- **GOTCHA — never partial-update a fill layer**: `setLayerProperties` serializes with
  `skipNulls: false`; any `FillLayerProperties` field left null is RESET to its
  style-spec default on iOS/web (`fill-color` → black). Always resend the full colour
  expressions with an opacity change (see `_applyCoverageOverlayOpacity`).
- **GOTCHA — feature ids don't survive Android's filter bridge**: the platform converter
  parses filter JSON numbers as float32, which rounds the 42-bit cell ids. Filter on the
  small-int `i`/`j` properties (as an `"i_j"` string) instead — see
  `_applyBasePatchFilter`.
- **Files**: `lib/widgets/map_widget.dart` (`_addCoverageOverlay`, `_applyCoveragePatch`),
  `lib/providers/app_state_provider.dart` (`_patchOwnCells`),
  `lib/services/coverage_tile_refresh.dart`, `lib/utils/coverage_refresh.dart`,
  `lib/services/api_service.dart` (`freshenVectorTile`),
  `lib/utils/coverage_tile_palette.dart`, `lib/utils/mvt_cells.dart`.

### Multi-region groups

A zone can belong to a multi-region group (Ottawa, Montreal and Quebec City as `ONQC`). The
`/status` in-zone answer carries `zone.group = {code, name, members}` for a grouped zone and no
key at all for a standalone one; `/auth` carries the same object, which the app does not need.
Contract: `MeshMapper_Server/docs/APP_API.md` (sections 2 and 3.1). The app parses it in exactly
one place, `parseZoneGroup` in `lib/utils/zone_group.dart`: a missing, null or non-map `group`, a
non-string code, or a code that is not `[A-Z0-9]+` after trim and upper-case all mean "no group",
so a server that never sends the key (production before the server change, and Offline Mode's
own auth) leaves the app behaving exactly as before. The name is trimmed (blank to null) and the
members trimmed and upper-cased. There is no setting: it is on whenever the server says the zone
is grouped. `AppStateProvider.zoneGroup` parses `_currentZone` on each read, and
`_noteZoneGroupChange` logs `[APP] Zone group: CODE (N members)` (or `none`) once per change,
after both `_currentZone = newZone` assignments in the `/status` handler.

- **What follows the group.** Labels: `displayZoneCode` is the group code when there is one,
  else the zone code, and `shortZoneCode` cuts it for the short labels (`shortZoneLabel`,
  `kShortZoneLabelMax` = 4: anything longer becomes the first 4 characters and an ellipsis, so
  `FINLAND` reads `FINL…`). The status bar, the map's GPS chip, the Connection screen chip, the
  Live Activity, the watch snapshot and Siri's session snapshot all read `shortZoneCode` where
  they read `zoneCode` before, the two external-surface preflight keys included (they dedupe the
  displayed payload, so a group arriving on an unchanged member zone must still flush).
  `displayZoneName` is the group's name when the server sent one, else the zone's. The compact
  Regional Settings card adds a `Region` row with the full group code beside the member code
  (`RegionalConfigCard.groupCode`), hidden in Offline Mode. Labels never bump `mapRevision`
  (Rule 9). Coverage: `coverageHostCode` (group code, else zone code) is the subdomain the
  coverage overlay's tile template, the post-wardrive `fresh=1` refetch (`CoverageRefreshContext.host`),
  both coverage taps (`fetchCellCoverage`, `fetchRepeaterCoveragePoints`; `app_coverage.php` is
  never sent a `zone` in its body) and Smart Pinging's tiles (`_syncRecentCoverage` configures
  `RecentCoverageService` with it) are read from, because the group's own site
  (`<code>.meshmapper.net`) merges every member. `MapWidget` keys the overlay on it
  (`_lastOverlayHostCode`), so a move between two members of one group changes nothing on the
  map, and leaving the group is an ordinary host change (session patch dropped, overlay rebuilt)
  through the existing zone watcher. Repeaters are still FETCHED from the member's site
  (`fetchRepeaters(iata)`; the member already answers for the whole group) and the borders from
  the central `/border` endpoint, keyed on the phone's position (`_fetchBorderPolygons`), but
  both are KEYED on `_repeaterContextKey`, which is `coverageHostCode`:
  `_repeatersLoadedForIata`, `BorderLoader.loadedKey`, the in-flight fetch dedupe,
  `_invalidateRepeatersForContext` and the scope lifecycle's "list still current" check all
  compare the key, so a move inside the group neither clears nor refetches either list, and two
  members racing a fetch collapse to one request.
- **Border redraws.** `RegionBorderState` publishes a new `regionBorderRevision` and
  calls `_notifyMapNow()` when cached or downloaded outlines replace the current ones,
  or visible data is cleared. The map watches that revision so coordinate edits with
  unchanged point counts redraw. Unchanged zone checks and repeated clears do no work.
  Showing, hiding and refreshing borders use the same asynchronous layer queue.
- **Border loading** (`lib/services/border_loader.dart`). A group's `/border` answer can be
  several MB, so `BorderLoader` gates every request made from the zone check: one at a time
  (the guard holds until the request has really ended), one load per context and `border_hash`,
  and after a failed, empty or misplaced answer a pause of 5, then 15, then 30 minutes (reset by
  a new context, a new hash or a success). `ApiService.fetchBorderPolygons` sends an
  `http.AbortableRequest` and aborts each attempt at 60 s, which closes the socket; a plain
  Future `.timeout` would leave the body downloading in the background. An abort is never
  replayed; the one `_send` replay (a reused connection closed before any header) gets its own
  60 s. `/border` is sent the fix `/status` placed the phone with (`_lastZoneCheckPosition`),
  and an answer must contain the zone and, in a group, only members (`bordersFitZone`), else
  it is dropped as a failure. A `/border` body carries its own `border_hash` only when every
  polygon is real (see `MeshMapper_Server/docs/APP_API.md`); only such an answer is saved,
  under that hash, to the `region_borders` lazy Hive box (polygons) plus the small
  `region_borders_index` box (hash and save time, kept in memory), four contexts, compacted
  after a replace or eviction, JSON work in `compute()`. The `/status` `zone.border_hash` only
  decides whether the saved copy is current: a match is served without asking `/border`, also
  across a zone transfer and a restart, and a known miss is not read again. An answer with no
  body hash (degraded, or an older server) and the HTTP 503 `border_unavailable` are never
  saved; the first is shown and loads once per context, the second backs off. Clearing the
  borders for another context (or the context moving on mid-request) forgets the loaded
  context, so returning to it loads it again.
- **What stays the member.** `zone.code` is still the session's identity everywhere the server
  reads it: the `/auth` `iata`, `_sessionZoneCode`, every upload, the wire tags, the custom API
  forward (`iataGetter`) and the offline `iataOverride`, `Repeater.iata` and the Siri repeater
  entity key, and the host of every `fetchRepeaters` call. Only the labels and the coverage host
  change. `_sessionGroupCode` (read-only `sessionGroupCode`) is stored beside `_sessionZoneCode`
  at every site that sets it (connect, the switch to online, the visible transfer, the handoff)
  and cleared with it.
- **The hidden handoff.** The server never moves a session between zones (below), so the app
  still changes session at every border; inside a group the user does not see it. The `/status`
  in-zone handler classifies a zone change under a live session with the pure
  `classifyZoneMove(sessionZone, sessionGroup, newZone, newGroup)`: `none` (same zone, or no
  session), `hiddenHandoff` (another member of the session's own group), `fullTransfer`
  (anything else: a different group, or no group on either side). The outer gates are the old
  ones (connected, not Offline Mode, not in zone grace, no transfer in progress), and zone-grace
  re-entry keeps the visible transfer, grace being a visible state already. A `fullTransfer`
  awaits `_handleZoneTransfer` exactly as before. A `hiddenHandoff` fires `_startGroupHandoff`
  unawaited, or logs `[ZONE] Group handoff deferred` and returns when a session swap already
  holds the recovery slot (a later tick still reads the old session zone, so it lands here again
  and must not start a second swap; the running one owns the move).

  `_handOffWithinGroup`, in order: stop a scope runner (`ScopeStopEvent.zoneTransfer`, borrowed
  routes kept), hold new TX (`PingService.setSessionRecoveryInProgress`, the recovery hold: a TX that comes
  due bows out and re-arms a full interval as the backstop, and once the hold releases the
  service pulls that very leg in to `heldTxReleaseDelay`, 1 s, Hybrid's alternation kept since
  the TX leg that bowed out is the one that runs), pause the queue's scheduled uploads
  (`ApiQueueService.pauseScheduledUploads`, see API Queue System), wait for an on-air TX window
  to queue its old wire tag (`waitForTxWindow`), flush the RX buffer, drain the queue under the
  old session (at most 5 rounds of `forceUploadWithHoldWait`, each first awaiting
  `waitForUploadToFinish` since the queue silently skips a second upload, stopping when a round
  does not shrink the queue), wait once more for any upload still on the wire (15 s, a `[ZONE]`
  warning when the bound runs out), release the old session with
  `disconnect_cause: zone_transfer` and `keepPolicy: true` (the id, wire key, counter, expiry,
  storm-brake hold and keepalive timers go; `txAllowed`, `rxAllowed`, the channels and scopes and
  the enforce, hop-width, Smart Pinging and scope-discovery terms stay for the mint to overwrite,
  so the ping buttons, the status bar and the Smart Pinging lookup, whose `_syncRecentCoverage`
  gate reads `hasApiSession || _groupHandoffOwnsRecoverySlot`, never show the two round trips as
  "Flood unavailable" with no session. A handoff that ends without a session forgets them in full
  through `ApiService.clearSession`, and a release the server did not confirm is a `[ZONE]`
  warning), then `_mintAndApplyReplacementSession` with the new member's
  code. A lost release can return the same session. Use the confirmed
  signed session's origin and retain its queued tags if the id is unchanged.
  Only a replacement id resets deferred credit. Signed queue binding prunes
  tags by session id while the legacy queue uses `dropStaleTaggedItems`.
  A region group shares all companions, so the handoff needs no Stage 2
  registration. A radio registered in one member is registered throughout
  the group, and `unknown_device` cannot answer the mint. A Start or a manual ping (the Siri and watch lanes
  included, which go through `toggleAutoPing` and `sendPing`) that lands in the release-to-mint
  gap waits for the handoff in `_checkSessionBeforeAction` (bounded by
  `sessionRecoveryWaitTimeout`; the pure `sessionCheckWaitsForHandoff`) before its session
  check, since `checkSessionValid` answers `no_session` there; the handoff never reaches that
  check while it holds the slot (the capacity remap runs after the slot clears), so the wait is
  never on itself. Only after a successful apply do
  `_sessionZoneCode` and `_sessionGroupCode` move, the keepalive is re-armed with
  `enableHeartbeat` (the release cancelled its timers and a connect auth never schedules one),
  the periodic scope repeater refresh is re-armed when Discovery or Hybrid is running and the timer
  is not, and `notifyListeners()` runs. The TX hold and the upload pause are released in a
  `finally` on every path. Back in `_startGroupHandoff`, a `recovered` handoff into a member
  with no TX capacity while Active or Hybrid runs is remapped the way the visible transfer's
  restore is (`_remapAutoModeAfterHandoff` through `_resolveAutoModeForZone`, Discovery when RX is
  allowed, the shared cooldown cleared first), with a `[ZONE]` line and a warning in the error
  log: the one case a hidden handoff changes what is on screen. A stop already pending
  (`isPendingDisable`, a parked disable or the stop teardown) outranks the remap, which returns
  with a `[ZONE]` line and leaves the mode to the stop, since the switch would force-disable the
  mode and drop the parked disable (the external lanes' stillStopping rule). It never sets `_isZoneTransferInProgress`, never stops auto-ping, the
  RX logger, the zone refresh timer or the idle disconnect timer, never clears the borders or the
  repeater list, and never calls `clearOnDisconnect`: auto-ping keeps its schedule through the
  swap, so Hybrid does not flip early or late at the border, and the cost is about a second of
  TX hold: a TX due during it goes out about a second after the release, not an interval later.

  The handoff rides the expiry recovery's single in-flight slot (`_liveSessionRecoveryInFlight`,
  the same `whenComplete` identity clear), so disconnect, auto-reconnect, the Offline Mode hot
  switch, zone transfer and dispose already supersede it (the generation bump) and wait for it,
  bounded by `sessionRecoveryWaitTimeout`. Ownership is `_ownsSessionRecovery` plus
  `!_isInZoneGracePeriod`: zone grace keeps the session and disables the heartbeat without
  bumping the generation, and its re-entry runs the visible transfer, so a handoff still running
  then bows out. While the handoff holds the slot `_groupHandoffOwnsRecoverySlot` is set and
  `_recoverExpiredLiveSession` answers every `session_expired` with `superseded` at once
  (`resolveSessionRecoveryJoin` in `lib/services/session_recovery_join.dart`): the drain upload
  is itself a lane that can ask, and handing it the handoff's own future made the two wait on
  each other for good. The upload comes back held with no retry spent, the keepalive and the
  preflight bow out, and the handoff mints the replacement itself. The results are the
  recovery's: `recovered`, `superseded` (something else owns the cleanup; a session minted
  meanwhile is released unawaited) or `failed`, which never leaves a minted session behind (an
  apply failure releases it, awaited). Every exit past the keepPolicy release that ends without a
  stored session forgets the kept zone policy (`ApiService.clearSession`), the superseded ones
  included, since every superseding owner gates its own release on `hasSession`. On `failed` the
  old session is gone and a connected online radio must not sit without one, so
  `_startGroupHandoff` acts on the pure `groupHandoffFollowUp` (still connected, not Offline Mode,
  not in grace): `transfer`, the visible `_handleZoneTransfer` to the zone the phone is in NOW
  (the member the handoff was for, a third member a later tick moved it to, or the old member it
  moved back into; the transfer just auths in its target), or `disconnect` when no zone is known,
  the way a failed visible transfer ends. A
  throw out of the handoff is caught there and treated as `failed`, since nothing awaits the
  method.
- **A reconnect in the gap.** The connect workflow's step 6 POSTs `/auth` on every reconnect
  (the server reuses a live session, else mints one in the current zone), so an online reconnect
  lands with a session even when a handoff it superseded had already released the old one.
  `_onReconnectSuccess` keeps a backstop for the one state that must never persist (connected,
  online, no session): `_reacquireSessionAfterReconnect` mints through
  `_mintAndApplyReplacementSession`, re-arms the session zone, the zone refresh timer and the
  keepalive, all before auto-ping is restored; a reconnect that holds its session is unchanged.
  How the backstop ends is the pure `reconnectBackstopOutcome` (`lib/utils/zone_group.dart`).
  When it cannot get a session with the radio still connected (no zone to re-join, or a failed
  mint) it ends through `disconnect()`, the path a failed visible transfer's auth takes: the
  radio's name and path mode restored, the
  transport closed. `_abandonAutoReconnect` assumes a dead link and does none of that, so taken
  there it showed Disconnected with the radio still connected. The
  abandon's alert is kept (dated to the drop) and the reason goes to the error log
  (`_abandonReconnectOnLiveLink`). After its mint the backstop also re-reads the transport
  (`CompanionTransport.connectionStatus`), because the step does not change on a transport drop
  and the BLE listener leaves a drop alone while `_isAutoReconnecting` is set, with the reconnect
  timers already cancelled: a link lost during that POST hands back to `_startAutoReconnect`
  with the auto-ping state captured at the original drop carried over
  (`_restartAutoReconnectAfterBackstop`), whatever the mint answered, rather than restoring
  auto-ping on a dead link; a session it minted is preserved by the reconnect as usual. A
  superseding owner (disconnect, cancel, Offline Mode, dispose) is honoured whatever the link
  did. On the API side a release only
  forgets the session it released, so a stale release answer landing after a reconnect's connect
  auth cannot null the new session.
- **Server side.** `/wardrive` (online only) no longer moves a session between regions. A
  batch's zone is its newest item's; when it lands outside the session's own zone the server
  stores the WHOLE batch under the session's own zone and answers 200 in three cases: in a zone
  of the same enabled group at any distance, in another zone within 50 km of the session's zone,
  or in no zone at all within 50 km. Farther away it answers 403 `outside_zone` with the session
  kept (the app's zone grace path). `/status` always answers the true zone, so the transfer
  trigger is unchanged. What the handoff relies on: the queue is drained under the old session
  first (those batches stick to the old zone, which is what makes the drain lossless even though
  the newest ping lies in the member just entered), and the old session is released BEFORE the
  new `/auth` (a still-live old row would double count the driver against a full group).
  `disconnect_cause: zone_transfer` rides every zone-move release, visible or hidden, is
  whitelisted server-side and shows as "Zone transfer" under Session Endings. See
  `MeshMapper_Server/docs/APP_API.md`: the Border crossings paragraph under the `/wardrive`
  errors, the `outside_zone` row, and the `disconnect_cause` row in section 3.3.
- **Accepted residual**: a batch POSTed under the old session that lands at the server after
  the release answers `bad_session`, the fatal path, the same window the visible transfer always
  had; the paused timers and the awaited drain narrow it to a batch another lane put out during
  the release POST itself.
- Logged under `[ZONE]` (the handoff), `[APP]` (the group), `[SESSION]` (the joiner rule),
  `[API QUEUE]` (the pause and the in-flight wait) and `[MAP]` (the overlay host). Tests:
  `test/utils/zone_group_test.dart` (parsing, the short label, the move classifier, the
  follow-up rule), `test/services/session_recovery_join_test.dart`,
  `test/services/api_queue_upload_pause_test.dart`,
  `test/services/api_service_keep_policy_test.dart`, `test/services/ping_service_held_tx_test.dart`,
  `test/widgets/regional_config_card_test.dart`.

### Coverage Connection Lines (tap-to-inspect)

Tapping coverage data draws connection lines from points the tap flow ALREADY
fetches (no extra network calls), matching the web client's exact matching +
fan-out logic (`MeshMapper_Server/dev/index.php`):

- **Tap a coverage tile (Feature A)**: fans out a theme-aware blue dashed line
  from the cell centre to every UNIQUE repeater that heard the cell's pings (with
  a distance pill per line) and hides the repeaters that didn't. Hooks the
  blob-filtered points already computed in `_showCellSummary`. Port of
  `updateAllActiveLines`/`updateActiveLinesInternal` via `heardEndpointsForCell`.
- **Tap a repeater (Feature B)**: draws the repeater's matched coverage cells
  (status/tile-coloured fills, deduped per grid cell with highest-priority status
  winning, red/DROP hidden) plus a status-coloured dashed line from the repeater
  to each cell centre. The base coverage tiles DIM and every OTHER repeater is
  hidden so the focused repeater's cells/lines pop (web `setSoloCircle` +
  tile-dim parity); both restored on close.
  Reuses the points fetched in `_showRepeaterDetails`. Port of
  `buildChartFromPoints` (`RepeaterStats.fromCoverageWithPoints`) +
  `drawRepeaterCoverageFromCache` (`repeaterCoverageCells`).
- **Repeater Coverage Lines switch** (Settings > Map > Coverage Overlay,
  `preferences.showRepeaterCoverageLines`, default off; the web's "Repeater
  Coverage" layer `mm_std_repcov` defaults on): gates only Feature B's lines.
  The cells, dim and framing always draw, in status colours (the web's
  lines-off highlight blue is not copied). `_drawRepeaterCoverage` keeps the
  lines in `_repeaterCoverageLines` (`RepeaterCoverageLines`, cleared with the
  cells in `_clearCoverageCells` and on style reload), so a flip redraws or
  clears the selected repeater's lines at once (web `mmRedrawSelectedCoverage`
  parity). The setter does not bump `mapRevision`: MapWidget applies it from a
  direct provider listener (`_onRepeaterCoverageLinesNotify`), which leaves the
  shared lines layer alone while a tapped tile's fan-out (Feature A, not
  covered by the switch) owns it (`repeaterCoverageLinesAfterSwitch`).
- **Volume cap**: the tile fan-out keeps the farthest 250 lines, a repeater the
  farthest 5000 cells (longest reach kept), logged under `[COVERAGE]` when
  truncated.
- **Layers** (`map_widget.dart`): `coverage-lines-layer` (shared A/B, per-feature
  `color`) and `coverage-cells-layer` (per-feature fill) — install-once empty,
  updated via `setGeoJsonSource`, kept separate from the focus-mode lines so the
  two features never wipe each other. Imperative draws (no `mapRevision` bump).
  Teardown funnels through `_clearCellHighlight` (A) and `_clearRepeaterIsolation`
  (B), which also restore the dimmed backdrop and the hidden/all repeaters.
- **Files**: `lib/widgets/map_widget.dart` (`_updateCoverageLines`,
  `_updateCoverageCells`, `_drawRepeaterCoverage`, `_syncCoverageDistanceLabels`),
  `lib/utils/coverage_summary.dart` (`heardEndpointsForCell`,
  `repeaterCoverageCells`, `RepeaterStats.fromCoverageWithPoints`),
  `lib/utils/coverage_tile_palette.dart` (`colorsForStatus`).

### Mapping pings over GRP_DATA

`MappingCodec` encodes the public group envelope once. The app never
installs the group key on the radio. The first 16 bytes of SHA-256 over
ASCII `MeshMapper/GRP_DATA/v1` give the key. Its SHA-256 starts with the
group hash byte `1a`. The plaintext is the little-endian uint16 application
ID, one byte of blob length, the blob and minimal zero padding to 16 bytes.
The blob holds version `01`, little-endian Unix seconds (uint32) and the
ASCII tag. Broadcast My Coordinates appends `:latitude,longitude` with
five decimal places to the radio body only. There is no sender field.
Anyone with a receiver can decode the coordinates if this legacy option is on. The two-byte MAC is the start of HMAC-SHA256 over the
AES-128-ECB ciphertext using the group key extended with 16 zero bytes.
It validates framing. Only the server can attribute a ping to a drive.

The current Server supplies integer `grp_data_app_id` (provisionally
[0x01D0](https://github.com/meshcore-dev/MeshCore/pull/4166), `D0 01` on air).
A live admission selects the codec. Fresh signed heartbeat and batch replies
can change it. Pending floods cannot use an old codec after rotation or a
server change. A missing or reserved ID on admission prevents data TX.
Both Subscribers can report the same frames. Each site validates its own
sessions and applies its existing slot and Flood settings.

Connection requires firmware code 13 or later in byte 1 of the device info
reply. The release string is display-only. Send `ping_transport: "grp_data_v1"`
with online admission and `rx_only: true` for a connected companion with
client repeat on, unverified settings or unsupported raw commands.
Mapping requires `tx_allowed: true`, Flood enabled and a valid wiretag.
Discovery and direct requests retain their own permissions. Only admission
can acquire a slot. Refill and replay responses never extend the drive
deadline. Never fall back to sending group text.

Command 65 with priority 1 carries a complete version-zero flood. Header
`19` is unscoped. Header `18` adds two little-endian transport codes. The
first comes from HMAC-SHA256 over byte `06` and the group payload with
the applied scope key. The second starts at zero. Without a regional
override, command 64 reads the default. Only an explicit empty default
permits an unscoped send. The initial path byte encodes the enforced
hop width. Recheck the permit at transport submission. Arm the tracker
at that point and match identical group bytes in raw `0x88` returns
with a repeater path. A confirmed rejection spends the tag without
creating coverage. A lost reply after submission keeps the echo window
and queues one observation even without a local echo.

### TX Wire-Tag (Location Privacy)

The server issues an 11-character tag, marker `2` plus ten canonical
base64url characters. Request `tag_format: "compact"` on new signed
admissions and refills. Legacy signed blocks start with `MM:`. Strip
that prefix only after validation and reject duplicate aliases. Normalize
unused tags under the same owner in the reservation flush. Preserve
outstanding refill bodies, frozen uploads and pending captures exactly.
Existing clients may still send GRP_TXT. The legacy codec remains a
test oracle. The app never mints tags.

The queue retains the compact `wire_tag` and `ping_counter` in Hive
fields 17 and 16 for MeshMapper only. Neither goes to a custom endpoint.

1. `TagReservations` serializes the owner record in `drive_reservations_v1`.
   Accept consecutive blocks of 64 through the final 63 counters ending at
   2,047. With eight or fewer tags remaining, attach `refill` to the next
   batch or heartbeat. Retain the same `op_id`, `previous` and format choice through loss
   and restart. Allow one standalone attempt after ten seconds using that
   same operation. A repeated answer cannot allocate twice.
2. Before the first radio write, flush the consumed counter, remaining
   tags and original pending TX together. A write refusal spends that
   counter. After listening, copy the TX and heard repeaters to the owner
   queue under the session ID and counter. Flush before clearing the
   pending entry. A definite pre-write cancellation drops the observation
   but still spends the counter. A write of uncertain outcome preserves the
   observation. Forced teardown settles an interrupted echo window before
   replacing the drive. A failed handoff retries ahead of the next reservation,
   upload or snapshot. Before transferring heard repeaters, save the
   completed result with the reservation so a rebind or restart recovers it.
   A forced stop cancels a queued preflight without waiting for a lease or
   a plugin lock. After platform submission, allow up to two seconds for
   a definite refusal, then retain an uncertain outcome. A reconnect with
   the final counter spent follows normal terminal cleanup instead of
   restoring a mode.
3. On the same session, resume above the greater of the saved consumption
   and the server's validated `resume_counter`. Without consumption history
   skip through `issued_through`. Never wrap. The final listening window
   drains before a session-limit disconnect.
4. Replacing the session removes only stale tagged TX rows. Eligible
   untagged rows under the same owner retain their original capture data.
   An ordinary disconnect excludes tagged rows from manual recordings and
   leaves the exclusion count in diagnostics. Preserve the saved-session
   notice for nonempty recordings and surface any save failure.

### The One Session Status Model

"What is the session doing right now?" is worked out in exactly one place,
`lib/services/status/session_status_resolver.dart`, and every surface reads that
one answer. Before this existed the phone buttons, the Live Activity, the watch,
Siri and the Android notification each derived the state themselves, so they
could disagree about it, not merely lag.

`resolveSessionStatus(...)` is a pure function of about two dozen facts (each
timer flattened to a running flag plus an absolute deadline, no clock and no live
object) and returns a `SessionStatus`: a single glance answer (`activity`,
`owner`, `deadline`) plus four `LaneStatus` lanes (manual, txAuto, discovery,
targeted). The precedence is one ordered list of observations, each naming the
lane it belongs to; the single-phase surfaces take the first, and each button
takes the first belonging to its own lane, or reports being held by it. That is
what makes "the surfaces cannot disagree" structural: a surface can only report a
state some lane is actually in.

Who reads what:

- **The in-app buttons** (`lib/services/status/ping_control_labels.dart`) read
  the four lanes. `AppStateProvider.sessionStatus` resolves the model fresh on
  each layout so the countdowns stay live.
- **The Live Activity, watch and Siri** read the glance answer, projected to a
  title and detail by `resolveSessionPhase`
  (`lib/services/status/session_phase_resolver.dart`). The watch and Siri pass it
  through `resolveWatchSurfacePhase`, which substitutes `idle` in the two cases
  the wrist renders while the phone shows nothing (a truly idle Starting, and a
  post-stop cooldown with no glance session).
- **The Android foreground notification** reads `androidNotificationContent`
  (`lib/services/status/android_notification.dart`) for its finished title and
  body; the background isolate composes nothing.

**A pending stop belongs to the mode being stopped.** It is the one state that is NOT a lane
observation: it is laid over the glance only, so the lane the mode is closing keeps counting
its own window down. The glance names that mode's lane as the `owner` (`_autoLane(autoMode)`),
and the buttons ask the same question through `isTxStopping` / `isPassiveStopping` /
`isTraceStopping` in `ping_control_labels.dart`. Exactly one is true whenever a stop is
pending, Active taking anything no other mode claims, so a stop is never rendered nowhere and
never on a button whose mode was not running. `isPendingDisable` used to be a lane-less
boolean that every renderer put on the Active/Hybrid button, so stopping Discovery turned
Active orange and read "Stopping" for a mode that had never been enabled. The button that
owns the stop also stops taking taps while it drains, which Active always did and Discovery and
Trace did not (their `isXRunning ||` short-circuited past the guard, and a second tap tore the
lane down without clearing the parked disable, leaving the stop up for the full 12 second
backstop).

"Is the session stopping" is one fact, `AppStateProvider.isPendingDisable`: a disable parked
behind an in-flight ping, OR the teardown that follows one (`_autoPingStopping`). The latch
half matters because the parked flag is cleared by `PingService` on the first line of the
drain and the provider's half of the teardown runs after that, across three awaits, and the
inline stop path parks no flag at all. Without it the session read as running for the back
half of every stop, and a repeat Stop from Siri or the watch landing there was admitted and
re-ran the teardown, re-arming the 5 second cooldown from zero. The Siri/watch lane answers a
repeat Stop with a no-op, "MeshMapper is already stopping"
(`resolveExternalSessionTransition`, ahead of its idle test because one stop path clears the
session flag while the disable is still parked), and `PingService.disableAutoPing` returns
early when a disable is already parked, so no caller can strand one: the old fall-through ran
the immediate teardown, which disposes the tracker whose window completion is the only thing
that drains it. `forceDisableAutoPing` is still the way to override a parked disable. A Start
arriving on that lane while the stop drains is REFUSED with `stillStopping` ("MeshMapper is
still stopping. Try again shortly."), ahead of both the already-running and the already-starting
tests, the mirror of the Stop branch: a parked disable still reads as an active session, so the
answer used to be a no-op reported as success ("MeshMapper is already running in Active mode")
about a session that was visibly stopping. It is the same reason `resolveSessionStartAvailability`
gives for the same state, which is the gate the phone's own buttons and the watch's enablement
read; the transition used to admit and lean on that second gate, so a surface consulting only
this resolver was one call away from starting a mode on top of a draining stop.

All three send lanes latch `_pingInProgress` BEFORE their fresh GPS fix, never after it, so a
Stop pressed during that fetch parks rather than tearing the lane down under a send that is
still running. Trace was the exception and it showed: its stop ran the immediate teardown,
disposed the TraceTracker and nulled the distance anchor, and the suspended send then resumed
with nothing to stop it, putting a trace on the air for a session the user had already
stopped, arming a listening window against a disposed tracker (a countdown whose completion
could never fire), and leaving a stale anchor that skipped the next session's first trace. The
corollary of the latch is that every bow-out past it (no fix, the 25 m rule) has to drain a
parked disable itself, or that stop waits out the 12 second backstop.

Each ping needs a position timestamp within five seconds of the phone clock.
The GPS read can return a cached fix on timeout. Pairing a tunnel entrance fix
with a later ping time can make a drive look like a flight. TX, discovery and
trace skip that attempt and retry on their normal schedules. An old position
also leaves a deferred ping banked. A manual tap requests a new fix if the
position stream has gone quiet and skips the send if the fix is still old.

The latch only covers the graceful stop, the one that parks. `forceDisableAutoPing` consults
nothing: it clears the mode flags and disposes the trackers whatever is in flight, and that is
the stop behind a disconnect, the airborne block, a session error, a zone grace or transfer,
and a mode switch. So all three sends re-read the mode after the fresh fix and bow out without
transmitting if the lane is gone. That matters most for the airborne block, which exists to
stop transmitting from an aircraft and was letting one more packet out on every lane. On the
TX side only automatic sends need a running mode. A manual ping can run outside
a session's auto mode. Both recheck the connection and airborne latch after a GPS read.

The mode re-read is not enough on its own, because `forceDisableAutoPing` also clears
`_pingInProgress` (it has to: a force disable during a 5 second echo window would otherwise
leave the flag latched for the next session) and a zone transfer can re-auth and restart the
session inside the old send's fetch. The resumed send then read the mode as on and went out
alongside the new session's first ping. So each lane also captures `PingService._sendEpoch`
before its fetch; `forceDisableAutoPing` bumps it, and a send that finds it moved bows out
without touching the flag, which by then is either already clear or held by the new session's
send. The trace lane's `finally` makes the same exception for its flag reset.

The discovery lane's `finally` is shaped like the trace lane's: it resets `_pingInProgress`
first, under `!armedWindow && epoch == _sendEpoch`, and drains a parked disable after. The
reset used to be a *condition* of the drain (`!armedWindow && !_pingInProgress &&
_pendingDisable`), so a throw anywhere in the latched region left the flag set for the life of
the service, which every discovery, trace, auto and manual ping reads, and made the drain
unreachable on exactly that path.

A session recovery is the third way a scheduled attempt bows out, and it has to re-arm the
lane on the way. `sendTxPing` checks `_sessionRecoveryInProgress` twice, once before the fresh
fix and once after it, and both bow-outs call `_rescheduleAutoLane`, which picks the Hybrid or
the Active schedule exactly as the 25 m skip path picks it. Every interval timer here is
one-shot and the provider clears the recovery flag in a `finally` only, so a tick that landed
during a recovery used to end the lane for the rest of the session with the mode flags still
reading enabled. A manual ping arms nothing. The second bow-out clears `_pingInProgress`
before it reschedules, as the validation skip path does: `onAutoPingScheduled` fires
synchronously, and a disable arriving while that flag is still true latches as pending with no
window left to drain it.

Two observations carry an `onGlance` flag so a state can belong to a lane (which
the buttons read) without moving the single glance answer, or reach both. The
`SessionActivity` type is an alias of `LiveActivityPhase`, so a phase dropped
anywhere fails to compile rather than rendering blank.

The `sending` observation is gated on `autoPingSkipReason == null` as well as
`isPingInProgress`, because that flag latches at the top of the send, before the
fresh fix and validation: an auto attempt about to defer (covered) or skip (25 m)
would otherwise flash `Sending` for the length of the GPS read before dropping to
Deferred/Skipped (the Hybrid-while-parked flapping). A real send clears the skip
reason as it validates, so it still reads `Sending`. The deferred/skipped
observation is correspondingly widened to fire in that same in-progress gap
(`isAutoPingRunning || (isPingInProgress && autoPingSkipReason != null)`), not
only while the interval timer runs: the timer fires and is not rescheduled until
the attempt validates, so without this the lane falls through to the resting
`active` and the button flashes the bare mode word (`Hybrid Mode`) in the gap.

**Kept out of the per-tick path on purpose:** the model carries no validator
result (no `canPing()`, geodesic distance or coverage lookup). It is resolved on
every countdown tick, about 2 Hz for a whole session, and this app has a
wardriving overheat history. The one label that needs the validators
(`blockingHint`) takes them as a separate argument, so only that caller pays.

Golden tables pin all of it (`test/services/status/`): a per-return-site table
for the phase resolver, a per-lane table for the buttons, and an agreement test
over the glance surfaces (the watch and Siri projection substitutes `idle` in
exactly two defined cases and otherwise passes the phase through, the resolver
never itself produces `idle`, and the two states the buttons alone used to show
now reach the glance). The differential harness that proved the button lift
changed no output was scaffolding against the pre-lift implementation and was
retired with it once the lift landed (`ac108b6`); the per-lane table guards the
buttons now.

Know what is NOT covered: no test puts a button label beside a glance title, so
the agreement between those two is structural (one resolver, one ordered
precedence list) rather than asserted. A condition that reads a fact outside the
lane it belongs to can therefore still split them with every table green, which
is how a stale `AutoPingTimer.skipReason` once left `Deferred` on a resting
Active button beside Send Ping's `Listening`. When you add an observation, gate
it on the same session and lane facts as its neighbours.

### Apple Companion Surfaces (Watch + Live Activity)

Both surfaces are **projections of phone-owned state**. The phone keeps the
MeshCore connection, the GPS fix, the session lifecycle, the transmit policy and
command admission; the wrist and the Live Activity render that state and send
intent back. Nothing on either surface may decide that a transmit is legal.

`docs/LIVE_ACTIVITIES.md` covers the ActivityKit half. The invariants below
belong to the watch bridge, and breaking one of them costs battery on two
devices or puts a packet on air from the wrong place.

**Delivery and suppression** (`lib/services/watch/watch_bridge_service.dart`)

Every gate runs before the next, and each exists for a different failure:

1. **Debounce** — 200 ms. Coalesces a burst of `notifyListeners()`.
2. **Urgency preflight** — the flush decides whether it may wait *before*
   building anything. `WatchSnapshot.buildUrgencyKey` is a small scalar
   projection (session, mode, phase, connection, control enablement, cue ID,
   map-geo inclusion); if it hasn't moved, the 2 s floor applies and no
   geography is constructed, sorted or encoded. `LiveActivityService` mirrors
   this with `LiveActivitySnapshot.buildPreflightUrgencyKey` and a 15 s floor.
   **Sustained per-tick work is the thing to avoid here** — the countdown
   timers drive a flush at ~2 Hz for a whole session, and this app has a
   wardriving overheat history.
3. **Payload fingerprint** — JSON of the payload minus `updatedAtMs`. Timestamp
   metadata must never defeat dedupe; the watch renders countdowns from the
   absolute `phaseEndsAt` deadline instead. An explicit `forceRefresh` is the
   one thing that may send an identical payload again.
4. **Movement gate** — `WatchWire.minMoveMeters` (15 m). Expressed as "nothing
   but the fix changed, and the fix didn't move far enough", measured against
   the fix the watch last *received*. A refused or dropped send must not
   consume the wearer's next 15 m.
5. **Send throttle** — the same 2 s floor, applied to delivery. A forced
   refresh outlives a deferral rather than being dropped.

Urgent updates use `sendMessage` and *always* fall through to
`updateApplicationContext`, so a missed message can't strand the watch.

**The two paths are not ordered against each other, and the watch enforces
that.** `sendMessage` does not populate `receivedApplicationContext`, so the
retained context can hold a payload the watch already superseded live — and
`resume` ingests that context on every wrist raise. `WatchSessionClient.apply`
therefore refuses anything whose `updatedAt` predates what is already rendered.
Both stamps come from the one phone clock, so they compare raw. The refusal is
lifted once the held snapshot is stale, which bounds a backwards clock step to
90 seconds of refusal instead of the life of the process. There is deliberately
no wire `seq`: a counter restarting at zero is indistinguishable from an ancient
one without a process identity beside it, which is a version conversation for
behaviour this already has.

**Cache invalidation.** Dart's dedupe caches mirror native's `lastContextData`.
Native clears that only in `sessionWatchStateDidChange` and on `clear`, and says
so with `nativeCacheCleared` on the `availabilityChanged` push. Reachability
flips on every wrist raise and lower — treating those as invalidation forces a
full context resend per glance and voids the map-geo lease.

**Map-geo lease.** While the map isn't visible the watch asks the phone to omit
geography. The phone treats that as a *lease*, not a latch: suppression expires
after `_mapGeoClaimFreshFor` (10 min) back to full geography, and the watch
renews it every 5 minutes. A lost command therefore fails safe — toward sending
too much rather than a permanently blank map. Renewals are deduplicatable;
only a stated `forceRefresh` defeats the payload fingerprint.

**Command admission.** Wrist commands are intent, revalidated by the phone.
`transferUserInfo` is the *only* transport — there is deliberately no
`sendMessage` path into admission, because that can execute a command and still
fail its reply as undeliverable, leaving the wrist unable to tell a refusal from
a lost ack.

- IDs make WatchConnectivity's redelivery idempotent. A *queued* command refused
  once stays remembered — redelivery after conditions change must never turn
  yesterday's tap into a transmit. Only an untimestamped command forgets, since
  it cannot be aged and its sender may legitimately retry.
- A redelivery is answered with the **outcome recorded the first time**, not a
  blanket acceptance. Replying "accepted" to the redelivery of something the
  bridge refused describes a transmit that never happened.
- Timestamped commands must land inside `_maximumCommandAge` (30 s), with
  `_clockTolerance` (5 s) of slack in both directions.
- **The two devices do not share a clock, and that is a normal condition.**
  `issuedAtMs` is stamped in the watch's clock and the command carries
  `clockOffsetMs` beside it, so the phone measures a real elapsed age rather
  than an age plus the skew. The watch learns that offset only from a live
  `sendMessage`, whose transit is milliseconds; an application context may have
  sat retained for hours and says nothing about the current offset. Absent
  offset means zero, which is the old behaviour exactly. `_clockTolerance` now
  covers the residual — transit and measurement error — not the skew itself.
  The offset is *not* folded into `issuedAtMs`, because that value doubles as
  the ordering key for map-geo suppression claims and rewriting it would make
  the key jump backwards the first time an offset is learned.
- `requestSnapshot` and `stopSession` are exempt from the age window: one
  transmits nothing, and the other takes the radio *off* air, so lateness can
  only make refusing it worse. **A stop therefore names its session**, from the
  snapshot the wearer was looking at when they tapped, and is refused if the
  phone has since moved on. Without that the exemption assumed one session was
  as good as another, and a stop queued against A could silently end B. The
  field is optional: absent means an older watch build and is admitted as
  before, because refusing those would strand a wearer whose Stop button the
  phone had quietly stopped honouring.
- `resolveSessionStartAvailability` is the single start gate for both the
  offered button and the admitted command. Discovery sends a direct request
  on start and every 30 seconds, so the manual ping, RX window and cooldown
  guards apply to every mode. Hybrid also needs an online session with
  TX permission and Flood enabled.
- **Flood traffic is an existence policy, not a preference.** The phone builds
  Send Ping and the Active/Hybrid button inside
  `if (!txNotAllowed && floodTrafficVisible)`, so with flood off those controls
  do not exist — and `floodTrafficEnabled` folds in the regional
  `flood_disabled` veto a zone admin sets. It gates the wrist on both sides:
  `resolveAvailableWatchStartModes` withdraws Hybrid, and
  `resolveSessionStartAvailability` plus `_manualPingAvailability` refuse with
  'Flood Traffic Off'. The preference **defaults off**, so a wrist that skips
  this admits the common configuration rather than an edge one.

**Failure cues.** A one-shot cue rides *every* snapshot until it is older than
`WatchWire.cueReadableFor` (90 s), which mirrors `WatchSessionClient.staleAfter`.
It is deliberately **not** dropped when native accepts a payload carrying it:
that reply means `updateApplicationContext` took the blob, not that the watch
ingested it, and the wearer's wrist is usually down at that moment. Because the
cue ID is in the urgency key, dropping it there made the very next flush urgent
and overwrote the retained context with a cue-less payload — so a suspended
watch woke to idle UI and no account of the failure. Re-attaching is free: the
watch keys haptics on `presentedCueIDs` and drops the cue itself past the
boundary rather than asserting a dead failure as current.

`presentedCueIDs` is process-local, so that de-duplication covers WatchConnectivity
redelivery but **not** a watch process that dies and relaunches. Launch ingests
the retained context, and a cue still inside `cueFreshFor` (30 s) buzzes again
against an empty set. Widening the attachment window from about a second to 90 s
widened that case with it — deliberately. One duplicate haptic after a relaunch
is a far smaller failure than the silence it replaced, and closing it properly
means persisting presented IDs across launches for a payload the watch is
already re-reading on purpose.

**Wire versioning** (`WatchWire.version`, mirrored in
`ios/Shared/MeshMapperWatchPayload.swift`)

Bump only when a field **changes meaning or is removed**. Additive optional
fields must not bump it: a bump strands compatible pairs, and older peers are
required to default absent fields safely. The watch reads `wireVersion` with a
minimal probe struct *before* attempting the full decode, so a payload that a
future breaking change makes undecodable still reaches the "update the iPhone
app" prompt instead of going silently stale.

**CarPlay during Alpha drives.** The wide dashboard uses optional
`carPlay` context alongside the shared heard list. A send captures the
confirmed regional scope until the next operation. Direct scope checks
show the target and result count only. A timeout differs from an empty reply.
The pending window hides previous rows on this surface only. No extra radio
requests, location fields, or scope lists are needed.

**One heard list.** The map's Top Heard box (`_topRepeatersOverlay`, the
latest ping's rows by SNR, plus the passive RX slot) is the single source
for the watch's heard rows (`ExternalSurfaceGeoBuilder.buildHeard`) and the
Live Activity's rows (`buildLiveActivityHeard` in
`lib/services/live_activity/live_activity_heard.dart`). The stored list holds up
to `UserPreferences.topHeardRowsMax` (8) rows. The in-app box shows
`topHeardRows` of them (3 to 8, Settings > Map > Top Heard Rows), and the watch
and Live Activity take the first three (`_surfaceTopHeardRows`), which keeps the
watch's `maxHeard` cap from dropping the RX row. It is replaced only by a
ping that heard something (direct TX echoes, discovery nodes, a successful trace
at its window's close), so a silent ping leaves the last heard set in place on
all three; the Live Activity marks rows from before the latest send as last
heard rather than wiping them. Multi-hop echoes are not in it. The Live Activity
used to keep a private list with other rules and drifted from the map.

**Geography caps** — `maxPings` 60, `maxRepeaters` 20, `maxHeard` 4. Applied by
`WatchGeoBuilder` on the sending side, after merging every source and sorting by
recency, so a busy TX history cannot erase discovery or trace markers.

**Heard-row names** resolve from the fullest identity each row arrived with,
via `WatchGeoBuilder.resolveOverlayRepeaters`. A path hash is 1–3 bytes and in a
busy zone routinely matches several repeaters, where naming one would be a coin
flip — but the phone often knows exactly who answered: a discovery response
carries the responder's full 64-character public key, and a trace carries its
4-byte target. Those identities travel beside the overlay rows in
`_overlayIdentityById`, **replaced wholesale per ping and never merged**, because
a hash that meant one repeater in a discovery response says nothing about who a
later TX echo under the same hash was.
A user's own nickname for the resolved repeater wins over the server name; see
"Repeater Nicknames".

TX echoes and passive RX carry only the path byte, so they fall back to prefix
matching and keep refusing to guess. That fallback indexes per *distinct*
prefix length: the RX slot's hash can be a different width than the top rows',
so a single-length index silently drops the odd row's name and distance.

Uniqueness is required at every step. A longer identity makes a collision
vanishingly unlikely, not impossible, and a confidently wrong name stays worse
than none. **Never resolve names on the watch** — it holds only the nearest 20
repeaters, so it would name rows the phone refused as ambiguous across the full
catalogue.

**Live Activity host support.** ActivityKit answers `sync` with `true`, `false`,
or `"unsupported"`. `false` means *not right now* — authorization is off, or
`Activity.request` was refused because the app is backgrounded — and earns the
30 s backoff. `"unsupported"` (and a `MissingPluginException`) means this host
can never show one, and Dart stops asking for the rest of the process rather
than running a guaranteed-fail retry loop all session.

**App Intents, Siri, and future Apple surfaces.** Every App Intent in this app
is iOS 26+: the extension has a 26.0 deployment target and the Runner intent
types are annotated `@available(iOS 26.0, *)`. Devices below that get none of
these Siri actions, and none of the app's other surfaces depend on them.

Mutation intents live in the
Runner process because session and connection changes must pass through the
same phone-owned admission path as the watch. Read-only intents *run* in a
separate extension against the bounded App Group snapshot in
`ios/Shared/AppIntents/`; they must not launch Flutter.

**There is exactly one `AppShortcutsProvider`, `MeshMapperAppShortcuts`, and it
lives in the Runner target.** App Shortcuts are indexed from the app, so a
provider inside the App Intents extension is never registered and its phrases
silently do nothing when spoken: no error, just a pause and no result. Apple
additionally requires that every intent a provider names is a member of the
*same* target as the provider, which is why the read intents and their entities
(`MeshMapperReadIntents.swift`, `RepeaterEntity.swift`,
`HeardRepeaterEntity.swift`) are compiled into Runner **and** the extension.
Dual target membership is Apple's documented arrangement for an intent that
backs an App Shortcut and must also run in an extension; a shared framework is
explicitly not an option for these. The provider is capped at ten shortcuts
(five are used), and exceeding it is a compile error.

When adding a read intent: add its file to both targets, and add the shortcut to
`MeshMapperAppShortcuts`, never to a second provider. Despite its historical `Siri` type names and
`siri-snapshot.json` filename, that Foundation-only snapshot is the reusable
low-frequency contract for future native glance surfaces.

Keep future targets separated by lifecycle:

- A widget may read the App Group snapshot directly and add only optional,
  bounded fields to wire version 1. A meaning change or removal requires a
  coordinated version bump.
- The last valid snapshot deliberately survives Runner termination. Read
  intents qualify it by age; process teardown is not proof that a background
  session stopped, and `dispose()` is not a reliable iOS lifecycle callback.
- Adopt `IndexedEntity` only with an explicit owner that calls
  `indexAppEntities` and removes stale entries. Conformance alone does not put
  repeaters in Spotlight.
- A CarPlay map scene needs its own native scene/target, entitlement and
  foreground lifecycle. It may bootstrap from the shared snapshot, but live
  location/map updates need a dedicated bridge rather than polling the Siri
  file or importing `SiriIntentCoordinator`.
- Every added target gets its own bundle ID, App Group entitlement and explicit
  App Store provisioning-profile entry. Do not put target-specific frameworks
  or lifecycle into the shared snapshot model.
- Native controls express intent; Dart remains the owner of connection,
  session and radio-policy admission.

**One deadline, both sides.** `SiriIntentCoordinator` stops waiting after
`SiriCommand.responseTimeout` (10 s, or 30 s for Connect) and tells the person
it failed, capped at `SiriCommand.intentBudget` (25 s) from the moment
`perform()` created the command (`responseDeadline`). The cap exists because
iOS ends an App Intent on its own 30 seconds after `perform()` starts and shows
a generic failure ("an unknown error occurred" on iOS 26), discarding whatever
the intent returns afterwards; measured on device, iOS cut a Connect run at
30.01 s while our own 30 s timer, started later, never got to answer. That same
instant travels to Dart as `expiresAtMs`, so giving up is one decision rather
than two, and it is rechecked at three points:

1. Admission refuses an already-expired command outright.
2. `toggleAutoPing`/`sendPing` recheck after the awaited session check, before
   any existing mode is torn down.
3. `PingService` rechecks the command deadline after GPS and radio waits,
   including the asynchronous journal write. A cancellation before the
   durable reservation spends no tag. A cancellation after it leaves the
   counter spent and cancels the pending observation before dispatch.

   Both details are load-bearing, and each was got wrong once:

   - **Ahead of the early returns.** The `null`-position and "too close to last
     discovery" returns call `_scheduleNextDiscovery()` and report success, so a
     check below them lets a GPS fix that crossed the deadline start a session
     that transmits on the next tick anyway.
   - **After the write gate, not just after GPS.** `MeshCoreConnection._write`
     parks non-sign frames behind an in-progress `CMD_SIGN` (five seconds per
     phase, chunk phase looping), and that wait is unbounded by design ("delayed,
     never failed"). It sits *inside* the send call, past everything a caller can
     check. `awaitWritableState()` exists so a deadline-carrying caller takes
     that wait where abandoning is still free; it is awaited only on that path,
     so ordinary pings keep queuing exactly as before.

Point 3 is the one that matters: Discovery and Hybrid await a GPS fix *inside*
`enableAutoPing`, so points 1 and 2 alone would let the radio key up after Siri
had already reported cancellation. When the gate fires there,
`_abandonAutoPingStart()` unwinds the half-started session and `enableAutoPing`
returns false, so the session does not come up either. Active mode's initial
ping is awaited only when a gate is supplied, so the ordinary start path keeps
its existing fire-and-forget timing.

`PingService.transmitAbortedByDeadline` distinguishes "the caller had already
given up" from the ordinary reasons a send is skipped: cooldown, failed
validation, no GPS. It is reset on entry to every gated path, and both the start
and the manual-ping paths read it so the refusal says the request arrived too
late rather than the generic "couldn't send the ping".

The gate reaches only the session's *first* transmission; later pings come from
timers and belong to the session, not to the surface that started it. Checks 2
and 3 also close `externalCommandCommitMargin` early, because work that has not
begun cannot finish inside a deadline that is nearly gone; check 1 applies no
margin and refuses only a command that has already expired. Stop stays exempt
throughout; stopping is the safe direction, and a safe-direction command must
never be abandoned because a voice request timed out. A surface that sends no
`expiresAtMs`, such as the watch, still falls back to the shared 30-second
`maximumExternalCommandAge`.

**Start while GPS wakes up.** A Shortcut can run Connect, Start Hybrid,
then Open App. On iOS a background launch can leave GPS stopped until that
last action. `SiriGpsStart` lets the Shortcut continue immediately in that
case. Its answer asks the user to open MeshMapper now and does not claim the
session has started. A cached lock on a stopped stream cannot release Start.
If GPS is already acquiring a fix, the action waits for the actual result.
A live lock and Discovery starts take the usual path.

Only Active and Hybrid requests that pass the other checks can wait. The
single pending request lives in memory and keeps the original deadline,
including the two-second commit margin. A usable GPS update triggers a fresh
admission check on the same connection. Stop, disconnect, reconnect, disposal
or a manual ping or mode change cancels the wait. An expired request cannot
start on a later resume. The wait never launches the app or starts GPS itself.

**Connect's deadline is a response deadline, not a cancellation guarantee.**
This is the one mutation where the two differ, and the difference is deliberate.

Up to the point of dialling, Connect behaves like the rest:
`_connectToLastCompanion` checks the deadline as soon as the 10-second readiness
wait ends (a cold launch can spend that whole budget before admission has even
run), `resolveLastCompanionConnection` then checks `expiresAt` ahead of the age
rule and ahead of every state-based refusal, and it requires
`externalCommandCommitMargin` before dialling. Refusing there is free and avoids
pointless transport churn.

Once dialling starts there is no way back: `connectToDevice`/`connectViaTcp`
have no cancellation seam, and a BLE GATT phase alone may run 15 seconds before
protocol setup and authentication. A reconnect begun with ~20 seconds left can
therefore finish after the intent has given up; that is ordinary, not an edge
case, which is why the preflight margin is a sanity check rather than a
guarantee. Such a reconnect is deliberately left connected: it transmits nothing
on the mesh, starts no session, and is what the person asked for; tearing it
down would only make them wait out another cold reconnect.

**Connect answers early and lets the dial run.** An unreachable radio runs three
15 second BLE attempts, which no deadline under iOS's 30 seconds can hold. So
`_connectToLastCompanion` waits for the dial only for
`lastCompanionAnswerWindow` (`last_companion_connection.dart`): 12 seconds
(`lastCompanionQuickAnswer`; a reachable radio connects in 4 to 7), shortened to
stay 3 seconds clear of `expiresAtMs` (`lastCompanionAnswerMargin`). A dial that
finishes inside it answers with its real outcome; one that does not answers
"MeshMapper is connecting to X. Check the app in a moment." (admitted, success)
and carries on. `_reconnectForSiri` never throws, because by then nothing may be
awaiting it. Logged under `[SIRI]`: every command's receipt, time left and answer
(`AppIntentBridgeService`), the dial's start, window, finish and whether it
finished after the intent was answered. The native side logs the channel wait,
the send, the answer and any timeout through `os.Logger` (category `Siri`), which
shows in the device syslog but not in the app's debug file.

Because of that, `SiriCommand.Kind.timeoutMessage` is per-kind, and the rule is
that only a kind which really is cancelled may say so:

| Kind | On timeout | Why |
| --- | --- | --- |
| Start, Manual Ping | "…the request was cancelled" | True: Dart holds the same deadline and checks it before every RF send. |
| Connect | "…may still be connecting" | No cancellation seam once a transport is dialling. |
| Stop | "…may still be stopping" | Deliberately deadline-exempt, and teardown may queue a pending disable behind an RX window. |

**Adding a kind means deciding which column it belongs in.** Connect earns the
first wording only if `connectToDevice`/`connectViaTcp` gain a cancellation
seam; Stop only if it is made cancellable, which it should not be. Until then,
do not change either message back.

**"Current session" needs a session boundary.** The observation history is
bounded at two hours, which routinely spans several sessions. `session.startedAt`
carries the running session's start so the Recent Repeaters intent can filter
against it, and `uniqueRepeatersHeard` counts only observations at or after it;
with nothing running both report empty rather than borrowing the previous
session's results.

The boundary must be captured *before* the session's first transmission, not
after it: `enableAutoPing()` sends and records the opening discovery before it
returns, so taking the timestamp afterwards would push a Discovery or Hybrid
session's own first observation outside its boundary. `toggleAutoPing` therefore
reads the clock before the call and passes it to `_startLiveActivitySession`,
and the filter is inclusive of that instant. A manual ping that is later upgraded
to an automatic mode deliberately keeps its original boundary: that is one
session under one ID, and the manual ping and its RX window are that session's
own results. Any surface that says "current" or "this session" must also
check `updatedAt` against `MeshMapperSnapshotFreshness.currentClaimLimit`; the
snapshot deliberately outlives Runner and can be days old.

The snapshot contains at most 64 recent observations and 64 repeaters. That
catalogue bound is also the entity-lookup bound: `RepeaterEntityQuery` searches
only the cached active/recent entries, never the full loaded repeater set, which
is why the intent is named "Find Recent MeshMapper Repeater". Widening the
lookup means widening the catalogue or adding a separate compact index. Do not
leave a broad name over a narrow index, and keep that in mind when reviving the
withdrawn phrase, since an empty or stale catalogue is one candidate cause of
the lookup failure. Recent
observations are ranked and truncated before catalogue identity resolution, so
large histories do not multiply the resolution work. A cheap scalar/revision
preflight key suppresses rebuilds when provider notifications do not change
the native projection. Preserve both bounds and the preflight path when adding
fields for another Apple surface.

The built-in voice phrases are refreshed at app launch. After installing an
update, open MeshMapper once, then use any of these forms (the app name is part
of every registered phrase):

- `Siri, reconnect MeshMapper` or `Siri, connect MeshMapper to the last device`.
- `Siri, start MeshMapper` defaults to Discovery.
- `Siri, start a Discovery session in MeshMapper`. Siri still accepts Passive.
- `Siri, start Active mode in MeshMapper`.
- `Siri, start Hybrid mapping with MeshMapper`.
- `Siri, stop MeshMapper`.
- `Siri, what is MeshMapper doing?` or `Siri, get MeshMapper status`.
- `Siri, what has MeshMapper heard?` or `Siri, recent repeaters in MeshMapper`.

Repeater lookup by name has no spoken phrase. `FindMeshMapperRepeaterIntent`
ships and can be used from the Shortcuts app, but spoken lookup did not work on
device and its `AppShortcut` is withdrawn until it does (see the TODO on the
intent). Adding the phrase back means adding the bullet back here.

Mutation intents return their completion message both as Siri dialog and as a
text output. A user-created Shortcut can pass that Result to a `Speak Text`
action when explicit audio is required. Direct Siri invocations normally speak
the dialog, but iOS still honors the system Siri Responses setting; select
Prefer Spoken Responses when voice feedback is required even in Silent mode.

Connect and Start require device authentication and may bring the app forward.
Connect reuses the last remembered BLE/TCP companion; USB still requires an
in-app selection. Connect can also outlast Siri's 30-second wait: a slow radio
may finish connecting after Siri has stopped listening, which is why its timeout
says the app may still be connecting rather than that the request was cancelled.
Starting does not silently change companions or reconnect; ask to connect first
when MeshMapper is disconnected.

### BLE Service UUIDs (MeshCore Companion Protocol)
- Service: `6E400001-B5A3-F393-E0A9-E50E24DCCA9E`
- RX Characteristic: `6E400002-B5A3-F393-E0A9-E50E24DCCA9E` (write to device)
- TX Characteristic: `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` (notifications from device)

### Passive text filters
The app builds receive filters in memory. Connection, reconnect and disconnect leave every radio channel slot untouched.
- **Default channels**: `Public` (fixed key `8b3387e9c5cdea6ac9e5edbaa115cd72`) and `#wardriving` (SHA-256 hash of channel name)
- **Regional channels**: Additional channels (e.g., `#ottawa`, `#testing`) delivered by the API after auth, based on the user's zone
- Channel hash (PSK identifier) used for legacy message decryption (AES-ECB via pointycastle)

### Packet Structure
- Custom binary protocol with header byte (0x18/0x19 = GRP_DATA, 0x14/0x15 = GROUP_TEXT, 0x11 = ADVERT, 0x26 = TRACE)
- Path encoding: `pathLen` byte encodes hash size (top 2 bits) + hop count (bottom 6 bits), followed by `hopCount * hashSize` path bytes
  - `pathHashSize = (pathLen >> 6) + 1` → 1, 2, 3, or 4 bytes per hop
  - `pathHashCount = pathLen & 63` → 0-63 hops
- SNR/RSSI metadata in BLE event payload
- Encrypted message payload (AES-ECB with channel key)

### Multi-Byte Path Support (v1.14.0+)

Alpha stores independent Path Bytes (2 or 3, default 3) and Trace Bytes (2 or 4, default 4). Only a regional `hop_bytes` of 2 or 3 overrides Path Bytes, including on direct drives. A companion without width support uses one byte. `PathWidthSession` serializes changes and tracks the original width by companion across a lost link. The connection takes an exclusive command lease and checks the radio's reply for every change, including restoration on clean disconnect. A failed change leaves the effective width unconfirmed and blocks scoped floods.
- **Purpose**: Expands repeater ID space from 256 (1-byte) to 65K (2-byte) or 16M (3-byte) unique IDs
- **TX mode**: Configured via `CMD_SET_PATH_HASH_MODE = 61 (0x3D)` — `[0x3D][0x00][mode]` where mode=0→1-byte, 1→2-byte, 2→3-byte
- **RX auto-detect**: Each received packet's `pathLen` byte is decoded to determine hash size, regardless of the user's TX setting
- **DeviceInfo**: v10+ firmware includes `path_hash_mode` byte after manufacturer + firmware version fields
- **API enforcement**: Auth response may include `hop_bytes` (1/2/3) to enforce regional path byte size
- **Lifecycle**: Radio mode is set during connection and restored to original on clean disconnect. Unclean disconnect leaves radio in configured mode.
- **Discovery pings**: NOT affected — mapping pings use the configured multi-byte path width

## Platform-Specific Notes

### Web (Chrome/Edge only)
- Safari NOT supported (no Web Bluetooth API)
- Uses `flutter_web_bluetooth` package
- Debug logging enabled via URL parameter `?debug=1`
- CORS issues during local development - use `--web-browser-flag="--disable-web-security"`

### Android
- Requires permissions: Bluetooth, Location (for BLE scanning)
- minSdkVersion: 24 (Flutter's `flutter.minSdkVersion` default; MapLibre GL needs 23+)
- Uses `flutter_blue_plus` package
- URL scheme `meshmapper-auth` (host `callback`) registered on MainActivity via a VIEW/DEFAULT/BROWSABLE intent-filter — the portal sign-in return. The bare `meshmapper://` scheme is deliberately NOT registered: it is a paste-only clipboard format (`docs/CUSTOM_API_ENDPOINT.md`).
- `android:fullBackupContent` / `android:dataExtractionRules` exclude `MeshMapperSecure`, `FlutterSecureKeyStorage` and their rollback files from backup and device transfer

### iOS
- Requires Info.plist entries: NSBluetoothAlwaysUsageDescription, NSLocationWhenInUseUsageDescription, NSLocationTemporaryUsageDescriptionDictionary (purpose key `CoverageMapping`, see Precise Location at Connect)
- Deployment target: 15.0 (the minimum Flutter 3.47.5 supports; iOS 13 and 14 devices cannot install the app)
- Background modes: bluetooth-central, location
- Uses `flutter_blue_plus` package
- `CFBundleURLTypes` registers the `meshmapper-auth` scheme (name `net.meshmapper.app.auth`) for the portal sign-in return

## Dependencies

Key packages used in this project:

- `flutter_blue_plus`: Mobile Bluetooth (Android/iOS)
- `flutter_web_bluetooth`: Web Bluetooth (Chrome/Edge)
- `geolocator`: GPS/Location
- `maplibre_gl`: Map rendering (MapLibre GL vector tiles via OpenFreeMap) — **vendored & patched**, see below
- `hive`: Local storage
- `provider`: State management
- `http`: API requests
- `pointycastle`: Encryption (AES-ECB, SHA-256) and the in-memory P-256 key of a regional read grant
- `jose` (pinned 0.3.8): assembles and verifies the compact ES256 request proof. Used with public keys only
- `json_canonicalizer` (pinned 1.1.0): canonical JSON for the proof header, claims and upload manifest. Never applied to a request body
- `app_links`: Custom-scheme deep links (`meshmapper-auth://callback`) for the portal sign-in return
- `flutter_secure_storage`: Keychain / Android Keystore storage for the portal app token

### Vendored `maplibre_gl` (`third_party/maplibre_gl`)

The app consumes upstream `0.27.1` through the local `dependency_overrides` path,
with `example/` and the Android/iOS `.gitignore` files omitted. The native delta
is confined to the two `MapLibreMapController` files, tagged `MESHMAPPER GUARD`:

- Android retains the `camera#move` and `camera#animate` guards. A missing map view
  or either dimension below one pixel completes the call with `false` before
  camera conversion. Upstream 0.27.1 still has no equivalent viewport check.
- iOS keeps upstream's central `camera#` deferral before camera conversion, but
  checks each bounds dimension below one point and limits each call to ten
  retries, spaced 16 ms apart. A permanently unusable viewport or a controller
  released while waiting completes the call with `false`. A viewport that becomes
  usable proceeds normally. Upstream only checks an exactly zero frame and
  redispatches indefinitely, leaving the Dart future unfinished on persistent
  layout failure. The retry bound is per call, not shared between camera calls.

These checks prevent a degenerate viewport from reaching native `unproject`,
which can produce NaN and an uncaught C++ `std::domain_error` (SIGABRT). Dart
cannot catch that native abort. The Dart `_mapHasRenderedOnce` / `_canAnimateCamera`
backstop in `map_widget.dart` remains in place.

The previous 0.25.0 vendor also carried ten Android returns after null-style
errors; the old documentation's claim that the camera guard was the only delta
was incorrect. Each site was checked against 0.27.1 and all ten are now retired:
`style#addImage`, `style#addImageSource`, `style#updateImageSource`,
`style#removeSource`, `style#removeLayer`, `style#setFilter`, `style#getFilter`,
and `layer#setVisibility` exit with `break` on `STYLE_NOT_READY`.
`style#addLayer` and `style#addLayerBelow` call `addRasterLayer`, which returns
`false` before accessing an unavailable style; both callers then report the
error and exit. No additional style-handler patch is carried.

**Native versions:** iOS is governed by
`third_party/maplibre_gl/ios/maplibre_gl/Package.swift`, which pins MapLibre
`6.28.0`; the podspec matches for CocoaPods consumers. Verify the actual Swift
package resolution when building this app. Android uses `android-sdk-opengl:13.5.0`,
including the app's explicit dependency for offline cache access. The previous
Android version was `12.3.1`. JDK 21 compiles the plugin; the app retains its
Java/Kotlin 17 targets.

**On upgrade:** compare against the upstream package, retain the camera guards
unless upstream provides equivalent persistent-viewport protection, and recheck
all native pins. `python3 -m unittest discover -s test/native` compiles and runs
the production Swift method's camera gate against controlled viewport and
lifetime scenarios on macOS. It does not replace real-device rendering checks.

## Development Workflow Requirements

### Debug Logging Convention (MANDATORY)

All debug log messages MUST include a tag in square brackets. Use the debug helper functions from `utils/debug_logger_io.dart`:

- `debugLog(message)` — General debug information
- `debugWarn(message)` — Warning conditions
- `debugError(message)` — Error conditions

```dart
debugLog('[BLE] Connection established');
debugLog('[GPS] Fresh position acquired: lat=45.12345');
debugWarn('[PING] GPS data is stale, requesting fresh position');
debugError('[API] Failed to post batch: $error');
```

**Required Tags:**

| Tag | Description |
|-----|-------------|
| `[BLE]` | Bluetooth connection and device communication |
| `[CONN]` | MeshCore connection protocol operations |
| `[SIRI]` | Siri App Intents bridge and snapshot publishing |
| `[EXTERNAL]` | External command execution (shared Siri/watch lane) |
| `[GPS]` | GPS/geolocation operations |
| `[PING]` | Ping sending and validation |
| `[RADMIN]` | Repeater administrators: admin session, claim and neighbour modules, the /repeater API, the Manage sheet |
| `[API QUEUE]` | API queue operations (batch posting) |
| `[RX BATCH]` | RX batch buffer operations |
| `[RX]` | RX packet handling and logging |
| `[TX]` | TX packet handling and logging |
| `[DECRYPT]` | Message decryption |
| `[CRYPTO]` | Cryptographic operations (SHA-256, AES) |
| `[UI]` | General UI updates (status bar, buttons, etc.) |
| `[CHANNEL]` | Passive channel filters |
| `[TIMER]` | Timer and countdown operations |
| `[WAKE LOCK]` | Wake lock acquisition/release (legacy, prefer `[WAKELOCK]`) |
| `[GEOFENCE]` | Geofence and distance validation |
| `[CAPACITY]` | Capacity check API calls |
| `[AUTO]` | Automatic mode operations (Active, Hybrid, Discovery or Trace) |
| `[INIT]` | Initialization and setup |
| `[AUTH]` | Authentication API operations |
| `[HEARTBEAT]` | Session heartbeat operations |
| `[API]` | General API operations |
| `[MODEL]` | Device model identification and power reporting |
| `[MAP]` | Map widget operations |
| `[DISC]` | Discovery ping operations |
| `[SCOPES]` | Scope discovery: the gate, the radio lease, the runner, the log entry |
| `[MAINTENANCE]` | Maintenance mode handling |
| `[RX FILTER]` | RX packet validation and carpeater filtering |
| `[AUDIO]` | Audio/sound notification operations |
| `[BACKGROUND]` | Background mode and foreground service |
| `[DEBUG]` | Debug file logging and submission |
| `[GRAPH]` | Noise floor graph operations |
| `[HYBRID]` | Hybrid mode ping alternation |
| `[OFFLINE]` | Offline mode operations |
| `[SCAN]` | BLE device scanning |
| `[WAKELOCK]` | Wake lock acquisition/release |
| `[WATCH]` | WatchConnectivity bridge: availability, snapshot delivery, wrist commands |
| `[ZONE]` | Zone checks, the visible zone transfer and the hidden handoff between members of a region group |
| `[LIVE ACTIVITY]` | ActivityKit bridge: sync, end, authorization failures, one line per publish and per held window |
| `[ACCOUNT]` | MyMeshMapper portal sign-in and companion device linking |

Never log without a tag.

### Describing Session State

There is no free-form status-string API (an older `statusMessage` / `StatusType`
/ `setStatus` shape was documented here but never existed in `lib/`). What the
session is doing is one value, resolved by `resolveSessionStatus` and read by
every surface. See **The One Session Status Model**. New UI that needs to say
what the session is doing reads that model rather than composing its own label,
so the surfaces stay in agreement. Transient user feedback (an error or an event
worth surfacing) goes to the error log, which is a separate concern.

### Documentation Update Requirements

When modifying code, update `DEVELOPMENT.md` (this file) for architectural changes.

### Documentation Checklist

- [ ] Added debug logging with tags to new code
- [ ] Updated `DEVELOPMENT.md` if architecture changed
- [ ] Added inline comments for complex logic
- [ ] Added Dart doc comments (`///`) for public APIs

### Code Style
- Use Dart documentation comments (`///`) for public classes and methods
- Prefer `async`/`await` over `.then()` chains
- Always wrap async operations in `try`/`catch` blocks
- Use `debugError()` for logging errors before handling
- State mutations via `AppStateProvider` with `notifyListeners()`

## Device Catalog

The catalog contract is `docs/DEVICE_CATALOG.md`.

The app has no bundled device list. `DeviceModelService` loads the last fully
validated server response from `SharedPreferences`, then starts one shared
10-second catalog refresh for the launch. It replaces memory and the cache only
after the whole response passes strict type, bound, and normalized-identity
validation (`DeviceCatalog.fromJson` in `lib/models/device_catalog.dart`: at most
500 devices, 50 aliases per device, 1 MiB encoded, no duplicate device ID and no
duplicate normalized identity). `initialize()` never throws. A platform-channel
failure or an unreadable preference store leaves the service with no storage and
no catalog, logged under `[MODEL]`, because app startup awaits this call and a
throw used to abort the rest of it: preferences, regional CARpeaters, repeater
claims, the remembered device and every listener below it were skipped, leaving
the app on defaults with no sign of why. A fetched catalog is published to memory
even when the cache write is refused, so a device that cannot persist still
recognizes radios for the rest of that launch.

A connect that finds no catalog cached arms one more refresh itself. At most one
per connect resolve, never while a refresh is in flight, and no sooner than
`connectRetryFloor` (30 s) after the previous refresh ended, so a dead link
cannot turn every connect into a fetch. Identification then waits at most
`connectWaitCap` (3 s) for a catalog to land, whatever deadline that refresh is
running to, and continues as unknown when the cap expires. The cap is sized
against `handshakeRerunWindow` in
`lib/services/bluetooth/ble_connect_retry_policy.dart` (20 s): resolution happens
at connection workflow step 4, before the first radio write of the handshake, and
spending a whole fetch deadline there would push a link that dies right after the
transport connect past the window that earns it a one-shot workflow rerun. The
fetch itself keeps running to its own deadline and lands in the cache for the
next connect.

Cache publication writes an inactive slot before switching the active pointer.
Startup reloads durable preferences before reading that pointer, because a failed
SharedPreferences write can still change its process cache. Legacy cached JSON
is retained as the fallback until a slot is successfully published.

Matching (`lib/services/device_model_matcher.dart`) is exact after shared
sanitization, approved build-suffix removal (a trailing
`(nightly|stable|dev)-<hex>`, case-insensitive) and ASCII-only normalization
(letters and digits, lower-cased). It considers manufacturer, short name, and
aliases, and recognizes a result only when exactly one device ID matches. There
is no partial or prefix fallback: a firmware identity the app does not recognize
is fixed by adding a server-side alias, not by loosening the match. Unknown or
unavailable-catalog paths remain connectable and preserve the existing manual
reporting-power flow. Recognition only selects the `power` and `txPower` values
reported to the API (`resolveReportingPower` in
`lib/services/reporting_power.dart`, where a saved per-radio override outranks
the matched model). Those figures, the PA amplifier models' included, live in the
server catalog; the app holds no power table of its own and never writes radio TX
settings.

Genuine unknown identities observed against a valid catalog enter a bounded,
versioned `SharedPreferences` outbox. The outbox is serialized, reports at most
once per normalized identity per launch, retains failed sends for a later launch,
and removes an item only after an exact `known`, `pending`, or `dismissed`
acknowledgement for the submitted generation. A successful catalog refresh
suppresses queued identities it now recognizes.

New observation generations combine a random launch nonce with a monotonic
counter. Evicting and reinserting an identity cannot reuse the token of an older
in-flight report. Positive integer generations from older saved outboxes remain
readable and can still be acknowledged on a later launch.

Network requests run outside the mutation chain. Acknowledgements re-enter it
before reading the stored generation and publishing a removal, so delayed writes
cannot overwrite newer observations or refresh cleanup. Failed local writes do
not dispatch a report or consume an attempt, and refresh recognition is checked
again after an observation finishes persisting.

The provider uses `preferencesForConnectingDevice` before online auth and
`prepareConnectedDevice` after every successful transport handshake. These
decisions live in `lib/providers/device_connection_setup.dart`: the current
radio's saved power overrides its selected model, and an unknown radio with no
saved choice clears the previous radio's configured flags. The post-connect
function also gates asynchronous unknown reporting on a completed connection.
Offline Mode follows the same post-connect decisions without the auth step.

## MeshMapper API Endpoints

**Base URL**: `https://meshmapper.net/`

**Credentials**: The retained browser client can read its Live App key from
`--dart-define=API_KEY=...`. Android and iOS builds carry no App key: Build.sh
passes only `APP_VERSION` and the release artifact check fails a build that
carries one (see "Release records"). The endpoints below describe the
released API.

- **POST /wardrive-api.php/status**: Check zone status (geo-auth)
- **POST /wardrive-api.php/auth**: Acquire/release session (geo-auth)
- **POST /wardrive-api.php/devices**: Refresh supported devices (public) or report an unknown
  identity. The mobile report is signed under `device.report` with an operation ID derived from
  the saved outbox entry, so a retry is the same operation. The browser report uses the App key
- **POST /wardrive-api.php/wardrive**: Submit wardrive data + heartbeat
- Wardrive auth: API key in JSON body (`key` field), NOT query string
- **GET https://<iata>.meshmapper.net/get_repeaters.php**: Region or group repeater list.
  The mobile app presents a regional read grant with a request proof and sends no key
  (see Signed request transport); `app_coverage.php` reads work the same way.
  The browser build sends the existing App key in `X-API-Key` on every request,
  including the first GPS zone check before connection. No portal login, session,
  regional Coverage key or enforcement-switch query is involved. The URL,
  `f_freq`/`f_bw`/`f_sf` filters, 15 second timeout and enabled-row parsing remain.
  Non-200 and transport/response failures throw `RepeaterFetchException`;
  401/403 explicitly identify authentication failure. Failed reads hold that host
  for 60 seconds, or the parsed `Retry-After` on 429 (75 second fallback, one hour
  cap), independently of wardrive backoff. There is no anonymous fallback or
  scheduled retry; later normal loads/refreshes can try again after the hold.
  The provider preserves a loaded list on refresh failure only while its zone
  and preset remain current, clears incompatible lists with a map notification,
  and drops in-flight results after either context changes. Both loading paths
  use the immutable `RepeaterListState` cache decisions, with all replacements
  and notifications owned by `AppStateProvider`. Overlapping failed requests
  retain the longest per-host backoff. Initial failures use
  the existing tagged load-error logging and remain eligible for a later check.
  Server header support and App-key quota isolation must be verified before
  rollout (MeshMapper/MeshMapper_Server#431). Server support ships with repeater
  enforcement OFF, followed by app 1.4.1 and authenticated integration checks.
  The operator enables the separate repeater enforcement switch only after the
  release and forced update. Other read API enforcement is independent.

### Maintenance Mode Response

All API endpoints may return maintenance mode:
```json
{
  "maintenance": true,
  "maintenance_message": "Scheduled maintenance until 3:00 PM EST",
  "maintenance_url": "https://meshmapper.net/status"
}
```
- **Disconnected**: Blocks connecting, shows maintenance message on Connection screen with suggestion to use Offline Mode
- **Connected**: Ends session, logs to error log, navigates to error log tab
- **Offline Mode**: Users can still wardrive in Offline Mode during maintenance and upload data later when service is restored

## Common Pitfalls

1. **Unified RX Handler accepts ALL packets** - No header filtering at entry point. Session log tracking filters headers internally.

2. **GPS freshness** - Pings use the five-second send check above. A fix can pass the 25 m movement check even if it is old. Zone checks and connect `/auth` use a separate 60-second limit and require accuracy within 50 m (`GpsService.isAccurateForZoneCheck`). The app uses the newest suitable fix (`bestRecentZoneCheckFix`) or waits briefly for one (4 s on connect). Before the first zone result, it shows the Weak GPS Signal state when accuracy is poor. A `gps_inaccurate` answer preserves any known zone result. The server also checks fix age.

3. **Control locking during ping lifecycle** - `sendPing()` disables all controls until API post completes. Must call unlock in ALL code paths (success/error).

4. **Disconnect cleanup has 3 different flows**:
   - **Unconfirmed uploads**: On manual disconnect, Close App or an ordinary failed reconnect, the online queue has up to five seconds to finish. Remaining eligible records go to Settings > Data > Offline Sessions for manual retry on the original server. A timeout can mean the server accepted the request but its reply was lost. Check the map before retrying. On mobile a batch that may have reached the server is not copied there: it is kept back, shown as Unconfirmed Uploads in Settings > Data, and settled by the server's record when that radio and account connect again (see API Queue System). Session-bound TX tags cannot be replayed. Forced drops, including stationary revocation, do not use this fallback.
   - **User disconnect** stops auto-ping, the noise floor session and the iOS per-mode service. Flush the RX logger, drain and preserve the queue, then release the session. Close the radio, dispose services and reset state. Android stops its session service after upload and release.
   - **Unexpected BLE disconnect**: Partial cleanup: preserves API session, API queue, and noise floor session for reconnection. Stops timers, disposes BLE-dependent objects (Android's session service and iOS's per-mode service keep running, so the process stays alive through the reconnect window), then starts auto-reconnect with exponential backoff (max 30s timeout; a connect still in flight when it runs out gets one 15 s grace). On reconnect success, restores auto-ping if it was active. The provider disposes the `PingService` here without a force disable, so `PingService.dispose()` itself bumps the send epoch and clears the modes, and no parked send can re-arm a lane. Three drops in a row each within 30 s of a reconnect success give up (`ReconnectFlapGuard`, error-log entry naming the radio's power and battery).
   - **Lost iOS pairing** (Apple error 14) stops retries and shows how to forget the companion in Bluetooth settings and pair it again. Auto-reconnect releases the session through normal disconnect cleanup. An encryption timeout (error 15) can still retry without removing the pairing.
   - **Reconnect failure or abandonment** runs the same queue preservation, releases the session and resets the antenna preference. An abandon that catches a connect in flight bumps `_connectGeneration` and cancels the BLE connect, so the stale attempt touches nothing a newer connection owns: a disposed `MeshCoreConnection` writes no frame and leaves the transport alone when its workflow fails. The abandon disposes the stale attempt's connection at once, not at the end of the cleanup's awaits, and that attempt's auth callback answers `superseded` without calling the API (an answer already on its way is not stored as the app's session). A connect the user starts during the cleanup moves the generation, and the cleanup's end then disposes only the connection, ping service and transport it started with, leaving the new ones alone. `connectViaTcp` checks the generation as `connectToDevice` does: a superseded TCP attempt moves no step, shows no error card and closes only the socket it opened. A user Cancel plays no disconnect alert.

   Auto-reconnect retains the queue. A signed disconnect leaves unsaved observations in their original owner box.

5. **Platform-specific Bluetooth classes** - `lib/main.dart` is the one place that picks `MobileBluetoothService` (`mobile_bluetooth.dart`) or `WebBluetoothService` (`web_bluetooth.dart`) by `kIsWeb`. Everywhere else depend on the abstract `BluetoothService` / `CompanionTransport` and never construct or import a platform class.

6. **Hive model generation required** - After modifying `@HiveType` classes, run `flutter pub run build_runner build --delete-conflicting-outputs`.

7. **Web Bluetooth requires HTTPS** - Development uses `flutter run -d chrome` which works, but production deployment needs HTTPS.

## Key File Reference

- `lib/main.dart` - App entry point, platform detection, theme
- `lib/providers/app_state_provider.dart` - Global state management
- `lib/screens/settings_screen.dart` - Settings tab: one row per settings folder, each opening a page under `lib/screens/settings/`
- `lib/screens/settings/` - Settings folder pages (General, Map, Wardriving, Data, API Endpoints, MeshMapper Account, Installation Status, About & Support, Developer Tools) plus the shared section card and auto-ping lock banner
- `lib/services/meshcore/connection.dart` - 9-step connection workflow, MeshCore protocol
- `lib/services/meshcore/unified_rx_handler.dart` - Packet routing (TX vs RX)
- `lib/services/meshcore/tx_tracker.dart` - Repeater echo detection (5s window)
- `lib/services/meshcore/disc_tracker.dart` - Discovery response tracking (7s window)
- `lib/services/app_auth/tag_reservations.dart` and `drive_deadline.dart` manage issued tags, pending TX and transmit permits.
- `lib/services/app_auth/signed_transport.dart` - `SignedTransport`, `PreparedOperation`, `RequestProof`, `ReadGrants`: the signed path for every protected mobile request
- `lib/services/scope_discovery/scope_regions_codec.dart` - Repeater scope reply codec: builds the regions request, parses the byte-faithful reply, the server's token rule
- `lib/services/meshcore/scope_lease.dart` - The short radio lease a scope request borrows: admission, the write gate, the hold cap, the request/restore frames
- `lib/services/scope_discovery/scope_discovery_rules.dart` - The due rule, the phone-side answer cache (including the no-answer hold), the per-device-hour upload budget
- `lib/services/scope_discovery/scope_runner.dart` - One discovery sweep's scope runner: choosing repeaters, the answer wait, the hard stop, persistence
- `lib/services/scope_discovery/scope_lifecycle.dart` - The scope discovery gate and the provider's lifecycle wiring: stop events, borrowed-route bookkeeping, the repeater refresh discard, the periodic repeater refresh timer
- `lib/services/scope_discovery/scope_provider_support.dart` - Pure helpers behind the provider's scope discovery wiring: server info lookup, refresh staleness at connect/mode-start, the mode-start refresh plan
- `lib/models/scope_log_entry.dart` - `ScopeLogEntry` / `ScopeLogOutcome` and the scope log's own capped list store
- `lib/widgets/scope_discovery_firmware_note.dart` - The firmware-floor note shown under the Scope Discovery switch
- `lib/services/meshcore/rx_logger.dart` - Passive observation logging
- `lib/services/transport/companion_transport.dart` - Transport-agnostic interface for companion connections
- `lib/services/transport/stream_frame_codec.dart` - TCP/USB Serial framing codec
- `lib/services/transport/stream_transport_base.dart` - Shared base for TCP/USB Serial transports
- `lib/services/transport/tcp_service.dart` - TCP socket transport with saved connections
- `lib/services/transport/android_serial_service.dart` - USB Serial transport for Android (USB OTG)
- `lib/services/transport/web_serial_service.dart` - USB Serial transport for Web (Web Serial API)
- `lib/services/ping_service.dart` - TX/RX/Discovery ping orchestration
- `lib/services/status/session_status_resolver.dart` - The one session model: pure `resolveSessionStatus` (glance answer plus four lanes)
- `lib/services/status/session_status.dart` - `SessionStatus` / `LaneStatus` / `SessionActivity` types
- `lib/services/status/session_phase_resolver.dart` - Projects the model to the glance title and detail (Live Activity, watch, Siri)
- `lib/services/status/ping_control_labels.dart` - The in-app button labels and countdowns, read from the model's lanes
- `lib/services/status/android_notification.dart` - Pure title/body for the Android foreground notification
- `lib/services/gps_service.dart` - GPS tracking and geofencing
- `lib/services/fix_altitude.dart` - The rule that labels a fix's altitude with its reference (msl or ellipsoid) and accuracy, or unknown
- `lib/services/fix_altitude_resolver.dart` - Per-fix store of resolved altitude references, background Android read, source generation
- `lib/services/android_altitude_channel.dart` - Dart side of the `meshmapper/altitude` channel that describes the last Android fix
- `lib/services/recent_coverage_service.dart` - Smart Pinging lookup: recently covered cells from filtered z13 tiles
- `lib/services/airborne_release.dart` - Pure builder for the airborne session-end text and release telemetry
- `lib/services/disconnect_alert_decision.dart` - Pure staleness rule for the disconnect alert, so a beep delayed by a suspended process is never played
- `lib/services/session_recovery_join.dart` - Pure rule for what a `session_expired` does while a recovery, or a group handoff, already holds the recovery slot
- `lib/services/api_queue_service.dart` - Persistent upload queue
- `lib/services/device_model_service.dart` - Device catalog cache, launch and connect-time refresh, unknown-device outbox
- `lib/services/device_model_matcher.dart` - Shared identity sanitization, normalization and exact catalog match
- `lib/models/device_catalog.dart` - Validated catalog envelope and its bounds
- `lib/models/device_model.dart` - One validated catalog device record
- `lib/services/reporting_power.dart` - Reporting-only power resolution with the per-radio override precedence
- `lib/providers/device_connection_setup.dart` - Pure pre-auth and post-connect device decisions
- `lib/services/background_service.dart` - Background operation (Android foreground service, iOS background modes)
- `lib/services/audio_service.dart` - Sound notifications for TX/RX events
- `lib/services/offline_session_service.dart` - Offline wardriving session storage
- `lib/services/debug_file_logger.dart` - Debug log file rotation and upload
- `lib/services/debug_submit_service.dart` - Bug report submission (4-step workflow)
- `lib/services/gps_simulator_service.dart` - GPS simulation for testing
- `lib/services/wakelock_service.dart` - Screen wake lock during auto-ping
- `lib/services/portal_account_service.dart` - MyMeshMapper portal lane (PKCE sign-in, nonce/link/unlink/me/logout)
- `lib/services/portal_token_store.dart` - Keychain/Keystore storage for the portal token and pending PKCE pair
- `lib/services/link_decision.dart` - Pure decision for whether to offer a device link
- `lib/services/repeater_admin/repeater_admin_session.dart` - Repeater admin session: contact, login, ACL proof, route, neighbour pager over the mesh
- `lib/services/repeater_admin/repeater_admin_module.dart` - ClaimModule and NeighboursModule: one payload per server action
- `lib/services/repeater_admin/repeater_admin_api.dart` - The /repeater leg (claim, unclaim, mine, neighbours) and its refusal mapping
- `lib/services/repeater_admin/repeater_admin_models.dart` - Repeater admin models, request builders and reply parsers
- `lib/services/repeater_admin/manage_target.dart` - Pure Manage-target resolver and the shared block reason
- `lib/widgets/repeater_admin_sheet.dart` - The Manage bottom sheet
- `lib/utils/pkce.dart` - RFC 7636 S256 PKCE pair generation
- `lib/services/watch/watch_bridge_service.dart` - WatchConnectivity transport: throttle, dedupe, movement gate, map-geo lease, command admission
- `lib/services/watch/watch_models.dart` - Watch wire contract and shared start-admission resolver
- `lib/services/watch/watch_geo_builder.dart` - Ping/repeater/heard geography for the wrist, with wire caps
- `lib/services/watch/watch_color.dart` - Wire colour projection shared with the phone map
- `lib/services/live_activity/live_activity_service.dart` - ActivityKit bridge: preflight urgency, throttle, dedupe, unavailable backoff
- `lib/services/live_activity/live_activity_heard.dart` - The Live Activity's heard rows, read from the map's Top Heard box (shared with the watch)
- `lib/services/live_activity/live_activity_models.dart` - Live Activity snapshot model and urgency keys
- `lib/services/external_surfaces/external_surface_publisher.dart` - Shared publish pipeline (preflight dedupe, throttle, retry) behind watch, Live Activity, and Siri snapshots
- `lib/services/external_surfaces/geo/external_surface_geo_builder.dart` - Ping/repeater/heard geography for external surfaces, with wire caps (was watch_geo_builder)
- `lib/services/external_commands/external_session_commands.dart` - Shared Siri/watch session-command admission and deadline rules
- `lib/services/external_commands/external_command_models.dart` - External command wire model, refusal reasons, and voice copy
- `lib/services/app_intents/app_intent_bridge_service.dart` - Siri method channel: command decode, dedupe, snapshot publish
- `lib/services/app_intents/siri_snapshot_builder.dart` - App Group snapshot content (recent heard, repeater catalogue, counts)
- `lib/services/app_intents/last_companion_connection.dart` - Connect-last-companion admission for the Siri intent
- `lib/screens/watch_diagnostics_screen.dart` - Watch transport diagnostics (Settings)
- `lib/services/meshcore/packet_validator.dart` - Packet validation and carpeater filtering
- `lib/services/meshcore/regional_carpeater_filter.dart` - The region's shared CARpeater list: own-key exclusion, hop-prefix and full-key matching
- `lib/models/repeater_scope.dart` - A repeater's confirmed scopes and default from the repeater list, and the detail sheet's chip order
- `lib/widgets/repeater_scope_chips.dart` - The repeater detail sheet's Scopes chip row
- `lib/utils/public_key.dart` - Full public key normalization (upper-case 64 hex)
- `lib/utils/zone_group.dart` - The zone's multi-region group: `parseZoneGroup`, the short label, the zone-move classifier and the handoff fallback rule
- `lib/utils/repeater_marker_style.dart` - Repeater marker geometry, the five-state colour registry, and the cluster dominant/presence expressions
- `lib/utils/cluster_spread.dart` - The zoom that pulls a repeater cluster apart, deciding zoom-vs-spread on tap
- `lib/utils/repeater_marker_painter.dart` - Draws the repeater chip, the cluster badge disc and its presence dots
- `lib/utils/repeater_nicknames.dart` - Personal repeater nicknames: `RepeaterNicknames.sanitize`, the 8-character cap, and resolution of a heard row to its nickname
- `lib/widgets/repeater_nickname_dialog.dart` - The dialog that sets or removes a nickname, shared by the map sheet and Settings
- `lib/widgets/repeater_nickname_widgets.dart` - `RepeaterHexBadge`, `RepeaterNicknameTag` and `RepeaterNicknameButton`, the pieces the nickname UI is drawn from
- `lib/screens/settings/repeater_nicknames_page.dart` - Settings > Map > Repeater Nicknames: the list with add, edit, remove and Undo
- `lib/models/noise_floor_session.dart` - Noise floor session data models
- `lib/widgets/noise_floor_chart.dart` - Noise floor graph visualization
