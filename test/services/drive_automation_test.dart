import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/drive_automation.dart';
import 'package:mesh_mapper/services/scope_discovery/scope_lifecycle.dart';
import 'package:mesh_mapper/services/server_config.dart';

class _Region extends Fake implements ApiService {
  _Region({this.enforced = false});
  final bool enforced;

  @override
  bool get enforceSmartPing => enforced;
  @override
  int get apiSmartPingDays => 21;
  @override
  bool get apiSmartPingFloodOnly => true;
  @override
  bool get enforceScopeDiscovery => enforced;
  @override
  int get apiScopeRefreshDays => 28;
  @override
  bool get enforceDiscDrop => enforced;
}

Position _fix(DateTime at, {double lat = 45}) => Position(
      latitude: lat,
      longitude: -75,
      timestamp: at,
      accuracy: 3,
      altitude: 0,
      altitudeAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
    );

void main() {
  const alpha = ServerConfig.isAlpha;
  for (final enforced in [false, true]) {
    for (final offline in [false, true]) {
      for (final legacy in [null, false, true]) {
        test('automatic settings after upgrade, saved $legacy, '
            'enforced $enforced, offline $offline', () {
          final prefs = UserPreferences.fromJson({
            if (legacy != null) ...{
              'smartPingEnabled': legacy,
              'smartPingDays': 30,
              'smartPingFloodOnly': true,
              'scopeDiscoveryEnabled': legacy,
              'scopeDiscoveryDays': 7,
              'discDropEnabled': legacy,
              'autoStopAfterIdle': legacy,
            },
          }).copyWith(offlineMode: offline);
          final policy = DriveAutomation(prefs, _Region(enforced: enforced));
          expect(policy.stopAfterIdle, alpha || legacy != false);
          expect(policy.autoSkip, alpha || enforced || legacy != false);
          expect(policy.skipDays, alpha ? 7 : enforced ? 21 : prefs.smartPingDays);
          expect(policy.floodOnly, !alpha);
          expect(policy.scopeDays, alpha ? 14 : enforced ? 28 : prefs.scopeDiscoveryDays);
          expect(policy.scopeDiscovery, alpha || enforced || legacy == true);
          expect(policy.reportNoReply, alpha || enforced || legacy == true);
          for (final offered in [false, true]) {
            for (final firmware in [null, 12, 13]) {
              expect(scopeDiscoveryGateOpen((
                offered: offered,
                enforced: enforced,
                userEnabled: policy.scopeDiscovery,
                offlineMode: prefs.offlineMode,
                firmwareCode: firmware,
              )), policy.scopeDiscovery && offered && !offline && firmware == 13);
            }
          }
        });
      }
    }
  }

  final start = DateTime.utc(2026, 12, 1);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));
  test('stop on the first check at 30 minutes despite two jitter spikes', () {
    final idle = DriveIdleClock();
    expect(idle.expired(_fix(start), start), isFalse);
    expect(idle.expired(_fix(at(1798), lat: 45.002), at(1798)), isFalse);
    expect(idle.expired(_fix(at(1799), lat: 45.002), at(1799)), isFalse);
    expect(idle.expired(_fix(at(1800)), at(1800)), isTrue);
    idle.reset();
    expect(idle.expired(_fix(at(1801)), at(1801)), isFalse);
  });

  test('late first fix does not move the Alpha idle deadline', () {
    if (!alpha) return;
    final idle = DriveIdleClock()..since = start;
    expect(idle.expired(_fix(at(25)), at(25)), isFalse);
    expect(idle.expired(_fix(at(1800)), at(1800)), isTrue);
  });

  test('old fixes cannot turn a pair of spikes into three', () {
    if (!alpha) return;
    final idle = DriveIdleClock();
    idle.expired(_fix(start), start);
    final first = _fix(at(1790), lat: 45.002);
    idle.expired(first, at(1790));
    idle.expired(_fix(at(1795), lat: 45.002), at(1795));
    expect(idle.expired(first, at(1800)), isTrue);
  });

  test('three fixes outside the anchor restart the full 30 minutes', () {
    final idle = DriveIdleClock();
    idle.expired(_fix(start), start);
    for (final t in [1780, 1790, 1800, 3599]) {
      expect(idle.expired(_fix(at(t), lat: 45.002), at(t)), isFalse);
    }
    expect(idle.expired(_fix(at(3601), lat: 45.002), at(3601)), isTrue);
  });

  test('rearming an Alpha timer cannot turn one spike into three fixes', () {
    if (!alpha) return;
    final idle = DriveIdleClock();
    idle.expired(_fix(start), start);
    final spike = _fix(at(1790), lat: 45.003);
    for (final t in [1790, 1795, 1799]) {
      expect(idle.expired(spike, at(t)), isFalse);
    }
    expect(idle.expired(_fix(at(1800)), at(1800)), isTrue);
  });
}
