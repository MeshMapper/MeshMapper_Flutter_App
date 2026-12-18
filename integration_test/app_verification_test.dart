// The owner's walk through app verification on the dev server, on a real
// phone. It starts the real app and watches it while the owner (in the app)
// and the operator (in Master Admin) do each step. It never presses a button
// and never sends a request of its own.
//
// OFF BY DEFAULT. Without the define below it registers one notice and does
// nothing: no app start, no storage access, no request. The define must be
// exactly the dev server's domain (ServerConfig.devDomain). The Live domain,
// an address, or any other value is refused before anything starts. With the
// define, the app is started only if the server saved on this phone is
// already the dev server; otherwise the walk stops before the app runs, so
// it can never make the app talk to Live.
//
//   flutter test integration_test/app_verification_test.dart -d <device> \
//     --dart-define=MM_VERIFICATION_DEV_SERVER=<the dev server's domain>
//
// Optional defines:
//   MM_VERIFICATION_ROLE=verified|personal   which kind of installation this
//       phone has. "verified" (default) is an official build on a supported
//       phone. "personal" is a personal build or an unsupported phone, which
//       uploads through account approval. Stages for the other role are
//       reported as not run.
//   MM_VERIFICATION_STAGES=a,b,c             run only these stages. Needed
//       for the stages that start from a fresh install or an in-place update.
//   MM_VERIFICATION_WAIT_MINUTES=10          how long a stage waits for a
//       person (1 to 60).
//
// The log prints one "[WALK]" line per step. It prints no installation id,
// account, session, token or position, and the summary at the end is safe
// to copy into the acceptance record. What the walk can see is this phone
// only: every check of coverage, credit and other phones stays with the
// operator, and each stage says so.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mesh_mapper/main.dart' as app;
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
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
  final minutes = RegExp(r'^[0-9]{1,2}$').hasMatch(value) ? int.parse(value) : 0;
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
  const WalkStage(this.id, this.role, this.instruction, this.expected, this.run);

  final String id;

  /// Null: any phone.
  final WalkRole? role;

  /// What the owner and the operator do. Shown before the stage waits.
  final String instruction;

  /// What must be true for the stage to pass, in words.
  final String expected;

  final Future<void> Function(Walk walk) run;
}

/// The running app as one stage sees it. Read only.
class Walk {
  Walk(this._tester, this.app, this.wait);

  final WidgetTester _tester;
  final AppStateProvider app;
  final Duration wait;

  GrantCoordinator? get grants => app.grants;
  bool get enrolled => grants?.enrolled ?? false;
  bool get personal => grants?.personal ?? false;
  AuthStatus? get status => grants?.status;
  String? get _install => app.installationStore?.state?.installId;
  String? get _approval => app.installationStore?.state?.approvalId;
  int get generation => app.installationStore?.state?.generation ?? 0;
  bool get driving => app.isConnected && !app.offlineMode;
  int get waitingDrives => app.offlineSessions.where((s) => !s.uploaded).length;

  /// A healthy installation of this phone's kind, with nothing held.
  bool get clear => enrolled && status == null;

  void say(String line) => debugPrint('[WALK]   $line');

  void _onDev() {
    if (!ServerConfig.isDev) {
      fail('The app left the dev server during the walk. Stopped.');
    }
  }

  /// Wait for a person. Fails when [never] turns true first.
  Future<void> until(String what, bool Function() done,
      {bool Function()? never, String? neverMeans, Duration? within}) async {
    say('waiting: $what');
    final clock = Stopwatch()..start();
    final limit = within ?? wait;
    while (true) {
      _onDev();
      if (never != null && never()) fail(neverMeans ?? 'not allowed: $what');
      if (done()) {
        say('seen: $what');
        return;
      }
      if (clock.elapsed >= limit) {
        fail('Timed out after ${limit.inMinutes} min waiting for: $what');
      }
      await _tester.pump(const Duration(seconds: 1));
    }
  }

  /// Nothing may change for [time].
  Future<void> holds(String what, bool Function() stays,
      {Duration time = _observe}) async {
    say('watching for ${time.inSeconds} s: $what');
    final clock = Stopwatch()..start();
    while (clock.elapsed < time) {
      _onDev();
      if (!stays()) fail('Did not hold: $what');
      await _tester.pump(const Duration(seconds: 1));
    }
    say('held: $what');
  }
}

Future<void> _verifiedEnrollment(Walk w) async {
  await w.until('a verified installation with an open drive',
      () => w.clear && !w.personal && w.driving,
      never: () => w.personal,
      neverMeans: 'This phone enrolled through an account, not by platform '
          'verification. Run it with MM_VERIFICATION_ROLE=personal.');
  expect(w._approval, isNull,
      reason: 'a verified installation carries no account approval');
}

