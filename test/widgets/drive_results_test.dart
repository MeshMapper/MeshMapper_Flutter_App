import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/models/drive_activity.dart';
import 'package:mesh_mapper/models/noise_floor_session.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/drive_results.dart';
import 'package:mesh_mapper/utils/drive_coverage.dart';
import 'package:mesh_mapper/utils/mvt_cells.dart';
import 'package:mesh_mapper/widgets/radio_activity.dart';
import 'package:provider/provider.dart';

class _App extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences get preferences => const UserPreferences();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _id = '00112233445566778899aabbccddeeff';
const _request = 'fedcba98765432100123456789abcdef';

void main() {
  test('answered sweeps and unique keys stay independent of reply volume', () {
    for (final n in [1, 5]) {
      final keys = <String>{};
      var counts = const DiscoveryTotals();
      for (var i = 0; i < 10; i++) {
        counts = counts.transmitted().finish(
            i < 2 ? [] : [for (var k = 0; k < n; k++) 'ab$k', 'AB0'], keys);
      }
      expect(counts.percent, 80);
      expect(counts.replies, 8 * n);
      expect(counts.unique, n);
      expect(counts.transmitted().percent, 80);
      expect(counts.transmitted().sent, 11);
    }
  });

  test('queue copies and offline replay preserve per-row identity', () {
    final disc = ApiQueueItem.fromDisc(
      discoveryRequestId: _request,
      latitude: 45,
      longitude: -75,
      repeaterId: '010203',
      nodeType: 'REPEATER',
      localSnr: 0,
      localRssi: -78,
      remoteSnr: 1,
      pubkeyFull: 'ab' * 32,
      timestamp: 123,
      externalAntenna: false,
    );
    final miss = ApiQueueItem.fromDiscDrop(
        discoveryRequestId: _request,
        latitude: 45,
        longitude: -75,
        timestamp: 124,
        externalAntenna: false);
    for (final row in [disc, miss]) {
      expect(row.copy().toApiJson()['discovery_request_id'], _request);
      expect(row.copy().recordingRow(), row.toApiJson());
    }
    final advert = ApiQueueItem.fromAdvert(
        packet: '11',
        latitude: 45,
        longitude: -75,
        timestamp: 125,
        driveRef: _id);
    expect(advert.copy().recordingRow()!['drive_ref'], _id);
    final legacy = ApiQueueItem.fromAdvert(
        packet: '11', latitude: 45, longitude: -75, timestamp: 126);
    expect(legacy.copy().recordingRow(), isNot(contains('drive_ref')));
  });

  test('server confirmation is positive, bound, cumulative and retry safe',
      () async {
    final record = NoiseFloorSession(
        id: _id, mode: 'passive', startTime: DateTime.now(), activity: {});
    final other = NoiseFloorSession(
        id: _request, mode: 'passive', startTime: DateTime.now(), activity: {});
    final rows = [
      {'type': 'ADVERT', 'drive_ref': _id}
    ];
    Map<String, Object> confirmation(Object n,
            {String zone = 'YOW', String ref = _id}) =>
        {'region': zone, 'count': n, 'drive_ref': ref};
    final result = {
      'success': true,
      'regional_discoveries': [
        confirmation(2),
        confirmation(2),
        confirmation(1),
        confirmation(1, zone: 'YHZ'),
        confirmation(0, zone: 'AAA'),
        confirmation(1, ref: _request),
        confirmation('3'),
        {'count': 1},
        'bad',
      ]
    };
    expect(readDiscoveries(null, rows), isEmpty);
    expect(readDiscoveries(result['regional_discoveries'], []), isEmpty);
    await deliverDiscoveries(result, rows, (receipts) async {
      for (final receipt in receipts) {
        expect(other.confirm(receipt), isFalse);
        record.confirm(receipt);
      }
    });
    final regions = record.activity!['regions'] as Map;
    expect(regions.length, 2);
    expect(regions['YOW']['count'], 2);
    expect(regions['YHZ']['count'], 1);
    expect(other.activity, isEmpty);
  });

  for (final grid in [100, 300]) {
    test(
        'a refreshed echo and alternate regional result cannot change the $grid m snapshot',
        () async {
      final original = DriveCoverage(grid, {});
      original.visit('YOW', 0.0001, 0.0001);
      original.visit('YOW', 0.0002, 0.0002);
      original.visit('OTHER', 0.0002, 0.0002);
      original.apply('yow', [const CoverageCell(1, 0, 0, 5)]);
      original.apply('other', [const CoverageCell(1, 0, 0, 4)]);
      expect(original.totals, {2: 1});
      final now = await original.compare(
        getGraph: (host) async => (
          host: host,
          revision: '1',
          asOf: 1,
          previous: false,
          supportsSightings: true
        ),
        getTile: (_, size, __, ___) async => [
          const CoverageCell(1, 0, 0, 5, null, true),
          const CoverageCell(2, 1, 2, 1)
        ],
        active: () => true,
      );
      expect(now, {1: 1});
      expect(original.totals, {2: 1});
    });
  }

  for (final n in [null, 0, 8, 10]) {
    testWidgets('Discovery panel shows a valid rate only ($n)', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: DiscoveryPanel(DiscoveryTotals(
                  sent: 11,
                  completed: n == null ? 0 : 10,
                  answered: n ?? 0,
                  replies: (n ?? 0) * 5)))));
      expect(find.text('11 requests sent this drive'), findsOneWidget);
      if (n == null) {
        expect(find.text('No completed requests yet'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
      } else {
        expect(find.text('${10 * n}%'), findsOneWidget);
        expect(find.text('$n of 10 requests answered'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNWidgets(10));
      }
    });
  }

  for (final theme in [ThemeData.light(), ThemeData.dark()]) {
    for (final floods in [0, 12]) {
      testWidgets('Drive results ${theme.brightness}, floods $floods',
          (tester) async {
        final drive = NoiseFloorSession(
            id: _id,
            mode: 'passive',
            startTime: DateTime(2026, 12, 9),
            endTime: DateTime(2026, 12, 9, 1),
            activity: {
              'zone': 'Ottawa',
              'grid': 300,
              'cells': {'yow/1/2': 1},
              'sent': 10,
              'completed': 10,
              'answered': 8,
              'unique': 11,
              'replies': 40,
              'scope': 3,
              'floods': floods,
              'adverts': 5
            });
        drive.confirm((drive: _id, region: 'YOW', name: 'Ottawa', count: 1));
        drive.confirm((drive: _id, region: 'YHZ', name: 'Halifax', count: 2));
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 1500);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>(
          create: (_) => _App(),
          child: MaterialApp(
              theme: theme,
              home: MediaQuery(
                  data:
                      const MediaQueryData(textScaler: TextScaler.linear(1.3)),
                  child: DriveResults(session: drive))),
        ));
        expect(tester.takeException(), isNull);
        expect(find.text('80%'), findsOneWidget);
        expect(find.text('Scope requests sent'), findsOneWidget);
        expect(find.text('Scoped floods sent'),
            floods > 0 ? findsOneWidget : findsNothing);
        expect(find.text('Checks skipped'), findsNothing);
        await tester.scrollUntilVisible(
            find.text('2 new repeaters discovered'), 250,
            scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
        expect(find.text('1 new repeater discovered'), findsOneWidget);
        expect(find.text('First reported in Ottawa on this drive.'),
            findsOneWidget);
        expect(find.text('2 new repeaters discovered'), findsOneWidget);
      });
    }
  }
}
