import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/widgets/regional_config_card.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  if (ServerConfig.isAlpha) {
    testWidgets('regional scope wins and remains separate from receive filters',
        (tester) async {
      await tester.pumpWidget(_wrap(const RegionalConfigCard(
        scope: 'east',
        canChooseScope: true,
        personalScope: 'mine',
        channels: ['#west'],
        compact: true,
      )));
      expect(find.text('#east'), findsOneWidget);
      expect(find.text('#mine'), findsNothing);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);
      for (final name in ['Public', '#wardriving', '#west']) {
        expect(find.text(name), findsOneWidget);
      }

      await tester.pumpWidget(_wrap(const RegionalConfigCard(
        canChooseScope: true,
        personalScope: 'mine',
        compact: true,
      )));
      expect(find.text('#mine'), findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsNothing);
      await tester.pumpWidget(_wrap(const RegionalConfigCard(
        personalScope: 'mine',
        compact: true,
      )));
      expect(find.text('#mine'), findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(find.text('Radio default'), findsNothing);
    });

    testWidgets('offline hides saved scopes and explains the destination',
        (tester) async {
      await tester.pumpWidget(_wrap(const RegionalConfigCard(
        scope: 'east',
        channels: ['#west'],
        isOfflineMode: true,
        compact: true,
      )));
      expect(find.text('#east'), findsNothing);
      expect(find.textContaining('#west'), findsNothing);
      expect(find.textContaining('MeshMapper Development'), findsOneWidget);
    });
  }

  testWidgets('a grouped zone shows the full group code and the member',
      (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneName: 'Ottawa',
        zoneCode: 'YOW',
        groupCode: 'FINLAND',
        compact: true)));
    expect(find.text(ServerConfig.isAlpha ? 'Ottawa' : 'Region'), findsOneWidget);
    expect(find.text('FINLAND'), findsOneWidget);
    expect(find.text('YOW'), findsOneWidget);
  });

  testWidgets('no group shows no Region row', (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneName: 'Ottawa', zoneCode: 'YOW', compact: true)));
    expect(find.text('Region'), findsNothing);
  });

  testWidgets('offline hides the Region row', (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneCode: 'YOW',
        groupCode: 'ONQC',
        isOfflineMode: true,
        compact: true)));
    expect(find.text('Region'), findsNothing);
  });
}
