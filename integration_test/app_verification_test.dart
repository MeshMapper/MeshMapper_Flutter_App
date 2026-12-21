// The owner's walk through app verification on the dev server, on a real
// phone. It starts the real app and watches it while the owner (in the app)
// and the operator (in Master Admin) do each step. It never presses a button
// and never sends a request of its own.
//
// It is a second entry point for the ordinary debug app, not a test suite:
// the app runs exactly as it always does and this script reads its state
// once a second.
//
//   flutter run -d <device> -t integration_test/app_verification_test.dart \
//     --dart-define=MM_VERIFICATION_DEV_SERVER=<the dev server's domain>
//
// Stop it with q. `flutter run` leaves the app and its data on the phone, so
// the next run carries on from what this one left. Do not start this file
// with the test command: on a phone that command removes the app, and every
// saved drive with it, when it ends. As the project stands the test command
// refuses to start, because the package it needs is deliberately not a
// dependency (it would be linked into iOS release builds).
//
// OFF BY DEFAULT. Without the define it prints one notice and does nothing:
// no app start, no storage access, no request. The define must be exactly
// the dev server's domain (ServerConfig.devDomain). The Live domain, an
// address, or any other value is refused before anything starts. With the
// define, the app is started only if the server saved on this phone is
// already the dev server; otherwise the walk stops before the app runs, so
// it can never make the app talk to Live.
//
// BEFORE YOU RUN IT
//  1. Use a phone kept for testing, or upload every one of its saved drives
//     first. If the phone already holds the app signed with a different key
//     (a store build, the official APK, a debug build from another
//     computer), the install fails on Android and the tool then removes that
//     app, with its saved drives, its installation key and its server
//     selection, before it installs this one. iOS has not been checked:
//     assume the same.
//  2. Do every run from the same computer, so each one is signed with the
//     same debug key, installs over the last one and keeps its data.
//  3. This is always a debug build, never an official one. The "verified"
//     role only works if the dev server has been set up to accept it: on
//     Android its release records must list this computer's debug signing
//     certificate and this build number, and on iOS its verifier must accept
//     the App Attest development environment (a TestFlight or App Store
//     build uses production). Dev may accept both environments.
//     Ask the operator before you start.
//  4. For the "personal" role on a phone that could be verified, add
//     --dart-define=PERSONAL_CLIENT=true, as for any personal build.
//  5. Some stages are their own run. Name them with MM_VERIFICATION_STAGES
//     and run again; the app and its data stay on the phone in between.
//     - manual_review and trusted_developer start from an installation that
//       has never asked for approval. Upload saved drives first, then
//       remove the app yourself before that run.
//     - upgrade_migration: first install, with plain `flutter run` from the
//       same computer, a debug build of the last version that still used
//       the App key. In it select the dev server and save a drive in
//       Offline Mode. Then run this stage alone from the current version.
//       That is an update between two debug builds. An update from one
//       store build to the next is a separate check.
//     - offline_upload_without_companion and late_retry may follow a run
//       that saved the drive they need.
//
// Optional defines:
//   MM_VERIFICATION_ROLE=verified|personal   which kind of installation this
//       phone has. "verified" (default) is one the dev server verifies by
//       platform evidence, see 3. "personal" uploads through account
//       approval, see 4. Stages for the other role are reported as not run.
//   MM_VERIFICATION_STAGES=a,b,c             run only these stages.
//   MM_VERIFICATION_WAIT_MINUTES=10          how long a stage waits for a
//       person (1 to 60).
//
// The log prints one "[WALK]" line per step. A result is "pass", "not run"
// or "FAIL:" followed by a fixed sentence from this file or the type of an
// unexpected error. It never holds an installation, approval, account or
// session id, a token or a position, so the summary at the end is safe to
// copy into the acceptance record. What the walk can see is this phone
// only: every check of coverage, credit and other phones stays with the
// operator, and each stage says so.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:mesh_mapper/main.dart' as app;
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/native_storage.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:provider/provider.dart';

