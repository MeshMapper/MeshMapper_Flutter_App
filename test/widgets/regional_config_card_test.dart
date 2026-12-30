import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/widgets/regional_config_card.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  if (ServerConfig.isAlpha) {
    testWidgets('regional scope stays separate from the expandable RX channels',
        (tester) async {
      await tester.pumpWidget(_wrap(const RegionalConfigCard(
        scope: 'east',
        canChooseScope: true,
        personalScope: 'mine',
        channels: ['#west', '#west', 'Public'],
        compact: true,
      )));
      expect(find.text('#east'), findsOneWidget);
      expect(find.text('#mine'), findsNothing);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);
      expect(find.text('#west'), findsNothing);
      expect(find.text('3'), findsOneWidget);
      await tester.tap(find.text('Channels used for RX'));
      await tester.pumpAndSettle();
      for (final name in ['Public', '#wardriving', '#west']) {
        expect(find.text(name), findsOneWidget);
      }

      await tester.tap(find.text('Channels used for RX'));
      await tester.pumpAndSettle();
      expect(find.text('#west'), findsNothing);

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

    testWidgets('RX info explains channel checks without opening the list',
        (tester) async {
      await tester.pumpWidget(_wrap(const RegionalConfigCard(compact: true)));
      await tester.tap(find.byTooltip('About RX channels'));
      await tester.pumpAndSettle();
      expect(find.textContaining('decrypts'), findsOneWidget);
      expect(find.textContaining('coverage'), findsOneWidget);
      await tester.tap(find.text('Got it'));
      await tester.pumpAndSettle();
      expect(find.text('Public'), findsNothing);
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

  testWidgets('the member stays visible without repeating the group in Alpha',
      (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneName: 'Ottawa',
        zoneCode: 'YOW',
        groupCode: 'FINLAND',
        compact: true)));
    if (ServerConfig.isAlpha) {
      expect(find.text('Active region'), findsOneWidget);
      expect(find.text('FINLAND'), findsNothing);
    } else {
      expect(find.text('Region'), findsOneWidget);
      expect(find.text('FINLAND'), findsOneWidget);
    }
    expect(find.text('YOW'), findsOneWidget);
  });

  testWidgets('a standalone zone already appears in the top bar', (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneName: 'Ottawa', zoneCode: 'YOW', compact: true)));
    expect(find.text('Region'), findsNothing);
    expect(find.text('Active region'), findsNothing);
  });

  testWidgets('offline hides the Region row', (tester) async {
    await tester.pumpWidget(_wrap(const RegionalConfigCard(
        zoneCode: 'YOW',
        groupCode: 'ONQC',
        isOfflineMode: true,
        compact: true)));
    expect(find.text('Region'), findsNothing);
    expect(find.text('Active region'), findsNothing);
  });
}
