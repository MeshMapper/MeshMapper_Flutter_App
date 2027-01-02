import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/coverage_summary.dart';
import 'package:mesh_mapper/utils/coverage_tile_palette.dart';
import 'package:mesh_mapper/utils/dynamic_coverage.dart';
import 'package:mesh_mapper/widgets/cell_summary_sheet.dart';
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

  testWidgets('only a supporting status enables the uncoloured area hint',
      (tester) async {
    final data = fixture();
    for (final enabled in [false, true]) {
      final status = coverageGraph('YOW', {
        ...data['status'] as CoverageJson,
        if (enabled) 'no_location_pings': true,
      })!;
      expect(status.supportsSightings, enabled);
      expect(coverageGraph('YOW', data['square'], status: status), status);
      expect(coverageGraph('YOW', data['repeater'], status: status), status);
      expect(coverageGraph('YYZ', data['square'], status: status), isNot(status));
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: DynamicCoverageLegend(
                      supportsSightings: status.supportsSightings)))));
      expect(find.textContaining('Press and hold'),
          enabled ? findsOneWidget : findsNothing);
    }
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
  testWidgets('neighbour directions keep their own hours and signal clocks',
      (tester) async {
    final data = fixture()['repeater'] as CoverageJson;
    final preset = data['presets'].first as CoverageJson;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final report = <String, dynamic>{
      'heard_at': now - 3600,
      'snr': -15,
      'qualified_at': now - 86400,
      'qualified_snr': -9
    };
    preset['neighbours'] = [
      <String, dynamic>{
        'name': 'Hill',
        'id': 'ABC123',
        'sent': <String, dynamic>{'hours': 18, 'reported': report},
        'received': <String, dynamic>{
          'hours': 3,
          'uploaded': <String, dynamic>{'heard_at': now - 60, 'snr': 0}
        }
      }
    ];
    final expandedPeers = <(String, String)>{};
    Widget panel() => surface(RepeaterCoveragePanel(
        expandedPeers: expandedPeers,
        data: data,
        expanded: true,
        onExpanded: (_) => fail('Changed repeater disclosure')));
    await tester.pumpWidget(panel());
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap('Verified neighbours (1)');
    expect(find.textContaining('distinct hours'), findsNothing);
    await tap('Hill');
    expect(find.text('Seen in 18 distinct hours over the last 7 days'),
        findsOneWidget);
    expect(find.text('Seen in 3 distinct hours over the last 7 days'),
        findsOneWidget);
    expect(find.text('Last heard · −15 dB · 1 hour ago'), findsOneWidget);
    expect(find.text('Last qualified · −9 dB · 1 day ago'), findsOneWidget);
    expect(find.text('Last heard · 0 dB · 1 minute ago'), findsOneWidget);
    report
      ..clear()
      ..addAll({'heard_at': now - 30, 'snr': -5});
    // The map temporarily unmounts the panel during graph refresh.
    await tester.pumpWidget(const SizedBox.shrink());
    preset['neighbours'].insert(0, <String, dynamic>{
      'name': 'Hill',
      'id': 'ABCD45',
      'sent': <String, dynamic>{'hours': 19}
    });
    await tester.pumpWidget(panel());
    expect(find.text('Hill · ABCD45'), findsOneWidget);
    expect(find.textContaining('19 distinct hours'), findsNothing);
    expect(find.textContaining('Last qualified'), findsNothing);
    expect(find.textContaining('Last heard · −5 dB'), findsOneWidget);
    await tap('Hill · ABC123');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(panel());
    expect(find.textContaining('distinct hours'), findsNothing);
    preset.remove('neighbours');
    await tester.pumpWidget(panel());
    expect(find.textContaining('Verified neighbours'), findsNothing);
    expect(tester.takeException(), isNull);
  });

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

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('long square disclosure, refresh and signal labels on $platform',
        (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      bool expanded = false;
      Object? tapped;
      String keyFor(int n) => n.toRadixString(16).padLeft(64, '0');
      Widget sheet(int connected, int total, {bool breakdown = true}) {
        final square = fixture()['square']['square'] as CoverageJson;
        square['total_repeaters'] = total;
        square['connected_repeaters'] = connected;
        square['dc'] = connected > 0;
        square['responders'] = [
          if (breakdown)
            for (var i = 1; i <= total; i++)
              <String, dynamic>{
                'id': keyFor(i),
                'presets': [
                  <String, dynamic>{
                    'preset': '910.525,62.5,7',
                    'connected': i <= connected,
                    'rx_snr': -i,
                    'tx_snr': i,
                    'count': 2
                  }
                ]
              }
        ];
        return MaterialApp(
          theme: ThemeData(platform: platform),
          home: Scaffold(
            body: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(1.7)),
                child: CellSummarySheet(
                  isImperial: false,
                  recordedLabels: true,
                  onMinimize: () {},
                  summaryFuture: Future.value(GridSummary.fromPoints(
                      [{'status': 6}], RepeaterLookup.fromRepeaters([]))),
                  connectivity: SquareCoveragePanel(
                    square: square,
                    expanded: expanded,
                    onExpanded: (value) => expanded = value,
                    nameFor: (key) => 'Station ${int.parse(key, radix: 16)}',
                    open: (id, preset) => tapped = (id, preset),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(sheet(2, 14));
      await tester.pumpAndSettle();
      final title = find.textContaining('2 of 14 repeaters');
      expect(find.text('Station 1'), findsNothing);
      await tester.ensureVisible(title);
      await tester.pumpAndSettle();
      Tristate state() =>
          tester.getSemantics(title).getSemanticsData().flagsCollection.isExpanded;
      expect(state(), Tristate.isFalse);
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(state(), Tristate.isTrue);
      final last = find.text('RX −14 dB · TX +14 dB');
      expect(last.hitTestable(), findsNothing);
      await tester.ensureVisible(last);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(last).semanticsLabel,
          'Received by companions, −14 dB, Received by the repeater, +14 dB');
      await tester.tap(last);
      expect(tapped, (keyFor(14), '910.525,62.5,7'));
      await tester.pumpWidget(sheet(0, 5));
      await tester.pumpAndSettle();
      expect(find.text('Station 5'), findsOneWidget);
      expect(find.text('Station 14'), findsNothing);
      final smaller = find.textContaining('0 of 5 repeaters');
      await tester.ensureVisible(smaller);
      await tester.pumpAndSettle();
      await tester.tap(smaller);
      await tester.pumpAndSettle();
      await tester.pumpWidget(sheet(2, 14));
      await tester.pumpAndSettle();
      expect(find.text('Station 1'), findsNothing);
      await tester.pumpWidget(sheet(2, 14, breakdown: false));
      await tester.pumpAndSettle();
      expect(title, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  Widget cellSheet(CoverageJson square, {bool covered = false}) {
    final points = <CoverageJson>[
      if (covered) {'status': 6}
    ];
    return MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 310,
          child: CellSummarySheet(
            isImperial: false,
            summaryFuture: Future.value(
                GridSummary.fromPoints(points, RepeaterLookup.fromRepeaters([]))),
            connectivity: SquareCoveragePanel(
                square: square,
                nameFor: (_) => fail('sightings must use public labels'),
                open: (_, __) => fail('unexpected tap'),
                expanded: false,
                onExpanded: (_) {}),
            sightings: NoLocationPings(
                square: square, expanded: false, onExpanded: (_) {}),
          ),
        ),
      ),
    );
  }

  testWidgets('sightings without a status are accessible and count each ping once',
      (tester) async {
    await tester.pumpWidget(cellSheet({
      'revision': 'r1',
      'no_location_pings': [
        [],
        [null, {'status': 'Ghost'}, {'repeater': 'Invalid', 'status': 'Other'}],
        [
          {'repeater': '0A2B', 'status': 'Ghost', 'snr': 0},
          {'repeater': 'Hilltop', 'status': 'No location', 'snr': -7.5},
          {'repeater': 'ABC1', 'status': 'Ghost', 'snr': null}
        ]
      ]
    }));
    await tester.pumpAndSettle();
    final title = find.text('No Repeater Location (1 ping)');
    expect(title, findsOneWidget);
    expect(find.byIcon(Icons.square_rounded), findsNothing);
    expect(find.text('DROP'), findsNothing);
    expect(find.text('Hilltop'), findsNothing);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('These pings do not contribute to coverage.'), findsOneWidget);
    expect(find.text('0A2B'), findsOneWidget);
    expect(find.text('Hilltop'), findsOneWidget);
    expect(find.text('ABC1'), findsOneWidget);
    expect(find.text('Invalid'), findsNothing);
    expect(find.text('Ghost'), findsNWidgets(2));
    expect(find.text('No location'), findsOneWidget);
    expect(find.text('SNR 0 dB'), findsOneWidget);
    expect(find.text('SNR −7.5 dB'), findsOneWidget);
    expect(find.textContaining(' dB'), findsNWidgets(2));
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('Hilltop'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('one sightings section follows normal details and the chart',
      (tester) async {
    final square = fixture()['square']['square'] as CoverageJson;
    square['no_location_pings'] = [
      for (final value in [0, 2, 3])
        [{'repeater': 'East Hill', 'status': 'No location', 'snr': value}],
    ];
    await tester.pumpWidget(cellSheet(square, covered: true));
    await tester.pumpAndSettle();
    expect(find.text('Discovery · Inferred'), findsOneWidget);
    final title = find.text('No Repeater Location (3 pings)');
    expect(tester.getTopLeft(title).dy,
        greaterThan(tester.getBottomLeft(find.text('AVG SNR')).dy));
    await tester.ensureVisible(title);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('East Hill'), findsNWidgets(3));
    expect(find.text('SNR +2 dB'), findsOneWidget);
    expect(find.text('Median SNR'), findsNothing);
    square.remove('no_location_pings');
    await tester.pumpWidget(cellSheet(square, covered: true));
    await tester.pumpAndSettle();
    expect(find.textContaining('No Repeater Location'), findsNothing);
    expect(find.text('East Hill'), findsNothing);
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
    expect(find.text('Recorded as · Flood echo'), findsOneWidget);
    expect(find.textContaining('Onward connectivity is unconfirmed'), findsOneWidget);
    expect(find.byType(InkWell), findsNothing);
    square['dc'] = true;
    await tester.pumpWidget(panel());
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Recorded as · Flood echo'), findsOneWidget);
    expect(find.textContaining('No observer confirmed this flood.'), findsOneWidget);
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
