import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';

import '../integration_test/app_verification_test.dart' as walk;

/// Host check of the owner's on-device walk
/// (`integration_test/app_verification_test.dart`). It never runs the walk:
/// it proves the file compiles, that it does nothing without its define,
/// and that only the dev server can open it. The device run stays with the
/// owner.
class _NoClients extends HttpOverrides {
  static int created = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created++;
    throw StateError('The walk must not open a connection while it is off');
  }
}

void main() {
  final previous = HttpOverrides.current;
  setUpAll(() => HttpOverrides.global = _NoClients());
  tearDownAll(() {
    HttpOverrides.global = previous;
    expect(_NoClients.created, 0,
        reason: 'something opened a connection during this host run');
    // The device binding is what would start the app. Off means it was
    // never created, so asking for it is an error.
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
      expect(
          walk.selectStages('late_retry,portal_logout').map((s) => s.id),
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

  // The walk's own entry point, exactly as a device would run it, but with
  // no define: it must register one passing notice and nothing else.
  group('entry point with the walk off', walk.main);
}
