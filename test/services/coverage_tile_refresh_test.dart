import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/coverage_tile_refresh.dart';
import 'package:mesh_mapper/utils/mvt_cells.dart';
import 'package:mesh_mapper/utils/radio_filter.dart';

ApiQueueItem fix(double lat, double lon) => ApiQueueItem.fromDiscDrop(
    latitude: lat, longitude: lon, timestamp: 1757400000, externalAntenna: false);

// One MVT feature with small, single-byte values. Geometry is unused.
http.Response tile(int i, int j, {String? changed, int status = 6}) {
  int zigzag(int n) => n < 0 ? -2 * n - 1 : 2 * n;
  final layer = [
    18, 10, 8, zigzag(i), 18, 6, 0, 0, 1, 1, 2, 2,
    26, 1, 105, 26, 1, 106, 26, 2, 115, 116,
    for (final value in [i, j, status]) ...[34, 2, 48, zigzag(value)],
  ];
  return http.Response.bytes([26, layer.length, ...layer], 200,
      headers: {if (changed != null) 'x-tile-changed': changed});
}

CoverageRefreshContext context({
  String host = 'YOW',
  int gridSize = 300,
  String? radioKey,
  int? recentDays,
}) =>
    (host: host, gridSize: gridSize, radioKey: radioKey, recentDays: recentDays);

class Drive {
  CoverageRefreshContext? overlay = context();
  final requests = <http.Request>[];
  final patches = <List<CoverageCell>>[];
  int inFlight = 0;
  int peak = 0;
  late final CoverageTileRefresh refresh;

  Drive(FutureOr<http.Response> Function(String key) respond) {
    final api = ApiService(client: MockClient((request) async {
      requests.add(request);
      inFlight++;
      if (inFlight > peak) peak = inFlight;
      try {
        return await respond(keyOf(request));
      } finally {
        inFlight--;
      }
    }));
    api.radioFilterGetter = () => radioFilterFromTag('${overlay?.radioKey},5');
    refresh = CoverageTileRefresh(
        api: api, current: () => overlay, onPatch: patches.add);
  }

  static String keyOf(http.Request request) {
    final p = request.url.queryParameters;
    return '${p['z']}/${p['x']}/${p['y']}';
  }

  List<String> get keys => requests.map(keyOf).toList();
}

const first = Duration(seconds: 7);
const retry = Duration(seconds: 3);

