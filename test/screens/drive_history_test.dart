import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart';
import 'package:mesh_mapper/models/scope_log_entry.dart';
import 'package:mesh_mapper/models/scope_marker.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/graph_screen.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:provider/provider.dart';

class _History extends ChangeNotifier implements AppStateProvider {
  _History(this.storedNoiseFloorSessions);

  @override
  final List<NoiseFloorSession> storedNoiseFloorSessions;
  @override
  NoiseFloorSession? get currentNoiseFloorSession => null;
  @override
  UserPreferences preferences = const UserPreferences();
  void hideScopes() {
    preferences = const UserPreferences(showScopeDiscoveryMarkers: false);
    notifyListeners();
  }

  NoiseFloorSession? opened;
  @override
  void viewHistorySessionOnMap(NoiseFloorSession session) => opened = session;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const alpha = ServerConfig.isAlpha;

  Future<void> showHistory(
      WidgetTester tester, List<NoiseFloorSession> drives) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>(
      create: (_) => _History(drives),
      child: const MaterialApp(home: GraphScreen()),
    ));
  }

  testWidgets('scope-only drive opens the map only when pins are visible',
      (tester) async {
    final now = DateTime(2026, 12, 30);
    final drive = NoiseFloorSession(id: 'a', startTime: now, mode: 'passive');
    final pin = ScopeMarker(
        sentAt: now,
        latitude: 45,
        longitude: -75,
        repeaterId: 'ABCD',
        discoveryRssi: -85,
        discoverySnr: 3.0);
    pin.finish(ScopeLogEntry(
        timestamp: now,
        latitude: 45,
        longitude: -75,
        repeaterId: 'ABCD',
        pubkeyHex: 'ABCD' * 16,
        outcome: ScopeLogOutcome.noResponse));
    drive.recordScope(pin);
    drive.endTime = now.add(const Duration(seconds: 30));
    await showHistory(tester, [drive]);
    final app = tester
        .element(find.byType(GraphScreen))
        .read<AppStateProvider>() as _History;
    await tester.tap(find.text('View on Map'));
    expect(app.opened, alpha ? same(drive) : isNull);
    if (!alpha) return;
    expect(find.textContaining('1 event'), findsOneWidget);
    app.opened = null;
    app.hideScopes();
    await tester.pump();
    await tester.tap(find.text('View on Map'));
    expect(app.opened, isNull);
  });

  testWidgets('empty History points to the available drive controls',
      (tester) async {
    await showHistory(tester, []);
    expect(
        find.text(alpha ? 'Drive History' : 'Session History'), findsOneWidget);
    expect(
        find.text(
            alpha ? 'No drives recorded yet' : 'No sessions recorded yet'),
        findsOneWidget);
    if (alpha) expect(find.textContaining('Start Wardriving'), findsOneWidget);
  });

  testWidgets('Discovery with recorded TX keeps its mode and original event',
      (tester) async {
    final time = DateTime(2025, 8, 7, 9, 3, 8);
    final event = PingEventMarker(
        timestamp: time, type: PingEventType.txSuccess, noiseFloor: -100);
    final session = NoiseFloorSession(
        id: 'original',
        mode: 'passive',
        startTime: time,
        endTime: time.add(const Duration(minutes: 1)),
        markers: [event]);
    await showHistory(tester, [session]);
    expect(find.textContaining('Discovery'), findsOneWidget);
    expect(find.textContaining('Hybrid'), findsNothing);
    await tester.tap(find.text('Noise Floor'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Discovery'), findsOneWidget);
    expect(session.mode, 'passive');
    expect(session.markers.single, same(event));
    expect(event.timestamp, time);
    expect(event.type, PingEventType.txSuccess);
  });

  if (alpha) {
    testWidgets('large type keeps the map and chart actions on a narrow phone',
        (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final time = DateTime(2025, 8, 7, 9, 3, 8);
      await showHistory(tester, [
        NoiseFloorSession(
            id: 'large',
            startTime: time,
            endTime: time.add(const Duration(minutes: 1)),
            mode: 'hybrid')
      ]);
      expect(find.text('Hybrid Mode'), findsOneWidget);
      expect(find.text('Map'), findsOneWidget);
      expect(find.text('Noise Floor'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final entry in {
    'passive': 'Wardriving',
    'targeted': 'Trace',
    'hybrid': 'Hybrid Mode',
    'active': 'Active Mode',
    'survey': 'survey',
  }.entries) {
    testWidgets('History and chart preserve recorded ${entry.key} mode',
        (tester) async {
      final session = NoiseFloorSession(
        id: 'original',
        startTime: DateTime(2025, 8, 7, 9, 3, 8),
        endTime: DateTime(2025, 8, 7, 9, 30),
        mode: entry.key,
      );
      final title = alpha ? entry.value : session.modeDisplay;
      await showHistory(tester, [session]);
      expect(find.text(title), findsOneWidget);
      if (alpha) {
        expect(find.textContaining('09:03:08'), findsOneWidget);
        if (session.mode == 'passive') {
          expect(find.textContaining('Discovery'), findsOneWidget);
        }
      }
      await tester.tap(find.text('Noise Floor'));
      await tester.pumpAndSettle();
      expect(find.text(title), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(session.mode, entry.key);
      expect(session.markers, isEmpty);
    });
  }
}
