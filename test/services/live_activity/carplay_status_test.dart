import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/scope_log_entry.dart';
import 'package:mesh_mapper/models/scope_marker.dart';
import 'package:mesh_mapper/services/live_activity/live_activity_models.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/watch/watch_color.dart';

void main() {
  const color = WatchColor(1, 0.6, 0);
  final now = DateTime.utc(2026, 12, 30);
  ScopeMarker request() => ScopeMarker(
      sentAt: now,
      latitude: 1,
      longitude: 2,
      repeaterId: '6505BC',
      discoveryRssi: -78,
      discoverySnr: 3);
  CarPlayStatus? lookup(ScopeMarker m) =>
      CarPlayStatus.lookup(m, m.repeaterId, color);
  LiveActivitySnapshot snapshot(CarPlayStatus? status) => LiveActivitySnapshot(
      sessionId: 'drive',
      mode: 'Discovery',
      phase: LiveActivityPhase.waitingDiscovery,
      phaseTitle: 'Discovery',
      isConnected: true,
      txCount: 1,
      rxCount: 0,
      discoveryCount: 2,
      traceCount: 0,
      queueSize: 0,
      repeaters: const [],
      totalHeardCount: 0,
      repeatersAreCurrent: false,
      updatedAt: now,
      carPlay: status);

  test(
      'only Alpha publishes the sent scope and refreshes during the same timer',
      () {
    const flood = CarPlayStatus(floodScope: 'yow', awaiting: true, tint: color);
    expect(
        snapshot(flood).toMap()['carPlay'],
        ServerConfig.isAlpha
            ? {'floodScope': 'yow', 'awaiting': true, 'tint': color.toMap()}
            : null);
    expect(snapshot(null).toMap().containsKey('carPlay'), isFalse);
    expect(snapshot(flood).urgencyKey != snapshot(null).urgencyKey,
        ServerConfig.isAlpha);
  });

  for (final (count, label) in [
    (-1, 'No reply'),
    (0, 'No scopes'),
    (1, '1 scope'),
    (2, '2 scopes')
  ]) {
    test('scope check becomes $label without publishing returned names', () {
      final marker = request();
      final pending = lookup(marker)!;
      expect(pending.result, 'Checking…');
      marker.finish(ScopeLogEntry(
          timestamp: now,
          latitude: 1,
          longitude: 2,
          repeaterId: marker.repeaterId,
          pubkeyHex: 'ABCD',
          outcome:
              count < 0 ? ScopeLogOutcome.noResponse : ScopeLogOutcome.answered,
          scopes: count < 0 ? null : List.filled(count, 'private-name')));
      final result = lookup(marker)!;
      expect(result.toMap(), {
        'scopeTarget': '6505BC',
        'scopeResult': label,
        'tint': color.toMap()
      });
      expect(snapshot(result).urgencyKey != snapshot(pending).urgencyKey,
          ServerConfig.isAlpha);
    });
  }
  test('cancelling a request never produces a timeout', () {
    final marker = request()..finish(null);
    expect(lookup(marker), isNull);
  });
}
