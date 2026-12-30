import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/scope_log_entry.dart';
import 'package:mesh_mapper/models/scope_marker.dart';
import 'package:mesh_mapper/widgets/scope_marker.dart';

void main() {
  for (final (outcome, scopes, message) in [
    (
      ScopeLogOutcome.noResponse,
      null,
      'No reply. This does not affect coverage.'
    ),
    (
      ScopeLogOutcome.answered,
      <String>[],
      'Answered. This repeater carries no scopes.'
    ),
    (ScopeLogOutcome.answered, ['yow'], 'Answered'),
    (ScopeLogOutcome.withheldHourlyCap, ['yow'], 'Answered'),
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
      expect(find.text('Repeater 8426A0'), findsOneWidget);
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
      if (scopes?.isNotEmpty == true) expect(find.text('yow'), findsOneWidget);
      expect(marker.visible, outcome != null);
      expect(marker.timedOut, outcome == ScopeLogOutcome.noResponse);
    });
  }
}