/// The opt-in. Empty in every ordinary build and test run.
const String target = String.fromEnvironment('MM_VERIFICATION_DEV_SERVER');
const String _role = String.fromEnvironment('MM_VERIFICATION_ROLE');
const String _stages = String.fromEnvironment('MM_VERIFICATION_STAGES');
const String _wait = String.fromEnvironment('MM_VERIFICATION_WAIT_MINUTES');

/// How long a "nothing may change" observation lasts. Longer than one
/// heartbeat, so a refusal would have had time to arrive.
const Duration _observe = Duration(seconds: 90);

const String offNotice =
    '[WALK] Off: no MM_VERIFICATION_DEV_SERVER define. Nothing was started '
    'and nothing was sent. See the top of this file.';

class WalkGate {
  const WalkGate._(this.open, this.refusal);

  /// True only for the dev server's own domain.
  final bool open;

  /// Null when the walk is simply off. A sentence when the define names
  /// something the walk must never be pointed at.
  final String? refusal;

  static WalkGate decide(String value) {
    if (value.isEmpty) return const WalkGate._(false, null);
    if (value == ServerConfig.devDomain) return const WalkGate._(true, null);
    return const WalkGate._(
        false,
        'MM_VERIFICATION_DEV_SERVER must be exactly the dev server\'s domain. '
        'The walk never runs against Live or any other site.');
  }
}

/// Checked after the saved server has been read and before the app starts.
String? preflight({required bool savedDev, required bool activeDev}) =>
    savedDev && activeDev
        ? null
        : 'This phone is not set to the dev server. Open the app normally, '
            'select the dev server in its developer settings, close it and '
            'run the walk again. The walk does not change the server itself.';

enum WalkRole { verified, personal }

WalkRole roleFrom(String value) => switch (value) {
      '' || 'verified' => WalkRole.verified,
      'personal' => WalkRole.personal,
      _ => throw ArgumentError.value(
          value, 'MM_VERIFICATION_ROLE', 'use verified or personal'),
    };

Duration waitFrom(String value) {
  if (value.isEmpty) return const Duration(minutes: 10);
  final minutes =
      RegExp(r'^[0-9]{1,2}$').hasMatch(value) ? int.parse(value) : 0;
  if (minutes < 1 || minutes > 60) {
    throw ArgumentError.value(
        value, 'MM_VERIFICATION_WAIT_MINUTES', 'use 1 to 60');
  }
  return Duration(minutes: minutes);
}

List<WalkStage> selectStages(String value) {
  if (value.isEmpty) return stages;
  final names = value.split(',');
  for (final name in names) {
    if (!stages.any((s) => s.id == name)) {
      throw ArgumentError.value(
          value, 'MM_VERIFICATION_STAGES', 'unknown stage "$name"');
    }
  }
  return stages.where((s) => names.contains(s.id)).toList();
}

class WalkStage {
  const WalkStage(
      this.id, this.role, this.instruction, this.expected, this.run);

  final String id;

  /// Null: any phone.
  final WalkRole? role;

  /// What the owner and the operator do. Shown before the stage waits.
  final String instruction;

  /// What must be true for the stage to pass, in words.
  final String expected;

  final Future<void> Function(Walk walk) run;
}

/// Why a stage did not pass. The message is always a sentence written in
/// this file. It never carries a value read from the app.
class WalkFailure implements Exception {
  const WalkFailure(this.message);

  final String message;
}

// Match a recording locally across immutable session updates. Neither the key
// nor the checkpoint is printed, even on failure.
typedef DriveKey = (String, DateTime);
typedef DriveState = ({bool uploaded, Object? checkpoint});

/// What a stage may read: the running app on a phone, a stand-in on the
/// host. Read only.
abstract interface class WalkView {
  bool get onDev;
  bool get enrolled;
  bool get personal;
  AuthStatus? get status;
  bool get hasApplication;
  String? get installId;
  String? get approvalId;
  int get generation;
  bool get connected;
  bool get offlineMode;
  bool get txAllowed;
  bool get listeningOnly;
  bool get portalSignedIn;
  bool get settingsLoaded;
  bool get installationLoaded;
  DateTime? get lastRx;
  Map<DriveKey, DriveState> get recordings;
  bool get savingDrive;
  bool get appKeyPresent;
  Future<bool> retiredKeyAbsent();
}

