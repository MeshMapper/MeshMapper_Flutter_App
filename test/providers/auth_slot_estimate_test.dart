import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';

/// The connection screen's slot count is the cached /status figure, less one
/// for the slot an /auth just took. A reused session (every auto-reconnect
/// inside the session's life) takes no new slot, but was counted as one, so
/// a reconnect loop walked the estimate down to zero.

void main() {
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
