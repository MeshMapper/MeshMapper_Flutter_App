import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/app_state_provider.dart';
import '../services/coverage_tile_refresh.dart';
import '../utils/coverage_summary.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/mvt_cells.dart';
import 'cell_summary_sheet.dart';
import 'dynamic_coverage_panel.dart';

typedef CoverageView = ({
  CoverageGraph graph,
  CoverageRefreshContext view,
  int poll
});

typedef _ResponderSelection = ({
  String id,
  String preset,
  CoverageRefreshContext view,
});

/// Keep the event route mounted underneath its square. Both views share
/// one signed answer per refresh. Only opening the full chart needs points.
class PingCoverageSection extends StatefulWidget {
  const PingCoverageSection(
      {super.key,
      required this.lat,
      required this.lon,
      required this.coverage,
      required this.enabled,
      required this.openRepeater});
  final double lat;
  final double lon;
  final ValueListenable<CoverageView?> coverage;
  final bool enabled;
  final void Function(String, String) openRepeater;

  @override
  State<PingCoverageSection> createState() => _PingCoverageSectionState();
}

class _PingCoverageSectionState extends State<PingCoverageSection> {
  Object? request;
  Future<CoverageJson?>? result;
  Future<GridSummary?>? summary;
  var expanded = false;
  var sightings = false;

  @override
  Widget build(BuildContext context) => section(full: false);

  Widget section({required bool full}) => Selector<AppStateProvider, Object>(
        selector: (_, state) => (
          state.offlineMode,
          state.regionBorderRevision,
          state.coverageOverlayContext,
          state.preferences.mapTilesEnabled
        ),
        builder: (_, selection, child) => ValueListenableBuilder(
          valueListenable: widget.coverage,
          builder: (ctx, current, child) {
            final app = ctx.read<AppStateProvider>();
            final lat = widget.lat;
            final lon = widget.lon;
            final view = app.coverageOverlayContext;
            final grid = app.preferences.coverageGridSize;
            final steps = kCoverageGridSteps[grid];
            final zone = app.zoneCode;
            final key = (selection, current, lat, lon, widget.enabled);
            if (request != key) {
              request = key;
              result = null;
              summary = null;
              if (mounted &&
                  !app.offlineMode &&
                  app.preferences.mapTilesEnabled &&
                  widget.enabled &&
                  current != null &&
                  view == current.view &&
                  zone != null &&
                  steps != null &&
                  markerInCoverageArea(lat, lon, app.regionBorders,
                      {zone.toUpperCase(), ...?app.zoneGroup?.members})) {
                final cell = GridCell.containing(lat, lon, steps[0], steps[1]);
                result = app.fetchOverlayDetails({
                  'request': 'dynamic_square',
                  'i': cell.i,
                  'j': cell.j,
                  'gsize': grid,
                });
              }
            }
            if (!full) {
              return PingCoverage(
                result: result,
                grid: grid,
                preset: view?.radioKey,
                open: () async {
                  expanded = sightings = false;
                  final contact =
                      await showModalBottomSheet<_ResponderSelection>(
                    context: ctx,
                    isScrollControlled: true,
                    useSafeArea: true,
                    builder: (_) => section(full: true),
                  );
                  // The sheet may have refreshed under a different preset
                  // or time filter since it opened. Use the tapped row's view.
                  if (!mounted ||
                      !ctx.mounted ||
                      contact == null ||
                      contact.view != app.coverageOverlayContext) {
                    return;
                  }
                  final openRepeater = widget.openRepeater;
                  Navigator.pop(ctx);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (contact.view == app.coverageOverlayContext) {
                      openRepeater(contact.id, contact.preset);
                    }
                  });
                },
              );
            }
            if (result == null || steps == null || view == null) {
              return const SafeArea(
                  child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('Coverage unavailable')));
            }
            final cell = GridCell.containing(lat, lon, steps[0], steps[1]);
            final blob = grid == 100 ? 1 : 0;
            final lookup = RepeaterLookup.fromRepeaters(app.repeaters);
            summary ??= app
                .fetchCellCoverage(
              lat: cell.centerLat,
              lon: cell.centerLon,
              radiusMeters: cell.blobFetchRadiusMeters(blob, grid.toDouble()),
            )
                .then<GridSummary?>((points) {
              if (request != key) return null;
              return GridSummary.fromPoints(
                  cell.filterWithinBlob(points, blob), lookup);
            }).catchError((Object _) => null);
            final stats = summary!;
            return FutureBuilder<CoverageJson?>(
              future: result,
              builder: (_, snap) {
                final square = snap.connectionState == ConnectionState.done
                    ? (snap.data?['square'])
                    : null;
                return CellSummarySheet(
                  isImperial: app.preferences.isImperial,
                  summaryFuture: stats,
                  recordedLabels: true,
                  connectivity: square is CoverageJson
                      ? SquareCoveragePanel(
                          square: square,
                          nameFor: (id) => lookup.resolveByHex(id)?.name,
                          expanded: expanded,
                          onExpanded: (v) => expanded = v,
                          open: (id, preset) => Navigator.pop(
                              ctx, (id: id, preset: preset, view: view)),
                        )
                      : Text(snap.connectionState != ConnectionState.done
                          ? 'Checking coverage…'
                          : snap.data?.containsKey('square') == true
                              ? 'No coverage recorded'
                              : 'Coverage unavailable'),
                  sightings: square is CoverageJson &&
                          current?.graph.supportsSightings == true
                      ? NoLocationPings(
                          square: square,
                          expanded: sightings,
                          onExpanded: (v) => sightings = v)
                      : null,
                );
              },
            );
          },
        ),
      );
}
