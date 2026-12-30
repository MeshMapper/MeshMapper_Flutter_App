import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/log_entry.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/log_screen.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/ping_symbol.dart';
import 'package:mesh_mapper/utils/activity_details.dart';
import 'package:mesh_mapper/widgets/repeater_id_chip.dart';
import 'package:provider/provider.dart';

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  final repeaters = [
    Repeater(
        id: 'AB',
        hexId: 'ABCDEF${'1' * 58}',
        name: 'Hill',
        lat: 45.01,
        lon: -75,
        lastHeard: 0,
        enabled: 1),
  ];
  @override
  UserPreferences get preferences => const UserPreferences();
  @override
  Never get currentPosition => throw StateError('Expected ping location');
  @override
  String? get zoneCode => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _log({bool empty = false}) {
  final state = _State();
  final time = DateTime(2026, 12, 24, 1, 2, 3);
  return ChangeNotifierProvider<AppStateProvider>.value(
    value: state,
    child: MaterialApp(
      home: Scaffold(
        body: AllPingsTab(
          allEntries: [
            if (!empty)
              UnifiedPingLogEntry(
                type: PingLogType.trace,
                timestamp: time,
                entry: TraceLogEntry(
                    timestamp: time,
                    latitude: 45,
                    longitude: -75,
                    targetRepeaterId: 'abcdef',
                    localSnr: 0,
                    localRssi: -108,
                    success: true),
              ),
          ],
          repeaters: state.repeaters,
          traceCount: empty ? 0 : 1,
          txCount: 0,
          rxCount: 0,
          discCount: 0,
          scopeCount: 0,
        ),
      ),
    ),
  );
}

void main() {
  const alpha = ServerConfig.isAlpha;

  test('History keeps the activity name and the original clock', () {
    expect(formatActivityTime(DateTime.utc(2026, 12, 30, 1, 2, 3)), '01:02:03');
    expect(historyActivityLabel(PingEventType.deferred), 'Skipped');
    expect(historyActivityLabel(PingEventType.txMultiHopOnly), 'Flood');
    expect(historyActivityLabel(PingEventType.discFail), 'Discovery');
    expect(historyActivityLabel(PingEventType.traceFail), 'Trace');
  });

  testWidgets('trace detail keeps measured zero and missing signal distinct',
      (tester) async {
    await tester.pumpWidget(_log());
    expect(find.text('01:02:03'), findsOneWidget);
    expect(find.text('0.0'), findsOneWidget);
    expect(find.text('-108'), findsOneWidget);
    expect(find.text('-'), findsOneWidget);
    expect(find.text(alpha ? 'ABCDEF' : 'abcdef'), findsOneWidget);
    if (!alpha) return;
    expect(find.text(PingSymbol.trace.label), findsOneWidget);
    await tester.tap(find.byType(RepeaterIdChip));
    await tester.pumpAndSettle();
    expect(find.text('Hill'), findsOneWidget);
    expect(find.text('1.1km'), findsOneWidget);
  });

  testWidgets('distinguishes empty activity from filters and search',
      (tester) async {
    await tester.pumpWidget(_log(empty: true));
    expect(find.text('No pings logged yet'), findsOneWidget);
    if (!alpha) return;
    await tester.pumpWidget(_log());
    await tester.tap(find.text('TRC').first);
    await tester.pump();
    expect(find.text('No pings match these filters'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pump();
    expect(find.text('No matching pings'), findsOneWidget);
  });
}
