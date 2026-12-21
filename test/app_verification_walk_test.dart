import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/server_config.dart';

import '../integration_test/app_verification_test.dart' as walk;

/// Host check of the owner's on-device walk
/// (`integration_test/app_verification_test.dart`). It never runs the walk on
/// the app: it proves the file compiles, that it does nothing without its
/// define, that only the dev server can open it, that its results never carry
/// an identifier, and that it adds nothing to a release build. The device run
/// stays with the owner.
class _NoClients extends HttpOverrides {
  static int created = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created++;
    throw StateError('The walk must not open a connection while it is off');
  }
}

/// Marks every identifier the stand-in app hands out.
const _mark = 'HOSTMARK';

/// A stand-in for the running app whose answers change on every read. Every
/// stage either times out, fails a comparison or passes, in no useful order.
class _Noise implements walk.WalkView {
  _Noise(int seed)
      : _random = Random(seed),
        _lean = const [0.5, 0.8, 0.95][seed % 3];

  final Random _random;

  /// How often a yes or no answer is yes. Leaning towards yes lets a stage
  /// get past its first wait and on to its comparisons.
  final double _lean;
  int ids = 0;

  bool get _coin => _random.nextDouble() < _lean;

  String? _id(String kind) {
    if (_random.nextInt(4) == 0) return null;
    ids++;
    return '${kind}_$_mark${_random.nextInt(3)}';
  }

  @override
  bool get onDev => true;
  @override
  bool get enrolled => _coin;
  @override
  bool get personal => _random.nextBool();
  @override
  AuthStatus? get status => switch (_random.nextInt(6)) {
        0 => AuthStatus.approvalPending,
        1 => AuthStatus.installRevoked,
        _ => null,
      };
  @override
  bool get hasApplication => _coin;
  @override
  String? get installId => _id('ins');
  @override
  String? get approvalId => _id('apr');
  @override
  int get generation => _random.nextInt(3);
  @override
  bool get connected => _coin;
  @override
  bool get offlineMode => _random.nextInt(4) == 0;
  @override
  bool get txAllowed => _coin;
  @override
  bool get listeningOnly => _coin;
  @override
  bool get portalSignedIn => _coin;
  @override
  bool get settingsLoaded => _coin;
  @override
  bool get installationLoaded => _coin;
  @override
  DateTime? get lastRx => _coin ? DateTime.utc(2026) : null;
  @override
  Map<walk.DriveKey, walk.DriveState> get recordings => {
        if (_coin)
          (_mark, DateTime.utc(2026)): (
            uploaded: _coin,
            checkpoint: _coin ? Object() : null
          ),
      };
  @override
  bool get savingDrive => _coin;
  @override
  bool get appKeyPresent => _random.nextInt(4) == 0;
  @override
  Future<bool> retiredKeyAbsent() async => _coin;
}

/// A healthy verified phone with an open drive, whose state a test changes
/// as the clock moves.
class _Phone implements walk.WalkView {
  @override
  bool onDev = true;
  @override
  bool enrolled = true;
  @override
  bool personal = false;
  @override
  AuthStatus? status;
  @override
  bool hasApplication = false;
  @override
  String? installId = 'ins_${_mark}_first';
  @override
  String? approvalId;
  @override
  int generation = 1;
  @override
  bool connected = true;
  @override
  bool offlineMode = false;
  @override
  bool txAllowed = true;
  @override
  bool listeningOnly = false;
  @override
  bool portalSignedIn = false;
  @override
  bool settingsLoaded = true;
  @override
  bool installationLoaded = true;
  @override
  DateTime? lastRx;
  @override
  final recordings = <walk.DriveKey, walk.DriveState>{};
  @override
  bool savingDrive = false;
  @override
  bool appKeyPresent = false;
  @override
  Future<bool> retiredKeyAbsent() async => true;
}

/// A verified phone that wrongly holds an account approval.
class _StrayApproval extends _Noise {
  _StrayApproval() : super(1);

  @override
  bool get enrolled => true;
  @override
  bool get personal => false;
  @override
  AuthStatus? get status => null;
  @override
  bool get connected => true;
  @override
  bool get offlineMode => false;
  @override
  String? get installId => 'ins_${_mark}_fixed';
  @override
  String? get approvalId => 'apr_${_mark}_fixed';
}

