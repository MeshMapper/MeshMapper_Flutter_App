import '../services/recent_coverage_service.dart' show recentCoverageTile;
import 'dynamic_coverage.dart';
import 'mvt_cells.dart';

/// Store only the visited squares and map winners known during the drive.
/// A local receive, echo or missed ping alone cannot establish the winner.
/// A zero is an unverified square, never a "no reply" result.
class DriveCoverage {
  DriveCoverage(this.grid, this.cells);
  final int grid;
  final Map cells;

  static String key(String host, int i, int j) => '${host.toLowerCase()}/$i/$j';

  void visit(String host, double lat, double lon) {
    final steps = kCoverageGridSteps[grid];
    if (steps == null ||
        !lat.isFinite ||
        !lon.isFinite ||
        lat.abs() > 90 ||
        lon.abs() > 180 ||
        !_validHost(host)) {
      return;
    }
    cells.putIfAbsent(
        key(host, (lat / steps[0]).floor(), (lon / steps[1]).floor()), () => 0);
  }

  static bool _validHost(String host) =>
      RegExp(r'^[a-zA-Z0-9-]{1,63}$').hasMatch(host);

  void apply(String host, Iterable<CoverageCell> patch) {
    for (final cell in patch) {
      if (cell.isBlock || cell.st < 1 || cell.st > 6) continue;
      final id = key(host, cell.i, cell.j);
      if (cells.containsKey(id)) {
        cells[id] = dynamicDisplayStatus(cell.st, cell.dc);
      }
    }
  }

  /// A member boundary can cross one physical square. Keep its best winner.
  Map<int, int> get totals {
    final winners = <String, int>{};
    cells.forEach((id, status) {
      final cell = (id as String).substring(id.indexOf('/') + 1);
      final prior = winners[cell] ?? 0;
      if (prior == 0 || (status != 0 && status < prior)) winners[cell] = status;
    });
    final result = <int, int>{};
    for (final status in winners.values) {
      result.update(status, (n) => n + 1, ifAbsent: () => 1);
    }
    return result;
  }

  /// History reads the same map squares, on demand. Never reclassify a
  /// marker locally or write a refreshed value into the original snapshot.
  Future<Map<int, int>?> compare({
    required Future<CoverageGraph?> Function(String) getGraph,
    required Future<List<CoverageCell>?> Function(CoverageGraph, int, int, int)
        getTile,
    required bool Function() active,
  }) async {
    final steps = kCoverageGridSteps[grid];
    if (steps == null) return null;
    final requests = <String, Set<({int x, int y})>>{};
    for (final id in cells.keys) {
      final parts = (id as String).split('/');
      if (parts.length != 3 || !_validHost(parts.first)) return null;
      final i = int.parse(parts[1]);
      final j = int.parse(parts[2]);
      final tile = recentCoverageTile((i + .5) * steps[0], (j + .5) * steps[1]);
      (requests[parts.first] ??= {}).add(tile);
    }
    final current = DriveCoverage(grid, {for (final id in cells.keys) id: 0});
    for (final host in requests.keys) {
      if (!active()) return null;
      final graph = await getGraph(host);
      if (graph == null || graph.host != host) return null;
      for (final tile in requests[host]!) {
        if (!active()) return null;
        final latest = await getTile(graph, grid, tile.x, tile.y);
        if (latest == null) return null;
        current.apply(host, latest);
      }
    }
    return current.totals;
  }
}