class _AppView implements WalkView {
  _AppView(this._app);

  final AppStateProvider _app;

  @override
  bool get onDev => ServerConfig.isDev;
  @override
  bool get enrolled => _app.grants?.enrolled ?? false;
  @override
  bool get personal => _app.grants?.personal ?? false;
  @override
  AuthStatus? get status => _app.grants?.status;
  @override
  bool get hasApplication => _app.grants?.hasApplication ?? false;
  @override
  String? get installId => _app.installationStore?.state?.installId;
  @override
  String? get approvalId => _app.installationStore?.state?.approvalId;
  @override
  int get generation => _app.installationStore?.state?.generation ?? 0;
  @override
  bool get connected => _app.isConnected;
  @override
  bool get offlineMode => _app.offlineMode;
  @override
  bool get txAllowed => _app.txAllowed;
  @override
  bool get listeningOnly => _app.listeningOnly;
  @override
  bool get portalSignedIn => _app.isPortalLoggedIn;
  @override
  bool get settingsLoaded => _app.preferencesLoaded;
  @override
  bool get installationLoaded => _app.grants != null;
  @override
  DateTime? get lastRx => _app.rxLogEntries.lastOrNull?.timestamp;
  // Each delivery checkpoint replaces the immutable journal map. Use an
  // opaque token so the walk never retains the contents of an old request.
  final _checkpoints = Expando<Object>();
  @override
  Map<DriveKey, DriveState> get recordings => {
        for (final s in _app.offlineSessions)
          if (!_app.isRecordingSession(s.filename))
            (s.filename, s.createdAt): (
              uploaded: s.uploaded,
              checkpoint: s.delivery.isEmpty
                  ? null
                  : (_checkpoints[s.delivery] ??= Object()),
            ),
      };
  @override
  bool get savingDrive =>
      _app.isUploadingOfflineSession || _app.hasUnsavedSessions;
  @override
  bool get appKeyPresent => ServerConfig.apiKey.isNotEmpty;
  @override
  Future<bool> retiredKeyAbsent() async =>
      await const NativeAuthStorage().readRetiredDevKey() ==
      RetiredKeyPresence.absent;
}

/// One stage's view of the app, with the two ways a stage waits.
class Walk {
  Walk(this.view, this.wait,
      {Future<void> Function(Duration)? pause,
      Duration Function()? elapsed,
      void Function(String)? log})
      : _pause = pause ?? Future<void>.delayed,
        _elapsed = elapsed ?? _stopwatch(),
        _log = log ?? debugPrint;

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final WalkView view;
  final Duration wait;
  final Future<void> Function(Duration) _pause;
  final Duration Function() _elapsed;
  final void Function(String) _log;

  bool get enrolled => view.enrolled;
  bool get personal => view.personal;
  AuthStatus? get status => view.status;
  bool get driving => view.connected && !view.offlineMode;

  /// A healthy installation of this phone's kind, with nothing held.
  bool get clear => enrolled && status == null;

  void say(String line) => _log('[WALK]   $line');

  /// Fails the stage with [reason], a fixed sentence, unless [ok].
  void need(bool ok, String reason) {
    if (!ok) throw WalkFailure(reason);
  }

  void onDev() =>
      need(view.onDev, 'The app left the dev server during the walk. Stopped.');

  /// Wait for a person. Fails when [never] turns true first.
  Future<void> until(String what, bool Function() done,
      {bool Function()? never, String? neverMeans, Duration? within}) async {
    say('waiting: $what');
    final start = _elapsed();
    final limit = within ?? wait;
    while (true) {
      onDev();
      if (never != null && never()) {
        throw WalkFailure(neverMeans ?? 'not allowed: $what');
      }
      if (done()) {
        say('seen: $what');
        return;
      }
      if (_elapsed() - start >= limit) {
        throw WalkFailure(
            'Timed out after ${limit.inMinutes} min waiting for: $what');
      }
      await _pause(const Duration(seconds: 1));
    }
  }

