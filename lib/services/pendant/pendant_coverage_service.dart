import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../utils/coverage_tile_palette.dart';
import '../../utils/debug_logger_io.dart';
import '../../utils/mvt_cells.dart';
import 'pendant_protocol.dart';

/// Shape of [ApiService.fetchCoverageTile].
typedef PendantTileFetch = Future<Uint8List?> Function({
  required String zone,
  required int z,
  required int x,
  required int y,
  required int gsize,
  int? recentDays,
});

/// Keeps the coverage grid cells around the phone loaded for the pendant.
///
/// Same tiles and filters the map overlay paints, so the pendant shows the
/// colours the phone's map shows. Fetched at z13 (one tile is a few km
/// across); every tile under a box [radiusMeters] around the fix is kept.
/// Failures keep whatever was loaded: the pendant is a convenience and must
/// never disturb the wardrive.
class PendantCoverageService {
  PendantCoverageService({
    required PendantTileFetch fetchTile,
    this.onChanged,
  }) : _fetchTile = fetchTile;

  static const int zoom = 13;
  static const double radiusMeters = 1500;
  static const Duration tileTtl = Duration(minutes: 5);
  static const Duration retryAfter = Duration(seconds: 30);

  final PendantTileFetch _fetchTile;

  /// Called whenever the loaded cell set changes.
  final void Function()? onChanged;

  String? _configKey;
  String? _zone;
  int _gridSize = 300;
  int? _days;
  String _cvdMode = 'none';
  bool _enabled = false;

  final Map<String, _Tile> _tiles = {};
  bool _draining = false;
  final List<({int x, int y})> _queue = [];

  /// Bumped whenever the cell set changes, so callers can dedupe sends.
  int revision = 0;

  void configure({
    required bool enabled,
    required String? zone,
    required int gridSize,
    required int? days,
    required String? radioKey,
    required String cvdMode,
  }) {
    final key = '$zone|$gridSize|$days|$radioKey';
    _enabled = enabled && zone != null;
    _zone = zone;
    _gridSize = gridSize;
    _days = days;
    if (_cvdMode != cvdMode) {
      _cvdMode = cvdMode;
      revision++;
    }
    if (key != _configKey) {
      _configKey = key;
      _tiles.clear();
      _queue.clear();
      revision++;
    }
  }

  /// Six 0xFFRRGGBB fill colours for st 1..6 under the active CVD palette.
  List<int> get palette => [
        for (var st = 1; st <= 6; st++)
          _parseHex(CoverageTilePalette.colorsForStatus(_cvdMode, st)[0]),
      ];

  static int _parseHex(String hex) {
    final h = hex.replaceFirst('#', '');
    return 0xFF000000 | int.parse(h.substring(0, 6), radix: 16);
  }

  void onPosition(double lat, double lon) {
    if (!_enabled) return;
    final now = DateTime.now();
    for (final t in _tilesWithin(lat, lon, radiusMeters)) {
      final key = '${t.x}/${t.y}';
      final tile = _tiles.putIfAbsent(key, _Tile.new);
      final stale =
          tile.fetchedAt == null || now.difference(tile.fetchedAt!) > tileTtl;
      final retryOk = tile.lastAttemptAt == null ||
          now.difference(tile.lastAttemptAt!) > retryAfter;
      if (stale && retryOk && !tile.loading && !_queue.contains(t)) {
        _queue.add(t);
      }
    }
    if (_tiles.length > 24) {
      // Forget tiles far behind us so a long drive doesn't grow forever.
      final keep = _tilesWithin(lat, lon, radiusMeters * 3)
          .map((t) => '${t.x}/${t.y}')
          .toSet();
      _tiles.removeWhere((k, _) => !keep.contains(k));
    }
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final t = _queue.removeAt(0);
        final zone = _zone;
        if (zone == null || !_enabled) break;
        final key = '${t.x}/${t.y}';
        final tile = _tiles.putIfAbsent(key, _Tile.new);
        tile.loading = true;
        tile.lastAttemptAt = DateTime.now();
        final configAtStart = _configKey;
        Uint8List? body;
        try {
          body = await _fetchTile(
            zone: zone,
            z: zoom,
            x: t.x,
            y: t.y,
            gsize: _gridSize,
            recentDays: _days,
          );
        } catch (e) {
          debugWarn('[PENDANT] Coverage tile $key failed: $e');
        }
        tile.loading = false;
        // Settings changed mid-flight: this tile belongs to the old config.
        if (configAtStart != _configKey) continue;
        if (body == null) continue;
        final cells =
            body.isEmpty ? const <CoverageCell>[] : decodeCoverageCells(body);
        tile.cells = [
          for (final c in cells)
            () {
              final b = c.bounds(_gridSize);
              return PendantCell(
                lat0: b[0],
                lon0: b[1],
                latStep: b[2],
                lonStep: b[3],
                st: c.st.clamp(1, 6),
              );
            }(),
        ];
        tile.fetchedAt = DateTime.now();
        revision++;
        onChanged?.call();
      }
    } finally {
      _draining = false;
    }
  }

  /// Loaded cells nearest to the fix first, deduplicated across tiles.
  List<PendantCell> cellsNear(double lat, double lon, {int max = 600}) {
    final seen = <String>{};
    final all = <PendantCell>[];
    for (final tile in _tiles.values) {
      final cells = tile.cells;
      if (cells == null) continue;
      for (final c in cells) {
        final k = '${c.lat0.toStringAsFixed(5)},${c.lon0.toStringAsFixed(5)},'
            '${c.latStep.toStringAsFixed(5)}';
        if (seen.add(k)) all.add(c);
      }
    }
    final cosLat = math.cos(lat * math.pi / 180);
    double d2(PendantCell c) {
      final dy = c.centerLat - lat;
      final dx = (c.centerLon - lon) * cosLat;
      return dx * dx + dy * dy;
    }

    all.sort((a, b) => d2(a).compareTo(d2(b)));
    return all.length > max ? all.sublist(0, max) : all;
  }

  void clear() {
    _tiles.clear();
    _queue.clear();
    revision++;
  }

  static Set<({int x, int y})> _tilesWithin(
      double lat, double lon, double meters) {
    final dLat = meters / 111000.0;
    final dLon = meters / (111000.0 * math.cos(lat * math.pi / 180.0));
    final a = _tileAt(lat - dLat, lon - dLon);
    final b = _tileAt(lat + dLat, lon + dLon);
    final out = <({int x, int y})>{};
    for (var x = math.min(a.x, b.x); x <= math.max(a.x, b.x); x++) {
      for (var y = math.min(a.y, b.y); y <= math.max(a.y, b.y); y++) {
        out.add((x: x, y: y));
      }
    }
    return out;
  }

  static ({int x, int y}) _tileAt(double lat, double lon) {
    const n = 1 << zoom;
    var x = (((lon + 180.0) / 360.0) * n).floor();
    final latRad = lat * math.pi / 180.0;
    final t = math.tan(latRad);
    final asinh = math.log(t + math.sqrt(t * t + 1));
    var y = ((1.0 - asinh / math.pi) / 2.0 * n).floor();
    x = x.clamp(0, n - 1);
    y = y.clamp(0, n - 1);
    return (x: x, y: y);
  }
}

class _Tile {
  List<PendantCell>? cells;
  DateTime? fetchedAt;
  DateTime? lastAttemptAt;
  bool loading = false;
}
