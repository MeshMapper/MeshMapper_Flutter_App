import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/carpeater_report.dart';
import 'package:mesh_mapper/widgets/carpeater_report_tile.dart';

void main() {
  final key = 'AB' * 32;
  CarpeaterReport entry(bool withdrawn, {bool filtered = true}) =>
      CarpeaterReport.parse([
        {
          'region': 'YOW',
          'key': key,
          'withdrawn': withdrawn,
          'remains_filtered': filtered
        }
      ]).single;

  testWidgets(
      'changing a regional report requires confirmation and displays continued filtering',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var calls = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CarpeaterReportTile(
      report: entry(false),
      onChange: (report) async {
        calls++;
        return entry(true);
      },
    ))));
    expect(find.textContaining('YOW'), findsOneWidget);
    for (final action in ['Cancel', 'Withdraw']) {
      await tester.tap(find.text('Withdraw my report'));
      await tester.pumpAndSettle();
      expect(calls, 0);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }
    expect(calls, 1);
    expect(find.textContaining('still filtered in YOW'), findsOneWidget);
  });

  testWidgets('a withdrawn report cannot be restored during a drive',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CarpeaterReportTile(
      report: entry(true),
      onChange: null,
    ))));
    expect(find.text('Restore my report'), findsOneWidget);
    expect(
        tester.widget<TextButton>(find.byType(TextButton)).onPressed, isNull);
  });
}
