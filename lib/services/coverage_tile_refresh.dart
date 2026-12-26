import 'dart:async';
import 'dart:math' as math;

import '../models/api_queue_item.dart';
import '../utils/coverage_refresh.dart';
import '../utils/debug_logger_io.dart';
import '../utils/mvt_cells.dart';
import 'api_service.dart';

typedef CoverageRefreshContext = ({
  String host,
  int gridSize,
  String? radioKey,
  int? recentDays,
});

typedef _Tile = ({int x, int y});
typedef _Cell = (int, int);

/// Keep the containing tile separate from spill. Its verdict applies to this
/// fix even if a neighbour changed for an unrelated reason.
class _Fix {
  final _Cell centre;
  final _Tile owner;
  final Set<_Tile> tiles;
  final bool retry;

  _Fix(this.centre, this.owner, this.tiles, {this.retry = false});

  factory _Fix.at(double lat, double lon, List<double> steps) {
    const n = 1 << 14;
    const pad = 0.005;
    int x(double value) =>
        (((value + 180) / 360) * n).floor().clamp(0, n - 1);
    int y(double value) {
      final t = math.tan(value.clamp(-85.051129, 85.051129) * math.pi / 180);
      final asinh = math.log(t + math.sqrt(t * t + 1));
      return ((1 - asinh / math.pi) / 2 * n).floor().clamp(0, n - 1);
    }

    // At high latitudes the padded box can span more than two tile rows.
    final west = x(lon - pad), east = x(lon + pad);
    final north = y(lat + pad), south = y(lat - pad);
    final centre = ((lat / steps[0]).floor(), (lon / steps[1]).floor());
    return _Fix(centre, (x: x(lon), y: y(lat)), {
      for (var i = west; i <= east; i++)
        for (var j = north; j <= south; j++) (x: i, y: j),
    });
  }
}

/// Post-upload refresh only. The map's base source and Smart Pinging request
/// their own tiles independently. A null context means the overlay is off.
class CoverageTileRefresh {
  CoverageTileRefresh({
    required this.api,
    required this.current,
    required this.onPatch,
  });

  final ApiService api;
  final CoverageRefreshContext? Function() current;
  final void Function(List<CoverageCell>) onPatch;

  final _pending = <_Fix>[];
  CoverageRefreshContext? _context;
  Timer? _timer;
  int _generation = 0;
  bool _running = false;
  bool _due = false;

  void cancel() {
    _generation++;
    _timer?.cancel();
    _due = false;
    _pending.clear();
    _context = null;
  }

  void discardStale() {
    if (_context != current()) cancel();
  }

  void upload(Iterable<ApiQueueItem> items) {
    final context = current();
    if (context != _context) cancel();
    if (context == null) return;
    final steps = kCoverageGridSteps[context.gridSize];
    if (steps == null) return;
    // Keep first attempts ahead of retries. At capacity an old retry
    // yields its slot before we drop a newly uploaded fix.
    final firstAttempts = _pending.where((fix) => !fix.retry).length;
    final batch = coverageRefreshFor(items, alreadyPending: firstAttempts);
    if (!batch.armsRefresh) return;
    _context = context;
    _pending.insertAll(firstAttempts, [
      for (final c in batch.coords) _Fix.at(c[0], c[1], steps),
    ]);
    if (_pending.length > maxPendingCoverageFixes) {
      _pending.removeRange(maxPendingCoverageFixes, _pending.length);
    }
    _schedule(const Duration(seconds: 7));
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _due = false;
    _timer = Timer(delay, () {
      _due = true;
      _drain();
    });
  }

  // A slow sweep can outlive a newer upload's timer. Serialize the two so
  // requests stay bounded and an old result cannot overwrite a newer one.
  Future<void> _drain() async {
    if (_running) return;
    _running = true;
    try {
      while (_due) {
        _due = false;
        discardStale();
        final context = _context;
        if (context == null || _pending.isEmpty) return;
        final fixes = _pending.toList();
        _pending.clear();
        await _sweep(fixes, context, _generation);
      }
    } finally {
      _running = false;
    }
  }

  Future<void> _sweep(List<_Fix> fixes, CoverageRefreshContext context,
      int generation) async {
    // Reserve every centre before spending the remaining budget on spill.
    final all = <_Tile>{
      for (final fix in fixes)
        if (fix.tiles.contains(fix.owner)) fix.owner,
      for (final fix in fixes) ...fix.tiles,
    };
    final tiles = all.take(56).toList();
    final retries = fixes.where((fix) => fix.retry).length;
    debugLog('[COVERAGE] Fresh-tile check: ${tiles.length} z14 tiles for '
        '${fixes.length} ping(s) ($retries retries, '
        '${all.length - tiles.length} capped)');

    final reach = context.gridSize == 100 ? 1 : 0;
    final wanted = <_Cell>{
      for (final fix in fixes)
        for (var di = -reach; di <= reach; di++)
          for (var dj = -reach; dj <= reach; dj++)
            (fix.centre.$1 + di, fix.centre.$2 + dj),
    };
    final found = <_Cell, CoverageCell>{};
    final failed = <_Tile>{};
    final unchanged = <_Tile>{};
    for (var i = 0; i < tiles.length; i += 4) {
      final chunk = tiles.skip(i).take(4);
      final results = await Future.wait(chunk.map((tile) async {
        final result = await api.freshenVectorTile(
            zone: context.host,
            z: 14,
            x: tile.x,
            y: tile.y,
            gsize: context.gridSize,
            recentDays: context.recentDays);
        return (tile, result);
      }));
      if (generation != _generation || current() != context) return;
      for (final (tile, result) in results) {
        if (result.changed == false) unchanged.add(tile);
        if (result.changed == null &&
            result.noVerdictReason != 'header absent') {
          failed.add(tile);
        }
        final body = result.body;
        if (body == null) continue;
        for (final cell in decodeCoverageCells(body)) {
          final key = (cell.i, cell.j);
          if (!cell.isBlock && wanted.contains(key)) {
            found.putIfAbsent(key, () => cell);
          }
        }
      }
    }

    final missing = fixes.where((fix) => !found.containsKey(fix.centre)).length;
    debugLog('[COVERAGE] Fresh z14 results: $missing missing centre(s), '
        '${unchanged.length} unchanged tile(s), ${failed.length} failed');
    if (found.isNotEmpty) onPatch(found.values.toList());
    if (generation != _generation || current() != context) return;
    // An absent verdict is normal on filtered hits. A missing centre or
    // explicit unchanged verdict can mean ingestion lag. Retry those fixes
    // with spill, and otherwise only failed requests. Never expand the cap.
    final attempted = tiles.toSet();
    for (final fix in fixes) {
      if (_pending.length >= maxPendingCoverageFixes) break;
      if (fix.retry) continue;
      final recheck = !found.containsKey(fix.centre) ||
          unchanged.contains(fix.owner);
      final again = fix.tiles.intersection(recheck ? attempted : failed);
      if (again.isNotEmpty) {
        _pending.add(_Fix(fix.centre, fix.owner, again, retry: true));
      }
    }
    // An active or already due timer belongs to newer uploads. They keep
    // their full seven seconds and share requests with any pending retry.
    if (_pending.isNotEmpty && !_due && !(_timer?.isActive ?? false)) {
      _schedule(const Duration(seconds: 3));
    }
  }
}
