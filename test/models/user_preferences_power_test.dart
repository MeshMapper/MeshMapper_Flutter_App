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
    expect(offlinePowerRow({'power': '0.16w', 'power_dbm': 22}),
        {'power': '0.16w', 'power_dbm': 22});
    expect(old['power'], '0.3w');
    expect(offlinePowerRow({'type': 'DEFER'}), {'type': 'DEFER'});
  });

  test('radio labels show nominal output without changing reporting values',
      () {
    final labels = {
      0.025: ('14 dBm', '14 dBm (25 mW)', 14),
      0.05: ('17 dBm', '17 dBm (50 mW)', 17),
      0.1: ('20 dBm', '20 dBm (100 mW)', 20),
      0.16: ('22 dBm', '22 dBm (160 mW)', 22),
      0.6: ('28 dBm', '28 dBm (630 mW)', 28),
      1.0: ('30 dBm', '30 dBm (1 W)', 30),
      2.0: ('33 dBm', '33 dBm (2 W)', 33),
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

  test('reported output takes precedence over old watts and firmware', () {
    final prefs = UserPreferences.fromJson(
        {'power_dbm': 28, 'powerLevel': 0.16, 'txPower': 10});
    expect(prefs.powerDbm, 28);
    expect(prefs.txPower, 10);
    expect(prefs.toJson()['power_dbm'], 28);
    for (final dbm in PowerLevel.dbmOptions) {
      expect(outputDbm(wattsForDbm(dbm)), dbm);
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
    expect(prefs.powerLevelDisplay, '24 dBm');
    expect(prefs.powerLevelDisplayWithDbm, '24 dBm');
  });
}
