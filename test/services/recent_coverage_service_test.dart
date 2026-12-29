import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/recent_coverage_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/mvt_cells.dart';

/// Smart Pinging's lookup. The service keeps the covered cells of every z13
/// tile within 500 m of the phone, refreshed every 5 minutes, and answers
/// "is the cell under this fix covered" without touching the network. When
/// it does not know, it says so, and the caller lets the ping go out.

/// Builds a minimal single-layer MVT whose only properties are i, j and st,
/// one feature per (i, j) pair, matching what decodeCoverageCells reads.
/// [statuses] gives the st of each cell in order; every cell is st 1 (green)
/// when it is left out.
Uint8List tileWithCells(List<(int, int)> cells, {List<int>? statuses}) {
  final st = statuses ?? List<int>.filled(cells.length, 1);
  final out = <int>[];
  void varint(List<int> b, int v) {
    while (v >= 128) {
      b.add((v % 128) + 128);
      v = v ~/ 128;
    }
    b.add(v);
  }

  int zigzag(int n) => n >= 0 ? n * 2 : -n * 2 - 1;
  void bytesField(List<int> b, int field, List<int> payload) {
    varint(b, field * 8 + 2);
    varint(b, payload.length);
    b.addAll(payload);
  }

  final layer = <int>[];
  // name (field 1)
  bytesField(layer, 1, 'coverage'.codeUnits);
  // keys (field 3): i, j, st
  bytesField(layer, 3, 'i'.codeUnits);
  bytesField(layer, 3, 'j'.codeUnits);
  bytesField(layer, 3, 'st'.codeUnits);
  // values (field 4): one sint value per distinct number used
  final numbers = <int>{};
  for (final c in cells) {
    numbers.add(c.$1);
    numbers.add(c.$2);
  }
  numbers.add(1);
  numbers.addAll(st);
  final valueIndex = <int, int>{};
  for (final n in numbers) {
    final v = <int>[];
    varint(v, 6 * 8 + 0); // field 6 sint_value, varint wire type
    varint(v, zigzag(n));
    valueIndex[n] = valueIndex.length;
    bytesField(layer, 4, v);
  }
  // features (field 2)
  var id = 1;
  for (var k = 0; k < cells.length; k++) {
    final c = cells[k];
    final f = <int>[];
    varint(f, 1 * 8 + 0); // id
    varint(f, id++);
    final tags = <int>[];
    varint(tags, 0);
    varint(tags, valueIndex[c.$1]!);
    varint(tags, 1);
    varint(tags, valueIndex[c.$2]!);
    varint(tags, 2);
    varint(tags, valueIndex[st[k]]!);
    bytesField(f, 2, tags);
    varint(f, 3 * 8 + 0); // type polygon
    varint(f, 3);
    bytesField(layer, 2, f);
  }
  // extent (field 5)
  varint(layer, 5 * 8 + 0);
  varint(layer, 4096);
  bytesField(out, 3, layer);
  return Uint8List.fromList(out);
}

class _Fetches {
  final calls = <({String zone, int x, int y, int gsize, int days})>[];
  final answers = <String, Uint8List?>{}; // 'x/y' -> body (null = failure)
  Completer<void>? gate; // when set, fetches wait on it
  Object? throwNext; // when set, the next call throws it instead of answering

  Future<Uint8List?> call({
    required String zone,
    required int x,
    required int y,
    required int gsize,
    required int days,
  }) async {
    calls.add((zone: zone, x: x, y: y, gsize: gsize, days: days));
    if (gate != null) await gate!.future;
    final boom = throwNext;
    if (boom != null) {
      throwNext = null;
      throw boom;
    }
    return answers['$x/$y'];
  }
}

// Ottawa-ish fix in the middle of a z13 tile.
const lat = 45.4215;
const lon = -75.6972;

