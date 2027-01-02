import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/services/coverage_tile_refresh.dart';
import 'package:mesh_mapper/utils/mvt_cells.dart';
import 'package:mesh_mapper/utils/zone_group.dart';
import 'package:mesh_mapper/widgets/ping_coverage_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/utils/dynamic_coverage.dart';
import 'package:mesh_mapper/widgets/dynamic_coverage_panel.dart';

void main() {
  test('history coordinates must fall in a currently served region', () {
    const polygon = [
      [44, -76],
      [46, -76],
      [46, -74],
      [44, -74]
    ];
    bool contains(double lat, double lon, [Object? ring = polygon]) =>
        markerInCoverageArea(lat, lon, [
          {'code': 'yow', 'polygon': ring}
        ], {
          'YOW',
          'YKG'
        });
    expect(contains(45, -75), isTrue);
    expect(contains(49, -75), isFalse);
    expect(contains(45, -73), isFalse);
    expect(contains(double.nan, -75), isFalse);
    expect(contains(45, -75, null), isFalse);
    expect(contains(45, -75, [...polygon, null]), isFalse);
    expect(
        markerInCoverageArea(45, -75, [
          {'code': 'SEA', 'polygon': polygon}
        ], {
          'YOW'
        }),
        isFalse);
  });

  for (final brightness in Brightness.values) {
    testWidgets(
        'shared square changes independently of a missed Trace ($brightness)',
        (tester) async {
      var opened = false;
      Future<void> show(Future<CoverageJson?>? future) async {
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
              body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.7)),
            child: SizedBox(
                width: 290,
                child: SingleChildScrollView(
                  child: Column(children: [
                    const Text('Trace · No reply'),
                    PingCoverage(
                        result: future,
                        grid: 100,
                        preset: '910.525,62.5,7',
                        open: () => opened = true),
                  ]),
                )),
          )),
        ));
        await tester.pump();
      }

      final delayed = Completer<CoverageJson?>();
      await show(delayed.future);
      expect(find.text('Trace · No reply'), findsOneWidget);
      expect(find.text('Checking coverage…'), findsOneWidget);
      for (final (raw, dc, source, title, evidence) in [
        (2, false, 'discovery', 'Direct contact', 'Discovery'),
        (2, true, 'discovery', 'Connected', 'Discovery · Inferred'),
        (5, true, 'echo', 'Connected', 'Recorded as · Flood echo'),
        (5, false, 'echo', 'Direct contact', 'Recorded as · Flood echo'),
        (1, false, 'observed', 'Connected', 'Two-way traffic · Observed'),
        (2, false, 'trace', 'Direct contact', 'Trace'),
      ]) {
        await show(Future.value({
          'square': {'st': raw, 'dc': dc, 'source': source}
        }));
        expect(find.text(title), findsOneWidget);
        expect(find.text(evidence), findsOneWidget);
        expect(find.text('Trace · No reply'), findsOneWidget);
        expect(find.textContaining('100 m'), findsOneWidget);
        expect(find.textContaining('62.5 kHz'), findsOneWidget);
      }
      delayed.complete({
        'square': {'st': 6}
      });
      await tester.pump();
      expect(find.text('Direct contact'), findsOneWidget);
      await tester.tap(find.text('Direct contact'));
      expect(opened, isTrue);
      for (final response in [
        null,
        <String, dynamic>{},
        {
          'square': {'st': 999}
        }
      ]) {
        await show(Future.value(response));
        expect(find.text('Coverage unavailable'), findsOneWidget);
      }
      await show(null);
      expect(find.text('Coverage unavailable'), findsOneWidget);
      for (final square in [
        null,
        {'no_location_pings': []}
      ]) {
        await show(Future.value({'square': square}));
        expect(find.text('No coverage recorded'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final stale in [false, true]) {
    testWidgets(
        'open refreshed responder only in its current view (stale: $stale)',
        (tester) async {
      final app = _App(300);
      final view = ValueNotifier<CoverageView?>(app.current(1));
      addTearDown(app.dispose);
      addTearDown(view.dispose);
      Object? opened;
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app,
        child: MaterialApp(
          initialRoute: '/marker',
          home: const Scaffold(body: Text('Map')),
          routes: {
            '/marker': (_) => Scaffold(
                  body: PingCoverageSection(
                    lat: 45.25,
                    lon: -75.2,
                    enabled: true,
                    coverage: view,
                    openRepeater: (id, preset) => opened = (id, preset),
                  ),
                ),
          },
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Direct contact'));
      await tester.pumpAndSettle();
      const preset = '910.525,62.5,7';
      app.radio = preset;
      view.value = app.current(2);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('0 of 1 repeater'));
      await tester.pumpAndSettle();
      final id = app.repeaters.single.hexId;
      final row = find.byKey(ValueKey((id, preset)));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      if (stale) app.radio = null;
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(opened, stale ? null : (id, preset));
      expect(find.byType(PingCoverageSection),
          stale ? findsOneWidget : findsNothing);
    });
  }

  for (final grid in [100, 300]) {
    testWidgets(
        'marker, map and square share $grid m results, even after refresh',
        (tester) async {
      final app = _App(grid);
      final view = ValueNotifier<CoverageView?>(app.current(1));
      addTearDown(app.dispose);
      addTearDown(view.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: app,
        child: MaterialApp(
            home: Scaffold(
                body: Builder(
          builder: (context) => TextButton(
              onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) =>
                        Column(mainAxisSize: MainAxisSize.min, children: [
                      const Text('Trace · No reply'),
                      PingCoverageSection(
                          lat: 45.25,
                          lon: -75.2,
                          enabled: true,
                          coverage: view,
                          openRepeater: (_, __) =>
                              fail('No repeater tap expected')),
                    ]),
                  ),
              child: const Text('History')),
        ))),
      ));
      await tester.tap(find.text('History'));
      await tester.pumpAndSettle();
      final steps = kCoverageGridSteps[grid]!;
      expect(app.reads, [
        {
          'request': 'dynamic_square',
          'gsize': grid,
          'i': (45.25 / steps[0]).floor(),
          'j': (-75.2 / steps[1]).floor(),
        }
      ]);
      expect(app.charts, 0);
      await tester.tap(find.text('Direct contact'));
      await tester.pumpAndSettle();
      expect(app.charts, 1);
      expect(app.reads.length, 1);
      expect(find.text('Recorded observations'), findsOneWidget);
      for (final title in [
        'Two-way',
        'Uplink only',
        'Discovery / Trace',
        'Receive only',
        'Flood echo',
        'No reply'
      ]) {
        expect(find.text(title), findsOneWidget);
      }
      expect(find.text('DEAD'), findsNothing);
      expect(
          find.textContaining('Total Pings: ${grid == 100 ? 8 : 7}',
              findRichText: true),
          findsOneWidget);
      app.connected = true;
      view.value = app.current(2);
      await tester.pumpAndSettle();
      expect(app.reads.length, 2);
      expect(find.text('Connected'), findsNWidgets(2));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Trace · No reply'), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      app.connected = false;
      view.value = app.current(3);
      await tester.pumpAndSettle();
      expect(find.text('Direct contact'), findsOneWidget);
      app.offline(true);
      await tester.pumpAndSettle();
      expect(find.text('Coverage unavailable'), findsOneWidget);
      view.value = app.current(4);
      await tester.pumpAndSettle();
      expect(app.reads.length, 3);
      app.move();
      app.offline(false);
      view.value = app.current(5);
      await tester.pumpAndSettle();
      expect(find.text('Coverage unavailable'), findsOneWidget);
      expect(app.reads.length, 3);
    });
  }
}