  /// Nothing may change for [time].
  Future<void> holds(String what, bool Function() stays,
      {Duration time = _observe}) async {
    say('watching for ${time.inSeconds} s: $what');
    final start = _elapsed();
    while (_elapsed() - start < time) {
      onDev();
      need(stays(), 'Did not hold: $what');
      await _pause(const Duration(seconds: 1));
    }
    say('held: $what');
  }
}

/// Runs one stage and words its result. The result is "pass" or "FAIL: "
/// with a fixed sentence, or with the type alone of an unexpected error,
/// whose text could carry private detail.
Future<String> outcomeOf(WalkStage stage, Walk walk) async {
  try {
    walk.onDev();
    await stage.run(walk);
    return 'pass';
  } on WalkFailure catch (e) {
    return 'FAIL: ${e.message}';
  } catch (e) {
    return 'FAIL: unexpected ${e.runtimeType}';
  }
}

Future<void> _verifiedEnrollment(Walk w) async {
  await w.until('a verified installation with an open drive',
      () => w.clear && !w.personal && w.driving,
      never: () => w.personal,
      neverMeans: 'This phone enrolled through an account, not by platform '
          'verification. Run it with MM_VERIFICATION_ROLE=personal.');
  w.need(w.view.approvalId == null,
      'a verified installation carries no account approval');
}

Future<void> _portalLogout(Walk w) async {
  w.need(w.clear && !w.personal && w.driving,
      'needs the open verified drive from verified_enrollment');
  final install = w.view.installId;
  final generation = w.view.generation;
  await w.until('portal sign-in in the app', () => w.view.portalSignedIn);
  await w.holds('the drive is unaffected by signing in',
      () => w.driving && w.clear && !w.personal,
      time: const Duration(seconds: 20));
  await w.until('portal sign-out in the app', () => !w.view.portalSignedIn);
  await w.holds('uploads continue after sign-out',
      () => w.driving && w.clear && !w.personal);
  w.need(w.view.installId == install && w.view.generation == generation,
      'signing out must not change the installation');
  w.need(w.view.approvalId == null,
      'signing in and out must not attach an account approval');
}

Future<void> _approvalOn(Walk w) async {
  await w.until('an approved personal installation',
      () => w.clear && w.personal && w.view.approvalId != null,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'The request went to manual review although automatic '
          'approval should be on.');
}

Future<void> _approvalOff(Walk w) async {
  // The provider can mount before the saved installation is available.
  // Wait only for storage, so a new approval cannot satisfy this check.
  await w.until(
      'the installation store to open', () => w.view.installationLoaded,
      within: const Duration(minutes: 1));
  w.need(w.clear && w.personal && w.view.approvalId != null,
      'needs the approved installation from account_approval_on');
  final approval = w.view.approvalId;
  await w.until('a drive open on the approved installation', () => w.driving);
  await w.until('that drive stopped', () => !w.view.connected);
  await w.until('a new drive open with automatic approval off',
      () => w.driving && w.clear,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'An installation approved earlier was sent back to review.');
  w.need(w.view.approvalId == approval,
      'the earlier approval must still be the one in use');
}

Future<void> _manualReview(Walk w) async {
  await w.until('a request waiting for review',
      () => w.status == AuthStatus.approvalPending && w.view.hasApplication);
  await w.holds('no online drive while the request waits', () => !w.driving,
      time: const Duration(seconds: 30));
  w.say('PENDING SEEN. Operator: approve it in the queue now.');
  await w.until('the approval collected by the app',
      () => w.clear && w.personal && w.view.approvalId != null);
}

Future<void> _trustedDeveloper(Walk w) async {
  await w.until('an approval without review for a trusted developer',
      () => w.clear && w.personal && w.view.approvalId != null,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'A trusted developer was sent to manual review.');
}

