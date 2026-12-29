import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/services/server_config.dart';

/// The connection screen's slot count is the cached /status figure, less one
/// for the slot an /auth just took. A reused session (every auto-reconnect
/// inside the session's life) takes no new slot, but was counted as one, so
/// a reconnect loop walked the estimate down to zero.

void main() {
  group('v1.4.2 mode restore after a zone change', () {
    AutoMode restore(
      AutoMode desired, {
      bool tx = false,
      bool direct = true,
      bool enforced = false,
      bool preferred = false,
    }) =>
        resolveZoneRestoreMode(
          desired,
          txAllowed: tx,
          discoveryAllowed: direct,
          enforceHybrid: enforced,
          preferredHybrid: preferred,
        );

    test('without TX, fall back to Discovery only with a current RX session', () {
      for (final mode in AutoMode.values) {
        final keepsTrace = ServerConfig.isAlpha && mode == AutoMode.targeted;
        expect(restore(mode), keepsTrace ? AutoMode.targeted : AutoMode.passive);
        expect(restore(mode, direct: false), mode);
      }
    });

    test('with TX, respect the hybrid policy and the original preference', () {
      expect(
          restore(AutoMode.active, tx: true, enforced: true), AutoMode.hybrid);
      expect(restore(AutoMode.hybrid, tx: true), AutoMode.active);
      expect(
          restore(AutoMode.hybrid, tx: true, preferred: true), AutoMode.hybrid);
      for (final mode in [AutoMode.passive, AutoMode.targeted]) {
        expect(restore(mode, tx: true, enforced: true), mode);
      }
    });
  });

  const tx = {'success': true, 'tx_allowed': true};
  test('disconnect and reconnect leave the cached capacity intact', () {
    final estimate = ZoneSlotEstimate();
    final zone = <String, dynamic>{'slots_available': 10};
    for (var i = 0; i < 3; i++) {
      estimate.admit(zone, tx);
      expect(estimate.available(zone), 9);
      estimate.admit(zone, {...tx, 'resume_counter': 0});
      expect(estimate.available(zone), 9);
      estimate.release();
      expect(estimate.available(zone), 10);
    }
  });

  test('a replacement drive can only occupy one slot in a snapshot', () {
    final estimate = ZoneSlotEstimate();
    final zone = <String, dynamic>{'slots_available': 2};
    estimate.admit(zone, tx);
    estimate.admit(zone, tx);
    expect(estimate.available(zone), 1);
    expect(zone['slots_available'], 2);
    expect(estimate.available({'slots_available': 6}), 6);
    estimate.admit(zone, {...tx, 'slots_available': 2});
    expect(estimate.available(zone), 2);
  });

  test('a status refresh during a drive requires a fresh count on release', () {
    final estimate = ZoneSlotEstimate();
    final before = <String, dynamic>{'slots_available': 10};
    final during = <String, dynamic>{'slots_available': 8};
    estimate.admit(before, tx);
    expect(estimate.needsRefreshOnRelease(before), isFalse);
    expect(estimate.available(during), 8);
    expect(estimate.needsRefreshOnRelease(during), isTrue);
    estimate.release();
    expect(estimate.needsRefreshOnRelease(during), isFalse);
    estimate.admit(during, {'tx_allowed': false});
    expect(estimate.needsRefreshOnRelease(during), isFalse);
  });

  test('a missing or zero count stays unchanged', () {
    final estimate = ZoneSlotEstimate();
    final zone = <String, dynamic>{};
    estimate.admit(zone, tx);
    expect(estimate.available(zone), isNull);
    zone['slots_available'] = 0;
    expect(estimate.available(zone), 0);
    estimate.release();
    expect(estimate.available(zone), 0);
  });

  test('a new session with TX takes a slot', () {
    expect(authTookNewSlot({'success': true, 'tx_allowed': true}), isTrue);
  });

  test('a reused session takes no slot', () {
    expect(
        authTookNewSlot(
            {'success': true, 'tx_allowed': true, 'resume_counter': 14}),
        isFalse);
  });

  test('a reused session with no pings yet still takes no slot', () {
    expect(
        authTookNewSlot(
            {'success': true, 'tx_allowed': true, 'resume_counter': 0}),
        isFalse);
  });

  test('no TX means no slot', () {
    expect(authTookNewSlot({'success': true, 'tx_allowed': false}), isFalse);
  });

  test('a server count is used as is, not adjusted', () {
    expect(
        authTookNewSlot(
            {'success': true, 'tx_allowed': true, 'slots_available': 3}),
        isFalse);
  });
}