Future<void> _portalLogout(Walk w) async {
  expect(w.clear && !w.personal && w.driving, isTrue,
      reason: 'needs the open verified drive from verified_enrollment');
  final install = w._install;
  final generation = w.generation;
  await w.until('portal sign-in in the app', () => w.app.isPortalLoggedIn);
  await w.holds('the drive is unaffected by signing in',
      () => w.driving && w.clear && !w.personal,
      time: const Duration(seconds: 20));
  await w.until('portal sign-out in the app', () => !w.app.isPortalLoggedIn);
  await w.holds('uploads continue after sign-out',
      () => w.driving && w.clear && !w.personal);
  expect(w._install == install && w.generation == generation, isTrue,
      reason: 'signing out must not change the installation');
  expect(w._approval, isNull);
}

Future<void> _approvalOn(Walk w) async {
  await w.until('an approved personal installation',
      () => w.clear && w.personal && w._approval != null,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'The request went to manual review although automatic '
          'approval should be on.');
}

Future<void> _approvalOff(Walk w) async {
  expect(w.clear && w.personal && w._approval != null, isTrue,
      reason: 'needs the approved installation from account_approval_on');
  final approval = w._approval;
  await w.until('a drive open on the approved installation', () => w.driving);
  await w.until('that drive stopped', () => !w.app.isConnected);
  await w.until('a new drive open with automatic approval off',
      () => w.driving && w.clear,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'An installation approved earlier was sent back to review.');
  expect(w._approval, approval,
      reason: 'the earlier approval is still the one in use');
}

Future<void> _manualReview(Walk w) async {
  await w.until('a request waiting for review',
      () => w.status == AuthStatus.approvalPending &&
          (w.grants?.hasApplication ?? false));
  await w.holds('no online drive while the request waits', () => !w.driving,
      time: const Duration(seconds: 30));
  w.say('PENDING SEEN. Operator: approve it in the queue now.');
  await w.until('the approval collected by the app',
      () => w.clear && w.personal && w._approval != null);
}

Future<void> _trustedDeveloper(Walk w) async {
  await w.until('an approval without review for a trusted developer',
      () => w.clear && w.personal && w._approval != null,
      never: () => w.status == AuthStatus.approvalPending,
      neverMeans: 'A trusted developer was sent to manual review.');
}

Future<void> _revokeAndRestore(Walk w) async {
  await w.until('an open drive on this installation',
      () => w.clear && w.driving);
  final install = w._install;
  final before = w.generation;
  await w.until('the revocation reaching the app',
      () => w.status == AuthStatus.installRevoked);
  await w.until('transmit stopped', () => !w.app.txAllowed,
      within: const Duration(minutes: 1));
  await w.holds('the revoked installation stays refused',
      () => w.status == AuthStatus.installRevoked && !w.app.txAllowed,
      time: const Duration(seconds: 30));
  w.say('REVOCATION SEEN. Operator: restore the installation now. '
      'Owner: then verify again in the app.');
  await w.until('a fresh grant after the restore', () => w.clear);
  expect(w._install, install, reason: 'a restore keeps the same installation');
  w.say('generation before $before, after ${w.generation}');
}

Future<void> _secondPhone(Walk w) async {
  await w.until('an open drive on this phone', () => w.clear && w.driving);
  w.say('Connect the second phone with the same radio now, drive for a '
      'minute, then disconnect it.');
  await w.holds('this drive is untouched by the second phone',
      () => w.driving && w.clear,
      time: const Duration(minutes: 3));
}

Future<void> _offlineWithoutCompanion(Walk w) async {
  await w.until('a saved offline drive', () => w.waitingDrives > 0);
  final waiting = w.waitingDrives;
  await w.until('the radio disconnected', () => !w.app.isConnected);
  await w.until('a saved drive uploaded with no radio connected',
      () => w.waitingDrives < waiting && !w.app.isConnected);
  expect(w.status, isNull, reason: 'the upload left nothing held');
}

Future<void> _upgradeMigration(Walk w) async {
  expect(ServerConfig.apiKey, isEmpty, reason: 'no App key after the update');
  expect(await const NativeAuthStorage().readRetiredDevKey(),
      RetiredKeyPresence.absent,
      reason: 'the retired dev key is gone from secure storage');
  await w.until('the app settings loaded', () => w.app.preferencesLoaded);
  expect(w.waitingDrives, greaterThan(0),
      reason: 'drives saved by the old build must still be queued. Run this '
          'stage alone, right after updating in place with saved drives.');
  final waiting = w.waitingDrives;
  await w.until('an old saved drive uploaded after enrollment',
      () => w.waitingDrives < waiting && w.enrolled);
  expect(w.status, isNull);
}