void main() {
  const expectedHost =
      ServerConfig.isAlpha ? 'onqc.dev.meshmapper.net' : 'onqc.meshmapper.net';

  test('filtered group hits use one unconditional z14 GET for duplicate fixes', () {
    fakeAsync((time) {
      final d = Drive((_) => tile(3, 7))
        ..overlay = context(
            host: 'ONQC', radioKey: '910.525,62.5,7', recentDays: 30);
      d.refresh.upload([fix(.009, .029), fix(.0091, .0291)]);
      time.elapse(const Duration(seconds: 6));
      expect(d.requests, isEmpty);
      time.elapse(const Duration(seconds: 1));
      expect(d.keys, ['14/8193/8191']);
      final request = d.requests.single;
      expect(request.method, 'GET');
      expect(request.headers, isNot(contains('if-none-match')));
      expect(request.url.host, expectedHost);
      expect(request.url.queryParameters, {
        'z': '14', 'x': '8193', 'y': '8191', 'gsize': '300', 'cf': '2',
        'fresh': '1', 'f_freq': '910.525', 'f_bw': '62.5', 'f_sf': '7',
        'f_days': '30',
      });
      expect(d.patches.single.single.st, 6);
      time.elapse(first);
      expect(d.requests, hasLength(1));
    });
  });

  test('Detailed blob alone cannot satisfy a missing centre in a changed tile', () {
    fakeAsync((time) {
      var ready = false;
      final d = Drive((key) => key.endsWith('/8191')
          ? tile(ready ? 4 : 3, 7, changed: '1')
          : http.Response('', 204))
        ..overlay = context(gridSize: 100);
      d.refresh.upload([fix(.004, .0099)]);
      time.elapse(first);
      expect(d.keys, ['14/8192/8191', '14/8192/8192']);
      expect(d.requests.first.url.queryParameters['gsize'], '100');
      expect(d.patches.single.single.i, 3);
      ready = true;
      time.elapse(retry);
      expect(d.patches.last.single.i, 4);
      expect(d.requests, hasLength(4));
    });
  });

  test('a changed neighbour and an old patch cannot mask a missing centre', () {
    fakeAsync((time) {
      var missing = false;
      final d = Drive((key) => key.endsWith('/8191')
          ? tile(3, 7, changed: '1')
          : missing ? http.Response('', 204) : tile(-5, 7));
      d.refresh.upload([fix(-.012, .029)]);
      time.elapse(first);
      missing = true;
      d.refresh.upload([fix(.009, .029), fix(-.012, .029)]);
      time.elapse(first);
      expect(d.patches.last.single.i, 3);
      missing = false;
      time.elapse(retry);
      expect(d.keys,
          ['14/8193/8192', '14/8193/8191', '14/8193/8192', '14/8193/8192']);
      expect(d.patches.last.single.i, -5);
    });
  });

  test('unchanged centre supplies its body and retries despite changed spill', () {
    fakeAsync((time) {
      final d = Drive((key) => key.endsWith('/8191')
          ? tile(3, 7, changed: '0')
          : http.Response('', 204, headers: {'x-tile-changed': '1'}))
        ..overlay = context(gridSize: 100);
      d.refresh.upload([fix(.003, .0099)]);
      time.elapse(first);
      expect(d.patches.single.single.st, 6);
      time.elapse(first);
      expect(d.requests, hasLength(4));
      expect(d.patches, hasLength(2));
    });
  });

  test('only a failed spill is retried after a complete on-demand hit', () {
    fakeAsync((time) {
      final d = Drive((key) => key.endsWith('/8191')
          ? tile(3, 7) : http.Response('', 503))
        ..overlay = context(gridSize: 100);
      d.refresh.upload([fix(.003, .0099)]);
      time.elapse(first + first);
      expect(d.keys, ['14/8192/8191', '14/8192/8192', '14/8192/8192']);
    });
  });

  test('empty, unreadable and failed centres get exactly one retry', () {
    for (final status in [200, 204, 304, 503, -1]) {
      fakeAsync((time) {
        final d = Drive((_) {
          if (status == -1) throw http.ClientException('offline');
          return http.Response(status == 200 ? 'garbage' : '', status);
        });
        d.refresh.upload([fix(.009, .029)]);
        time.elapse(first + const Duration(seconds: 2));
        expect(d.requests, hasLength(1));
        time.elapse(first);
        expect(d.keys, ['14/8193/8191', '14/8193/8191']);
        expect(d.patches, isEmpty);
      });
    }
  });

  test('padding spans three rows at 64 degrees, including the middle tile', () {
    fakeAsync((time) {
      final d = Drive((_) => http.Response('', 204));
      d.refresh.upload([fix(64, .01)]);
      time.elapse(first);
      expect(d.keys,
          unorderedEquals(['14/8192/4368', '14/8192/4369', '14/8192/4370']));
    });
  });

  test('reserve all 16 centres before spill, cap at 56 and fetch four at once', () {
    fakeAsync((time) {
      final d = Drive((_) => http.Response('', 204));
      d.refresh.upload([for (var i = 0; i < 17; i++) fix(0, i * .2197265625)]);
      time.elapse(first);
      expect(d.peak, 4);
      expect(d.keys.toSet(), hasLength(56));
      for (var i = 0; i < 16; i++) {
        expect(d.keys, contains('14/${8192 + i * 10}/8192'));
      }
      expect(d.keys, isNot(contains('14/8352/8192')));
      time.elapse(first);
      expect(d.requests, hasLength(112));
    });
  });

  test('new uploads take priority over retries when all 16 slots are full', () {
    fakeAsync((time) {
      final d = Drive((key) => key.endsWith('/8191')
          ? http.Response('', 204)
          : tile(-5, 7));
      d.refresh.upload(List.generate(16, (_) => fix(.009, .029)));
      time.elapse(first);
      d.refresh.upload([fix(-.012, .029)]);
      time.elapse(first);
      expect(d.keys, ['14/8193/8191', '14/8193/8192', '14/8193/8191']);
      expect(d.patches.single.single.i, -5);
    });
  });

  test('cancelling an in-flight sweep also protects a reopened overlay', () {
    fakeAsync((time) {
      final held = Completer<http.Response>();
      final d = Drive((_) => held.future);
      d.refresh.upload([fix(.009, .029)]);
      time.elapse(first);
      d.refresh.cancel();
      held.complete(tile(3, 7, changed: '0'));
      time.elapse(first);
      expect(d.patches, isEmpty);
      expect(d.requests, hasLength(1));
    });
  });

  test('a filter change between the first sweep and retry drops the retry', () {
    fakeAsync((time) {
      final d = Drive((_) => http.Response('', 204));
      d.refresh.upload([fix(.009, .029)]);
      time.elapse(first);
      d.overlay = context(recentDays: 30);
      time.elapse(retry);
      expect(d.requests, hasLength(1));
    });
  });

  test('a new upload owns its seven seconds and coalesces the older retry', () {
    fakeAsync((time) {
      final held = Completer<http.Response>();
      final d = Drive((key) => key.endsWith('/8191')
          ? held.future
          : Future.value(tile(-5, 7)));
      d.refresh.upload([fix(.009, .029)]);
      time.elapse(first);
      d.refresh.upload([fix(-.012, .029)]);
      held.complete(http.Response('', 204));
      time.elapse(const Duration(seconds: 6));
      expect(d.requests, hasLength(1));
      time.elapse(const Duration(seconds: 1));
      expect(d.keys.skip(1), unorderedEquals(['14/8193/8191', '14/8193/8192']));
      time.elapse(first);
      expect(d.requests, hasLength(3));
    });
  });

  test('slow fetch cannot consume a newer upload whose timer already fired', () {
    fakeAsync((time) {
      final held = Completer<http.Response>();
      final d = Drive((key) => key.endsWith('/8191')
          ? held.future
          : Future.value(tile(-5, 7)));
      d.refresh.upload([fix(.009, .029)]);
      time.elapse(first);
      d.refresh.upload([fix(-.012, .029)]);
      time.elapse(first);
      held.complete(tile(3, 7));
      time.flushMicrotasks();
      expect(d.keys, ['14/8193/8191', '14/8193/8192']);
      expect(d.patches.last.single.i, -5);
    });
  });

  test('a context switch stops further chunks, stale patches and retries', () {
    for (final next in [
      null, context(host: 'ONQC'), context(gridSize: 100),
      context(radioKey: '910.525,62.5,7'), context(recentDays: 7),
    ]) {
      fakeAsync((time) {
        final held = Completer<http.Response>();
        final d = Drive((_) => held.future);
        d.refresh.upload([fix(.009, .029), fix(0, 0)]);
        time.elapse(first);
        expect(d.requests, hasLength(4));
        d.overlay = next;
        held.complete(tile(3, 7, changed: '0'));
        time.elapse(first);
        expect(d.requests, hasLength(4));
        expect(d.patches, isEmpty);
      });
    }
  });

  test('inactive overlay, cancelled timer and replaced host drop old fixes', () {
    fakeAsync((time) {
      final d = Drive((_) => tile(-5, 7))..overlay = null;
      d.refresh.upload([fix(.009, .029)]);
      d.overlay = context();
      time.elapse(first);
      expect(d.requests, isEmpty);
      d.refresh.upload([fix(.009, .029)]);
      d.refresh.cancel();
      time.elapse(first);
      expect(d.requests, isEmpty);
      d.refresh.upload([fix(.009, .029)]);
      d.overlay = context(host: 'ONQC');
      d.refresh.upload([fix(-.012, .029)]);
      time.elapse(first);
      expect(d.keys, ['14/8193/8192']);
      expect(d.requests.single.url.host, expectedHost);
    });
  });
}
