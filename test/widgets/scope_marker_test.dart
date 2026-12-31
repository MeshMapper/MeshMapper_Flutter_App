import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/scope_log_entry.dart';
import 'package:mesh_mapper/models/scope_marker.dart';
import 'package:mesh_mapper/widgets/scope_marker.dart';

void main() {
  testWidgets('reply signal replaces the earlier measurement in both states',
      (tester) async {
    final marker = ScopeMarker(
        sentAt: DateTime(2026, 12, 30),
        latitude: 45,
        longitude: -75,
        repeaterId: '8426A0',
        discoveryRssi: -70,
        discoverySnr: 6.0);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Column(children: [
      ScopeMarkerSummary(marker),
      Expanded(child: ScopeMarkerDetails(marker))
    ]))));
    expect(find.text('Earlier Discovery signal'), findsOneWidget);
    expect(find.text('6.0 SNR'), findsNothing);
    marker.finish(
        ScopeLogEntry(
            timestamp: marker.sentAt,
            latitude: 45,
            longitude: -75,
            repeaterId: marker.repeaterId,
            pubkeyHex: '01' * 32,
            outcome: ScopeLogOutcome.answered,
            scopes: const ['yow']),
        signal: (snr: 8.25, rssi: -90));
    await tester.pump();
    expect(find.text('Scope reply signal'), findsOneWidget);
    expect(find.text('Earlier Discovery signal'), findsNothing);
    expect(find.text('1 scope'), findsOneWidget);
    expect(find.text('8.3 SNR'), findsOneWidget);
    expect(find.text('-90'), findsOneWidget);
    expect(find.text('6.0'), findsNothing);
    expect(find.text('Node'), findsOneWidget);
    expect(find.text('SNR'), findsOneWidget);
    expect(find.text('RSSI'), findsOneWidget);
    expect(find.byTooltip('Minimize'), findsOneWidget);
    expect(find.byTooltip('Close'), findsOneWidget);
  });

  testWidgets('scope names wrap on a narrow phone with larger text',
      (tester) async {
    final marker = ScopeMarker(
        sentAt: DateTime(2026, 12, 30),
        latitude: 45,
        longitude: -75,
        repeaterId: '8426A0',
        discoveryRssi: -119,
        discoverySnr: -12.5);
    marker.finish(ScopeLogEntry(
        timestamp: marker.sentAt,
        latitude: 44,
        longitude: -74,
        repeaterId: marker.repeaterId,
        pubkeyHex: '01' * 32,
        outcome: ScopeLogOutcome.answered,
        scopes: const ['*', '#Ottawa', 'on', 'onqc', 'can', 'na']));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
      body: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
          child: SizedBox(width: 320, child: ScopeMarkerDetails(marker))),
    )));
    expect(tester.takeException(), isNull);
    expect(find.text('#Ottawa'), findsOneWidget);
    expect(find.text('#*'), findsOneWidget);
    expect(find.text('#na'), findsOneWidget);
  });

  for (final (outcome, scopes, message) in [
    (ScopeLogOutcome.noResponse, null, 'This does not affect coverage.'),
    (ScopeLogOutcome.answered, <String>[], 'Carries no scopes'),
    (ScopeLogOutcome.answered, ['yow'], '#yow'),
    (ScopeLogOutcome.withheldHourlyCap, ['yow'], '#yow'),
    (null, null, 'Check interrupted.'),
  ]) {
    testWidgets('pending sheet updates in place for $outcome $scopes',
        (tester) async {
      final marker = ScopeMarker(
          sentAt: DateTime(2026, 12, 29, 10, 30, 42),
          latitude: 45,
          longitude: -75,
          repeaterId: '8426A0',
          discoveryRssi: -75,
          discoverySnr: 4.5);
      await tester.pumpWidget(
          MaterialApp(home: Scaffold(body: ScopeMarkerDetails(marker))));
      expect(find.text('Waiting for a reply…'), findsOneWidget);
      expect(find.text('8426A0'), findsOneWidget);
      expect(find.text('Earlier Discovery signal'), findsOneWidget);
      marker.finish(outcome == null
          ? null
          : ScopeLogEntry(
              timestamp: marker.sentAt.add(const Duration(seconds: 3)),
              latitude: 44,
              longitude: -74,
              repeaterId: marker.repeaterId,
              pubkeyHex: '01' * 32,
              outcome: outcome,
              scopes: scopes));
      await tester.pump();
      expect(find.text('45.00000, -75.00000'), findsOneWidget);
      expect(find.text(message), findsOneWidget);
      expect(find.text('Waiting for a reply…'), findsNothing);
      expect(find.text('Replied'), findsNothing);
      expect(find.byIcon(Icons.check), findsNothing);
      expect(find.text('4.5'), findsOneWidget);
      expect(find.text('-75'), findsOneWidget);
      if (outcome == ScopeLogOutcome.withheldHourlyCap) {
        expect(
            find.text(ScopeLogOutcome.withheldHourlyCap.label), findsOneWidget);
      }
      expect(marker.visible, outcome != null);
      expect(marker.timedOut, outcome == ScopeLogOutcome.noResponse);
    });
  }
}
