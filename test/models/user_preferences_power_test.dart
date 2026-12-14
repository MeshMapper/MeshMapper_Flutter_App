import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/utils/reporting_watts.dart';

void main() {
  test('queued and offline pings keep the second decimal on retry', () {
    expect(wirePower(0.16), '0.16w');
    expect(wirePower(0.3), '0.16w');
    expect(wirePower(0.25), '0.25w');
    expect(wirePower(1), '1.0w');
    expect(wirePower(null), isNull);
    final old = {'power': '0.3w', 'type': 'RX'};
    expect(offlinePowerRow(old), {'power': '0.16w', 'type': 'RX'});
    expect(old['power'], '0.3w');
    expect(offlinePowerRow({'type': 'DEFER'}), {'type': 'DEFER'});
  });

  test('radio labels show nominal output without changing reporting values',
      () {
    final labels = {
      0.16: ('≤0.16 W', '≤22 dBm (≤0.16 W)', 22),
      0.6: ('0.63 W', '28 dBm (0.63 W)', 28),
      1.0: ('1 W', '30 dBm (1 W)', 30),
      2.0: ('2 W', '33 dBm (2 W)', 33),
    };
    expect(PowerLevel.values, labels.keys.toList());
    for (final entry in labels.entries) {
      final prefs = UserPreferences(powerLevel: entry.key);
      expect(prefs.powerLevelDisplay, entry.value.$1);
      expect(prefs.powerLevelDisplayWithDbm, entry.value.$2);
      expect(prefs.toJson()['powerLevel'], entry.key);
      expect(PowerLevel.getTxPower(entry.key), entry.value.$3);
    }
  });

  test('legacy preferences restore the low category', () {
    expect(const UserPreferences().powerLevel, 0.16);
    final restored =
        UserPreferences.fromJson({'powerLevel': 0.3, 'txPower': 22});
    expect(restored.powerLevel, 0.16);
    expect(restored.toJson()['powerLevel'], 0.16);
    expect(PowerLevel.getTxPower(restored.powerLevel), 22);
  });

  test('custom catalog power is not mapped to the default category', () {
    const prefs = UserPreferences(powerLevel: 0.25);
    expect(prefs.powerLevelDisplay, '0.25 W');
    expect(prefs.powerLevelDisplayWithDbm, '0.25 W');
  });
}