class _App extends ChangeNotifier implements AppStateProvider {
  _App(int grid) : preferences = UserPreferences(coverageGridSize: grid);
  @override
  final UserPreferences preferences;
  @override
  bool offlineMode = false;
  void offline(bool value) {
    offlineMode = value;
    notifyListeners();
  }

  @override
  int regionBorderRevision = 1;
  @override
  String zoneCode = 'YOW';
  @override
  ZoneGroup? get zoneGroup => null;
  @override
  List<Repeater> get repeaters => [
        Repeater(
            id: 'AB',
            hexId: 'AB' * 32,
            name: 'Downtown',
            lat: 45.3,
            lon: -75.2,
            enabled: 1,
            lastHeard: 0),
      ];
  @override
  List<CoverageJson> get regionBorders => [
        {
          'code': 'YOW',
          'polygon': [
            [44, -76],
            [46, -76],
            [46, -74],
            [44, -74]
          ]
        },
      ];
  void move() {
    zoneCode = 'SEA';
    regionBorderRevision++;
    notifyListeners();
  }

  String? radio;
  @override
  CoverageRefreshContext get coverageOverlayContext => (
        host: zoneCode,
        gridSize: preferences.coverageGridSize,
        radioKey: radio,
        recentDays: null,
      );
  CoverageView current(int poll) => (
        graph: coverageGraph(zoneCode, {'enabled': true, 'revision': 'r1'})!,
        view: coverageOverlayContext,
        poll: poll,
      );
  final reads = <CoverageJson>[];
  bool connected = false;
  int charts = 0;
  @override
  Future<CoverageJson?> fetchOverlayDetails(CoverageJson fields) async {
    reads.add(fields);
    return {
      'square': {
        'st': 2,
        'dc': connected,
        'source': 'discovery',
        if (radio != null) ...{
          'total_repeaters': 1,
          'connected_repeaters': 0,
          'responders': [
            {
              'id': repeaters.single.hexId,
              'presets': [
                {'preset': radio, 'connected': false}
              ]
            }
          ]
        }
      }
    };
  }

  @override
  Future<List<CoverageJson>> fetchCellCoverage(
      {required double lat,
      required double lon,
      required double radiusMeters}) async {
    charts++;
    return [
      for (final status in [0, 1, 2, 3, 5, 6, 7])
        {'status': status, 'lat': lat, 'lon': lon},
      {
        'status': 0,
        'lat': lat + (preferences.coverageGridSize == 100 ? 0.0009 : 0.0027),
        'lon': lon
      },
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