void main() {
  test('sanity: the test tile round-trips through the app decoder', () {
    final cells = decodeCoverageCells(tileWithCells([(16822, -19713)]));
    expect(cells.length, 1);
    expect(cells.first.i, 16822);
    expect(cells.first.j, -19713);
    expect(cells.first.st, 1);
  });

  group('tile math', () {
    test('z13 tile for a fix', () {
      final t = recentCoverageTile(lat, lon);
      expect(t.x, 2373);
      expect(t.y, 2933);
    });

    test('one tile in the middle, more near an edge or corner', () {
      // Tile 2373/2933 spans lon -75.7178..-75.6738 and lat 45.3984..45.4293.
      expect(recentCoverageTilesWithin(45.4132, -75.6958, 500).length, 1);
      // 200 m from the west edge: two tiles.
      expect(recentCoverageTilesWithin(45.4132, -75.7152, 500).length, 2);
      // 200 m from the west edge and 200 m above the south edge: four tiles.
      expect(recentCoverageTilesWithin(45.3998, -75.7152, 500).length, 4);
    });
  });

  group('lookup', () {
    late _Fetches fetches;
    late DateTime now;
    late RecentCoverageService svc;

    setUp(() {
      fetches = _Fetches();
      now = DateTime(2026, 9, 5, 12);
      svc = RecentCoverageService(fetchTile: fetches.call, now: () => now);
      svc.configure(zone: 'YOW', gridSize: 300, days: 14, enabled: true);
    });

    (int, int) cellOf(double la, double lo) =>
        ((la / 0.0027).floor(), (lo / 0.00384).floor());

    test('both lanes follow grid changes and discard the previous host',
        () async {
      for (final size in [300, 100, 300]) {
        fetches.answers['2373/2933'] = size == 300
            ? tileWithCells([cellOf(lat, lon)], statuses: [2])
            : tileWithCells([]);
        svc.configure(zone: 'YOW', gridSize: size, days: 7, enabled: true);
        await svc.onPosition(lat, lon);
        for (final tx in [false, true]) {
          expect(svc.isCovered(lat, lon, forTx: tx),
              size == 300 ? RecentCoverage.covered : RecentCoverage.clear);
        }
        expect(fetches.calls.last.days, 7);
        expect(fetches.calls.last.gsize, size);
      }
      svc.configure(zone: 'YYZ', gridSize: 300, days: 7, enabled: true);
      expect(svc.isCovered(lat, lon, forTx: false), RecentCoverage.unknown);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)], statuses: [5]);
      await svc.onPosition(lat, lon);
      expect(fetches.calls.last.zone, 'YYZ');
      expect(svc.isCovered(lat, lon, forTx: false), RecentCoverage.unknown);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
    });

    test('unknown before any tile has loaded', () {
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
    });

    test('covered when the tile lists the cell, clear otherwise', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      expect(svc.loadedTileCount, 1);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      // A different cell in the same tile.
      expect(
          svc.isCovered(lat + 0.003, lon, forTx: true), RecentCoverage.clear);
      expect(fetches.calls.single.gsize, 300);
      expect(fetches.calls.single.days, 14);
      expect(fetches.calls.single.zone, 'YOW');
    });

    test('a 204 (empty body) is a loaded, empty tile', () async {
      fetches.answers['2373/2933'] = Uint8List(0);
      await svc.onPosition(lat, lon);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.clear);
    });

    test('a failed fetch stays unknown and retries after 30 s, not before',
        () async {
      fetches.answers['2373/2933'] = null;
      await svc.onPosition(lat, lon);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
      expect(fetches.calls.length, 1);

      now = now.add(const Duration(seconds: 10));
      await svc.onPosition(lat + 0.002, lon); // moved > 100 m
      expect(fetches.calls.length, 1, reason: 'inside the retry hold');

      now = now.add(const Duration(seconds: 30));
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      expect(fetches.calls.length, 2);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
    });

    test('a throwing fetch is a failed fetch, not a rejected future', () async {
      fetches.throwNext = StateError('the fetch blew up');
      // An unhandled throw here fails the test: onPosition runs off the GPS
      // listener and must never reject.
      await svc.onPosition(lat, lon);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
      expect(fetches.calls.length, 1);

      now = now.add(const Duration(seconds: 10));
      await svc.onPosition(lat + 0.002, lon); // moved > 100 m
      expect(fetches.calls.length, 1, reason: 'inside the retry hold');

      now = now.add(const Duration(seconds: 30));
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      expect(fetches.calls.length, 2);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
    });

    test('a throwing refresh keeps the old set', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      now = now.add(const Duration(minutes: 6));
      fetches.throwNext = StateError('the fetch blew up');
      await svc.onPosition(lat + 0.002, lon);
      expect(fetches.calls.length, 2);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
    });

    test('a failed refresh keeps the old set', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      now = now.add(const Duration(minutes: 6));
      fetches.answers['2373/2933'] = null;
      await svc.onPosition(lat + 0.002, lon);
      expect(fetches.calls.length, 2);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
    });

    test('a fresh tile is reused; a 5 minute old one is refetched', () async {
      fetches.answers['2373/2933'] = tileWithCells([]);
      await svc.onPosition(lat, lon);
      await svc.onPosition(lat + 0.002, lon);
      expect(fetches.calls.length, 1);
      now = now.add(const Duration(minutes: 5, seconds: 1));
      await svc.onPosition(lat, lon);
      expect(fetches.calls.length, 2);
    });

    test('small moves do not re-evaluate', () async {
      fetches.answers['2373/2933'] = tileWithCells([]);
      await svc.onPosition(lat, lon);
      now = now.add(const Duration(minutes: 6));
      await svc.onPosition(lat + 0.0003, lon); // ~33 m
      expect(fetches.calls.length, 1);
    });

    test('tiles outside the 500 m box are evicted', () async {
      fetches.answers['2373/2933'] = tileWithCells([]);
      fetches.answers['2372/2933'] = tileWithCells([]);
      await svc.onPosition(45.4132, -75.7152); // near the west edge: 2 tiles
      expect(svc.loadedTileCount, 2);
      await svc.onPosition(45.4132, -75.6958); // middle: 1 tile
      expect(svc.loadedTileCount, 1);
    });

    test('fetches run one at a time', () async {
      fetches.gate = Completer<void>();
      fetches.answers['2373/2933'] = tileWithCells([]);
      fetches.answers['2372/2933'] = tileWithCells([]);
      final pending = svc.onPosition(45.4132, -75.7152);
      await Future<void>.delayed(Duration.zero);
      expect(fetches.calls.length, 1, reason: 'second waits for the first');
      fetches.gate!.complete();
      await pending;
      expect(fetches.calls.length, 2);
    });

    test('a tile that came back unfiltered is ignored', () async {
      // f_types=green,cyan can only answer st 1 or 2. A region server without
      // the f_* filter support serves the whole cached tile with a 200, and
      // treating those cells as covered would stop auto pings region-wide.
      fetches.answers['2373/2933'] = tileWithCells(
          [cellOf(lat, lon), cellOf(lat + 0.003, lon)],
          statuses: [1, 5]);
      await svc.onPosition(lat, lon);
      expect(svc.loadedTileCount, 0);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
    });

    if (ServerConfig.isAlpha) {
      test('only raw status 1 or 2 can suppress either automatic lane', () async {
        for (final status in [-1, 0, 1, 2, 3, 4, 5, 6]) {
          svc.clear();
          fetches.answers['2373/2933'] =
              tileWithCells([cellOf(lat, lon)], statuses: [status]);
          await svc.onPosition(lat, lon);
          for (final tx in [false, true]) {
            expect(svc.isCovered(lat, lon, forTx: tx) == RecentCoverage.covered,
                status == 1 || status == 2, reason: 'st=$status, TX=$tx');
          }
        }
      });
    }

    test('a session mark is covered at once, even with no tile', () {
      svc.markCovered(lat, lon, CoverageColor.green);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      expect(
          svc.isCovered(lat + 0.01, lon, forTx: true), RecentCoverage.unknown);
    });

    group('flood only', () {
      void floodOnly(bool on) => svc.configure(
          zone: 'YOW', gridSize: 300, days: 14, enabled: true, floodOnly: on);

      Future<void> loadGreenAndCyan() async {
        fetches.answers['2373/2933'] = tileWithCells(
            [cellOf(lat, lon), cellOf(lat + 0.003, lon)],
            statuses: [1, 2]);
        await svc.onPosition(lat, lon);
      }

      test('all pings: green and cyan cells hold both kinds', () async {
        floodOnly(false);
        await loadGreenAndCyan();
        for (final la in [lat, lat + 0.003]) {
          expect(svc.isCovered(la, lon, forTx: true), RecentCoverage.covered);
          expect(svc.isCovered(la, lon, forTx: false), RecentCoverage.covered);
        }
      });

      test('a green cell holds TX, never discovery', () async {
        floodOnly(true);
        await loadGreenAndCyan();
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
        expect(svc.isCovered(lat, lon, forTx: false), RecentCoverage.clear);
      });

      test('a cyan cell holds nothing', () async {
        floodOnly(true);
        await loadGreenAndCyan();
        expect(
            svc.isCovered(lat + 0.003, lon, forTx: true), RecentCoverage.clear);
        expect(svc.isCovered(lat + 0.003, lon, forTx: false),
            RecentCoverage.clear);
      });

      test('discovery is clear even before a tile loads', () {
        floodOnly(true);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
        expect(svc.isCovered(lat, lon, forTx: false), RecentCoverage.clear);
      });

      test('a cyan session mark does not hold TX, a green one does', () {
        floodOnly(true);
        svc.markCovered(lat, lon, CoverageColor.cyan);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
        svc.markCovered(lat, lon, CoverageColor.green);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      });

      test('a green session mark is not downgraded by a later cyan mark', () {
        floodOnly(true);
        svc.markCovered(lat, lon, CoverageColor.green);
        svc.markCovered(lat, lon, CoverageColor.cyan);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      });

      test('switching flood only keeps loaded tiles', () async {
        floodOnly(false);
        await loadGreenAndCyan();
        expect(svc.loadedTileCount, 1);
        final fetched = fetches.calls.length;
        floodOnly(true);
        expect(svc.floodOnly, isTrue);
        expect(svc.loadedTileCount, 1);
        await svc.onPosition(lat + 0.002, lon);
        expect(fetches.calls.length, fetched);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      });
    });

    test('follows the 100 m grid when configured for it', () async {
      svc.configure(zone: 'YOW', gridSize: 100, days: 14, enabled: true);
      final c = ((lat / 0.0009).floor(), (lon / 0.00128).floor());
      fetches.answers['2373/2933'] = tileWithCells([c]);
      await svc.onPosition(lat, lon);
      expect(fetches.calls.single.gsize, 100);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered);
      expect(
          svc.isCovered(lat + 0.001, lon, forTx: true), RecentCoverage.clear);
    });

    test('reconfiguring the window or grid clears the cache', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      svc.markCovered(lat + 0.01, lon, CoverageColor.green);
      svc.configure(zone: 'YOW', gridSize: 300, days: 7, enabled: true);
      expect(svc.loadedTileCount, 0);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
      expect(
          svc.isCovered(lat + 0.01, lon, forTx: true), RecentCoverage.unknown,
          reason: 'session marks belong to the old configuration');
    });

    test('same configuration keeps the cache', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      svc.configure(zone: 'YOW', gridSize: 300, days: 14, enabled: true);
      expect(svc.loadedTileCount, 1);
    });

    test('a radio preset change clears the cache', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      svc.markCovered(lat + 0.01, lon, CoverageColor.green);
      expect(svc.loadedTileCount, 1);
      svc.configure(
          zone: 'YOW',
          gridSize: 300,
          days: 14,
          enabled: true,
          radioKey: '906.875,250,10');
      expect(svc.loadedTileCount, 0,
          reason:
              'tiles fetched under the old preset answer for the wrong layer');
      expect(
          svc.isCovered(lat + 0.01, lon, forTx: true), RecentCoverage.unknown,
          reason: 'session marks belong to the old preset');
    });

    test('the same radio preset keeps the cache', () async {
      svc.configure(
          zone: 'YOW',
          gridSize: 300,
          days: 14,
          enabled: true,
          radioKey: '910.525,62.5,7');
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      svc.configure(
          zone: 'YOW',
          gridSize: 300,
          days: 14,
          enabled: true,
          radioKey: '910.525,62.5,7');
      expect(svc.loadedTileCount, 1);
    });

    test('inactive when disabled or without a zone: clear, no fetches',
        () async {
      svc.configure(zone: 'YOW', gridSize: 300, days: 14, enabled: false);
      await svc.onPosition(lat, lon);
      expect(svc.isActive, isFalse);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.clear);
      svc.configure(zone: null, gridSize: 300, days: 14, enabled: true);
      await svc.onPosition(lat, lon);
      expect(svc.isActive, isFalse);
      expect(fetches.calls, isEmpty);
    });

    test('clear drops everything', () async {
      fetches.answers['2373/2933'] = tileWithCells([cellOf(lat, lon)]);
      await svc.onPosition(lat, lon);
      svc.markCovered(lat, lon, CoverageColor.green);
      svc.clear();
      expect(svc.loadedTileCount, 0);
      expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.unknown);
    });

    group('deferral dedupe', () {
      test('the same 300 m square reports once', () {
        expect(svc.markDeferred(lat, lon), isTrue);
        expect(svc.markDeferred(lat, lon), isFalse);
      });

      test('a parked phone reports once however many times it defers', () {
        // This answer gates the deferred marker as well as the DEFER report.
        // The coverage check runs ahead of the 25 m rule, so a phone parked on
        // mapped ground defers on every interval tick: without the dedupe the
        // noise floor session grew a marker per tick (persisted to Hive) and
        // the map was bumped for a square that already had one on it.
        var recorded = 0;
        for (var i = 0; i < 10; i++) {
          if (svc.markDeferred(lat, lon)) recorded++;
        }
        expect(recorded, 1, reason: 'one marker and one DEFER for the square');

        // Driving into the next square is a new record.
        final step = kCoverageGridSteps[300]![0];
        expect(svc.markDeferred(lat + step, lon), isTrue);
      });

      test(
          'three fixes 100 m apart in one 300 m square report once, on the 100 m grid too',
          () {
        svc.configure(zone: 'YOW', gridSize: 100, days: 14, enabled: true);
        // Anchor at the bottom-left of a 300 m cell so the three fixes stay
        // inside it: 0.0009 deg lat is the 100 m step, three of them fit in
        // the 0.0027 deg 300 m step.
        final steps = kCoverageGridSteps[300]!;
        final base = (lat / steps[0]).floor() * steps[0] + steps[0] * 0.1;
        expect(svc.markDeferred(base, lon), isTrue);
        expect(svc.markDeferred(base + 0.0009, lon), isFalse);
        expect(svc.markDeferred(base + 0.0018, lon), isFalse);
        // The next 300 m square is a new report.
        expect(svc.markDeferred(base + 0.0027, lon), isTrue);
      });

      test('reports even while the lookup is inactive', () {
        svc.configure(zone: 'YOW', gridSize: 300, days: 14, enabled: false);
        expect(svc.markDeferred(lat, lon), isTrue);
      });

      test('clearDeferred empties only the deferred set', () {
        svc.markCovered(lat, lon, CoverageColor.green);
        expect(svc.markDeferred(lat, lon), isTrue);
        svc.clearDeferred();
        expect(svc.markDeferred(lat, lon), isTrue);
        expect(svc.isCovered(lat, lon, forTx: true), RecentCoverage.covered,
            reason: 'the session mark is untouched');
      });

      test('clear resets it with the rest', () {
        expect(svc.markDeferred(lat, lon), isTrue);
        svc.clear();
        expect(svc.markDeferred(lat, lon), isTrue);
      });
    });
  });
}