Future<void> _revokeAndRestore(Walk w) async {
  await w.until(
      'an open drive on this installation', () => w.clear && w.driving);
  final install = w.view.installId;
  await w.until('the revocation reaching the app',
      () => w.status == AuthStatus.installRevoked);
  await w.until('transmit stopped', () => !w.view.txAllowed,
      within: const Duration(minutes: 1));
  await w.holds('the revoked installation stays refused',
      () => w.status == AuthStatus.installRevoked && !w.view.txAllowed,
      time: const Duration(seconds: 30));
  w.say('REVOCATION SEEN. Operator: restore the installation now. '
      'Owner: then verify again in the app.');
  await w.until('a fresh grant after the restore', () => w.clear);
  w.need(
      w.view.installId == install, 'a restore must keep the same installation');
}

Future<void> _secondPhone(Walk w) async {
  await w.until('an open drive on this phone', () => w.clear && w.driving);
  w.say('Connect the second phone with the same radio now, drive for a '
      'minute, then disconnect it.');
  await w.holds(
      'this drive is untouched by the second phone', () => w.driving && w.clear,
      time: const Duration(minutes: 3));
}

Map<DriveKey, DriveState> _pending(Walk w) => {
      for (final entry in w.view.recordings.entries)
        if (!entry.value.uploaded) entry.key: entry.value,
    };

bool _uploaded(Walk w, Iterable<DriveKey> drives) {
  if (w.view.savingDrive) return false;
  final now = w.view.recordings;
  return drives.any((key) => now[key]?.uploaded == true);
}

Future<void> _offlineWithoutCompanion(Walk w) async {
  await w.until('a saved offline drive', () => _pending(w).isNotEmpty);
  await w.until('the radio disconnected', () => !w.view.connected);
  final waiting = _pending(w);
  await w.until('a saved drive uploaded with no radio connected',
      () => _uploaded(w, waiting.keys),
      never: () => w.view.connected);
  w.need(w.status == null, 'the upload must leave nothing held');
}

Future<void> _upgradeMigration(Walk w) async {
  w.need(!w.view.appKeyPresent, 'no App key may remain after the update');
  w.need(await w.view.retiredKeyAbsent(),
      'the retired dev key must be gone from secure storage');
  await w.until('the app settings loaded', () => w.view.settingsLoaded);
  final waiting = _pending(w);
  w.need(
      waiting.isNotEmpty,
      'drives saved by the old build must still be queued. Run this stage '
      'alone, right after updating in place with saved drives.');
  await w.until('an old saved drive uploaded after enrollment',
      () => w.enrolled && _uploaded(w, waiting.keys));
  w.need(w.status == null, 'the upload must leave nothing held');
}

Future<void> _lateRetry(Walk w) async {
  await w.until('a saved drive waiting to upload',
      () => !w.view.savingDrive && _pending(w).isNotEmpty);
  final waiting = _pending(w);
  w.say(
      'Start the upload and interrupt the network. Wait for the retry prompt.');
  late DriveKey drive;
  late Object attempt;
  // A smaller queue could mean deletion. Require a new delivery checkpoint
  // from an attempt that ended with the original recording still pending.
  await w.until('an interrupted upload', () {
    if (w.view.savingDrive) return false;
    final now = w.view.recordings;
    for (final entry in waiting.entries) {
      final state = now[entry.key];
      w.need(state != null && !state.uploaded,
          'A saved drive disappeared or uploaded before interruption.');
      final checkpoint = state?.checkpoint;
      if (checkpoint != null && checkpoint != entry.value.checkpoint) {
        drive = entry.key;
        attempt = checkpoint;
        return true;
      }
    }
    return false;
  });
  await w.holds('the interrupted drive is kept on the phone', () {
    final state = w.view.recordings[drive];
    return !w.view.savingDrive &&
        state?.uploaded == false &&
        state?.checkpoint == attempt;
  }, time: const Duration(minutes: 2));
  w.say('Restore the network and retry the interrupted drive now.');
  await w.until('the retried upload finished', () => _uploaded(w, [drive]));
  w.need(w.status == null, 'the upload must leave nothing held');
}

