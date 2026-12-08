import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/pendant/pendant_bridge_service.dart';

void main() {
  group('PendantBridgeService.holdFor', () {
    final t0 = DateTime(2026, 1, 1, 12);

    Duration? hold({
      bool full = false,
      String? key = 'a',
      String? lastKey = 'a',
      DateTime? lastSentAt,
      required DateTime now,
    }) =>
        PendantBridgeService.holdFor(
          full: full,
          key: key,
          lastKey: lastKey,
          lastSentAt: lastSentAt ?? t0,
          now: now,
        );

    test('unchanged key waits out the rest of the floor', () {
      expect(hold(now: t0.add(const Duration(milliseconds: 500))),
          const Duration(milliseconds: 1500));
    });

    test('unchanged key sends once the floor has passed', () {
      expect(hold(now: t0.add(PendantBridgeService.minInterval)), isNull);
    });

    test('a changed key sends at once', () {
      expect(hold(lastKey: 'b', now: t0.add(const Duration(milliseconds: 1))),
          isNull);
    });

    test('a full resend is never held', () {
      expect(hold(full: true, now: t0), isNull);
    });

    test('no key builder, or nothing sent yet, sends at once', () {
      expect(hold(key: null, now: t0), isNull);
      expect(
          PendantBridgeService.holdFor(
            full: false,
            key: 'a',
            lastKey: 'a',
            lastSentAt: null,
            now: t0,
          ),
          isNull);
    });
  });
}
