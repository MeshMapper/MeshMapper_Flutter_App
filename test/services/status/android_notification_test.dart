import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/drive_activity.dart';
import 'package:mesh_mapper/models/ping_data.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart' show AutoMode;
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/status/android_notification.dart';

/// The Android foreground notification's title and body, one row per mode.
///
/// This is the single source the provider's four hand-written mode strings
/// collapsed into, and the background isolate now only displays what it
/// produces. The strings are pinned byte for byte so the refactor cannot move
/// them.
void main() {
  const stats = PingStats(
    txCount: 3,
    rxCount: 7,
    traceCount: 5,
    discovery: DiscoveryTotals(sent: 6, completed: 5, answered: 4),
  );
  ({String title, String body}) content(AutoMode mode) =>
      androidNotificationContent(mode: mode, stats: stats, queueSize: 2);

  test('the listening state replaces every driving mode', () {
    for (final mode in AutoMode.values) {
      final n = androidNotificationContent(
          listeningOnly: true,
          mode: mode,
          stats: stats,
          queueSize: 2);
      expect(n.title, 'MeshMapper - Listening only');
      expect(n.body, 'RX: 7 | Queue: 2');
    }
  });

  test('active shows the TX line', () {
    final n = content(AutoMode.active);
    expect(n.title, 'MeshMapper - Active Mode');
    expect(n.body, 'TX: 3 | RX: 7 | Queue: 2');
  });

  test('Discovery uses its public name for the notification and server', () {
    expect(AutoMode.passive.wireName, 'discovery');
    final n = content(AutoMode.passive);
    if (ServerConfig.isAlpha) {
      expect(n.title, 'MeshMapper - Wardriving');
      expect(n.body, 'DISC: 6 | RX: 7 | Queue: 2');
    } else {
      expect(n.title, 'MeshMapper - Discovery Mode');
      expect(n.body, 'RX: 7 | Queue: 2');
    }
  });

  test('hybrid shows the TX line, like active', () {
    final n = content(AutoMode.hybrid);
    expect(n.title, 'MeshMapper - Hybrid Mode');
    expect(n.body, 'TX: 3 | RX: 7 | Queue: 2');
  });

  test('targeted reads Trace, in the title and the body', () {
    final n = content(AutoMode.targeted);
    expect(n.title, 'MeshMapper - Trace Mode');
    expect(n.body, 'Trace: ${stats.traceCount} | RX: 7 | Queue: 2');
  });

  test('connected with no mode running names the radio', () {
    final n = androidConnectedNotificationContent(radioName: 'MeshCore-AB12');
    expect(n.title, 'MeshMapper - Connected');
    expect(n.body, 'Connected to MeshCore-AB12');
  });

  test('connecting claims no connection and names no radio', () {
    final n = androidConnectingNotificationContent();
    expect(n.title, 'MeshMapper - Connecting');
    expect(n.body, 'Connecting to your radio');
  });

  test('the zone grace period says it is looking for a zone', () {
    final n = androidZoneGraceNotificationContent();
    expect(n.title, 'MeshMapper - Outside zone');
    expect(n.body, 'Searching for a nearby zone');
  });
}