Future<void> _tagsAndOutage(Walk w) async {
  // The server permission can remain true after the local deadline.
  bool transmittingAllowed() => w.view.txAllowed && !w.view.listeningOnly;
  bool disconnected() => !w.driving;
  await w.until('an open drive that may transmit',
      () => w.clear && w.driving && transmittingAllowed());
  w.say('Cut cellular and Wi-Fi now. Keep Bluetooth on and keep driving.');
  await w.until('transmit stopped at the deadline', () => w.view.listeningOnly,
      never: disconnected);
  // The queue can grow before the cutoff, or from discoveries alone.
  final previous = w.view.lastRx;
  await w.until('a new receive log entry after transmission stopped', () {
    final latest = w.view.lastRx;
    return latest != null && (previous == null || latest.isAfter(previous));
  },
      never: () => disconnected() || !w.view.listeningOnly,
      neverMeans: 'The pause ended before a new receive entry was logged.');
  w.say('Restore the network within 30 minutes of the outage starting.');
  await w.until('the same drive transmitting again',
      () => w.clear && transmittingAllowed(),
      never: disconnected);
}

/// The script, in the order a full walk runs it.
const List<WalkStage> stages = [
  WalkStage(
      'verified_enrollment',
      WalkRole.verified,
      'Owner: with the radio paired and inside a dev zone, connect and start '
          'a drive. Do not sign in to the portal.',
      'The installation enrolls by platform verification, with no account, '
          'and the drive opens. Operator checks the enrollment outcome in '
          'Master Admin.',
      _verifiedEnrollment),
  WalkStage(
      'portal_logout',
      WalkRole.verified,
      'Owner: while the drive runs, sign in to the portal in the app, then '
          'sign out again.',
      'The drive keeps uploading through sign-in and sign-out and the '
          'installation does not change. Operator checks the drive carries '
          'no account.',
      _portalLogout),
  WalkStage(
      'account_approval_on',
      WalkRole.personal,
      'Operator: automatic approval ON. Owner: choose personal uploads, sign '
          'in and allow it in the browser.',
      'The installation is approved at once, without review.',
      _approvalOn),
  WalkStage(
      'account_approval_off',
      WalkRole.personal,
      'Operator: switch automatic approval OFF. Owner: start a drive, stop '
          'it, start another.',
      'An installation approved earlier keeps working with no new approval.',
      _approvalOff),
  WalkStage(
      'manual_review',
      WalkRole.personal,
      'Automatic approval still OFF. Owner: on a fresh install, request '
          'personal uploads. Operator: approve only when the log says '
          'PENDING SEEN. Run this stage alone.',
      'The request waits, no online drive opens while it waits, and the app '
          'collects the approval after the operator decides.',
      _manualReview),
  WalkStage(
      'trusted_developer',
      WalkRole.personal,
      'Operator: mark the owner account as a trusted developer, automatic '
          'approval still OFF. Owner: on a fresh install, request personal '
          'uploads. Run this stage alone.',
      'The request is approved without review.',
      _trustedDeveloper),
  WalkStage(
      'revoke_and_restore',
      null,
      'Owner: start a drive. Operator: revoke this installation. When the '
          'log says REVOCATION SEEN, restore it. Owner: verify again.',
      'The app is refused and stops transmitting, stays refused, and works '
          'again only after the restore and fresh proof. Operator checks '
          'both audit entries and that earlier coverage is unchanged.',
      _revokeAndRestore),
  WalkStage(
      'same_radio_second_phone',
      null,
      'Owner: with a drive open here, connect a second phone that reports '
          'the same radio, drive a minute, disconnect it.',
      'This drive is untouched. Operator checks two separate sessions and '
          'one credit per observation.',
      _secondPhone),
  WalkStage(
      'offline_upload_without_companion',
      null,
      'Owner: record a short drive in Offline Mode and stop it. Switch the '
          'radio off, then upload the saved drive.',
      'The saved drive uploads with no radio connected. Operator checks '
          'normal placement and credit.',
      _offlineWithoutCompanion),
  WalkStage(
      'upgrade_migration',
      null,
      'Run this stage alone, right after updating in place over a debug '
          'build that held an App key, with saved drives and the dev server '
          'selected before the update. Then upload one saved drive.',
      'The dev selection and the saved drives survive, no App key remains, '
          'and an old drive uploads after enrollment.',
      _upgradeMigration),
  WalkStage(
      'late_retry',
      null,
      'Owner: start uploading a saved drive, cut the network while it runs, '
          'wait for the two-minute check to finish, then reconnect and retry.',
      'The drive stays on the phone while interrupted and finishes on the '
          'retry. Operator checks nothing was credited twice.',
      _lateRetry),
  WalkStage(
      'tags_and_outage',
      null,
      'Owner: drive in a mode that sends tagged pings. Cut cellular and '
          'Wi-Fi, keep Bluetooth on, keep driving past repeaters, restore '
          'the network within 30 minutes.',
      'Transmit stops at the deadline, receive logging continues, and the '
          'same drive transmits again after recovery. Operator checks the '
          '14 character tags matched observer reports in both arrival '
          'orders, with and without coordinates.',
      _tagsAndOutage),
];