String _read(String path) => File(path).readAsStringSync();

void main() {
  final previous = HttpOverrides.current;
  setUpAll(() => HttpOverrides.global = _NoClients());
  tearDownAll(() {
    HttpOverrides.global = previous;
    expect(_NoClients.created, 0,
        reason: 'something opened a connection during this host run');
    // The app's binding is what would start the app. Off means it was never
    // created, so asking for it is an error.
    expect(() => WidgetsBinding.instance, throwsFlutterError,
        reason: 'the walk started a binding without the define');
  });

  group('the gate', () {
    test('no define: off, and that is not an error', () {
      final gate = walk.WalkGate.decide('');
      expect(gate.open, isFalse);
      expect(gate.refusal, isNull);
    });

    test('only the dev server opens it', () {
      final gate = walk.WalkGate.decide(ServerConfig.devDomain);
      expect(gate.open, isTrue);
      expect(gate.refusal, isNull);
    });

    test('Live, a look-alike, an address or a padded name is refused', () {
      for (final value in [
        ServerConfig.liveDomain,
        'https://${ServerConfig.devDomain}',
        '${ServerConfig.devDomain}/',
        ' ${ServerConfig.devDomain}',
        ServerConfig.devDomain.toUpperCase(),
        'dev.example.invalid',
        'x${ServerConfig.devDomain}',
        'live',
        'dev',
        '1',
        'true',
      ]) {
        final gate = walk.WalkGate.decide(value);
        expect(gate.open, isFalse, reason: value);
        expect(gate.refusal, isNotNull, reason: value);
      }
    });

    test('this host run carries no define', () {
      expect(walk.target, isEmpty);
      expect(walk.WalkGate.decide(walk.target).open, isFalse);
    });
  });

  group('before the app may start', () {
    test('the saved server and the active server must both be dev', () {
      expect(walk.preflight(savedDev: true, activeDev: true), isNull);
      expect(walk.preflight(savedDev: false, activeDev: false), isNotNull);
      expect(walk.preflight(savedDev: true, activeDev: false), isNotNull);
      expect(walk.preflight(savedDev: false, activeDev: true), isNotNull);
    });
  });

  group('the script', () {
    test('covers every stage of the owner walk, in order', () {
      final ids = walk.stages.map((s) => s.id).toList();
      expect(ids.toSet().length, ids.length, reason: 'no stage twice');
      const required = [
        'verified_enrollment',
        'portal_logout',
        'account_approval_on',
        'account_approval_off',
        'manual_review',
        'trusted_developer',
        'revoke_and_restore',
        'same_radio_second_phone',
        'offline_upload_without_companion',
        'upgrade_migration',
        'late_retry',
      ];
      expect(ids.where(required.contains).toList(), required);
    });

    test('every stage says what to do and what must happen', () {
      for (final stage in walk.stages) {
        expect(stage.instruction.trim(), isNotEmpty, reason: stage.id);
        expect(stage.expected.trim(), isNotEmpty, reason: stage.id);
        expect(RegExp(r'^[a-z0-9_]+$').hasMatch(stage.id), isTrue,
            reason: stage.id);
      }
    });

    test('a run can be limited to named stages, kept in walk order', () {
      expect(walk.selectStages(''), walk.stages);
      expect(walk.selectStages('late_retry,portal_logout').map((s) => s.id),
          ['portal_logout', 'late_retry']);
      expect(() => walk.selectStages('portal_logout,nonsense'),
          throwsArgumentError);
      expect(() => walk.selectStages(','), throwsArgumentError);
    });

    test('the device role is verified unless it says personal', () {
      expect(walk.roleFrom(''), walk.WalkRole.verified);
      expect(walk.roleFrom('verified'), walk.WalkRole.verified);
      expect(walk.roleFrom('personal'), walk.WalkRole.personal);
      expect(() => walk.roleFrom('Personal'), throwsArgumentError);
      expect(() => walk.roleFrom('both'), throwsArgumentError);
    });

    test('the wait is bounded', () {
      expect(walk.waitFrom(''), const Duration(minutes: 10));
      expect(walk.waitFrom('3'), const Duration(minutes: 3));
      for (final bad in ['0', '-1', '61', 'ten', '1.5']) {
        expect(() => walk.waitFrom(bad), throwsArgumentError, reason: bad);
      }
    });
  });

  group('what a result may say', () {
    // A clock that only moves when the walk waits, so an hour of waiting
    // takes no time here.
    walk.Walk observer(walk.WalkView view, List<String> lines,
        {void Function(int seconds)? onTick}) {
      var clock = Duration.zero;
      return walk.Walk(view, const Duration(minutes: 1),
          pause: (step) async {
            clock += step;
            onTick?.call(clock.inSeconds);
          },
          elapsed: () => clock,
          log: lines.add);
    }

    final file = (_mark, DateTime.utc(2026));
    final other = (_mark, DateTime.utc(2026, 1, 2));
    const pending = (uploaded: false, checkpoint: null);
    final interrupted = (uploaded: false, checkpoint: Object());
    final uploaded = (uploaded: true, checkpoint: Object());

    Future<String> observeFiles(
        String id, void Function(_Phone, int) change) async {
      final phone = _Phone()..connected = false;
      phone.recordings[file] = pending;
      phone.recordings[other] = pending;
      final lines = <String>[];
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == id),
          observer(phone, lines, onTick: (t) => change(phone, t)));
      expect('$lines $result', isNot(contains(_mark)));
      return result;
    }

    for (final id in [
      'offline_upload_without_companion',
      'upgrade_migration',
      'late_retry'
    ]) {
      test('$id cannot pass just because a pending drive was deleted',
          () async {
        final result = await observeFiles(id, (phone, t) {
          if (t == 1) phone.recordings[file] = interrupted;
          if (t == (id == 'late_retry' ? 122 : 2)) {
            phone.recordings.remove(file);
          }
        });
        expect(result, startsWith('FAIL:'));
      });

      test('$id observes the saved drive being acknowledged', () async {
        final result = await observeFiles(id, (phone, t) {
          if (t == 2) phone.recordings[file] = interrupted;
          if (t == (id == 'late_retry' ? 123 : 3)) {
            phone.recordings[file] = uploaded;
          }
        });
        expect(result, 'pass');
      });
    }

    test('time before a failed attempt does not count towards the retry wait',
        () async {
      final result = await observeFiles('late_retry', (phone, t) {
        if (t == 20) phone.recordings[file] = interrupted;
        if (t == 121) phone.recordings[file] = uploaded;
      });
      expect(result, startsWith('FAIL: Did not hold'));
    });

    test('a slow successful upload is not an interruption', () async {
      final result = await observeFiles('late_retry', (phone, t) {
        if (t == 1) phone.recordings[file] = interrupted;
        phone.savingDrive = t < 15;
        if (t == 15) phone.recordings[file] = uploaded;
      });
      expect(result, startsWith('FAIL:'));
    });

    test('retrying a different drive cannot finish the interrupted one',
        () async {
      final result = await observeFiles('late_retry', (phone, t) {
        if (t == 1) phone.recordings[file] = interrupted;
        if (t == 122) phone.recordings[other] = uploaded;
      });
      expect(result, startsWith('FAIL:'));
    });

    test('a local deadline pauses TX despite the earlier server permission',
        () async {
      final phone = _Phone();
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == 'tags_and_outage'),
          observer(phone, [], onTick: (t) {
            phone.listeningOnly = t >= 3 && t < 8;
            if (t == 5) phone.lastRx = DateTime.utc(2026, 1, 2);
          }));
      expect(result, 'pass');
    });

    test('an earlier RX cannot prove receive logging after a cutoff', () async {
      final phone = _Phone();
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == 'tags_and_outage'),
          observer(phone, [], onTick: (t) {
            if (t == 2) phone.lastRx = DateTime.utc(2026, 1, 1);
            phone.listeningOnly = t >= 3 && t < 8;
          }));
      expect(result, startsWith('FAIL:'));
    });

    test('a disconnect cannot stand in for a transmit deadline', () async {
      final phone = _Phone();
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == 'tags_and_outage'),
          observer(phone, [], onTick: (t) {
            phone.connected = phone.txAllowed = t < 3 || t >= 8;
            if (t == 5) phone.lastRx = DateTime.utc(2026, 1, 2);
          }));
      expect(result, startsWith('FAIL:'));
    });

    test('a cold start restores the saved approval before the first drive',
        () async {
      final phone = _Phone()
        ..installationLoaded = false
        ..enrolled = false
        ..connected = false;
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == 'account_approval_off'),
          observer(phone, [], onTick: (t) {
            if (t == 2) {
              phone
                ..installationLoaded = true
                ..enrolled = true
                ..personal = true
                ..approvalId = 'apr_${_mark}_saved';
            }
            phone.connected = t == 3 || t >= 6;
          }));
      expect(result, 'pass');
    });

    test('an approval issued after startup cannot replace a missing one',
        () async {
      final phone = _Phone()..personal = true;
      final result = await walk.outcomeOf(
          walk.stages.firstWhere((s) => s.id == 'account_approval_off'),
          observer(phone, [], onTick: (t) {
            phone.approvalId = 'apr_${_mark}_new';
            phone.connected = t < 3 || t >= 6;
          }));
      expect(result, startsWith('FAIL: needs the approved installation'));
    });

    // Each comparison that reads an identifier, made to fail on purpose.
    final changes = <String, (String, _Phone, void Function(_Phone, int))>{
      'portal_logout': (
        'signing out must not change the installation',
        _Phone(),
        (phone, t) {
          phone.portalSignedIn = t >= 3 && t < 40;
          if (t >= 60) phone.installId = 'ins_${_mark}_other';
        }
      ),
      'account_approval_off': (
        'the earlier approval must still be the one in use',
        _Phone()
          ..personal = true
          ..approvalId = 'apr_${_mark}_first',
        (phone, t) {
          phone.connected = t < 3 || t >= 6;
          if (t >= 4) phone.approvalId = 'apr_${_mark}_second';
        }
      ),
      'revoke_and_restore': (
        'a restore must keep the same installation',
        _Phone(),
        (phone, t) {
          final revoked = t >= 3 && t < 50;
          phone.status = revoked ? AuthStatus.installRevoked : null;
          phone.txAllowed = !revoked;
          if (t >= 40) phone.installId = 'ins_${_mark}_other';
        }
      ),
    };
    changes.forEach((id, change) {
      test('$id: a changed identifier fails without being named', () async {
        final (sentence, phone, script) = change;
        final lines = <String>[];
        final result = await walk.outcomeOf(
            walk.stages.firstWhere((s) => s.id == id),
            observer(phone, lines, onTick: (t) => script(phone, t)));
        expect(result, 'FAIL: $sentence');
        expect(lines.join('\n'), isNot(contains(_mark)));
      });
    });

    test('the same stages pass when nothing changes', () async {
      for (final id in changes.keys) {
        final (_, _, script) = changes[id]!;
        final phone = _Phone();
        if (id == 'account_approval_off') {
          phone
            ..personal = true
            ..approvalId = 'apr_${_mark}_first';
        }
        final result = await walk.outcomeOf(
            walk.stages.firstWhere((s) => s.id == id),
            observer(phone, [], onTick: (t) {
              final install = phone.installId;
              final approval = phone.approvalId;
              script(phone, t);
              phone
                ..installId = install
                ..approvalId = approval;
            }));
        expect(result, 'pass', reason: id);
      }
    });

    test('a failed comparison of identifiers names no identifier', () async {
      final lines = <String>[];
      final stage =
          walk.stages.firstWhere((s) => s.id == 'verified_enrollment');
      final result =
          await walk.outcomeOf(stage, observer(_StrayApproval(), lines));
      expect(result, startsWith('FAIL: '));
      expect(result, contains('no account approval'));
      expect('$result\n${lines.join('\n')}', isNot(contains(_mark)));
    });

    test('no stage ever puts an identifier in a result or a log line',
        () async {
      final seen = <String>{};
      final said = <String>{};
      var handedOut = 0;
      for (var seed = 0; seed < 300; seed++) {
        for (final stage in walk.stages) {
          final lines = <String>[];
          final view = _Noise(seed);
          final result = await walk.outcomeOf(stage, observer(view, lines));
          handedOut += view.ids;
          seen.add(result.split(':').first);
          if (result != 'pass') said.add(result);
          expect(result == 'pass' || result.startsWith('FAIL: '), isTrue,
              reason: stage.id);
          expect('$result\n${lines.join('\n')}', isNot(contains(_mark)),
              reason: '${stage.id}, seed $seed');
        }
      }
      expect(handedOut, greaterThan(500),
          reason: 'the stand-in must really hand out identifiers');
      expect(said.length, greaterThan(10),
          reason: 'many different failures must have been worded');
      expect(seen, containsAll(['pass', 'FAIL']),
          reason: 'both outcomes must have been exercised');
    });

    test('an unexpected error is reported by type only', () async {
      final stage = walk.WalkStage('boom', null, 'do', 'expect',
          (w) async => throw StateError('ins_${_mark}_in_an_error_text'));
      final result =
          await walk.outcomeOf(stage, observer(_StrayApproval(), []));
      expect(result, 'FAIL: unexpected StateError');
    });

    test('a stage stops as soon as the app leaves the dev server', () async {
      final stage = walk.stages.first;
      final result =
          await walk.outcomeOf(stage, observer(_LeftDev(), <String>[]));
      expect(result, startsWith('FAIL: '));
      expect(result, contains('left the dev server'));
    });
  });

  group('what the walk adds to a build', () {
    test('no test plugin is a dependency, so no release build can link one',
        () {
      for (final file in ['pubspec.yaml', 'pubspec.lock']) {
        expect(_read(file), isNot(contains('integration_test')), reason: file);
      }
      // Tracked and rewritten by the tool on every build: it must read the
      // same after `flutter pub get` and after a release build.
      expect(
          _read('android/app/src/main/java/io/flutter/plugins/'
              'GeneratedPluginRegistrant.java'),
          isNot(contains('integration_test')));
    });

    test('the walk is the app plus an observer, with no test framework', () {
      final source = _read('integration_test/app_verification_test.dart');
      expect(source, isNot(contains("import 'package:integration_test")));
      expect(source, isNot(contains("import 'package:flutter_test")));
      expect(source, isNot(contains("import 'package:test")));
    });
  });

  group('how the owner is told to run it', () {
    final places = {
      'the walk file': _read('integration_test/app_verification_test.dart')
          .split('\nimport ')
          .first,
      'DEVELOPMENT.md': _read('DEVELOPMENT.md'),
    };

    test('with flutter run, which leaves the app and its drives in place', () {
      places.forEach((name, text) {
        expect(text, contains('flutter run'), reason: name);
        expect(text, contains('-t integration_test/app_verification_test.dart'),
            reason: name);
        expect(text, contains('--dart-define=MM_VERIFICATION_DEV_SERVER='),
            reason: name);
        // `flutter test` on a device removes the app when it ends. It may be
        // named only to warn against it.
        for (final line in text.split('\n')) {
          if (!line.contains('flutter test integration_test')) continue;
          fail('$name still tells the owner to use flutter test: $line');
        }
      });
    });

    test('with the conditions that keep saved drives safe', () {
      places.forEach((name, text) {
        final flat = text.replaceAll(RegExp(r'\s*\n(//)?\s*'), ' ');
        for (final needed in [
          'saved drives',
          'signed with a different key',
          'same computer',
          'debug build',
          'PERSONAL_CLIENT=true',
          'App Attest development environment',
          'upgrade_migration',
        ]) {
          expect(flat, contains(needed), reason: '$name: $needed');
        }
      });
    });
  });

  // The walk's own entry point, exactly as a device would run it, but with
  // no define: one notice and nothing else.
  test('entry point with the walk off', () {
    final printed = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) => printed.add('$message');
    try {
      walk.main();
    } finally {
      debugPrint = original;
    }
    expect(printed, [walk.offNotice]);
    expect(walk.offNotice, contains('Nothing was started'));
  });
}

/// The app after it has been switched away from the dev server.
class _LeftDev extends _StrayApproval {
  @override
  bool get onDev => false;
}
