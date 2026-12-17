import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/utils/repeater_format.dart';

void main() {
  const now = 1800000000;
  const week = 7 * 86400;
  const row = {'id': 'AA', 'lat': 45, 'lon': -75, 'last_heard': now};
  test('a recent advert does not update a clock reading in the cache', () {
    final rep = Repeater.fromJson({
      ...row,
      'time_offset': '79334648',
      'clock_measured_at': '1795107410',
    });
    final cached = Repeater.fromJson(rep.copyWith().toJson());
    expect(cached.clockMeasuredAt, 1795107410);
    final clock =
        repeaterClock(cached.timeOffset, cached.clockMeasuredAt, now: now);
    expect(clock.status, 'Unknown');
    expect(clock.skew, isNull);
    expect(clock.checked, isNotNull);
    expect(clock.details, contains('Last checked'));
  });
  test('legacy, incomplete and future readings never claim sync or skew', () {
    final rep = Repeater.fromJson({...row, 'time_offset': -88888});
    for (final stamp in [rep.clockMeasuredAt, 0, -1, now + 600]) {
      final clock = repeaterClock(rep.timeOffset, stamp, now: now);
      expect(clock.status, 'Unknown');
      expect(clock.skew, isNull);
      expect(clock.checked, isNull);
    }
    expect(repeaterClock(null, now, now: now).status, 'Unknown');
  });
  test('both synced and skewed readings expire after seven days', () {
    for (final off in [0, -120, 120, -121, 121]) {
      final fresh = repeaterClock(off, now - week, now: now);
      expect(fresh.status, off.abs() <= 120 ? 'Synced' : 'Off');
      expect(fresh.skew, humanizeClockSkew(off));
      expect(fresh.details, contains('Last checked'));
      final stale = repeaterClock(off, now - week - 1, now: now);
      expect(stale.status, 'Unknown');
      expect(stale.skew, isNull);
    }
  });
}
