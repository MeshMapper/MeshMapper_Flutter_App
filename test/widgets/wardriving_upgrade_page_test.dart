import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/screens/settings/wardriving_upgrade_page.dart';

void main() {
  for (final enabled in [false, true]) {
    testWidgets('Upgrade explains airtime and keeps flood choice $enabled',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      bool? result;
      await tester.pumpWidget(MaterialApp(
          home: Builder(
              builder: (context) => TextButton(
                    onPressed: () async {
                      result = await Navigator.push<bool>(
                          context,
                          MaterialPageRoute(
                              builder: (_) =>
                                  WardrivingUpgradePage(floodsOn: enabled)));
                    },
                    child: const Text('Show'),
                  ))));
      await tester.tap(find.text('Show'));
      await tester.pumpAndSettle();
      expect(find.textContaining('local airtime'), findsOneWidget);
      expect(find.text('Scoped floods start off'),
          enabled ? findsNothing : findsOneWidget);
      final button =
          find.text(enabled ? 'View advanced settings' : 'Back to map');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(result, enabled);
    });
  }
}