/// The app's own state, once the app (not its "saved server unavailable"
/// retry screen) is on screen.
AppStateProvider? _runningApp() {
  final top = WidgetsBinding.instance.rootElement;
  if (top == null) return null;
  Element? root;
  void visit(Element element, bool inside) {
    if (root != null) return;
    final within = inside || element.widget is app.MeshMapperApp;
    if (within && element.widget is MaterialApp) {
      root = element;
      return;
    }
    element.visitChildren((child) => visit(child, within));
  }

  visit(top, false);
  final found = root;
  return found == null
      ? null
      : Provider.of<AppStateProvider>(found, listen: false);
}

Future<void> _run() async {
  final WalkRole role;
  final List<WalkStage> selected;
  final Duration wait;
  try {
    role = roleFrom(_role);
    selected = selectStages(_stages);
    wait = waitFrom(_wait);
  } on ArgumentError catch (e) {
    debugPrint('[WALK] Refused: ${e.name}: ${e.message}');
    return;
  }

  // Read the saved server exactly as the app does at startup. This opens
  // local storage only. The app itself is not running yet.
  WidgetsFlutterBinding.ensureInitialized();
  await Hive.initFlutter();
  final saved = await ServerSettingsStore().applyAtStartup();
  final refusal = preflight(savedDev: saved.dev, activeDev: ServerConfig.isDev);
  if (refusal != null) {
    debugPrint('[WALK] Refused: $refusal');
    return;
  }

  app.main();
  final clock = Stopwatch()..start();
  AppStateProvider? state;
  while ((state = _runningApp()) == null) {
    if (clock.elapsed >= wait) {
      debugPrint('[WALK] Stopped: the app did not start.');
      return;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  if (!ServerConfig.isDev) {
    debugPrint('[WALK] Stopped: the app started on another server.');
    return;
  }
  final walk = Walk(_AppView(state!), wait);

  final outcome = <String, String>{};
  for (final stage in selected) {
    if (stage.role != null && stage.role != role) {
      outcome[stage.id] = 'not run (needs a ${stage.role!.name} device)';
      continue;
    }
    debugPrint('[WALK] ${stage.id}');
    debugPrint('[WALK]   do: ${stage.instruction}');
    debugPrint('[WALK]   expect: ${stage.expected}');
    outcome[stage.id] = await outcomeOf(stage, walk);
    debugPrint('[WALK]   result: ${outcome[stage.id]}');
  }

  debugPrint('[WALK] Summary for the acceptance record '
      '(${role.name} device, dev server, debug build):');
  outcome.forEach((id, result) => debugPrint('[WALK]   $id: $result'));
  final failed = outcome.values.where((r) => r.startsWith('FAIL')).length;
  debugPrint(failed == 0
      ? '[WALK] Done. No stage failed. Stop with q; the app stays installed.'
      : '[WALK] Done. $failed stage(s) FAILED. Stop with q; the app stays '
          'installed.');
}

void main() {
  final gate = WalkGate.decide(target);
  if (!gate.open) {
    debugPrint(
        gate.refusal == null ? offNotice : '[WALK] Refused: ${gate.refusal}');
    return;
  }
  unawaited(_run().catchError((Object e) {
    // Type only: an unexpected error text could carry private detail.
    debugPrint('[WALK] Stopped: unexpected ${e.runtimeType}');
  }));
}