Future<void> _lateRetry(Walk w) async {
  await w.until('a saved drive waiting to upload', () => w.waitingDrives > 0);
  final waiting = w.waitingDrives;
  w.say('Start the upload, cut the network while it runs, wait at least two '
      'minutes, restore the network and retry.');
  await w.holds('the interrupted drive is kept on the phone',
      () => w.waitingDrives >= waiting,
      time: const Duration(minutes: 2));
  await w.until('the retried upload finished', () => w.waitingDrives < waiting);
  expect(w.status, isNull);
}

Future<void> _tagsAndOutage(Walk w) async {
  await w.until('an open drive that may transmit',
      () => w.clear && w.driving && w.app.txAllowed);
  final queued = w.app.queueSize;
  w.say('Cut cellular and Wi-Fi now. Keep Bluetooth on and keep driving.');
  await w.until('transmit stopped at the deadline', () => !w.app.txAllowed);
  await w.until('receive logging continued during the outage',
      () => w.app.queueSize > queued);
  w.say('Restore the network within 30 minutes of the outage starting.');
  await w.until('the same drive transmitting again',
      () => w.clear && w.driving && w.app.txAllowed);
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
      'Run this stage alone, right after updating in place over a build '
          'that held an App key, with saved drives and the dev server '
          'selected before the update. Then upload one saved drive.',
      'The dev selection and the saved drives survive, no App key remains, '
          'and an old drive uploads after enrollment.',
      _upgradeMigration),
  WalkStage(
      'late_retry',
      null,
      'Owner: start uploading a saved drive, cut the network while it runs, '
          'wait at least two minutes, restore the network and retry.',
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

void main() {
  final gate = WalkGate.decide(target);
  if (!gate.open) {
    test('app verification walk is off', () {
      if (gate.refusal != null) fail(gate.refusal!);
      debugPrint('[WALK] Off: no MM_VERIFICATION_DEV_SERVER define. Nothing '
          'was started and nothing was sent. See the top of this file.');
    });
    return;
  }

  final role = roleFrom(_role);
  final selected = selectStages(_stages);
  final wait = waitFrom(_wait);
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('app verification owner walk on the dev server', (tester) async {
    // Read the saved server exactly as the app does at startup. This opens
    // local storage only. The app itself is not running yet.
    await Hive.initFlutter();
    final saved = await ServerSettingsStore().applyAtStartup();
    final refusal = preflight(savedDev: saved.dev, activeDev: ServerConfig.isDev);
    if (refusal != null) fail(refusal);

    app.main();
    final clock = Stopwatch()..start();
    // The app's own root, not the "saved server unavailable" retry screen.
    final root = find.descendant(
        of: find.byType(app.MeshMapperApp), matching: find.byType(MaterialApp));
    while (root.evaluate().isEmpty) {
      if (clock.elapsed >= wait) fail('The app did not start.');
      await tester.pump(const Duration(seconds: 1));
    }
    if (!ServerConfig.isDev) fail('The app started on another server.');
    final state = Provider.of<AppStateProvider>(tester.element(root.first),
        listen: false);
    final walk = Walk(tester, state, wait);

    final outcome = <String, String>{};
    for (final stage in selected) {
      if (stage.role != null && stage.role != role) {
        outcome[stage.id] = 'not run (needs a ${stage.role!.name} device)';
        continue;
      }
      debugPrint('[WALK] ${stage.id}');
      debugPrint('[WALK]   do: ${stage.instruction}');
      debugPrint('[WALK]   expect: ${stage.expected}');
      try {
        walk._onDev();
        await stage.run(walk);
        outcome[stage.id] = 'pass';
      } on TestFailure catch (e) {
        outcome[stage.id] = 'FAIL: ${e.message}';
      } catch (e) {
        // Type only: an unexpected error text could carry private detail.
        outcome[stage.id] = 'FAIL: unexpected ${e.runtimeType}';
      }
      debugPrint('[WALK]   result: ${outcome[stage.id]}');
    }

    debugPrint('[WALK] Summary for the acceptance record '
        '(${role.name} device, dev server):');
    outcome.forEach((id, result) => debugPrint('[WALK]   $id: $result'));
    binding.reportData = {'app_verification_walk': outcome, 'role': role.name};
    expect(outcome.values.where((r) => r.startsWith('FAIL')), isEmpty,
        reason: 'see the [WALK] lines above');
  }, timeout: Timeout.none);
}
