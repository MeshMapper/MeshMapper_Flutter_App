import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/coverage_tile_palette.dart';
import 'package:mesh_mapper/utils/dynamic_coverage.dart';
import 'package:mesh_mapper/widgets/dynamic_coverage_panel.dart';

CoverageJson fixture() =>
    jsonDecode(File('test/fixtures/dynamic_coverage.json').readAsStringSync());

void main() {
  test('only an opted-in Alpha may request the overlay', () {
    expect(ServerConfig.dynamicCoverage,
        ServerConfig.isAlpha && const bool.fromEnvironment('DYNAMIC_COVERAGE'));
    if (ServerConfig.dynamicCoverage) {
      expect(ServerConfig.isDev, isTrue);
    }
  });

  test('status, repeater and square share a revision scoped to their host', () {
    final data = fixture();
    final graph = coverageGraph('YOW', data['status']);
    expect(graph, isNotNull);
    expect(graph, coverageGraph('YOW', data['square']));
    expect(graph, coverageGraph('YOW', data['repeater']));
    expect(coverageGraphSuffix(graph, 'YOW'), '&dc=1&dcr=${graph!.revision}');
    expect(coverageGraphSuffix(graph, 'YOW', squareRevision: 'late&fresh=1'),
        '&dc=1&dcr=${graph.revision}.late%26fresh%3D1');
    expect(coverageGraphSuffix(graph, 'YYZ'), isEmpty);
    for (final status in [
      null,
      <String, dynamic>{},
      {'enabled': false, 'revision': 'x'},
      {'enabled': true}
    ]) {
      expect(coverageGraph('YOW', status), isNull);
    }
    final unconfirmed = coverageGraph(
        'YOW', {'enabled': true, 'revision': 'r2', 'graph_as_of': null});
    expect(unconfirmed, isNotNull);
    expect(graph, isNot(unconfirmed));
    expect(coverageGraphSuffix(null, 'YOW'), isEmpty);
  });

  test('previous evidence expires at precisely 20 past UTC', () {
    final start = DateTime.utc(2026, 12, 31, 6);
    final graph = coverageGraph('YOW', {
      'enabled': true,
      'revision': 'rev1',
      'graph_previous': true,
      'graph_as_of': start.millisecondsSinceEpoch ~/ 1000 - 3601
    });
    expect(coverageGraphRemaining(graph, start), const Duration(minutes: 20));
    expect(
        coverageGraphRemaining(graph, start.add(const Duration(minutes: 20))),
        Duration.zero);
    expect(
        coverageGraphRemaining(graph, start.add(const Duration(hours: 1)))!
            .isNegative,
        isTrue);
  });

  test('only raw Discovery and echo can be upgraded across all palettes', () {
    for (final palette in [
      'none',
      'tritanopia',
      'protanopia',
      'deuteranopia',
      'achromatopsia'
    ]) {
      final fill = CoverageTilePalette.fillColorExpression(palette,
          dynamicCoverage: true);
      final border = CoverageTilePalette.borderColorExpression(palette,
          dynamicCoverage: true);
      for (final st in [1, 2, 3, 4, 5, 6]) {
        final eligible = st == 2 || st == 5;
        expect(dynamicDisplayStatus(st, true), eligible ? 1 : st);
        expect(dynamicDisplayStatus(st, false), eligible ? 2 : st);
        for (final (index, expr) in [fill, border].indexed) {
          final actual = st == 6 ? expr.last : expr[expr.indexOf(st) + 1];
          String color(int status) =>
              CoverageTilePalette.colorsForStatus(palette, status)[index];
          expect(
              actual,
              eligible
                  ? [
                      'case',
                      [
                        '==',
                        ['get', 'dc'],
                        1
                      ],
                      color(1),
                      color(2)
                    ]
                  : color(st));
        }
      }
    }
  });

  Widget surface(Widget panel) => MaterialApp(
      home: Scaffold(
          body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.7)),
              child: SizedBox(
                  width: 310, child: SingleChildScrollView(child: panel)))));
  testWidgets(
      'server square starts collapsed and preserves exact preset, zero and last heard',
      (tester) async {
    final square = fixture()['square']['square'] as CoverageJson;
    final r = square['responders'][0];
    final id = r['id'];
    final preset = r['presets'][0];
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    preset['last_heard'] = now - 172810;
    bool expanded = false;
    Object? tapped;
    Widget panel() => surface(SquareCoveragePanel(
        square: square,
        nameFor: (_) => 'Downtown',
        open: (id, p) => tapped = (id, p),
        expanded: expanded,
        onExpanded: (v) => expanded = v));
    await tester.pumpWidget(panel());
    expect(find.text('Discovery · Inferred'), findsOneWidget);
    expect(find.text('Downtown'), findsNothing);
    await tester.ensureVisible(find.textContaining('1 of 1 repeater'));
    await tester.tap(find.textContaining('1 of 1 repeater'));
    await tester.pumpAndSettle();
    expect(expanded, isTrue);
    expect(find.text('Downtown'), findsOneWidget);
    expect(find.textContaining('MHz'), findsNothing);
    expect(find.textContaining('observations'), findsNothing);
    expect(find.text('Last heard 2 days ago'), findsOneWidget);
    r['presets'].add(<String, dynamic>{
      ...preset,
      'connected': false,
      'preset': '910.525,125,7',
      'count': 1,
      'last_heard': null,
      'rx_snr': 0,
      'tx_snr': -8
    });
    await tester.pumpWidget(panel());
    expect(find.text('Downtown'), findsOneWidget);
    expect(find.text('910.525 MHz · 62.5 kHz · SF7'), findsOneWidget);
    expect(find.text('910.525 MHz · 125 kHz · SF7'), findsOneWidget);
    expect(find.text('1 observation'), findsOneWidget);
    final median = find.text('RX 0 dB · TX −8 dB');
    await tester.ensureVisible(median);
    await tester.tap(median);
    expect(tapped, (id, '910.525,125,7'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('echo keeps a direct fallback without responders',
      (tester) async {
    final square = <String, dynamic>{'st': 5, 'source': 'echo'};
    Widget panel() => surface(SquareCoveragePanel(
        square: square,
        nameFor: (_) => null,
        open: (id, p) => fail('unexpected tap'),
        expanded: false,
        onExpanded: (_) {}));
    await tester.pumpWidget(panel());
    expect(find.text('Direct contact'), findsOneWidget);
    expect(find.text('Mesh connection unconfirmed'), findsOneWidget);
    expect(find.byType(InkWell), findsNothing);
    square['dc'] = true;
    await tester.pumpWidget(panel());
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Flood echo · Inferred'), findsOneWidget);
  });

  testWidgets(
      'correct contact preset shown under combined status and collapse survives refresh',
      (tester) async {
    final data = fixture()['repeater'] as CoverageJson;
    data['presets'].add({
      'preset': '910.525,125,7',
      'connected': false,
      'spaced': false,
      'members': 3,
      'witness_at': null
    });
    bool? open;
    Widget panel() => surface(RepeaterCoveragePanel(
        data: data,
        contactPreset: '910.525,125,7',
        expanded: open,
        onExpanded: (v) => open = v));
    await tester.pumpWidget(panel());
    await tester.pumpAndSettle();
    expect(find.text('Mesh connected'), findsNWidgets(2));
    expect(find.text('Used for this contact'), findsOneWidget);
    expect(find.text('Direct contact only'), findsOneWidget);
    expect(find.text('3 of 5 repeaters'), findsOneWidget);
    expect(find.text('3+ sites over 250 m apart'), findsOneWidget);
    expect(find.text('3 separated sites not verified'), findsOneWidget);
    expect(
        find.text('No observer evidence in the last 7 days'), findsOneWidget);
    final title = find.text('Mesh connected').first;
    await tester.ensureVisible(title);
    await tester.tap(title);
    await tester.pumpWidget(panel());
    expect(open, isFalse);
    expect(find.text('Used for this contact'), findsNothing);
    data['presets'] = [];
    await tester.pumpWidget(panel());
    expect(find.text('Direct contact only'), findsNothing);
    expect(find.text('Mesh connected'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
