import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:provider/provider.dart';

import 'activity_signal_chip.dart';
import 'gps_info_chip.dart';
import 'scope_marker.dart';
import '../models/scope_marker.dart';

import '../models/log_entry.dart';
import '../models/map_view_state.dart';
import '../models/noise_floor_session.dart';
import '../models/ping_data.dart';
import '../models/repeater.dart';
import '../providers/app_state_provider.dart';
import '../services/coverage_tile_refresh.dart' show CoverageRefreshContext;
import '../services/gps_service.dart';
import '../services/repeater_admin/repeater_admin_models.dart';
import '../services/server_config.dart';
import '../utils/activity_details.dart';
import '../utils/async_callback_boundary.dart';
import '../utils/coverage_summary.dart';
import '../utils/coverage_tile_palette.dart';
import '../utils/cluster_spread.dart';
import '../utils/coalesced_async_runner.dart';
import '../utils/debug_logger_io.dart';
import '../utils/geo_validation.dart';
import '../utils/gps_marker_colors.dart';
import '../utils/mvt_cells.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/distance_formatter.dart';
import '../utils/ping_colors.dart';
import '../utils/ping_symbol.dart';
import '../utils/public_key.dart';
import '../utils/repeater_collision.dart';
import '../utils/repeater_format.dart';
import '../utils/repeater_marker_painter.dart';
import '../utils/repeater_marker_style.dart';
import '../utils/map_style_errors.dart';
import '../utils/marker_data_version.dart';
import '../utils/serial_task_gate.dart';
import 'cell_summary_sheet.dart';
import 'dynamic_coverage_panel.dart';
import 'ping_coverage_section.dart';
import 'repeater_admin_sheet.dart';
import 'repeater_picker_sheet.dart' show showDrivePicker;
import 'repeater_id_chip.dart';
import 'repeater_nickname_dialog.dart';
import 'repeater_nickname_widgets.dart';
import 'repeater_scope_chips.dart';
import 'rx_path_chain.dart';

/// Satellite style as inline MapLibre style JSON (ArcGIS raster source).
/// The `glyphs` URL is required because our native symbol layers
/// (repeater cluster count, individual repeater hex IDs, distance labels)
/// use `textField`, and MapLibre iOS wedges its resource loader with
/// NSURLError -1002 if it tries to resolve glyphs against a style that
/// doesn't declare a glyphs URL.
const _satelliteStyleJson =
    '{"version":8,"glyphs":"https://tiles.openfreemap.org/fonts/{fontstack}/{range}.pbf","sources":{"satellite":{"type":"raster","tiles":["https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}"],"tileSize":256,"maxzoom":17}},"layers":[{"id":"satellite-layer","type":"raster","source":"satellite"}]}';

/// Default font stack used for all native text labels (textField property).
/// Available in OpenFreeMap glyph sets (Liberty, Bright, Dark, Positron).
const _defaultFontStack = ['Noto Sans Regular'];

String _repeaterIdentity(Repeater repeater) => rcCleanHex(repeater.hexId);

/// Image-name constants for the marker bitmaps registered via
/// `controller.addImage()` and referenced by `SymbolOptions.iconImage`.
///
/// Repeater shapes have one bitmap per (status color × hop_byte shape) — 12
/// total. Coverage markers have one bitmap per (ping type × success state) for
/// the user's currently-selected style — 8 total per style preference. GPS
/// marker has one bitmap per (style × colour choice) — 14 total.
class _MapImages {
  _MapImages._();

  // Simplified-mode repeater CHIP bodies: status x hop_bytes. The chip body is
  // baked here and MapLibre places the hex on top as a shared-glyph text
  // label. Width follows the hop's hex length, so the label always has room in
  // the space right of the state bar.
  // Names: rep_active_1, rep_dead_2, rep_dup_3, etc.
  static String repeater(String status, int hopBytes) =>
      'rep_${status}_$hopBytes';

  // Detailed-mode baked repeater CHIP bitmaps: status x hop_bytes x hex label.
  // The hex is baked into the icon (no text-field) so overlapping un-clustered
  // chips can't have a label detach onto a neighbour's box. One image per
  // distinct (status, hop, hex); registered lazily + deduped. See
  // _renderRepeaterChipPng / _ensureRepeaterChipImages.
  // Names: repchip_active_2_A1B2, etc.
  static String repeaterChip(String status, int hopBytes, String hex) =>
      'repchip_${status}_${hopBytes}_$hex';

  // Cluster badge disc, one per DOMINANT state. The count rides on top as a
  // text label and the presence dots are a separate strip image, so "which
  // states are present" and "which one dominates" stay two independent facts
  // instead of needing one bitmap per combination of the two.
  // Names: repbadge_active, repbadge_backbone, etc.
  static String repeaterBadge(String status) => 'repbadge_$status';

  // Cluster presence-dot strip, one per bitmask of the states present.
  // Registered lazily for the masks the visible repeaters can actually
  // produce: a zone showing three states needs 8 of these, not 32.
  // Names: repdots_0 .. repdots_31.
  static String repeaterDots(int mask) => 'repdots_$mask';

  static final List<String> repeaterStatuses = [
    for (final status in RepeaterMarkerStatus.values) status.wireKey,
  ];
  static const repeaterHopBytes = [1, 2, 3];

  // Coverage marker bitmaps: type × success state
  // Names: cov_tx_ok, cov_disc_fail, etc.
  static String coverage(String type, bool success) =>
      'cov_${type}_${success ? "ok" : "fail"}';

  static const coverageTypes = ['tx', 'rx', 'disc', 'trace', 'deferred'];

  // A shape's default and explicitly choosing that color share an image.
  static String gps(String style, String color) =>
      'gps_${style}_${GpsMarkerColors.resolve(style, color)}';
}

/// Renders a [CustomPainter] into a PNG byte buffer using `dart:ui`.
///
/// This is the bridge between our existing Flutter `CustomPainter` marker
/// rendering code and MapLibre's native annotation system. The bytes returned
/// here can be passed to `controller.addImage(name, bytes)` and then referenced
/// by `SymbolOptions.iconImage: name`. The native engine renders the symbol
/// in the same pass as the map tiles, eliminating the Flutter platform-view
/// sync lag that affects widget overlays.
///
/// [size] is the logical size in pixels — the output bitmap is upscaled by
/// [devicePixelRatio] for crispness on high-DPI screens. Default 3.0 covers
/// Renders a distance-label pill: white text on a semi-transparent rounded
/// rectangle background. Returns the PNG bytes and the logical size (width/
/// height in logical pixels, NOT device pixels) so the caller can use it for
/// screen-space collision tests.
///
/// Sized dynamically to the text — the pill grows with longer labels. Uses
/// devicePixelRatio=3.0 to match the other bitmap markers on this map.
Future<({Uint8List bytes, Size size})> _renderDistanceLabelPng(
  String text, {
  double devicePixelRatio = 3.0,
}) async {
  const fontSize = 11.0;
  const horizontalPad = 6.0;
  const verticalPad = 3.0;
  const cornerRadius = 6.0;

  // Measure the text first so we can size the pill to fit.
  final textPainter = TextPainter(
    text: TextSpan(
      text: text,
      style: const TextStyle(
        fontSize: fontSize,
        color: Colors.white,
        fontWeight: FontWeight.w600,
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout();

  final logicalWidth = textPainter.width + horizontalPad * 2;
  final logicalHeight = textPainter.height + verticalPad * 2;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(devicePixelRatio);

  // Background pill.
  final bgPaint = Paint()..color = Colors.black.withValues(alpha: 0.72);
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromLTWH(0, 0, logicalWidth, logicalHeight),
      const Radius.circular(cornerRadius),
    ),
    bgPaint,
  );

  // Subtle light border for separation from dark map backgrounds.
  final borderPaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.25)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0;
  canvas.drawRRect(
    RRect.fromRectAndRadius(
      Rect.fromLTWH(0.5, 0.5, logicalWidth - 1, logicalHeight - 1),
      const Radius.circular(cornerRadius),
    ),
    borderPaint,
  );

  textPainter.paint(canvas, const Offset(horizontalPad, verticalPad));

  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (logicalWidth * devicePixelRatio).round(),
    (logicalHeight * devicePixelRatio).round(),
  );
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  picture.dispose();
  image.dispose();
  if (byteData == null) {
    throw StateError('Failed to encode distance label to PNG bytes');
  }
  return (
    bytes: byteData.buffer.asUint8List(),
    size: Size(logicalWidth, logicalHeight),
  );
}

/// Encodes a recorded picture of [logicalSize] to PNG bytes at [dpr].
Future<Uint8List> _encodePicture(
  ui.Picture picture,
  Size logicalSize,
  double dpr,
  String what,
) async {
  final image = await picture.toImage(
    (logicalSize.width * dpr).round(),
    (logicalSize.height * dpr).round(),
  );
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  picture.dispose();
  image.dispose();
  if (byteData == null) {
    throw StateError('Failed to encode $what to PNG bytes');
  }
  return byteData.buffer.asUint8List();
}

/// How much of the screen the repeater detail sheet's facts card may occupy
/// before it starts scrolling inside itself.
///
/// Measured, not picked: the sheet used to open at about 58% of the screen,
/// and a repeater carrying the full set of admin-entered site details pushed
/// it to 81%. The card accounts for roughly 32 points of that, so capping it
/// here returns the sheet to its old opening height while leaving every
/// shorter card, which is most of them, exactly as it was.
const double _repeaterCardMaxHeightFraction = 0.32;

/// Height of the repeater chip's whole BOX in the detail sheet's header,
/// glow margin included, against the 44 the old solid pill occupied.
///
/// The map bakes its chips at their final size, 24 logical px tall (28 for a
/// newly discovered one). That is right on a map and small beside a
/// `titleLarge` name, so the sheet draws the SAME chip scaled up rather than a
/// lookalike built from a `Container`. Scaling the canvas takes the bar, the
/// state line, the hairline, the corner radius and the label with it, so the
/// proportions the design rests on survive exactly.
///
/// It measures the BOX, not the body, because [repeaterChipGlowMargin] is
/// transparent padding the chip needs but the header cannot spend. Sizing the
/// body to 40 instead put the box at 67 tall and up to 127 wide for a
/// six-character id, against the old badge's 44 by roughly 70, and the name
/// beside it had nowhere left to go.
///
/// 44 is the old badge's own footprint, so swapping the pill for this chip
/// cannot reflow the header, and it lands the label at about 13 px, which is
/// the size the old badge used for anything longer than two characters. Raise
/// it if the chip reads too small on a device; it is the only number to
/// change, and everything else scales with it.
const double _sheetChipBoxHeight = 44;

/// The scale every header chip is drawn at. Derived from the ORDINARY chip, so
/// it is one number for all of them and a new repeater stays proportionally
/// taller here exactly as it is on the map, rather than being squashed back to
/// a common height and losing the signal.
const double _sheetChipScale = _sheetChipBoxHeight /
    (RepeaterMarkerStyle.chipHeight + repeaterChipGlowMargin * 2);

/// Draws one repeater chip in the map's marker style, at the requested scale.
///
/// Deliberately a thin wrapper over [paintRepeaterChip] and
/// [paintRepeaterChipLabel], the same functions that bake the map's bitmaps.
/// A palette change, a geometry change or a new state then moves the marker
/// and this chip together; a hand-rolled copy would drift the moment either
/// side was touched, which is exactly what the old solid-fill pill did.
class MapRepeaterChip extends StatelessWidget {
  const MapRepeaterChip({
    super.key,
    this.scale = _sheetChipScale,
    required this.hex,
    required this.accent,
    required this.bodyRadius,
    required this.isNew,
  });

  final double scale;
  final String hex;
  final Color accent;
  final double bodyRadius;
  final bool isNew;

  @override
  Widget build(BuildContext context) {
    final label = repeaterChipLabelPainter(hex, isNew: isNew);
    final chip = RepeaterMarkerStyle.chipSize(hex.length,
        isNew: isNew, measuredLabelWidth: label.width);
    // The glow is drawn outside the chip's own box, so the widget reserves the
    // same margin the baked bitmaps do or it would be clipped at the edges.
    final logical = Size(
      chip.width + repeaterChipGlowMargin * 2,
      chip.height + repeaterChipGlowMargin * 2,
    );
    return SizedBox(
      width: logical.width * scale,
      height: logical.height * scale,
      child: CustomPaint(
        painter: _RepeaterChipPainter(
          label: label,
          chip: chip,
          accent: accent,
          bodyRadius: bodyRadius,
          isNew: isNew,
          scale: scale,
        ),
      ),
    );
  }
}

class _RepeaterChipPainter extends CustomPainter {
  _RepeaterChipPainter({
    required this.label,
    required this.chip,
    required this.accent,
    required this.bodyRadius,
    required this.isNew,
    required this.scale,
  });

  final TextPainter label;
  final Size chip;
  final Color accent;
  final double bodyRadius;
  final bool isNew;
  final double scale;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(scale);
    final body = paintRepeaterChip(
      canvas,
      Rect.fromLTWH(repeaterChipGlowMargin, repeaterChipGlowMargin, chip.width,
          chip.height),
      accent,
      bodyRadius,
      isNew: isNew,
    );
    paintRepeaterChipLabel(canvas, body, label);
  }

  @override
  bool shouldRepaint(_RepeaterChipPainter old) =>
      old.accent != accent ||
      old.bodyRadius != bodyRadius ||
      old.isNew != isNew ||
      old.scale != scale ||
      old.label.text?.toPlainText() != label.text?.toPlainText();
}

/// Bakes a complete repeater chip (body, state bar, edge and the hex label)
/// into a single PNG, so the label is part of the icon and can never detach
/// onto a neighbouring chip's box (the MapLibre symbol two-pass "all icons,
/// then all glyphs" overlap bug). Used ONLY in Detailed grid mode, where
/// repeaters are un-clustered and can overlap. Simplified keeps the cheap
/// shared-glyph text-field path, since clustering guarantees spacing there.
Future<Uint8List> _renderRepeaterChipPng(
  String hex,
  Color accent,
  double borderRadius, {
  required bool isNew,
  double devicePixelRatio = RepeaterMarkerStyle.bakeDevicePixelRatio,
}) async {
  final textPainter = repeaterChipLabelPainter(hex, isNew: isNew);
  final chip = RepeaterMarkerStyle.chipSize(hex.length,
      isNew: isNew, measuredLabelWidth: textPainter.width);
  final logical = Size(
    chip.width + repeaterChipGlowMargin * 2,
    chip.height + repeaterChipGlowMargin * 2,
  );

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(devicePixelRatio);

  final body = paintRepeaterChip(
    canvas,
    Rect.fromLTWH(repeaterChipGlowMargin, repeaterChipGlowMargin, chip.width,
        chip.height),
    accent,
    borderRadius,
    isNew: isNew,
  );

  paintRepeaterChipLabel(canvas, body, textPainter);

  return _encodePicture(
      recorder.endRecording(), logical, devicePixelRatio, 'repeater chip');
}

/// Bakes the cluster badge disc: neutral body, a ring in the DOMINANT state's
/// colour, and the hairline outside it. The count and the presence dots are
/// drawn over this by their own layers.
///
/// A circle, not a pill: hex ids like 41, CC and FD are real, so a pill
/// reading "23" would be ambiguous with a single repeater.
Future<Uint8List> _renderRepeaterBadgePng(
  Color ring, {
  double devicePixelRatio = RepeaterMarkerStyle.bakeDevicePixelRatio,
}) async {
  const size =
      Size(RepeaterMarkerStyle.badgeCanvas, RepeaterMarkerStyle.badgeCanvas);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(devicePixelRatio);
  paintRepeaterBadge(canvas, ring);

  return _encodePicture(
      recorder.endRecording(), size, devicePixelRatio, 'repeater badge');
}

/// Bakes the cluster badge's presence-dot row: one dot per state PRESENT, all
/// the same size, centred as a row.
///
/// Uniform on purpose. The dots answer "which states are in here"; the badge
/// ring answers "which one dominates". Sizing them by share would blur the two
/// questions into one ambiguous picture.
Future<Uint8List> _renderRepeaterDotsPng(
  List<Color> dots, {
  double devicePixelRatio = RepeaterMarkerStyle.bakeDevicePixelRatio,
}) async {
  const size = Size(
      RepeaterMarkerStyle.dotStripWidth, RepeaterMarkerStyle.dotStripHeight);

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(devicePixelRatio);
  paintRepeaterDots(canvas, dots);

  return _encodePicture(
      recorder.endRecording(), size, devicePixelRatio, 'repeater dots');
}

Future<Uint8List> _renderPainterToPng(
  CustomPainter painter,
  Size size, {
  double devicePixelRatio = 3.0,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  // Scale the canvas so the painter still draws at logical size, but the
  // resulting bitmap has more actual pixels.
  canvas.scale(devicePixelRatio);
  painter.paint(canvas, size);
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (size.width * devicePixelRatio).round(),
    (size.height * devicePixelRatio).round(),
  );
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  picture.dispose();
  image.dispose();
  if (byteData == null) {
    throw StateError('Failed to encode CustomPainter to PNG bytes');
  }
  return byteData.buffer.asUint8List();
}

/// Map style options.
///
/// Declaration order matters: it determines the cycle order when the user
/// taps the "switch style" button (see `_cycleMapStyle`). Liberty is first
/// because it's the default for new users.
enum MapStyle {
  liberty,
  dark,
  light,
  satellite,
}

extension MapStyleExtension on MapStyle {
  /// Convert from stored string preference to MapStyle enum.
  /// Defaults to Liberty for unknown / unset preferences.
  static MapStyle fromString(String value) {
    switch (value) {
      case 'dark':
        return MapStyle.dark;
      case 'light':
        return MapStyle.light;
      case 'satellite':
        return MapStyle.satellite;
      case 'liberty':
      default:
        return MapStyle.liberty;
    }
  }

  String get label {
    switch (this) {
      case MapStyle.dark:
        return 'Dark';
      case MapStyle.light:
        return 'Light';
      case MapStyle.liberty:
        return 'Liberty';
      case MapStyle.satellite:
        return 'Satellite';
    }
  }

  IconData get icon {
    switch (this) {
      case MapStyle.dark:
        return Icons.dark_mode;
      case MapStyle.light:
        return Icons.light_mode;
      case MapStyle.liberty:
        return Icons.map;
      case MapStyle.satellite:
        return Icons.satellite_alt;
    }
  }

  /// MapLibre style URL (or inline JSON for satellite)
  String get styleUrl {
    switch (this) {
      case MapStyle.dark:
        return 'https://tiles.openfreemap.org/styles/dark';
      case MapStyle.light:
        return 'https://tiles.openfreemap.org/styles/bright';
      case MapStyle.liberty:
        return 'https://tiles.openfreemap.org/styles/liberty';
      case MapStyle.satellite:
        return _satelliteStyleJson;
    }
  }

  /// Whether this style can be packaged as an offline region. Satellite uses
  /// inline raster JSON which MapLibre's offline downloader doesn't support.
  bool get isDownloadable {
    switch (this) {
      case MapStyle.dark:
      case MapStyle.light:
      case MapStyle.liberty:
        return true;
      case MapStyle.satellite:
        return false;
    }
  }

  /// Styles offered in the offline download picker.
  static List<MapStyle> get downloadable =>
      MapStyle.values.where((s) => s.isDownloadable).toList();
}

/// Resolved repeater with SNR and ambiguity info for ping focus mode.
/// Line color is based on [snr] (green/yellow/red). When a short hex ID
/// matches multiple repeaters, [ambiguous] is true and the line gets a
/// distinct border to indicate uncertainty.
class _ResolvedRepeater {
  final Repeater repeater;
  final double? snr;
  final bool ambiguous;
  const _ResolvedRepeater(this.repeater, this.snr, this.ambiguous);
}

/// A minimized info popup (cell summary or repeater detail) rendered as a 2-row
/// bottom pill — and the DEFAULT state a tap opens in. [title] is the row-1
/// identity (icon + name); [statsBuilder] builds the row-2 stat chips (it may
/// use a FutureBuilder for lazily-fetched values). [onReshow] expands to the
/// full detail sheet; [onClose] dismisses it and runs any cleanup (e.g. clearing
/// the cell footprint). Mirrors the ping-focus minimize, but for the tap popups.
class _MinimizedInfoPopup {
  final Widget title;
  final WidgetBuilder statsBuilder;
  final VoidCallback onReshow;
  final VoidCallback onClose;
  const _MinimizedInfoPopup({
    required this.title,
    required this.statsBuilder,
    required this.onReshow,
    required this.onClose,
  });
}

/// Map widget with TX/RX markers
/// Uses MapLibre GL with OpenFreeMap vector tiles
class MapWidget extends StatefulWidget {
  /// Bottom padding in pixels to account for overlays (e.g., control panel in portrait)
  /// The map will offset its center point upward by half this value
  final double bottomPaddingPixels;

  /// Right padding in pixels to account for overlays (e.g., side panel in landscape)
  /// The map will offset its center point left by half this value
  final double rightPaddingPixels;

  /// External control for map controls expanded state (landscape mode)
  /// When null, uses internal state
  final bool? mapControlsExpanded;

  /// Callback when map controls toggle is tapped (landscape mode)
  final VoidCallback? onMapControlsToggle;

  const MapWidget({
    super.key,
    this.bottomPaddingPixels = 0,
    this.rightPaddingPixels = 0,
    this.mapControlsExpanded,
    this.onMapControlsToggle,
  });

  @override
  State<MapWidget> createState() => _MapWidgetState();
}

class _MapWidgetState extends State<MapWidget> with WidgetsBindingObserver {
  MapLibreMapController? _mapController;

  // Tracks the app lifecycle so we can suppress every animateCamera() call
  // while the app is not in the foreground OR while the GL surface is
  // settling after a state transition. MapLibre Native's
  // constrainCameraAndZoomToBounds (PR #2475) calls Projection::unproject
  // internally — when the GL surface is degenerate (zero-sized on first
  // frame, or not yet restored after iOS background suspension), unproject
  // produces NaN and the LatLng constructor throws std::domain_error →
  // SIGABRT. Suppressing animations for one frame after style-load and
  // after resume lets the surface reach a valid state first.
  AppLifecycleState _appLifecycleState = AppLifecycleState.resumed;
  bool _cameraAnimationReady = false;

  // Set true the first time the map reports idle (`_onMapIdle`). The map only
  // goes idle AFTER it has actually rendered a frame / loaded tiles, so this is
  // the throw-safe Dart signal that the native viewport is non-degenerate. The
  // one-frame `_cameraAnimationReady` latch above proved insufficient: a bad
  // launch (tiles never load → viewport stays degenerate for the whole session)
  // kept _cameraAnimationReady=true yet still aborted the very first flyTo. Until
  // the map renders, every programmatic camera move is held (and the one-shot
  // initial zoom re-attempts on later ticks instead of burning). The native
  // viewport guard in the vendored maplibre_gl plugin is the final backstop for
  // the case where the map reports idle on a still-degenerate surface.
  bool _mapHasRenderedOnce = false;

  bool get _canAnimateCamera =>
      _appLifecycleState == AppLifecycleState.resumed &&
      _cameraAnimationReady &&
      _mapHasRenderedOnce;

  // Auto-follow GPS like a navigation app
  bool _autoFollow = false; // Disabled by default - users often zoom out first
  bool _prefsApplied = false; // Guard to load saved prefs only once
  bool _isMapReady = false;
  LatLng? _lastGpsPosition;
  bool _hasInitialZoomed =
      false; // Track if we've done the one-time initial zoom to GPS
  bool _hasZoomedToLastKnown =
      false; // Track if we've zoomed to last known position (before GPS)
  // The zoom MapLibreMap was created at (initialCameraPosition is read once).
  double? _initialCameraZoom;
  // False until the camera has been handed the remembered zoom (one of the
  // startup zooms above) or the user has moved it off the creation zoom.
  // Until then a camera idle is still the creation camera, possibly built
  // before preferences loaded, and recording it would overwrite the zoom
  // about to be restored.
  bool _zoomRestoreSettled = false;
  bool _loggedMpxSanityCheck =
      false; // One-time log comparing formula vs MapLibre m/px

  // Map rotation mode
  bool _alwaysNorth =
      true; // true = north always up, false = rotate with heading
  double? _lastHeading; // Track last heading for smooth rotation

  // Desired camera zoom while auto-follow is active. Set when the user taps
  // "center on position" and updated when the user pinch-zooms. Each auto-
  // follow GPS tick uses this as the animation target zoom — otherwise a tick
  // that arrives during the initial zoom animation cancels it (animateCamera
  // replaces in-flight animations), leaving the camera stuck at an
  // intermediate zoom and the marker off-center.
  double? _autoFollowDesiredZoom;

  // Bearing derivation state. geolocator's Position.heading is only reliable
  // at speed — on both Android (Location.getBearing() requires hasBearing()
  // and speed > 0) and iOS (CLLocation.course == -1 when invalid) it's
  // effectively 0 or -1 when stationary or walking slowly. We keep our own
  // anchor-to-current bearing as a fallback so the arrow/walk marker and
  // heading-mode map rotation behave correctly at low speeds.
  LatLng? _bearingAnchor; // last fix used as the bearing origin
  double? _computedHeading; // last known-good bearing in degrees 0..360

  // MeshMapper overlay toggle (on by default)
  bool _showMeshMapperOverlay = true;

  // Region boundary overlay toggle (on by default)
  bool _showRegionBorders = true;

  // Repeater pins toggle (on by default). When false, _syncRepeaterSymbols
  // pushes an empty FeatureCollection so the pins clear without touching the
  // layer styling (see #347).
  bool _showRepeaters = true;

  // Rotation lock (disable rotation gestures while keeping pinch-to-zoom)
  bool _rotationLocked = false;

  // Map navigation trigger tracking (from log screen)
  int _lastNavigationTrigger = 0;

  // History session map view tracking
  List<PingEventMarker>? _fittedHistory;

  // Ping focus mode — highlight connected repeaters when a marker is tapped
  LatLng? _focusedPingLocation;
  DateTime? _focusedPingTimestamp;
  List<_ResolvedRepeater> _focusedRepeaters = [];
  LatLng? _preFocusCenter;
  double? _preFocusZoom;
  bool _wasAutoFollowBeforeFocus = false;
  bool _wasRotatingBeforeFocus = false; // true if heading mode was active
  // True while ANY focus-style camera is engaged (ping focus OR a community
  // tile/repeater coverage view). The pre-focus snapshot above is saved ONCE on
  // the first entry and restored ONCE when the last view closes, so switching
  // directly between views animates only once and restores to the original view.
  bool _cameraFocusActive = false;

  /// The zoom a focus view or history fit last left the camera at, until the
  /// camera moves off it. See [_rememberCameraZoom].
  double? _transientZoomHeld;
  bool _focusPanelMinimized = false;
  dynamic _focusedPingSource; // TxPing | RxPing | DiscLogEntry | TraceLogEntry

  // A minimized cell-summary / repeater-detail popup, shown as a tappable pill
  // (parity with the ping-focus minimize). Separate from focus state so it can't
  // entangle focus mode; null when nothing is minimized.
  _MinimizedInfoPopup? _minimizedInfoPopup;

  // MapLibre style and overlay tracking.
  // Tracks the coverage host (the region or group code) we last rendered the
  // coverage overlay for. When the zone check succeeds after the style has
  // already loaded (e.g. first check failed with gps_inaccurate and a later
  // retry succeeded), _addCoverageOverlay would otherwise never re-run and the
  // coverage layer would stay missing.
  String? _lastOverlayHostCode;

  /// What the coverage overlay's tiles are fetched for: the host code AND the
  /// server it is a code on. The same code on another server (see
  /// [ServerConfig]) is a different overlay and must be rebuilt.
  static String? _overlayHostKey(AppStateProvider appState) {
    final code = appState.coverageHostCode;
    return code == null ? null : ServerConfig.scoped(code);
  }

  // Last coverage overlay opacity we pushed into MapLibre. Compared against
  // the current preference in _onCoverageOpacityNotify to detect slider
  // changes and apply them live via _applyCoverageOverlayOpacity (no layer
  // rebuild needed).
  double? _lastAppliedCoverageOpacity;
  // Set while _onCoverageOpacityNotify has an apply in flight.
  // _applyCoverageOverlayOpacity only records the new value AFTER both awaited
  // setLayerProperties calls, and the listener runs on every provider notify
  // (GPS at ~2 Hz, the passive-RX storm at 10-20/sec), so without this a single
  // slider step fires duplicate platform calls and duplicate log lines for the
  // whole round trip.
  bool _coverageOpacityApplyInFlight = false;
  // Guard flag that coalesces multiple overlay-refresh triggers (zone and
  // pref changes) in the same frame into a single post-frame callback.
  // Without this, two watchers can schedule concurrent _refreshCoverageOverlay
  // runs whose remove/add calls interleave and produce "Source already exists"
  // errors in the native log.
  bool _coverageRefreshScheduled = false;

  // Coverage overlay IDs: each refresh allocates fresh suffixed IDs so
  // a remove+add sequence never collides with a stale native source.
  String? _activeCoverageSourceId;
  String? _activeCoverageLayerId;
  int _coverageBufferCounter = 0;
  // Guards against opening two GRID SUMMARY sheets when both the feature-tap and
  // the onMapClick hit-test fire for the same coverage cell tap.
  bool _cellSummaryShowing = false;
  // True from a tile tap until the cell popup (pill OR sheet) is closed — gates
  // drawing the footprint highlight so it isn't drawn after a dismiss. Cleared
  // in _clearCellHighlight (the teardown for both the pill and the sheet).
  bool _cellPopupActive = false;
  int _cellGeneration = 0;
  bool _respondersExpanded = false;
  bool _sightingsExpanded = false;
  final _squareDetails = ValueNotifier<Future<CoverageJson?>?>(null);
  final _coverageView =
      ValueNotifier<CoverageView?>(null);
  void Function()? _refreshOpenSquare;
  Timer? _graphPoll;
  Timer? _graphExpiry;
  String? _squareRevision;
  String? _graphHost;
  int _graphGeneration = 0;

  // Only the active overlay probes server support. The revision covers
  // evidence as well as colour changes, including a roll to the prior graph.
  void _watchGraph(AppStateProvider app, {bool force = false}) {
    if (!ServerConfig.dynamicCoverage || !mounted ||
        _appLifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final host = app.coverageHostCode;
    if (host != _graphHost || force) {
      if (host != _graphHost && _graphHost != null) {
        app.setOverlayGraph(null);
        _squareRevision = null;
      }
      _graphExpiry?.cancel();
      _enforceGraphDeadline(app);
      _graphHost = host;
      _graphPoll?.cancel();
      final generation = ++_graphGeneration;
      if (host != null && host.isNotEmpty) {
        _checkGraph(app, host, generation);
      }
    }
    _updateCoverageView(app);
  }

  void _enforceGraphDeadline(AppStateProvider app) {
    final remaining = coverageGraphRemaining(app.overlayGraph, DateTime.now());
    if (remaining == null) return;
    if (remaining > Duration.zero) {
      _graphExpiry = Timer(remaining, () {
        if (mounted) _watchGraph(app, force: true);
      });
      return;
    }
    app.setOverlayGraph(null);
    _updateCoverageView(app);
    if (_activeCoverageLayerId != null) _refreshCoverageOverlay(app);
  }

  void _updateCoverageView(AppStateProvider app) {
    final view = app.coverageOverlayContext;
    final graph = app.overlayGraph;
    final next = view == null || graph == null ? null :
        (graph: graph, view: view, poll: _coverageView.value?.poll ?? 0);
    if (next == _coverageView.value) return;
    _coverageView.value = next;
    _refreshOpenSquare?.call();
  }

  Future<void> _checkGraph(AppStateProvider app, String host, int generation) async {
    final fetched = await app.fetchOverlayGraph(host);
    final remaining = coverageGraphRemaining(fetched, DateTime.now());
    final graph = remaining != null && remaining <= Duration.zero ? null : fetched;
    if (!mounted || generation != _graphGeneration ||
        app.coverageHostCode != host) {
      return;
    }
    _graphPoll = Timer(const Duration(minutes: 5), () {
      if (mounted && _activeCoverageLayerId != null) {
        _watchGraph(app, force: true);
      } else {
        _graphHost = null;
      }
    });
    if (app.overlayGraph == graph) {
      if (graph != null) {
        final current = _coverageView.value;
        if (current != null) {
          _coverageView.value = (graph: graph, view: current.view, poll: current.poll + 1);
        }
        _refreshOpenSquare?.call();
      }
      return;
    }
    _graphExpiry?.cancel();
    _squareRevision = null;
    app.setOverlayGraph(graph);
    _enforceGraphDeadline(app);
    _updateCoverageView(app);
    // Rebuild the overlay on any graph change including capability loss.
    if (_activeCoverageLayerId != null) await _refreshCoverageOverlay(app);

  }

  // Grid size is baked into the tile URL and the CVD palette into the layer
  // paint; a change to either rebuilds the overlay via the build watcher.
  int? _lastAppliedGridSize;
  String? _lastAppliedCvd;

  /// The radio preset filter key the overlay was last built with (Task: the
  /// preset filter is baked into the tile URL like the grid size). Null
  /// means unfiltered.
  String? _lastAppliedRadioKey;
  int? _lastAppliedRecentDays;
  // Session coverage patch: a GeoJSON layer carrying the user's own
  // freshly-pinged cells ON TOP of the base overlay; the base layer's copies
  // of those cells are hidden via setFilter so translucent fills never stack.
  // The base source is never swapped during a session — only the patch
  // updates, so nothing visibly changes except the changed cells.
  static const String _patchSourceId = 'meshmapper-coverage-patch';
  static const String _patchLayerId = 'meshmapper-coverage-patch-layer';
  bool _patchLayerReady = false;

  /// Serializes every coverage overlay/patch style mutation. These flows are
  /// multi-await sequences whose ready-flags are checked before the first
  /// await; two of them interleaving (the zone-transfer rebuild racing the
  /// post-upload patch refresh) double-added the patch source and crashed at
  /// a region boundary (#495), and the same class of race froze the GPS puck
  /// when its duplicate install failed permanently (#482). Entry points
  /// enqueue; the *Locked bodies and the helpers they call must never
  /// enqueue, or they deadlock the gate.
  final SerialTaskGate _coverageGate = SerialTaskGate();

  // Tap-to-highlight overlay: a fill layer painting the clicked cell's
  // (2·blob+1)² block (3×3 Detailed / 1 cell Simplified), centred on the tapped
  // tile, in one uniform dominant colour while the coverage backdrop dims
  // (web highlightSpotCoverage parity). Installed once (empty); populated on a
  // cell tap and cleared to empty when the summary sheet closes — no per-tap
  // layer churn.
  static const String _cellHighlightSourceId = 'meshmapper-cell-highlight';
  static const String _cellHighlightLayerId = 'meshmapper-cell-highlight-layer';
  bool _cellHighlightReady = false;
  // While a tapped cell's footprint is shown, the coverage backdrop is dimmed so
  // the bright footprint pops (parity with the web's spot-click). True between
  // _showCellFootprint and _clearCellHighlight; gates the opacity restore and
  // suppresses the build-method opacity-sync (which would otherwise un-dim).
  bool _coverageDimmedForCell = false;
  // Below this zoom, coverage cells are only a pixel or two wide, so a tile tap
  // is almost always accidental — ignore cell taps when zoomed further out (a
  // 300 m cell is ~8 px at z11, ~16 px at z12). Tune if needed.
  static const double _kMinCellTapZoom = 12.0;
  // Same backdrop dim while a selected repeater's coverage cells/lines are shown
  // (Feature B, web `drawRepeaterCoverageFromCache` parity). True between
  // _drawRepeaterCoverage and _clearRepeaterIsolation; gates the opacity restore
  // and suppresses the build-method opacity-sync.
  bool _coverageDimmedForRepeater = false;
  static const double _kCellHighlightFadeOpacity = 0.15;
  int _lastAppliedPatchVersion = -1;
  bool _styleLoaded = false;
  bool _hasStyleLoadedOnce =
      false; // True after first onStyleLoadedCallback (prevents re-centering on style switch)

  // Tracks the last marker data version we synced to native annotations.
  // The build() method computes a version hash from app state and only triggers
  // _syncAllAnnotations when the hash changes (avoiding unnecessary diff work).
  int _lastMarkerDataVersion = -1;
  // Serializes concurrent _syncAllAnnotations runs. Without this, a second
  // build() can fire a sync while the previous one is still awaiting platform
  // calls — both would mutate _coverageSymbols / _distanceLabelSymbols, and
  // the older sync's cleanup loop would remove symbols the newer sync just
  // added. The flag causes re-entrant post-frame callbacks to bail; after the
  // in-flight sync finishes, the finally block checks if the data version
  // advanced during the run and triggers a rebuild if so.
  bool _syncInFlight = false;

  // GPS marker sync runs on its own gate, separate from _syncAllAnnotations.
  // GPS position is camera/sensor state — it changes every tick during
  // auto-follow but the marker data (repeaters, pings, focus) does not.
  // Routing GPS through _syncAllAnnotations made setGeoJsonSource fire on
  // every tick, which triggered MapLibre's global symbol-collision recalc
  // and made base-style POI labels flicker. Splitting the gates keeps
  // _syncGpsSymbol cheap and lets _syncAllAnnotations idle when nothing
  // marker-related has changed.
  int _lastGpsSyncVersion = -1;
  bool _gpsSyncInFlight = false;

  // Tile load failure detection — shows a banner if map tiles haven't loaded
  // within a timeout after style load. Cleared when onMapIdle fires.
  // Only surfaces the banner after 3 consecutive timeouts to avoid confusing
  // users with transient failures.
  int _consecutiveTileLoadFailures = 0;
  static const _tileLoadFailureThreshold = 3;

  /// Tracks the last-applied mapTilesEnabled value so we can detect changes
  /// in _buildMap and call setOffline() without a full style reload.
  bool? _lastMapTilesEnabled;
  Timer? _tileLoadTimeoutTimer;
  static const _tileLoadTimeoutSeconds = 8;

  // Re-entrance guard for _onStyleLoaded. The iOS plugin can fire
  // onStyleLoadedCallback multiple times during a single style switch,
  // which causes the sync logic to race against itself. This flag bails
  // any nested call.
  bool _styleLoadInProgress = false;
  final CoalescedAsyncRunner _styleLoadRunner = CoalescedAsyncRunner();

  // Serializes region border rebuilds. The style restore and the build()
  // watcher can both ask at once; overlapping remove-then-add runs raced
  // into sourceAlreadyExists and could leave the border line missing.
  final CoalescedAsyncRunner _regionBorderRunner = CoalescedAsyncRunner();

  // Monotonic counter for the Android deferred style re-sync. Bumped when a
  // style reload BEGINS (a new styleString handed to MapLibreMap), at the
  // start of every _restoreStyle, and again when a re-sync is armed at the end
  // of one. The delayed callback bails when the generation it captured no
  // longer matches, meaning a newer style load superseded it. Bumping at the
  // start matters: a callback armed by the previous load would otherwise pass
  // all its checks while the next restore is still mid-flight, pushing into a
  // style whose cluster layers do not exist yet (so the coverage fill, with no
  // belowLayerId to anchor to, lands above the repeater stack).
  int _androidStyleResyncGen = 0;

  // Style URL last handed to MapLibreMap. A change is the true start of a
  // style reload: the plugin's didUpdateWidget fires a native setStyle that
  // wipes every source and layer long before onStyleLoadedCallback fires.
  String? _lastStyleUrl;

  // True only after _setupRepeaterClusterLayers has finished creating the
  // cluster GeoJSON source AND all 3 layers. Set to false at the start of
  // each style load. Used as an additional guard for build()-triggered post-
  // frame syncs so they don't race ahead of source creation and try to call
  // setGeoJsonSource on a source that doesn't exist yet (which produces the
  // "Failed to update repeater source: sourceNotFound" error at startup).
  bool _clusterLayersReady = false;

  // True while the focus-lines source + 1-2 line layers are installed in the
  // current style. Lets _updateFocusLines short-circuit when there's nothing
  // to remove and nothing to add — touching MapLibre's layer stack (even with
  // no-op removes that hit try/catch) crosses the platform channel and can
  // nudge the symbol-collision pass.
  bool _focusLinesInstalled = false;

  // Community coverage connection lines/cells (tap a tile -> fan out to heard
  // repeaters; tap a repeater -> its coverage cells + lines). Install-once empty
  // layers, updated in place via setGeoJsonSource. Separate from the focus-mode
  // lines (which key off _focusedPingLocation and are rebuilt by
  // _syncAllAnnotations) so the two features never wipe each other.
  bool _coverageLinesInstalled = false;
  bool _coverageCellsInstalled = false;
  // The selected repeater's coverage lines, kept while its cells are on the
  // map (cleared with them in _clearCoverageCells) so the Repeater Coverage
  // Lines switch can redraw or clear them without a reselect.
  RepeaterCoverageLines? _repeaterCoverageLines;
  // The switch value _onRepeaterCoverageLinesNotify last saw, so it acts only
  // on a flip and not on every provider notify.
  bool? _lastSeenShowRepeaterCoverageLines;
  // Set while a tapped cell's fan-out is shown: the repeater ids that heard the
  // cell's pings. Non-null -> _buildRepeaterFeatureCollection hides every
  // repeater NOT in the set (web fades-but-keeps; the app hides for consistency
  // with focus/isolation). Built from the capped endpoints. Null = inactive.
  Set<String>? _coverageHeardRepeaterIds;
  // Distance-label pills for the cell fan-out lines (own tracking, mirrors the
  // focus-mode distance labels but keyed by endpoint lat/lon at 6dp).
  final Map<String, Symbol> _coverageDistanceLabelSymbols = {};
  final Set<String> _registeredCoverageLabelImages = {};
  final Map<String, Size> _registeredCoverageLabelImageSizes = {};

  // Native annotation tracking — populated by sync methods.
  // Maps from app-state IDs to MapLibre Symbol/Line objects so we can diff
  // (add new, update existing, remove deleted) on each data version change.
  // NOTE: repeaters do NOT use the annotation manager — they live in a custom
  // cluster-enabled GeoJSON source so MapLibre can group nearby markers into
  // count bubbles at low zoom. See _setupRepeaterClusterLayers().
  Timer? _scopePulse;
  final Map<String, Symbol> _coverageSymbols = {}; // key: "{type}_{ts.ms}"
  // Last-applied visual signature (iconImage|iconSize) per coverage symbol.
  // A symbol's geometry is baked into its key, so only icon image/size can
  // change after creation (TX red→green on echo, focus enlarge). We skip the
  // native updateSymbol round-trip when the signature is unchanged — without
  // this, every sync re-pushed ALL accumulated symbols (O(n)/event), which
  // made marker/ping display lag grow with session length. See _syncCoverageSymbols.
  final Map<String, String> _coverageSymbolSig = {};
  // Per-key render order: a monotonic counter assigned on first sight, so a
  // newer symbol always sorts above an older one. Replaces a timestamp-derived
  // sort key that overflowed float32 (the native symbol-sort-key) and quantized
  // recent pings into ~4s buckets, stacking simultaneous RX unpredictably.
  final Map<String, int> _coverageZIndex = {};
  int _coverageZCounter = 0;
  // GPS puck lives in its OWN dedicated GeoJSON source + symbol layer rendered
  // ABOVE every other layer (coverage fills/pins, repeaters), so it is always on
  // top by LAYER ORDER — not by competing for a symbol-sort-key inside the shared
  // annotation source. Keeping it out of that shared source also removes the
  // one-frame blink where a freshly-added coverage pin painted over the puck
  // during the source's full re-layout (the old `_gpsZIndex` sort-key approach).
  // Installed via _ensureGpsPuckLayer (re-installed on style reload, see
  // _onStyleLoaded) and updated in place via setGeoJsonSource.
  static const String _gpsPuckSourceId = 'gps-puck-source';
  static const String _gpsPuckLayerId = 'gps-puck-layer';
  bool _gpsPuckLayerInstalled = false;
  final Set<String> _registeredGpsImages = {};
  final Map<String, Symbol> _distanceLabelSymbols =
      {}; // key: focused repeater id
  // Per focused-repeater metadata used by the collision-avoidance reflow:
  // the image size (for hit-box overlap tests) and the repeater lat/lon (so
  // we can slide the label along the ping→repeater line at a new parameter t).
  final Map<String, Size> _distanceLabelImageSize = {};
  final Map<String, LatLng> _distanceLabelRepeaterPos = {};
  // Tracks distance-label image names we've registered via addImage, so the
  // style-reload path can drop stale names from the map's image cache if ever
  // needed. Right now we just re-addImage on each sync (idempotent).
  final Set<String> _registeredDistanceLabelImages = {};
  final Map<String, Size> _registeredDistanceLabelImageSizes = {};
  // Detailed-mode baked repeater chip image names already registered via
  // addImage (deduped by "repchip_{status}_{hop}_{hex}"). Lazily grown by
  // _ensureRepeaterChipImages; cleared on style reload (native drops images).
  final Set<String> _registeredChipImages = {};

  // Cluster presence-dot strips registered so far, by image name. Grown lazily
  // by _ensureRepeaterDotImages and cleared on style reload with the chips,
  // because a native style teardown drops every registered image.
  final Set<String> _registeredDotImages = {};

  // When true, _syncAllAnnotations skips _updateFocusLines and
  // _syncDistanceLabels so the 500ms zoom-to-fit animation runs without
  // contention from heavy native platform calls. The deferred work runs
  // after the animation settles via _activatePingFocus's delayed callback.
  bool _focusSyncDeferred = false;

  // Repeater cluster source/layer IDs (custom GeoJSON layer with cluster: true)
  static const _repeaterSourceId = 'repeaters-source';
  static const _repeaterIndividualLayerId = 'repeaters-individual';
  static const _repeaterClusterBubbleLayerId = 'repeaters-cluster-bubble';
  static const _repeaterClusterDotsLayerId = 'repeaters-cluster-dots';
  static const _repeaterClusterCountLayerId = 'repeaters-cluster-count';
  static const _repeaterClusterHitLayerId = 'repeaters-cluster-hit';

  // Spiderfy source/layer IDs — non-clustered shadow source rendering spread
  // markers + leader lines for stacked repeaters that won't separate by zoom.
  static const _spiderSourceId = 'spider-source';
  static const _spiderLineLayerId = 'spider-leader-lines';
  static const _spiderSymbolLayerId = 'spider-symbols';
  // Matches the main source's clusterRadius (50px). Reused by the spiderfy
  // group-detection logic: pairs of repeaters within `clusterRadius × m/px
  // at the user's max zoom` of each other will visually overlap even when
  // fully zoomed in, so they're the candidates that won't be separated by
  // additional zoom and need to be spread apart instead.
  //
  // This is ALSO the value handed to the cluster source as `clusterRadius`,
  // and the one `clusterExpansionZoom` inverts to find the zoom a tap should
  // jump to. All three have to be the same number or the tap rule starts
  // describing a map that does not exist.
  static const double _clusterRadiusPx = 50;
  static const double _spiderInnerRadiusPx = 44;
  static const double _spiderOuterRadiusPx = 80;
  static const double _leaderLineEndShortenPx = 8;
  // Camera-zoom delta past which an open spider must collapse (positions are
  // pixel-radius derived and become wrong if the user zooms far enough).
  static const double _spiderCollapseZoomDelta = 0.25;

  // Regional boundary layer from the /border API.
  static const _regionBorderSourceId = 'region-border-source';
  static const _regionBorderLineLayerId = 'region-border-line';
  static const _regionBorderLabelLayerId = 'region-border-label';
  int _lastRegionBorderRevision = -1;

  // Tracks which marker style preference the coverage images are currently
  // registered for. When the user changes their preference, we re-register.
  String? _registeredCoverageStyle;

  // True after _registerMapImages() finishes — gates symbol creation.
  bool _imagesRegistered = false;

  // Last bearing seen by camera listener (for non-rotating GPS counter-rotation)
  double _lastBearing = 0;

  // Spiderfy state — when non-null, a stack of stacked repeaters has been
  // fanned out around _spiderCenter into the shadow `spider-source`.
  // Lifecycle: set by _spiderfy(), cleared by _collapseSpider().
  LatLng? _spiderCenter;
  List<Repeater> _spiderRepeaters = const [];
  // Captured on _spiderfy() so _onCameraChanged can detect a zoom delta past
  // _spiderCollapseZoomDelta and collapse (positions become invalid).
  double? _spiderOpenedAtZoom;

  // Repeater isolation — when non-null, ONLY this repeater is shown on the map;
  // every other repeater is skipped in _buildRepeaterFeatureCollection (web
  // parity: clicking a repeater hides the rest). Set when a single repeater's
  // detail sheet opens, cleared when it closes/minimizes or on empty-map tap.
  String? _isolatedRepeaterId;

  // Center and zoom of the world view the map opens on when neither a GPS fix
  // nor a saved last position is known. The first fix then zooms in from it.
  static const LatLng _defaultCenter = LatLng(20.0, 0.0);
  static const double _worldViewZoom = 0.5;
  static const double _defaultZoom = 15.0; // Closer zoom for driving

  // The map is not created until startup has checked for a saved last
  // position (or a fix arrived), so its one-shot initial camera is the user's
  // area rather than a placeholder. This timer is the backstop if that check
  // never reports back.
  static const Duration _startupGateTimeout = Duration(seconds: 3);
  Timer? _startupGateTimer;
  bool _startupGateExpired = false;
  bool _mapCreated = false;
  // True while the map sits on the world view it opened on: the min zoom is
  // relaxed to allow it, and the first zoom-in animates more slowly.
  bool _worldViewActive = false;

  Duration get _startupZoomDuration => _worldViewActive
      ? const Duration(milliseconds: 1800)
      : const Duration(milliseconds: 500);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startupGateTimer = Timer(_startupGateTimeout, () {
      if (mounted && !_mapCreated) setState(() => _startupGateExpired = true);
    });
    _appLifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    // Coverage-patch updates are driven by a DIRECT provider listener, not the
    // build() watchers: when the device sits still nothing else rebuilds this
    // widget, and a patch that waits for the next rebuild only appears after
    // the user happens to touch the map.
    _patchProviderRef = context.read<AppStateProvider>();
    _patchProviderRef!.addListener(_onCoveragePatchNotify);
    // GPS position drives camera-follow / heading / puck via a DIRECT listener
    // (not build()): the camera follows every tick WITHOUT rebuilding the map,
    // which would relayout the iOS platform view (~28 ms/tick). See
    // _handleGpsPosition. GPS notifies no longer bump mapRevision, so the map's
    // Selector doesn't rebuild on position.
    _patchProviderRef!.addListener(_onPositionNotify);
    // Coverage overlay opacity is UI-only state that must not bump mapRevision
    // (a rebuild per slider step would relayout the platform view), so it needs
    // a direct listener too. See _onCoverageOpacityNotify.
    _patchProviderRef!.addListener(_onCoverageOpacityNotify);
    _patchProviderRef!.addListener(_onCoverageFilterNotify);
    // The Repeater Coverage Lines switch does not bump mapRevision either.
    _lastSeenShowRepeaterCoverageLines =
        _patchProviderRef!.preferences.showRepeaterCoverageLines;
    _patchProviderRef!.addListener(_onRepeaterCoverageLinesNotify);
    if (ServerConfig.isAlpha) {
      _lastClear = _patchProviderRef!.markerClearRevision;
      _patchProviderRef!.addListener(_onMarkersCleared);
    }
  }

  AppStateProvider? _patchProviderRef;
  int _lastClear = 0;

  void _onMarkersCleared() {
    final app = _patchProviderRef;
    if (!mounted || app == null || app.markerClearRevision == _lastClear) return;
    _lastClear = app.markerClearRevision;
    if (!app.viewingHistorySession) _dismissPingFocus();
  }


  /// Fires on every provider notify; applies a flipped Repeater Coverage Lines
  /// switch to the selected repeater straight away (web
  /// `mmRedrawSelectedCoverage` parity), no rebuild. Leaves the lines layer
  /// alone unless the selected repeater's own lines are drawn: a tapped tile's
  /// fan-out shares the layer and the switch does not cover it.
  void _onRepeaterCoverageLinesNotify() {
    final appState = _patchProviderRef;
    if (appState == null || !mounted) return;
    final show = appState.preferences.showRepeaterCoverageLines;
    if (show == _lastSeenShowRepeaterCoverageLines) return;
    _lastSeenShowRepeaterCoverageLines = show;
    final drawn = _repeaterCoverageLines;
    final segments = repeaterCoverageLinesAfterSwitch(drawn,
        show: show,
        selectedRepeaterId: _isolatedRepeaterId,
        tileSelected: _cellPopupActive);
    if (drawn == null || segments == null) return;
    debugLog('[COVERAGE] repeater coverage lines ${show ? 'on' : 'off'}: '
        '${segments.length} drawn');
    _updateCoverageLines(segments, drawn.lat, drawn.lon, width: 1.5);
  }

  /// Auth/release can change the effective window on a UI-only notify.
  /// Observe it directly so the memoized map never keeps a regional override.
  void _onCoverageFilterNotify() {
    final appState = _patchProviderRef;
    if (appState == null || !mounted || !_isMapReady || !_styleLoaded) return;
    if (ServerConfig.dynamicCoverage && _activeCoverageLayerId != null &&
        (_graphHost != appState.coverageHostCode ||
         (_coverageView.value != null &&
          _coverageView.value?.view != appState.coverageOverlayContext))) {
      scheduleMicrotask(() => _watchGraph(appState));
    }
    if (_lastAppliedRecentDays == appState.coverageOverlayDays) return;
    _lastAppliedRecentDays = appState.coverageOverlayDays;
    appState.clearCoveragePatch();
    _clearCoverageConnections();
    if (_coverageRefreshScheduled) return;
    _coverageRefreshScheduled = true;
    scheduleMicrotask(() async {
      _coverageRefreshScheduled = false;
      if (!mounted || !_isMapReady || !_styleLoaded) return;
      await _refreshCoverageOverlay(appState);
    });
  }

  void _onCoveragePatchNotify() {
    final appState = _patchProviderRef;
    if (appState == null || !mounted) return;
    if (appState.coveragePatchVersion == _lastAppliedPatchVersion) return;
    if (!_isMapReady || !_styleLoaded) return;
    _lastAppliedPatchVersion = appState.coveragePatchVersion;
    _applyCoveragePatch(appState);
  }

  /// Fires on every provider notify; drives real-time camera-follow + GPS puck
  /// from the current position without rebuilding the map. Heavy work inside is
  /// version-gated, so non-position notifies are a cheap no-op.
  void _onPositionNotify() {
    final appState = _patchProviderRef;
    if (appState == null || !mounted) return;
    _handleGpsPosition(appState);
  }

  /// Fires on every provider notify; pushes a changed coverage overlay opacity
  /// straight into the live fill layers via the controller, no rebuild.
  ///
  /// This CANNOT be a build() watcher. The map is isolated behind the memoized
  /// mapRevision Selector (home_screen._buildMapSelector) and the opacity
  /// preference is UI-only state that deliberately does not bump mapRevision,
  /// so build() never re-runs when the slider moves. The value then only
  /// reached MapLibre on the next full overlay rebuild (#434).
  ///
  /// Skipped while ping focus mode is active (focus forces opacity to 0 and
  /// _dismissPingFocus restores the preference value directly) and while a
  /// tapped cell or an isolated repeater dims the backdrop, or this would
  /// un-dim it mid-sheet.
  void _onCoverageOpacityNotify() {
    final appState = _patchProviderRef;
    if (appState == null || !mounted) return;
    if (!_isMapReady || !_styleLoaded) return;
    if (_focusedPingLocation != null) return;
    if (_coverageDimmedForCell || _coverageDimmedForRepeater) return;
    if (_coverageOpacityApplyInFlight) return;
    final wanted = appState.preferences.coverageOverlayOpacity;
    if (_lastAppliedCoverageOpacity == null ||
        _lastAppliedCoverageOpacity == wanted) {
      return;
    }
    _coverageOpacityApplyInFlight = true;
    _applyCoverageOverlayOpacity(wanted).whenComplete(() {
      _coverageOpacityApplyInFlight = false;
      if (!mounted) return;
      // A slider step that landed mid-flight was dropped by the guard above.
      // Re-check so the final value still lands when no further notify follows
      // (e.g. sitting in Settings, not wardriving). Gated on the apply having
      // actually succeeded: on failure _lastAppliedCoverageOpacity is unchanged
      // and re-running would spin forever.
      if (_lastAppliedCoverageOpacity == wanted) _onCoverageOpacityNotify();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasBackground = _appLifecycleState != AppLifecycleState.resumed;
    _appLifecycleState = state;

    if (state != AppLifecycleState.resumed) {
      _graphPoll?.cancel();
      _graphExpiry?.cancel();
      _graphGeneration++;
      _graphHost = null;
      // Going to background — block camera animations immediately.
      _cameraAnimationReady = false;
    } else if (wasBackground && _isMapReady) {
      if (ServerConfig.dynamicCoverage && _activeCoverageLayerId != null) {
        _watchGraph(context.read<AppStateProvider>(), force: true);
      }
      // Resuming from background — GL surface needs a frame to restore
      // before constrainCameraAndZoomToBounds can project without NaN.
      _cameraAnimationReady = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _cameraAnimationReady = true;
          _recoverCoverageOverlayIfNeeded();
          // Markers that arrived while backgrounded were skipped because the
          // build() marker-sync is gated on _cameraAnimationReady (and left
          // _lastMarkerDataVersion stale). Now that the gate is open, force a
          // rebuild so build() detects the version diff and syncs the
          // accumulated pins — otherwise they don't render until the next
          // mapRevision bump (the next ping).
          setState(() {});
        }
      });
    }
  }

  /// Re-add the coverage overlay if it should be visible but was lost during
  /// a background/foreground transition.
  void _recoverCoverageOverlayIfNeeded() {
    if (_activeCoverageSourceId != null) return;
    if (!_showMeshMapperOverlay) return;
    final appState = context.read<AppStateProvider>();
    if (!appState.preferences.mapTilesEnabled) return;
    if (appState.coverageHostCode == null ||
        appState.coverageHostCode!.isEmpty) {
      return;
    }
    debugLog('[MAP] Recovering coverage overlay after app resume');
    _addCoverageOverlay(appState);
  }

  @override
  void dispose() {
    _scopePulse?.cancel();
    _graphPoll?.cancel();
    _graphExpiry?.cancel();
    _coverageView.dispose();
    _squareDetails.dispose();
    final controller = _mapController;
    // Invalidate the field before any async restore helper can resume. Those
    // helpers dereference the field after awaits, so they fail closed here;
    // keep the local only for listener cleanup below.
    _mapController = null;
    _startupGateTimer?.cancel();
    _styleLoadRunner.cancel();
    _regionBorderRunner.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _patchProviderRef?.removeListener(_onCoveragePatchNotify);
    _patchProviderRef?.removeListener(_onPositionNotify);
    _patchProviderRef?.removeListener(_onCoverageOpacityNotify);
    _patchProviderRef?.removeListener(_onCoverageFilterNotify);
    _patchProviderRef?.removeListener(_onRepeaterCoverageLinesNotify);
    if (ServerConfig.isAlpha) {
      _patchProviderRef?.removeListener(_onMarkersCleared);
    }
    _tileLoadTimeoutTimer?.cancel();
    if (controller != null) {
      controller.removeListener(_onCameraChanged);
      // Symbol/feature tap listeners are registered in _onMapCreated onto
      // separate callback collections that ChangeNotifier.dispose() does NOT
      // clear. Remove them explicitly so an in-flight tap that gets queued
      // before the platform channel is torn down can't reach into a disposed
      // State. try/catch swallows the edge case where _onMapCreated never ran.
      try {
        controller.onSymbolTapped.remove(_handleSymbolTap);
      } catch (_) {}
      try {
        controller.onFeatureTapped.remove(_handleFeatureTap);
      } catch (_) {}
    }
    super.dispose();
  }

  /// Camera change listener — fires every frame during pan/zoom (because
  /// trackCameraPosition: true is set on MapLibreMap). With native annotations,
  /// the markers themselves don't need a per-frame rebuild — they're rendered
  /// by the native map engine and stay in sync automatically. The only thing
  /// we still need to do here is update the GPS marker's iconRotate when the
  /// camera bearing changes, because for rotating styles (arrow/walk/chomper)
  /// iconRotate = heading - bearing and the bearing animates continuously in
  /// heading mode. Throttled by a small bearing delta to avoid spamming
  /// updateSymbol.
  void _onCameraChanged() {
    if (!mounted || _mapController == null) return;
    final pos = _mapController!.cameraPosition;
    if (pos == null) return;

    // If a spider is open and the user has zoomed past the collapse-delta
    // threshold, drop the spider — pixel-radius spread positions are now wrong
    // for the new zoom. Pure pan never crosses this threshold (zoom doesn't
    // change), so the spider follows pan naturally via its geo coordinates.
    // Once `_spiderCenter` is null after collapse, this branch no-ops.
    if (_spiderCenter != null && _spiderOpenedAtZoom != null) {
      if ((pos.zoom - _spiderOpenedAtZoom!).abs() > _spiderCollapseZoomDelta) {
        _collapseSpider();
      }
    }

    if ((pos.bearing - _lastBearing).abs() < 0.5) return;
    _lastBearing = pos.bearing;
    _updateGpsSymbolRotation();
  }

  @override
  void didUpdateWidget(MapWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    // When padding changes (panel opened/closed/minimized/orientation change), re-center if auto-following
    final paddingChanged =
        widget.bottomPaddingPixels != oldWidget.bottomPaddingPixels ||
            widget.rightPaddingPixels != oldWidget.rightPaddingPixels;
    if (paddingChanged) {
      debugLog('[MAP CENTER] didUpdateWidget padding change: '
          'bottom ${oldWidget.bottomPaddingPixels}->${widget.bottomPaddingPixels} '
          'right ${oldWidget.rightPaddingPixels}->${widget.rightPaddingPixels} '
          '_autoFollow=$_autoFollow _isMapReady=$_isMapReady '
          '_lastGpsPosition=${_lastGpsPosition != null}');
    }
    if (paddingChanged &&
        _autoFollow &&
        _isMapReady &&
        _lastGpsPosition != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _autoFollow && _lastGpsPosition != null) {
          final double targetBearing =
              (!_alwaysNorth && _computedHeading != null)
                  ? _computedHeading!
                  : 0.0;
          final double targetZoom = _autoFollowDesiredZoom ??
              _mapController?.cameraPosition?.zoom ??
              _defaultZoom;
          final adjustedPosition = _offsetPositionForPadding(
            _lastGpsPosition!,
            widget.bottomPaddingPixels,
            widget.rightPaddingPixels,
            targetZoom,
            targetBearing,
          );
          final cam = _mapController?.cameraPosition;
          debugLog('[MAP CENTER] re-center after padding change: '
              'gps=(${_lastGpsPosition!.latitude.toStringAsFixed(6)},${_lastGpsPosition!.longitude.toStringAsFixed(6)}) '
              'target=(${adjustedPosition.latitude.toStringAsFixed(6)},${adjustedPosition.longitude.toStringAsFixed(6)}) '
              'deltaLat=${(adjustedPosition.latitude - _lastGpsPosition!.latitude).toStringAsFixed(6)} '
              'deltaLon=${(adjustedPosition.longitude - _lastGpsPosition!.longitude).toStringAsFixed(6)} '
              'zoom=${targetZoom.toStringAsFixed(2)} bearing=${targetBearing.toStringAsFixed(2)} '
              'curZoom=${cam?.zoom.toStringAsFixed(2)} curBearing=${cam?.bearing.toStringAsFixed(2)} '
              'alwaysNorth=$_alwaysNorth');
          _animateAutoFollowCamera(
            target: adjustedPosition,
            zoom: targetZoom,
            bearing: targetBearing,
          );
        }
      });
    }
  }

  /// Smoothly animate the map to a new position with zoom
  void _animateToPositionWithZoom(LatLng target, double targetZoom,
      {Duration duration = const Duration(milliseconds: 500)}) {
    if (_mapController == null ||
        !_isMapReady ||
        !mounted ||
        !_canAnimateCamera) {
      return;
    }
    // Guard against NaN/infinite/out-of-range coords — MapLibre's native LatLng
    // ctor throws (uncaught → SIGABRT) on invalid input. See isValidLatLng.
    if (!isValidLatLng(target.latitude, target.longitude)) {
      debugWarn('[MAP] Skipping camera move to invalid target '
          '(${target.latitude}, ${target.longitude})');
      return;
    }
    _mapController!.animateCamera(
      CameraUpdate.newLatLngZoom(target, targetZoom),
      duration: duration,
    );
  }

  /// Atomic auto-follow camera update: animates target, zoom, and bearing
  /// together in a single animateCamera call.
  ///
  /// Using separate animateCamera calls for position and rotation races —
  /// the second call cancels the first, so each GPS tick in heading mode
  /// lost either the pan or the rotation. Bundling everything into one
  /// newCameraPosition update avoids the race entirely and also keeps the
  /// initial zoom animation from being cancelled by the first auto-follow
  /// tick.
  void _animateAutoFollowCamera({
    required LatLng target,
    required double zoom,
    required double bearing,
    int durationMs = 300,
  }) {
    if (_mapController == null ||
        !_isMapReady ||
        !mounted ||
        !_canAnimateCamera) {
      return;
    }
    // Guard against NaN/infinite/out-of-range coords — MapLibre's native LatLng
    // ctor throws (uncaught → SIGABRT) on invalid input. See isValidLatLng.
    if (!isValidLatLng(target.latitude, target.longitude)) {
      debugWarn('[MAP] Skipping auto-follow camera move to invalid target '
          '(${target.latitude}, ${target.longitude})');
      return;
    }
    _mapController!.animateCamera(
      CameraUpdate.newCameraPosition(CameraPosition(
        target: target,
        zoom: zoom,
        bearing: bearing,
      )),
      duration: Duration(milliseconds: durationMs),
    );
  }

  // ===========================================================================
  // Shared focus-camera lifecycle (ping focus + tile/repeater coverage views)
  // ===========================================================================

  /// Animate the camera to fit [points] on screen (north-up, with room for the
  /// bottom sheet/pill). No-op with fewer than 2 valid points (nothing to frame).
  void _fitCameraToPoints(List<LatLng> points) {
    if (_mapController == null ||
        !_isMapReady ||
        !mounted ||
        !_canAnimateCamera) {
      return;
    }
    final valid =
        points.where((p) => isValidLatLng(p.latitude, p.longitude)).toList();
    if (valid.length < 2) return;

    double minLat = valid[0].latitude, maxLat = valid[0].latitude;
    double minLon = valid[0].longitude, maxLon = valid[0].longitude;
    for (final p in valid) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLon) minLon = p.longitude;
      if (p.longitude > maxLon) maxLon = p.longitude;
    }

    // Leave room for the bottom sheet/pill that accompanies focus views.
    final bottomPad = MediaQuery.of(context).size.height * 0.4;
    _animateFitBounds(
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
      leftPad: 60,
      topPad: 60,
      rightPad: 60,
      bottomPad: bottomPad,
    );
  }

  /// Fit the camera to a lat/lon box, guarding the two inputs MapLibre will
  /// choke on: a degenerate (zero-area) box and edge padding that exceeds the
  /// map's rendered size. Either yields a non-finite zoom that propagates into
  /// MapLibre's native `unproject` and aborts the app with an uncaught C++
  /// `LatLng` throw (SIGABRT) — the same failure mode as an invalid coordinate,
  /// which a plain lat/lon validity check does not catch. A degenerate box falls
  /// back to a plain center+zoom move; padding is clamped to the live map size.
  void _animateFitBounds({
    required double minLat,
    required double maxLat,
    required double minLon,
    required double maxLon,
    double leftPad = 60,
    double topPad = 60,
    double rightPad = 60,
    double bottomPad = 60,
  }) {
    if (_mapController == null ||
        !_isMapReady ||
        !mounted ||
        !_canAnimateCamera) {
      return;
    }
    final centerLat = (minLat + maxLat) / 2;
    final centerLon = (minLon + maxLon) / 2;

    // A single point (or coincident cluster) has no span to frame — center on it
    // instead of asking MapLibre to fit a zero-area box.
    if (isDegenerateBounds(minLat, maxLat, minLon, maxLon)) {
      _animateToPositionWithZoom(
          LatLng(centerLat, centerLon), 16.0 - _zoomEpsilon);
      return;
    }

    // Belt-and-suspenders: never hand MapLibre a non-finite corner.
    if (!isValidLatLng(minLat, minLon) || !isValidLatLng(maxLat, maxLon)) {
      debugWarn('[MAP] Skipping fit-bounds with invalid corners '
          '($minLat,$minLon)-($maxLat,$maxLon)');
      return;
    }

    final size = context.size ?? MediaQuery.of(context).size;
    final pad = clampFitPadding(
        leftPad, topPad, rightPad, bottomPad, size.width, size.height);

    _mapController!.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(minLat, minLon),
          northeast: LatLng(maxLat, maxLon),
        ),
        left: pad.left,
        top: pad.top,
        right: pad.right,
        bottom: pad.bottom,
      ),
      duration: const Duration(milliseconds: 500),
    );
  }

  /// Engage the shared focus camera: save the user's current camera / auto-follow
  /// / rotation ONCE (so a switch between focus views keeps the original
  /// snapshot), then lock north-up and stop following. Idempotent — a no-op when
  /// a focus camera is already active. Camera/follow/rotation ONLY: it does NOT
  /// touch the coverage overlay opacity or [isFocusModeActive] (each mode owns
  /// those).
  void _enterFocusCamera() {
    if (_cameraFocusActive) return;
    _cameraFocusActive = true;
    final pos = _mapController?.cameraPosition;
    _preFocusCenter = pos?.target;
    _preFocusZoom = pos?.zoom;
    _wasAutoFollowBeforeFocus = _autoFollow;
    _wasRotatingBeforeFocus = !_alwaysNorth;
    if (_autoFollow) _autoFollow = false;
    if (!_alwaysNorth) {
      _alwaysNorth = true;
      // Snap rotation to north instantly so the zoom-to-fit view is stable.
      if (_isMapReady && _mapController != null && _canAnimateCamera) {
        _mapController!.animateCamera(
          CameraUpdate.bearingTo(0),
          duration: const Duration(milliseconds: 1),
        );
      }
    }
  }

  /// Disengage the shared focus camera: animate back to the saved center/zoom and
  /// restore auto-follow / rotation (after the zoom-back settles). Idempotent.
  void _exitFocusCamera() {
    if (!_cameraFocusActive) return;
    _cameraFocusActive = false;
    // Before the zoom-back, so the saved center lands at the true map center.
    _clearFitPadding();
    final center = _preFocusCenter;
    final zoom = _preFocusZoom;
    final restoreFollow = _wasAutoFollowBeforeFocus && !_autoFollow;
    final restoreRot = _wasRotatingBeforeFocus && _alwaysNorth;
    if (center != null && zoom != null) {
      _animateToPositionWithZoom(center, zoom);
      // Defer follow/rotation restore so they don't clobber the zoom-back
      // animation mid-flight (both share the animation controller).
      if (restoreFollow || restoreRot) {
        Future.delayed(const Duration(milliseconds: 550), () {
          if (!mounted) return;
          setState(() {
            if (restoreFollow) _autoFollow = true;
            if (restoreRot) _alwaysNorth = false;
          });
        });
      }
    } else {
      setState(() {
        if (restoreFollow) _autoFollow = true;
        if (restoreRot) _alwaysNorth = false;
      });
    }
  }

  /// Android only: drop the edge padding a fit-to-box ([_animateFitBounds]) left
  /// on the native map. MapLibre Android keeps a `newLatLngBounds` padding as
  /// the map's viewport padding, and every later camera move (none carry a
  /// padding) keeps it, so the map center stays pushed up by the room left for
  /// the focus sheet. Auto-follow then adds its own control panel offset on top
  /// and the GPS marker lands near the top of the screen. iOS applies a fit's
  /// padding to that one move only, so it needs nothing here.
  void _clearFitPadding() {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_mapController == null || !_isMapReady || !_canAnimateCamera) return;
    debugLog('[MAP CENTER] clearing fit padding after focus view');
    _mapController!.updateContentInsets(EdgeInsets.zero).catchError((e) {
      debugLog('[MAP CENTER] clearing fit padding failed: $e');
    });
  }

  /// True while any focus view (ping focus, tile coverage, repeater coverage) is
  /// open. Drives [_exitFocusCameraIfDone] so a view switch (which clears the old
  /// view AFTER the new one is claimed) keeps the camera engaged.
  bool get _anyFocusViewActive =>
      _focusedPingLocation != null ||
      _cellPopupActive ||
      _isolatedRepeaterId != null;

  /// Restore the shared focus camera only when no focus view remains open.
  void _exitFocusCameraIfDone() {
    if (!_anyFocusViewActive) _exitFocusCamera();
  }

  /// Smoothly animate the map rotation to match heading
  /// MapLibre bearing is clockwise from north (same as GPS heading)
  void _animateToRotation(double targetHeading) {
    if (_mapController == null ||
        !_isMapReady ||
        !mounted ||
        _alwaysNorth ||
        !_canAnimateCamera) {
      return;
    }

    final currentBearing = _mapController!.cameraPosition?.bearing ?? 0;

    // Calculate shortest rotation path
    double delta = targetHeading - currentBearing;
    while (delta > 180) {
      delta -= 360;
    }
    while (delta < -180) {
      delta += 360;
    }

    // Skip if rotation change is very small (less than 2 degrees)
    if (delta.abs() < 2) return;

    _mapController!.animateCamera(
      CameraUpdate.bearingTo(targetHeading),
      duration: Duration(milliseconds: delta.abs() < 45 ? 300 : 500),
    );
  }

  /// Produce a reliable heading in degrees (0..360) from successive GPS fixes.
  ///
  /// Prefers `Position.heading` when the device is moving fast enough for the
  /// hardware bearing to be trustworthy; otherwise derives the bearing from
  /// the delta between the last anchor fix and the current one. Returns the
  /// last known-good value (possibly null) when we don't have enough motion
  /// yet. This exists because geolocator reports heading=0 (Android) or
  /// -1 (iOS) at rest and during slow/stop-and-go movement, which would
  /// otherwise leave the arrow/walk marker stuck pointing north.
  double? _computeHeading(Position p) {
    final here = LatLng(p.latitude, p.longitude);

    // Fast path: trust the GPS chip when it's actually moving.
    // geolocator reports speed in m/s. 1 m/s ≈ 3.6 km/h — slower than that,
    // the hardware bearing is either stale or not computed.
    final gpsHeading = p.heading;
    if (p.speed >= 1.0 && gpsHeading >= 0 && gpsHeading <= 360) {
      _bearingAnchor = here;
      _computedHeading = gpsHeading;
      return _computedHeading;
    }

    // Slow/stationary path: compute our own bearing once we have enough travel.
    if (_bearingAnchor == null) {
      _bearingAnchor = here;
    } else {
      final moved = Geolocator.distanceBetween(
        _bearingAnchor!.latitude,
        _bearingAnchor!.longitude,
        here.latitude,
        here.longitude,
      );
      if (moved >= 5.0) {
        final bearing = Geolocator.bearingBetween(
          _bearingAnchor!.latitude,
          _bearingAnchor!.longitude,
          here.latitude,
          here.longitude,
        );
        // bearingBetween returns -180..180; normalize to 0..360.
        _computedHeading = (bearing + 360) % 360;
        _bearingAnchor = here;
      }
    }

    return _computedHeading; // may be null until first meaningful motion
  }

  /// Offset a lat/lon position by screen pixels (to account for UI overlays).
  /// Shifts the camera target so the GPS marker sits in the visible (unpadded)
  /// part of the map:
  /// - bottomPadding > 0: camera shifts "screen-down" so marker appears toward
  ///   the top half (portrait with bottom panel open).
  /// - rightPadding > 0: camera shifts "screen-right" so marker appears toward
  ///   the left half (landscape with side panel open on the right).
  ///
  /// [atZoom] and [atBearing] override the current camera values. Callers that
  /// are *about* to animate the camera to a new zoom/bearing must pass the
  /// target values — otherwise the offset gets computed at an interpolated
  /// mid-animation value and the marker settles off-center.
  LatLng _offsetPositionForPadding(
    LatLng position,
    double bottomPadding, [
    double rightPadding = 0,
    double? atZoom,
    double? atBearing,
  ]) {
    if (_mapController == null || !_isMapReady) return position;
    if (bottomPadding <= 0 && rightPadding <= 0) return position;

    // MapLibre's internal projection uses 512-logical-px tile units (see
    // MapLibre style spec — vector and raster sources are reprojected onto a
    // 512px grid regardless of source tile size). The previous formula here
    // assumed 256-px tiles, which made every offset 2× too large and pushed
    // the GPS marker far above the visible-area centre.
    final zoom = atZoom ?? _mapController!.cameraPosition?.zoom ?? _defaultZoom;
    final metersPerPixel = 40075000 /
        (512 * math.pow(2, zoom)) *
        math.cos(position.latitude * math.pi / 180);

    // One-time sanity check: log MapLibre's authoritative m/px and compare
    // to our formula. If they differ, the tile-size assumption is wrong.
    if (!_loggedMpxSanityCheck) {
      _loggedMpxSanityCheck = true;
      _mapController!
          .getMetersPerPixelAtLatitude(position.latitude)
          .then((mapLibreMpx) {
        debugLog(
            '[MAP CENTER] m/px sanity: formula=${metersPerPixel.toStringAsFixed(4)} '
            'maplibre=${mapLibreMpx.toStringAsFixed(4)} '
            'ratio=${(metersPerPixel / mapLibreMpx).toStringAsFixed(3)} '
            '(zoom=${zoom.toStringAsFixed(2)} lat=${position.latitude.toStringAsFixed(4)})');
      }).catchError((e) {
        debugLog('[MAP CENTER] m/px sanity check failed: $e');
      });
    }

    // Compute the desired camera shift in WORLD METERS along the
    // (north, east) axes. Working in metres up front avoids the previous
    // unit-mixing bug, where lat-degrees and lon-degrees were rotated as if
    // they were the same unit (1° lat ≠ 1° lon away from the equator).
    //
    // We want the marker (at `position`) to appear shifted "screen-up" by
    // `bottomPadding/2` and "screen-left" by `rightPadding/2` relative to
    // screen centre, so the camera target itself shifts in the opposite
    // direction (screen-down + screen-right).
    final bearingDeg =
        atBearing ?? _mapController!.cameraPosition?.bearing ?? 0;
    final bearingRad = bearingDeg * math.pi / 180;
    final cosB = math.cos(bearingRad);
    final sinB = math.sin(bearingRad);

    // At bearing β (clockwise from north), world unit-vectors of the
    // screen axes are:
    //   screen-down  = (-cosβ, -sinβ)   in (north, east)
    //   screen-right = (-sinβ,  cosβ)
    final downMetres = bottomPadding / 2 * metersPerPixel;
    final rightMetres = rightPadding / 2 * metersPerPixel;
    final northShift = downMetres * -cosB + rightMetres * -sinB;
    final eastShift = downMetres * -sinB + rightMetres * cosB;

    // Convert metres → degrees. 1° latitude ≈ 111 km everywhere; 1° longitude
    // shrinks by cos(latitude).
    final latOffset = northShift / 111000;
    final lonOffset =
        eastShift / (111000 * math.cos(position.latitude * math.pi / 180));

    return LatLng(
        position.latitude + latOffset, position.longitude + lonOffset);
  }

  /// Drives camera-follow, derived heading, one-time zooms, and the GPS-marker
  /// puck from the current GPS position. Invoked on EVERY GPS tick by a direct
  /// provider listener (`_onPositionNotify`) so the camera follows in real time
  /// WITHOUT rebuilding `MapWidget` — a rebuild relayouts the iOS platform view
  /// (~28 ms) every tick, which was the dominant wardriving CPU/heat cost. The
  /// camera move itself is the same native controller call (`animateCamera`) as
  /// before; only its trigger moved out of `build()`. Also called from `build()`
  /// as an idempotent safety net (all heavy work is version-gated).
  void _handleGpsPosition(AppStateProvider appState) {
    // Map center — prefer current GPS, fallback to last known. Only adopt a
    // source position when its coords are valid; otherwise stay on the safe
    // default center (invalid coords abort the app in MapLibre's LatLng ctor).
    LatLng center = _defaultCenter;
    final pos = appState.currentPosition;
    final lastKnown = appState.lastKnownPosition;
    if (pos != null && isValidLatLng(pos.latitude, pos.longitude)) {
      center = LatLng(pos.latitude, pos.longitude);
    } else if (lastKnown != null &&
        isValidLatLng(lastKnown.lat, lastKnown.lon)) {
      center = LatLng(lastKnown.lat, lastKnown.lon);
    }

    // One-time zoom to last known position when GPS is not yet available.
    if (appState.currentPosition == null &&
        lastKnown != null &&
        isValidLatLng(lastKnown.lat, lastKnown.lon) &&
        !_hasZoomedToLastKnown &&
        _isMapReady &&
        _canAnimateCamera) {
      _hasZoomedToLastKnown = true;
      _zoomRestoreSettled = true;
      final lastKnownCenter = LatLng(lastKnown.lat, lastKnown.lon);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          final zoom = _startupZoom(appState, 15.0 - _zoomEpsilon);
          _animateToPositionWithZoom(lastKnownCenter, zoom,
              duration: _startupZoomDuration);
          debugLog('[MAP] Initial zoom to last known position '
              '(zoom=${zoom.toStringAsFixed(2)})');
        }
      });
    }

    if (appState.currentPosition != null) {
      // Recompute derived heading (more reliable than position.heading at low
      // speeds); _computedHeading is updated as a side effect.
      _computeHeading(appState.currentPosition!);

      // One-time initial zoom to GPS (even with auto-follow off, centered on GPS).
      if (!_hasInitialZoomed && _isMapReady && _canAnimateCamera) {
        _hasInitialZoomed = true;
        _zoomRestoreSettled = true;
        final initialPosition = center;
        _lastGpsPosition = initialPosition;
        // The zoom the user last left the map at, or 16 on a first launch.
        final initialZoom = _startupZoom(appState, 16.0 - _zoomEpsilon);
        // Follow ticks aim at the startup zoom too, so one that lands during
        // this animation cannot strand the camera at an in-between zoom.
        // _onCameraIdle hands zoom back to the camera once it settles.
        if (_autoFollow) _autoFollowDesiredZoom ??= initialZoom;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            if (_autoFollow) {
              final adjustedPosition = _offsetPositionForPadding(
                  initialPosition,
                  widget.bottomPaddingPixels,
                  widget.rightPaddingPixels,
                  initialZoom);
              _animateToPositionWithZoom(adjustedPosition, initialZoom,
                  duration: _startupZoomDuration);
              debugLog('[MAP] Initial zoom to GPS position (with panel offset, '
                  'zoom=${initialZoom.toStringAsFixed(2)})');
            } else {
              _animateToPositionWithZoom(initialPosition, initialZoom,
                  duration: _startupZoomDuration);
              debugLog('[MAP] Initial zoom to GPS position '
                  '(zoom=${initialZoom.toStringAsFixed(2)})');
            }
          }
        });
      }

      // Auto-follow: bundle pan, zoom, and bearing into one animateCamera call.
      // Gate on _canAnimateCamera (not just _cameraAnimationReady) so the first
      // follow tick is also held until the map has rendered once — same backstop
      // as the initial zoom against the degenerate-viewport flyTo abort.
      if (_autoFollow && _isMapReady && _canAnimateCamera) {
        final newPosition = center;
        if (_lastGpsPosition == null ||
            _lastGpsPosition!.latitude != newPosition.latitude ||
            _lastGpsPosition!.longitude != newPosition.longitude) {
          _lastGpsPosition = newPosition;
          final double targetBearing =
              (!_alwaysNorth && _computedHeading != null)
                  ? _computedHeading!
                  : 0.0;
          final double targetZoom = _autoFollowDesiredZoom ??
              _mapController?.cameraPosition?.zoom ??
              _defaultZoom;
          if (!_alwaysNorth && _computedHeading != null) {
            _lastHeading = _computedHeading;
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _autoFollow) {
              final adjustedPosition = _offsetPositionForPadding(
                newPosition,
                widget.bottomPaddingPixels,
                widget.rightPaddingPixels,
                targetZoom,
                targetBearing,
              );
              _animateAutoFollowCamera(
                target: adjustedPosition,
                zoom: targetZoom,
                bearing: targetBearing,
              );
            }
          });
        }
      }

      // Heading-based rotation when NOT auto-following.
      if (!_autoFollow &&
          !_alwaysNorth &&
          _isMapReady &&
          _computedHeading != null) {
        final heading = _computedHeading!;
        if (_lastHeading == null) {
          _lastHeading = heading;
          debugLog(
              '[MAP] First heading after startup (${heading.toStringAsFixed(1)}°) — stored without rotating');
        } else if ((heading - _lastHeading!).abs() > 2) {
          _lastHeading = heading;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_alwaysNorth && !_autoFollow) {
              _animateToRotation(heading);
            }
          });
        }
      }
    } else {
      // GPS lock lost — clear bearing state so reacquisition starts fresh.
      _bearingAnchor = null;
      _computedHeading = null;
    }

    // GPS marker puck — cheap updateSymbol, gated by gpsVersion (position +
    // heading + style). Real-time every tick; does NOT go through the heavy
    // _syncAllAnnotations pipeline.
    if (_isMapReady &&
        _styleLoaded &&
        _imagesRegistered &&
        _cameraAnimationReady) {
      final gpsVersion = Object.hash(
        appState.currentPosition?.latitude,
        appState.currentPosition?.longitude,
        _computedHeading,
        appState.preferences.gpsMarkerStyle,
        appState.preferences.gpsMarkerColor,
      );
      if (gpsVersion != _lastGpsSyncVersion) {
        // NOT recorded here: _syncGpsSymbol records the version of what it
        // actually pushed. Recording eagerly marked dropped updates (in-flight
        // skip, failed install) as applied, and with GpsService's
        // distanceFilter there is no periodic tick to paper over the gap, so
        // the puck stayed wherever the drop left it until the next real
        // movement (#482).
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          if (_gpsSyncInFlight) return;
          _gpsSyncInFlight = true;
          try {
            await _syncGpsSymbol(appState);
          } catch (e) {
            debugError('[MAP] _syncGpsSymbol failed: $e');
          } finally {
            _gpsSyncInFlight = false;
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // NOTE: read (not watch). This widget is rebuilt by a Selector in
    // home_screen.dart keyed on AppStateProvider.mapRevision (+ layout inputs),
    // so it must NOT subscribe to the whole provider — that was the overheating
    // root cause (the map rebuilt on every notifyListeners). build() runs
    // whenever the Selector rebuilds it, at which point read gives fresh state.
    final appState = context.read<AppStateProvider>();

    // Load saved map toggle preferences once, after Hive has finished loading
    if (!_prefsApplied && appState.preferencesLoaded) {
      _prefsApplied = true;
      _autoFollow = appState.preferences.mapAutoFollow;
      _alwaysNorth = appState.preferences.mapAlwaysNorth;
      _rotationLocked = appState.preferences.mapRotationLocked;
    }

    // Determine map center - prefer current GPS, fallback to last known, then
    // the world view. Only adopt a source position when its coords are valid —
    // this feeds initialCameraPosition, and an invalid LatLng aborts the app in
    // MapLibre's native ctor (the launch/resume crash).
    LatLng center = _defaultCenter;
    var positionKnown = false;
    final centerPos = appState.currentPosition;
    final centerLastKnown = appState.lastKnownPosition;
    if (centerPos != null &&
        isValidLatLng(centerPos.latitude, centerPos.longitude)) {
      center = LatLng(centerPos.latitude, centerPos.longitude);
      positionKnown = true;
    } else if (centerLastKnown != null &&
        isValidLatLng(centerLastKnown.lat, centerLastKnown.lon)) {
      center = LatLng(centerLastKnown.lat, centerLastKnown.lon);
      positionKnown = true;
    }

    // Create the map only once its initial camera is known (see
    // _startupGateTimer). It is read once at creation, so this is decided once.
    if (!_mapCreated &&
        (positionKnown || appState.lastPositionLoaded || _startupGateExpired)) {
      _mapCreated = true;
      _startupGateTimer?.cancel();
      if (positionKnown) {
        _initialCameraZoom = appState.mapViewState.zoom ?? _defaultZoom;
      } else {
        _initialCameraZoom = _worldViewZoom;
        _worldViewActive = true;
        debugLog('[MAP] No saved position: opening on world view');
      }
    }

    // Camera-follow / derived heading / one-time zooms / GPS-marker puck now
    // run in _handleGpsPosition, invoked every GPS tick by _onPositionNotify
    // (real-time follow WITHOUT rebuilding the map / relayouting the platform
    // view). Called here too as an idempotent safety net — version-gated.
    _handleGpsPosition(appState);

    // Handle navigation trigger from log screen or graph
    // Reset map state and navigate to the target location
    if (_isMapReady &&
        appState.mapNavigationTrigger != _lastNavigationTrigger) {
      _lastNavigationTrigger = appState.mapNavigationTrigger;
      final target = appState.mapNavigationTarget;
      final trigger = _lastNavigationTrigger;
      if (target != null) {
        // Reset map controls to default state
        _autoFollow = false; // Disable center on GPS
        _autoFollowDesiredZoom = null;
        _alwaysNorth = true; // Set to north-up mode
        _rotationLocked = false; // Unlock rotation
        _lastHeading = null; // Reset heading tracking
        _bearingAnchor = null; // Reset derived-heading anchor
        _computedHeading = null;

        // Navigate to the coordinates with close zoom (18 = street level view)
        // Center directly on target without offset - we want the pin in the middle
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _mapController != null) {
            if (trigger != appState.mapNavigationTrigger) return;
            final targetPosition = LatLng(target.lat, target.lon);

            // Rotate map back to north (0 degrees) first
            final currentBearing = _mapController!.cameraPosition?.bearing ?? 0;
            if (currentBearing.abs() > 2 && _canAnimateCamera) {
              _mapController!.animateCamera(CameraUpdate.bearingTo(0));
            }

            // Animate to the exact target position (no offset)
            _animateToPositionWithZoom(targetPosition, 18.0 - _zoomEpsilon);
            final request = appState.takeMapScopeRequest();
            if (request != null) _showScopeDetails(request);
          }
        });
      }
    }

    // Handle history session view — fit camera to session bounds on transition
    final history = appState.historySessionMarkers;
    if (_isMapReady && history != null && history != _fittedHistory) {
      _fittedHistory = history;
      _autoFollow = false;
      _alwaysNorth = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _mapController == null ||
            history != appState.historySessionMarkers) {
          return;
        }
        _fitCameraToHistoryMarkers(history, appState.historyScopeMarkers);
      });
    } else if (history == null && _fittedHistory != null) {
      _fittedHistory = null;
      // The camera is left at the session fit: not a zoom to remember.
      _transientZoomHeld = _mapController?.cameraPosition?.zoom;
    }

    // Sync native annotations whenever marker data changes (provider triggers
    // a rebuild). The version hash detects changes to ping/repeater counts,
    // GPS position, focus state, prefs, etc. Native annotations stay in sync
    // with the camera automatically — we only need to push data updates.
    //
    // _clusterLayersReady is the critical guard here: it ensures the cluster
    // GeoJSON source actually exists before any sync attempts to push data
    // into it. Without this, a Provider data update arriving in the brief
    // window between _registerMapImages and _setupRepeaterClusterLayers
    // (inside _onStyleLoaded) would race ahead and call setGeoJsonSource on
    // a not-yet-created source, throwing "sourceNotFound".
    if (_isMapReady &&
        _styleLoaded &&
        _imagesRegistered &&
        _clusterLayersReady &&
        _cameraAnimationReady) {
      final dataVersion = _computeMarkerDataVersion(appState);
      if ((!ServerConfig.isAlpha || !_syncInFlight) &&
          dataVersion != _lastMarkerDataVersion) {
        _lastMarkerDataVersion = dataVersion;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          // Guard against concurrent build()-triggered syncs stepping on each
          // other. _syncAllAnnotations awaits multiple native platform calls
          // and can take ~100ms+; during auto-ping bursts multiple rebuilds
          // would otherwise schedule overlapping runs whose cleanup loops
          // would remove symbols the other sync just added.
          if (_syncInFlight) return;
          _syncInFlight = true;
          try {
            await _syncAllAnnotations(appState);
          } catch (e) {
            debugError('[MAP] _syncAllAnnotations failed: $e');
          } finally {
            _syncInFlight = false;
            if (mounted) {
              final freshVersion = _computeMarkerDataVersion(appState);
              if (freshVersion != _lastMarkerDataVersion) {
                setState(() {});
              }
            }
          }
        });
      }
    }

    // (GPS marker puck sync moved into _handleGpsPosition — runs every tick.)

    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    // Get safe area padding for dynamic island/notch in landscape
    final safePadding = MediaQuery.of(context).padding;
    final topPadding = isLandscape ? 16.0 : 8.0;
    final leftPadding = isLandscape ? safePadding.left + 8 : 8.0;

    return Stack(
      children: [
        // Map — wait for Hive-loaded preferences before constructing
        // MapLibreMap, otherwise the default mapStyle ('liberty') would
        // render first and then swap to the user's saved style.
        if (appState.preferencesLoaded)
          _buildMap(appState, center)
        else
          const ColoredBox(
            color: Color(0xFF1A1A1A),
            child: SizedBox.expand(),
          ),

        // GPS Info + Top Repeaters overlay (hidden during history view)
        if (!appState.viewingHistorySession)
          Positioned(
            top: topPadding,
            left: leftPadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Rebuilt per fix through its own Selector, never with the
                // map: build() here runs only on mapRevision bumps, which
                // left the chip frozen between pings while disconnected.
                Selector<AppStateProvider, GpsChipReadings>(
                  selector: (_, state) => GpsChipReadings.from(
                    position: state.currentPosition,
                    distanceFromLastPing: state.distanceFromLastPing,
                    isImperial: state.preferences.isImperial,
                  ),
                  builder: (_, readings, __) => GpsInfoChip(readings: readings),
                ),
                if (appState.preferences.showTopRepeaters) ...[
                  const SizedBox(height: 6),
                  _buildTopRepeatersOverlay(appState),
                ],
              ],
            ),
          ),

        // Map controls (hidden during history view)
        if (!appState.viewingHistorySession)
          Positioned(
            top: topPadding,
            right: 8,
            child: _buildCollapsibleMapControls(appState),
          ),

        if (_consecutiveTileLoadFailures >= _tileLoadFailureThreshold)
          Positioned(
            top: topPadding,
            left: 0,
            right: 0,
            child: Center(
              child: _buildTileLoadFailedBanner(),
            ),
          ),

        // Minimized focus panel pill — the DEFAULT view for a ping tap (and what
        // the full sheet collapses to). Gated on _focusedPingSource (not
        // _focusedPingLocation) so a "missed" ping — heard by nobody, so no focus
        // location/camera — still shows its pill. Full-width like the info pill so
        // its 2-row layout has room. Not a modal: the map stays interactable.
        if (_focusPanelMinimized && _focusedPingSource != null)
          Positioned(
            bottom: 16 + MediaQuery.of(context).padding.bottom,
            left: 16,
            right: 16,
            child: _buildMinimizedFocusPanel(),
          ),

        // Minimized cell-summary / repeater-detail pill — same idea as the focus
        // pill, for the tap popups. Map stays interactive while it's shown.
        if (_minimizedInfoPopup != null)
          Positioned(
            bottom: 16 + MediaQuery.of(context).padding.bottom,
            left: 16,
            right: 16,
            child: _buildMinimizedInfoPill(_minimizedInfoPopup!),
          ),

        // History session pill (bottom, styled like minimized focus panel).
        // Hidden while a minimized focus/info pill occupies the same bottom
        // slot, so the pill takes over the bottom area instead of stacking on
        // top of (or under) this banner — parity with how the live-session
        // control panel hides on infoPopupMinimized / isFocusModeActive.
        if (appState.viewingHistorySession &&
            _minimizedInfoPopup == null &&
            !(_focusPanelMinimized && _focusedPingSource != null))
          Positioned(
            bottom: 16 + MediaQuery.of(context).padding.bottom,
            left: 16,
            right: 16,
            child: Center(
              child: _buildHistoryBanner(appState),
            ),
          ),
      ],
    );
  }

  /// Banner shown when map tiles fail to load within the timeout window.
  Widget _buildTileLoadFailedBanner() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 80),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.orange.shade900.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.orange.shade700, width: 1),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off, color: Colors.white, size: 16),
          SizedBox(width: 8),
          Flexible(
            child: Text(
              'Map tiles unavailable — check connection',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Pill shown at the bottom of the map when viewing a history session
  Widget _buildHistoryBanner(AppStateProvider appState) {
    final count = (appState.historySessionMarkers?.length ?? 0) +
        appState.historyScopeMarkers.length;
    return GestureDetector(
      onTap: () => appState.clearHistorySession(),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.5),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.2),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.history,
              color: Theme.of(context).colorScheme.primary,
              size: 18,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                ServerConfig.isAlpha ? 'Drive History' : 'Session History',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Theme.of(context).colorScheme.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              ServerConfig.isAlpha && count == 1 ? '1 event' : '$count events',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => appState.clearHistorySession(),
              child: Icon(
                Icons.close,
                size: 18,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Collapsible map controls (toggle at top, expands downward)
  Widget _buildCollapsibleMapControls(AppStateProvider appState) {
    // Use external state if provided, otherwise use internal state
    // Portrait keeps its own state in the provider so it survives a relaunch.
    final isExpanded =
        widget.mapControlsExpanded ?? appState.mapViewState.mapControlsExpanded;
    final onToggle = widget.onMapControlsToggle ??
        () => setState(() => appState.setMapControlsColumnExpanded(
            !appState.mapViewState.mapControlsExpanded));

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Toggle button (always visible) - at top
        GestureDetector(
          onTap: onToggle,
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.7),
              borderRadius: isExpanded
                  ? const BorderRadius.vertical(top: Radius.circular(8))
                  : BorderRadius.circular(8),
            ),
            child: Icon(
              isExpanded ? Icons.expand_less : Icons.expand_more,
              color: Colors.white,
              size: 22,
            ),
          ),
        ),
        // Map controls (only when expanded) - below the toggle button
        if (isExpanded) _buildMapControls(appState),
      ],
    );
  }

  /// Method channel to the iOS native bridge (AppDelegate.swift). iOS
  /// maplibre_gl 0.25.0 has no `setOffline` implementation, so we ship our
  /// own: a URLProtocol that fails tile requests fast while offline mode is
  /// engaged, letting MapLibre-iOS render only its cached tiles.
  static const _iosOfflineChannel = MethodChannel('meshmapper/ios_map_offline');

  /// Toggle MapLibre between online (network tiles) and offline (cache-only).
  /// Android uses the plugin's native `setOffline`; iOS uses our bridge.
  Future<void> _setOfflineIfSupported(bool offline) async {
    if (kIsWeb) return;
    try {
      if (Platform.isIOS) {
        await _iosOfflineChannel
            .invokeMethod('setOffline', {'offline': offline});
      } else {
        await setOffline(offline);
      }
      debugLog('[MAP] setOffline($offline) — '
          'tiles ${offline ? "cache-only" : "enabled"}');
    } catch (e) {
      debugWarn('[MAP] setOffline failed: $e');
    }
  }

  Widget _buildMap(AppStateProvider appState, LatLng center) {
    final mapStyle =
        MapStyleExtension.fromString(appState.preferences.mapStyle);
    // Always use the real style so downloaded offline tiles can render from
    // cache. Network access is controlled via setOffline() instead.
    final newStyleUrl = mapStyle.styleUrl;

    // A style swap starts here, not at onStyleLoadedCallback: handing a new
    // styleString to MapLibreMap makes the plugin's didUpdateWidget fire a
    // native setStyle, and every source, layer and registered image is gone
    // from that moment. Mark the style as not loaded so nothing pushes into
    // the style being torn down (_restoreStyle sets it true again once the
    // new one is up), and bump the deferred re-sync generation so a callback
    // armed by the previous load bails instead of pushing into the incoming
    // style.
    if (_lastStyleUrl != null && _lastStyleUrl != newStyleUrl) {
      debugLog('[MAP] Style reload starting, marking style not loaded');
      _styleLoaded = false;
      _androidStyleResyncGen++;
    }
    _lastStyleUrl = newStyleUrl;

    // Detect mapTilesEnabled toggle changes and switch MapLibre between
    // online (network tiles) and offline (cache-only) mode. This avoids
    // a full style reload — the same style stays loaded but MapLibre stops
    // or starts making network requests for tiles.
    //
    // When disabling tiles, also drop the coverage overlay source/layer:
    // MapLibre's ambient cache would still serve previously-fetched tiles,
    // but the overlay is a live-data layer and shouldn't linger on the map
    // in an indeterminate half-cached state once the user opted out. When
    // re-enabling, re-add it so it reappears without waiting for a style
    // reload or cache-bust.
    final tilesEnabled = appState.preferences.mapTilesEnabled;
    if (_lastMapTilesEnabled != tilesEnabled && _isMapReady) {
      final wasEnabled = _lastMapTilesEnabled;
      _lastMapTilesEnabled = tilesEnabled;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await _setOfflineIfSupported(!tilesEnabled);
        if (wasEnabled == true && !tilesEnabled) {
          await _removeCoverageOverlay();
          // No overlay on the map -> the post-wardrive fresh-tile flow must
          // not keep rendering server tiles for it.
          appState.reportVectorOverlayActive(false);
        } else if (wasEnabled == false && tilesEnabled && _styleLoaded) {
          await _addCoverageOverlay(appState);
        }
      });
    }

    // Style changes flow through MapLibreMap.styleString — the plugin's
    // didUpdateWidget detects the new value and fires a native setStyle.
    // onStyleLoadedCallback → _onStyleLoaded re-registers images, rebuilds
    // cluster layers, re-adds the coverage overlay, and re-syncs annotations.

    // Detect coverage host (region or group code) or overlay-pref changes →
    // schedule a SINGLE coalesced refresh; the _coverageRefreshScheduled flag
    // ensures at most one refresh is queued per frame even when both change
    // together. A move between two members of the same group keeps the host,
    // so nothing here fires for it.
    //
    // The host watcher is needed because _addCoverageOverlay only runs
    // during _onStyleLoaded — if the first zone check failed with
    // gps_inaccurate, the style loads with coverageHostCode=null and the
    // overlay is skipped. When a later retry sets the zone, nothing else
    // would trigger the coverage layer.
    final zoneChanged = _overlayHostKey(appState) != _lastOverlayHostCode &&
        _isMapReady &&
        _styleLoaded;
    // Grid size is baked into the tile URL and the CVD palette into the layer
    // paint, so either change rebuilds the overlay.
    final prefsForOverlay = appState.preferences;
    final overlayPrefChanged = _isMapReady &&
        _styleLoaded &&
        ((_lastAppliedGridSize != null &&
                _lastAppliedGridSize != prefsForOverlay.coverageGridSize) ||
            (_lastAppliedCvd != null &&
                _lastAppliedCvd != prefsForOverlay.colorVisionType));
    // A Grid Mode change ALSO toggles repeater clustering (Detailed = 100 is
    // un-clustered). `cluster` is fixed at source creation, so the repeater
    // source/layers must be rebuilt — not just the coverage overlay.
    final gridChanged = _isMapReady &&
        _styleLoaded &&
        _lastAppliedGridSize != null &&
        _lastAppliedGridSize != prefsForOverlay.coverageGridSize;
    // Every marker bitmap is baked with the palette that was active when the
    // style loaded, so a Colour Vision change has to re-bake them. Without
    // this the repeater markers, the cluster badges and the coverage pins keep
    // the old palette until the user happens to cycle the basemap.
    final cvdChanged = _isMapReady &&
        _styleLoaded &&
        _lastAppliedCvd != null &&
        _lastAppliedCvd != prefsForOverlay.colorVisionType;
    // The preset filter is baked into the tile URL like the grid size, so a
    // change (connect on a different preset, or the remembered value
    // arriving) rebuilds the overlay. The first add records the key itself.
    final radioChanged = _isMapReady &&
        _styleLoaded &&
        _lastAppliedGridSize != null &&
        _lastAppliedRadioKey != appState.radioFilterKey;

    if (zoneChanged || overlayPrefChanged || radioChanged) {
      if (zoneChanged) {
        _lastOverlayHostCode = _overlayHostKey(appState);
        // The session patch belongs to the old region's (or group's) grid.
        appState.clearCoveragePatch();
      }
      if (overlayPrefChanged) {
        // Patched cell ids/geometry are per grid preset; a palette-only
        // change keeps them (the rebuild restyles the patch layer too).
        if (gridChanged) {
          appState.clearCoveragePatch();
        }
        // An open community coverage view (cell fan-out / repeater cells) is
        // tied to the old grid steps/blob and palette — clear it so it doesn't
        // render stale geometry/colours over the rebuilt overlay.
        _clearCoverageConnections();
        _lastAppliedGridSize = prefsForOverlay.coverageGridSize;
        _lastAppliedCvd = prefsForOverlay.colorVisionType;
      }
      if (radioChanged) {
        debugLog(
            '[MAP] Coverage overlay preset changed: ${_lastAppliedRadioKey ?? 'any'} -> ${appState.radioFilterKey ?? 'any'}');
        // The session patch and any open community view were decoded from
        // the old preset's tiles.
        appState.clearCoveragePatch();
        _clearCoverageConnections();
        _lastAppliedRadioKey = appState.radioFilterKey;
      }
      if (!_coverageRefreshScheduled) {
        _coverageRefreshScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          _coverageRefreshScheduled = false;
          if (!mounted) return;
          // Re-bake first: a layer rebuild below would otherwise wire itself
          // to bitmaps still carrying the outgoing palette. The lazily-baked
          // caches are dropped so the resync re-registers those too.
          if (cvdChanged) {
            _registeredChipImages.clear();
            _registeredDotImages.clear();
            await _registerMapImages(appState);
            debugLog('[MAP] Re-baked marker bitmaps for colour vision '
                '${prefsForOverlay.colorVisionType}');
          }
          // Rebuild the repeater source/layers with the new cluster flag BEFORE
          // the coverage overlay refresh — coverage targets the bottom repeater
          // layer as its belowLayerId, so those layers must exist first. Collapse
          // any open spider so its (cluster-only) state doesn't leak across the
          // rebuild.
          if (gridChanged && _clusterLayersReady) {
            _collapseSpider();
            _clusterLayersReady = false;
            await _setupRepeaterClusterLayers(
                clustered: appState.preferences.coverageGridSize != 100);
            await _syncRepeaterSymbols(appState);
          } else if (cvdChanged) {
            // addImage replaces by name, so the chips already on the map pick
            // the new palette up on their own. The lazily-baked ones were just
            // dropped from the cache and only a sync re-registers them.
            await _syncRepeaterSymbols(appState);
          }
          await _refreshCoverageOverlay(appState);
          // Region borders sit below the repeater stack; re-add them so they
          // stay beneath the freshly-rebuilt repeater layers.
          if (gridChanged && _showRegionBorders) {
            await _refreshRegionBorders(appState);
          }
        });
      }
    }

    // The provider publishes one revision per accepted replacement or clear.
    // Unrelated map rebuilds need no polygon scan.
    final borderRevision = appState.regionBorderRevision;
    if (borderRevision != _lastRegionBorderRevision &&
        _isMapReady &&
        _styleLoaded) {
      _lastRegionBorderRevision = borderRevision;
      if (_showRegionBorders) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _refreshRegionBorders(appState);
        });
      }
    }

    // (Session-patch application: direct provider listener
    // _onCoveragePatchNotify — see initState for why it's not a build watcher.)

    // (Coverage overlay opacity: direct provider listener
    // _onCoverageOpacityNotify, for the same reason. Opacity is UI-only state
    // that must not bump mapRevision, so a build() watcher here would never
    // run when the slider moves.)

    return Stack(
      children: [
        // Until the startup position is known, a plain backdrop holds the
        // map's place (see _startupGateTimer).
        if (!_mapCreated)
          Positioned.fill(
            child: ColoredBox(color: Theme.of(context).colorScheme.surface),
          )
        else
          // MapLibre GL map (base tiles via style; coverage overlay added programmatically)
          MapLibreMap(
            styleString: newStyleUrl,
            // Read once by the platform view at creation, so pin the zoom the
            // map was created at: _onCameraIdle compares against it.
            initialCameraPosition: CameraPosition(
              target: center,
              zoom: _initialCameraZoom!,
            ),
            minMaxZoomPreference: MinMaxZoomPreference(
                _worldViewActive ? _worldViewZoom : MapViewState.minZoom,
                _maxUserZoom),
            rotateGesturesEnabled: !_rotationLocked,
            scrollGesturesEnabled: true,
            zoomGesturesEnabled: true,
            tiltGesturesEnabled: false, // 2D wardriving map
            compassEnabled: false, // We have our own controls
            // The (i) attribution button carries the OpenStreetMap and
            // OpenFreeMap credit the ODbL requires, so it has to stay visible.
            // Bottom-left, lifted by the control panel's height (the same
            // padding the camera uses), so it rides just above the panel
            // instead of underneath it. Both platforms apply the margins live
            // through the map options diff, so it follows the panel as it
            // opens, minimises and closes.
            attributionButtonPosition: AttributionButtonPosition.bottomLeft,
            attributionButtonMargins:
                math.Point(8, widget.bottomPaddingPixels + 8),
            // CRITICAL: must be true so the controller's `cameraPosition` getter
            // stays synced with the platform side. Without this, the Dart-side
            // _cameraPosition is set once at construction and never updated, which
            // breaks our sync projection (markers project to stale positions and
            // get filtered out by viewport bounds). Also enables camera-move events
            // during gestures so _onCameraChanged fires every frame for live
            // marker overlay updates.
            trackCameraPosition: true,
            onMapCreated: _onMapCreated,
            onStyleLoadedCallback: () => _handleStyleLoadedCallback(appState),
            onMapIdle: _onMapIdle,
            onCameraIdle: _onCameraIdle,
            // onMapClick fires ONLY for taps that DON'T hit an interactive
            // layer (the iOS/Android plugin routes feature hits to
            // `feature#onTap` and doesn't dispatch onMapClick in that case).
            // That's exactly what we need for the empty-area-collapse path —
            // tapping the map background closes any open spider.
            // Custom-layer feature taps still flow through
            // `controller.onFeatureTapped` (registered in _onMapCreated).
            onMapClick: _onMapEmptyTap,
            // Sightings alone have no fill feature to hit. An intentional
            // hold opens the sheet without changing empty taps or radio use.
            onMapLongClick: !ServerConfig.dynamicCoverage ? null : (_, point) {
              if (mounted && _activeCoverageLayerId != null &&
                  _coverageView.value?.graph.supportsSightings == true) {
                _showCellSummary(point, expand: true);
              }
            },
          ),
        // No widget marker overlay — markers are now native MapLibre
        // annotations rendered by the platform view itself.
      ],
    );
  }

  void _onMapCreated(MapLibreMapController controller) {
    _mapController = controller;
    // Wire up native annotation tap callbacks. These streams fire when the
    // user taps on a symbol/line that the platform-side hit-test matches.
    // Since the controller is created exactly once, this listener registration
    // happens exactly once too — no need to remove and re-add on style switch.
    controller.onSymbolTapped.add(_handleSymbolTap);
    // Generic feature tap handler — fires for ANY interactive style layer,
    // including our custom repeater cluster + individual layers (which are
    // NOT managed by the annotation manager). We dispatch in _handleFeatureTap
    // based on the layerId.
    controller.onFeatureTapped.add(_handleFeatureTap);
  }

  /// Routes a native symbol tap to the appropriate detail sheet.
  /// The tap event carries the [Symbol] object, which has the metadata Map we
  /// attached when calling addSymbol() in the various sync methods. We use the
  /// `kind` and `id` keys to look up the original ping/repeater object from
  /// app state and call the existing `_show*Details()` method (which expects
  /// the full object, not just an ID).
  void _handleSymbolTap(Symbol symbol) {
    if (!mounted || (ServerConfig.dynamicCoverage &&
        ModalRoute.of(context)?.isCurrent == false)) {
      return;
    }
    final data = symbol.data;
    if (data == null) return;
    final kind = data['kind'] as String?;
    final id = data['id'];
    final appState = context.read<AppStateProvider>();

    switch (kind) {
      // 'repeater' is no longer handled here — repeaters are in a custom
      // cluster GeoJSON layer (not the annotation manager) and dispatch
      // through _handleMapClick + queryRenderedFeatures instead.
      case 'tx':
        final ping = appState.txPings
            .where((p) => p.timestamp.millisecondsSinceEpoch == id)
            .firstOrNull;
        if (ping != null) _showTxPingDetails(ping);
        break;
      case 'rx':
        final ping = appState.rxPings
            .where((p) => p.timestamp.millisecondsSinceEpoch == id)
            .firstOrNull;
        if (ping != null) _showRxPingDetails(ping);
        break;
      case 'disc':
        final entry = appState.discLogEntries
            .where((e) => e.timestamp.millisecondsSinceEpoch == id)
            .firstOrNull;
        if (entry != null) _showDiscPingDetails(entry);
        break;
      case 'trace':
        final entry = appState.traceLogEntries
            .where((e) => e.timestamp.millisecondsSinceEpoch == id)
            .firstOrNull;
        if (entry != null) _showTraceDetails(entry);
        break;
      case 'scope':
      case 'history_scope':
        if (!ServerConfig.isAlpha ||
            (kind == 'history_scope') != appState.viewingHistorySession ||
            !appState.preferences.showScopeDiscoveryMarkers) {
          return;
        }
        final scopes = kind == 'history_scope'
            ? appState.historyScopeMarkers
            : appState.scopeMarkers;
        final marker = scopes.where((m) =>
            m.visible && m.sentAt.microsecondsSinceEpoch == id).firstOrNull;
        if (marker != null) {
          if (ServerConfig.dynamicCoverage) {
            _showScopeDetails(marker);
          } else {
            _minimizeScope(marker);
          }
        }
        break;
      case 'deferred':
      case 'history_deferred':
        final markers = kind == 'deferred'
            ? appState.deferredPingMarkers
            : appState.historySessionMarkers ?? <PingEventMarker>[];
        final marker =
            markers.where((m) => _deferredMarkerId(m) == id).firstOrNull;
        if (marker != null) _showDeferredPingDetails(marker);
        break;
      case 'history_tx':
      case 'history_rx':
      case 'history_disc':
      case 'history_trace':
        final marker = appState.historySessionMarkers
            ?.where((m) => m.timestamp.millisecondsSinceEpoch == id)
            .firstOrNull;
        if (marker != null) _showHistoryMarkerAsLive(marker);
        break;
    }
  }

  /// Fires for taps on the map background that don't hit any interactive
  /// custom-layer feature. Used to close an open spider when the user taps
  /// somewhere outside the spread / cluster — the standard "click empty
  /// area to dismiss" interaction. Wired via the MapLibreMap `onMapClick`
  /// parameter.
  void _onMapEmptyTap(math.Point<double> point, LatLng coordinates) {
    if (!mounted) return;
    debugLog('[MAP] tap dispatch: empty '
        'x=${point.x.toStringAsFixed(1)} y=${point.y.toStringAsFixed(1)} '
        'spider=${_spiderCenter != null}');
    if (_spiderCenter != null) {
      _collapseSpider();
      return; // dismissing the spider shouldn't also open a cell summary
    }
    // Safety net for a stranded isolation (active but no sheet and no pill
    // keeping the selection alive). While minimized to a pill, the repeater
    // stays the active selection, so leave the others hidden — don't restore.
    if (_isolatedRepeaterId != null && _minimizedInfoPopup == null) {
      _clearRepeaterIsolation(); // restore hidden repeaters, don't open a cell
      return;
    }
    // Safety net for a stranded Feature A fan-out (faded repeaters + lines but
    // no pill keeping the cell summary alive) — full teardown (clears the
    // footprint/dim/fade and restores the shared focus camera) on empty tap.
    if (_coverageHeardRepeaterIds != null && _minimizedInfoPopup == null) {
      _clearCellHighlight();
      return;
    }
    // Fallback cell hit-test: some platforms don't dispatch coverage fill-layer
    // taps through onFeatureTapped, so query the coverage layer at the tap point.
    _maybeShowCellSummaryAt(point, coordinates);
  }

  /// Hit-test the active coverage fill layer around [point]; if a cell is there,
  /// open its GRID SUMMARY. The onMapClick fallback to _handleFeatureTap.
  Future<void> _maybeShowCellSummaryAt(
      math.Point<double> point, LatLng coordinates) async {
    final layerId = _activeCoverageLayerId;
    if (layerId == null || _mapController == null) return;
    try {
      // Hit-test a small BOX around the tap, not the exact pixel: at low zoom a
      // coverage cell is only a pixel or two wide (a 300 m cell ≈ 2 px at z9), so
      // an exact-point query nearly always lands in a gap and the tap "doesn't
      // register". A ~30 px box makes tiles tappable at any zoom.
      const pad = 15.0;
      final rect =
          Rect.fromLTWH(point.x - pad, point.y - pad, pad * 2, pad * 2);
      // Include the session patch layer (the user's own freshly-pinged cells,
      // drawn on top of the base) so tapping a patched cell still hit-tests.
      final layers = <String>[layerId];
      if (_patchLayerReady) layers.add(_patchLayerId);
      final features =
          await _mapController!.queryRenderedFeaturesInRect(rect, layers, null);
      if (!mounted || features.isEmpty) return;
      _showCellSummary(coordinates);
    } catch (e) {
      debugWarn('[COVERAGE] cell hit-test failed: $e');
    }
  }

  /// Open the GRID SUMMARY bottom sheet for the coverage cell at [coordinates].
  /// Lazily fetches the cell's coverage points and aggregates them client-side,
  /// mirroring the web cell-click popup (minus PING HISTORY).
  void _showCellSummary(LatLng coordinates, {bool expand = false}) {
    if (!mounted || _cellSummaryShowing ||
        (ServerConfig.dynamicCoverage && ModalRoute.of(context)?.isCurrent == false)) {
      return;
    }
    // Don't open a cell summary when zoomed too far out — cells are barely
    // visible there, so taps are almost always accidental. Both tap paths
    // (_handleFeatureTap + _maybeShowCellSummaryAt) funnel here, so this one
    // guard covers them and also skips the network fetch below.
    final zoom = _mapController?.cameraPosition?.zoom ?? 0;
    if (zoom < _kMinCellTapZoom) {
      debugLog('[COVERAGE] cell tap ignored — zoom '
          '${zoom.toStringAsFixed(2)} < $_kMinCellTapZoom');
      return;
    }
    final appState = context.read<AppStateProvider>();
    final zone = appState.coverageHostCode;
    if (zone == null || zone.isEmpty) return;

    final gridSize = appState.preferences.coverageGridSize;
    // Snap to the clicked CELL (same grid as the server/web) so the summary is
    // identical anywhere in the cell and matches the web's lazyShowPingsAt.
    final steps = kCoverageGridSteps[gridSize] ?? const [0.0009, 0.00128];
    final cell = GridCell.containing(
        coordinates.latitude, coordinates.longitude, steps[0], steps[1]);
    // The Detailed (100 m) coverage tile smears each ping over a 3×3 cell block
    // (server $blob=1); Simplified (300 m) doesn't (blob=0). So a green cell can
    // be coloured by a ping up to blob cells away — fetch out to the block's far
    // corner and keep the pings whose blob covers this cell, else a blob-painted
    // neighbour cell falsely reads "no coverage data here" (matches the web's
    // ($gsize === 100 ? 1 : 0) blob rule for both presets).
    final blob = gridSize == 100 ? 1 : 0;
    final radius = cell.blobFetchRadiusMeters(blob, gridSize.toDouble());
    var lookup = RepeaterLookup.fromRepeaters(appState.repeaters);
    final isImperial = appState.preferences.isImperial;

    debugLog('[COVERAGE] cell tap @ '
        '${coordinates.latitude.toStringAsFixed(5)},'
        '${coordinates.longitude.toStringAsFixed(5)} '
        'cell=${cell.i}/${cell.j} blob=$blob r=${radius.toStringAsFixed(0)}m');

    // Supersede a currently-minimized popup. If it was a cell, its footprint
    // stays until this tap's own footprint replaces it (no bright flash); if it
    // was a repeater, drop the pill AND restore the hidden repeaters.
    // Mark the cell view active BEFORE the teardowns so the shared focus camera
    // isn't restored mid-switch (it stays engaged and re-fits below).
    _cellPopupActive = true;
    final generation = ++_cellGeneration;
    _respondersExpanded = false;
    _sightingsExpanded = false;
    _clearMinimizedInfoPopup();
    _clearRepeaterIsolation();
    // Switching from a minimized ping focus: tear it down so its pill doesn't
    // linger and overlap this cell view's pill at the shared bottom slot
    // (symmetric to _enterPingFocus, which tears down the coverage views). The
    // cell view is already claimed (_cellPopupActive = true), so this dismiss's
    // _exitFocusCameraIfDone no-ops and the shared focus camera stays engaged.
    _dismissPingFocus();
    _enterFocusCamera();

    // Feature A: fan out a dashed line from the cell centre to every UNIQUE
    // repeater that heard the cell's pings (web `updateAllActiveLines` parity),
    // hide the repeaters that didn't, and label each line with its distance.
    // Lines are theme-aware blue (web keys off the basemap; we key off the
    // Flutter theme). Read brightness before the async gap.
    final fanColor =
        Theme.of(context).brightness == Brightness.dark ? '#4da6ff' : '#00008b';
    void draw(List<CoverageJson> pts, {required bool initial}) {
      if (!mounted || !_cellPopupActive || generation != _cellGeneration) return;
      final eps = _capByFarthest(
        heardEndpointsForCell(pts, lookup,
            startLat: cell.centerLat, startLon: cell.centerLon),
        (e) => e.distanceMeters,
        250,
        '[COVERAGE] cell fan-out',
      );
      final segments = [
        for (final e in eps) (lat: e.lat, lon: e.lon, color: fanColor)
      ];
      _updateCoverageLines(segments, cell.centerLat, cell.centerLon);
      _syncCoverageDistanceLabels(
          segments, cell.centerLat, cell.centerLon, isImperial);
      // Empty -> null restores all repeaters (never hide-all on an empty set).
      _coverageHeardRepeaterIds =
          eps.isEmpty ? null : {for (final e in eps) rcCleanHex(e.repeaterId)};
      _syncRepeaterSymbols(appState);
      // Match ping focus: frame the cell + the repeaters that heard it (no-op
      // when nothing was heard, leaving the single-point north-up view).
      if (initial) {
        _fitCameraToPoints([
          LatLng(cell.centerLat, cell.centerLon),
          for (final e in eps) LatLng(e.lat, e.lon),
        ]);
      }
    }

    // A late observer match can change the raw counts without changing the
    // display colour. Keep the sheet, pill and lines on the same filtered read.
    Future<List<CoverageJson>>? points;
    late Future<GridSummary?> summary;
    void readPoints({required bool initial, required bool available}) {
      if (!available) {
        points = null;
        summary = Future.value(null);
        draw([], initial: false);
        return;
      }
      if (!initial) lookup = RepeaterLookup.fromRepeaters(appState.repeaters);
      final read = appState.fetchCellCoverage(
        lat: cell.centerLat,
        lon: cell.centerLon,
        radiusMeters: radius,
      ).then((rows) => cell.filterWithinBlob(rows, blob));
      points = read;
      summary = read.then<GridSummary?>((pts) {
        if (read != points) return null;
        draw(pts, initial: initial);
        return GridSummary.fromPoints(pts, lookup);
      }).catchError((Object e) {
        if (read == points) draw([], initial: false);
        debugWarn('[COVERAGE] cell summary failed: $e');
        return null;
      });
    }

    // Footprint highlight + backdrop dim appear with the data (web parity with
    // highlightSpotCoverage(points)): the block fills in the dominant colour of
    // the in-blob pings. No pings → no footprint, no dim (web early-return).
    String? lastRevision;
    CoverageGraph? lastGraph;
    final tappedContext = appState.coverageOverlayContext;
    var first = true;
    void refreshSquare() {
      if (!mounted || generation != _cellGeneration) return;
      final view = _coverageView.value;
      final current = view?.view.host == zone &&
          view?.view.gridSize == gridSize && !appState.offlineMode;
      final legacy = first && view == null &&
          (!ServerConfig.dynamicCoverage || !appState.offlineMode);
      readPoints(initial: first, available: current || legacy);
      first = false;
      final details = current ? appState.fetchOverlayDetails({
        'request': 'dynamic_square', 'i': cell.i, 'j': cell.j, 'gsize': gridSize,
      }) : null;
      _squareDetails.value = details;
      // Signed square evidence remains usable even when its chart fails.
      Future<void> highlight() async {
        final square = (await details)?['square'];
        if (!mounted || !_cellPopupActive || generation != _cellGeneration ||
            details != _squareDetails.value) {
          return;
        }
        if (ServerConfig.dynamicCoverage &&
            ((view != null && (!current || square is! CoverageJson)) ||
             (view == null && (lastGraph != null ||
                 tappedContext != appState.coverageOverlayContext)))) {
          // An unfiltered map_data response cannot explain a filtered tile.
          // Keep the sheet open for recovery but remove the stale highlight.
          await _clearCellFootprint();
          return;
        }
        if (square is CoverageJson && square['revision'] is String) {
          final revision = square['revision'] as String;
          final changed = lastGraph == view?.graph &&
              lastRevision != null && revision != lastRevision;
          lastGraph = view?.graph;
          lastRevision = revision;
          if (changed && _activeCoverageLayerId != null) {
            _squareRevision = revision;
            appState.clearCoveragePatch();
            await _refreshCoverageOverlay(appState);
            if (!mounted || generation != _cellGeneration ||
                details != _squareDetails.value) {
              return;
            }
          }
        }
        // A sightings-only square has a revision but no coverage status.
        if (square is CoverageJson && square['st'] is! int) {
          await _clearCellFootprint();
          return;
        }
        final raw = square is CoverageJson
            ? square['st'] as int : dominantCoverageStatus(await points ?? []);
        if (!mounted || !_cellPopupActive || generation != _cellGeneration ||
            details != _squareDetails.value) {
          return;
        }
        if (raw == null) return;
        final status = current ? dynamicDisplayStatus(raw,
            square is CoverageJson && square['dc'] == true) : raw;
        await _showCellFootprint(cell, blob, status);
      }
      highlight().catchError((Object e) {
        debugWarn('[COVERAGE] cell highlight failed: $e');
      });
    }
    if (ServerConfig.dynamicCoverage) _refreshOpenSquare = refreshSquare;
    refreshSquare();

    // A hold opens the full sheet, even if there are no stats for a pill.
    final show = expand ? _presentCellSummarySheet : _minimizeCellSummary;
    show(
      cell: cell,
      blob: blob,
      summaryFuture: () => summary,
      isImperial: isImperial,
    );
  }

  /// Present (or re-present) the cell GRID SUMMARY sheet for [cell]. Bright map
  /// (transparent barrier so the footprint dim still pops) + a minimize button
  /// that collapses to a tappable pill, mirroring the ping-focus sheets. The
  /// footprint highlight + dim stay while minimized and are cleared on a real
  /// close. Reused by both the initial tap and the pill's reshow.
  void _presentCellSummarySheet({
    required GridCell cell,
    required int blob,
    required Future<GridSummary?> Function() summaryFuture,
    required bool isImperial,
  }) {
    _cellSummaryShowing = true;
    final app = context.read<AppStateProvider>();
    final generation = _cellGeneration;
    ({String id, String preset})? responder;
    Widget sheet(BuildContext ctx, CoverageJson? square) {
      // Keep the scroll view mounted while an open sheet refreshes.
      Widget? connectivity;
      if (ServerConfig.dynamicCoverage) {
        connectivity = const SizedBox.shrink();
        if (square != null && square['st'] is int) {
          final lookup = RepeaterLookup.fromRepeaters(app.repeaters);
          connectivity = SquareCoveragePanel(
            square: square,
            nameFor: (id) => lookup.resolveByHex(id)?.name,
            expanded: _respondersExpanded,
            onExpanded: (value) => _respondersExpanded = value,
            open: (id, preset) {
              responder = (id: id, preset: preset);
              Navigator.pop(ctx, 'responder');
            },
          );
        }
      }
      return CellSummarySheet(
        connectivity: connectivity,
        recordedLabels: app.overlayGraph != null,
        sightings: square == null || app.overlayGraph?.supportsSightings != true
            ? null
            : NoLocationPings(
                square: square,
                expanded: _sightingsExpanded,
                onExpanded: (value) => _sightingsExpanded = value,
              ),
        summaryFuture: summaryFuture(),
        isImperial: isImperial,
        onMinimize: () => Navigator.pop(ctx, 'minimized'),
      );
    }

    showModalBottomSheet<String>(
      isScrollControlled: ServerConfig.dynamicCoverage,
      context: context,
      useSafeArea: true,
      // Transparent barrier so the map stays bright (footprint dim still pops).
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        if (!ServerConfig.dynamicCoverage) return sheet(ctx, null);
        return ValueListenableBuilder(
          valueListenable: _squareDetails,
          builder: (_, future, child) => FutureBuilder<CoverageJson?>(
            future: future,
            builder: (_, snapshot) {
              final square = snapshot.data?['square'];
              if (snapshot.connectionState != ConnectionState.done ||
                  square is! CoverageJson || !mounted ||
                  generation != _cellGeneration) {
                return sheet(ctx, null);
              }
              return sheet(ctx, square);
            },
          ),
        );
      },
    ).then((result) {
      _cellSummaryShowing = false;
      if (!mounted || generation != _cellGeneration) return;
      final contact = responder;
      if (result == 'responder' && contact != null) {
        _showRepeaterDetailsById(contact.id, contactPreset: contact.preset);
      } else if (result == 'minimized') {
        // Collapse back to the stats pill (keep the footprint).
        _minimizeCellSummary(
          cell: cell,
          blob: blob,
          summaryFuture: summaryFuture,
          isImperial: isImperial,
        );
      } else {
        _clearCellHighlight();
      }
    });
  }

  /// Handles taps on custom layer features (repeater cluster bubbles and
  /// individual repeaters). Wired in [_onMapCreated] via
  /// `controller.onFeatureTapped.add(_handleFeatureTap)`.
  ///
  /// The iOS/Android tap dispatcher calls this for ANY tap that hits an
  /// interactive style layer, BEFORE falling back to `onMapClick`. Since our
  /// cluster source layers are interactive, taps on repeaters/clusters always
  /// route here (not through onMapClick).
  ///
  /// We dispatch by [layerId]:
  ///  - cluster bubble layer → zoom in 2 levels around the tap point
  ///  - individual repeater layer → look up the Repeater by id and open the
  ///    existing detail sheet
  ///
  /// [id] is the GeoJSON Feature `id` (the repeater's full public key for
  /// individual repeaters; MapLibre auto-generates one for cluster features).
  /// [annotation] is always null here since these layers aren't managed by
  /// the annotation manager.
  void _handleFeatureTap(
    math.Point<double> point,
    LatLng coordinates,
    String id,
    String layerId,
    Annotation? annotation,
  ) {
    if (!mounted) return;
    debugLog('[MAP] tap dispatch: layer=$layerId '
        'x=${point.x.toStringAsFixed(1)} y=${point.y.toStringAsFixed(1)} '
        'spider=${_spiderCenter != null}');

    // Spider spread marker: the user has picked one of the fanned-out repeaters
    // to inspect → collapse the spider and focus that repeater (focus mode + its
    // coverage cells), mirroring the GPS fall-through path in
    // _fallThroughToRepeaterAt.
    if (layerId == _spiderSymbolLayerId) {
      _collapseSpider();
      _showRepeaterDetailsById(id); // isolate: true (default)
      return;
    }

    // Cluster tap: zoom in by default, but spiderfy first when the cluster
    // contains markers stacked tightly enough that no further zoom would
    // separate them. We accept hits on either the bubble circle layer or
    // the count-text symbol layer (either may win the platform-side
    // top-down hit-test depending on tap position).
    //
    // The explicit 200ms duration is important for perceived responsiveness.
    // Without it, iOS uses setCamera(animated: true) which has a slow ease-in
    // start (~150ms before any noticeable motion). Passing a duration switches
    // the native code path to fly(to:withDuration:) which ramps in faster and
    // finishes in 200ms, making the tap feel "instant" rather than delayed.
    if (layerId == _repeaterClusterHitLayerId ||
        layerId == _repeaterClusterBubbleLayerId ||
        layerId == _repeaterClusterDotsLayerId ||
        layerId == _repeaterClusterCountLayerId) {
      _handleClusterBubbleTap(point, coordinates);
      return;
    }

    // Individual repeater: open the detail sheet. We ALSO check for stacked
    // siblings within the spider stick threshold and spread them out. In
    // Simplified Mode this is gated to max zoom (clustered, so the bubble-tap
    // path zooms in first; an individual hit below max zoom is a real lone
    // marker). In Detailed Mode there is no cluster bubble / "zoom in first"
    // path and stacked markers overlap at every zoom, so spiderfy fires at any
    // zoom — otherwise a stacked pile can only ever show one repeater's coverage
    // and the rest stay buried.
    if (layerId == _repeaterIndividualLayerId) {
      // If a spider is open and the user tapped a non-spider individual
      // (originals are filtered out via `inSpider`, so this can only be a
      // marker outside the spider's group), collapse the existing spider.
      if (_spiderCenter != null) {
        _collapseSpider();
      }

      final appState = context.read<AppStateProvider>();
      final detailed = appState.preferences.coverageGridSize == 100;
      if (_isAtMaxZoom() || detailed) {
        final group = _findSpiderGroup(coordinates, appState);
        if (group.length >= 2) {
          _spiderfy(coordinates, group);
          return;
        }
      }

      _showRepeaterDetailsById(id);
      return;
    }

    // Regional boundary: either the line or the label → info dialog.
    if (layerId == _regionBorderLineLayerId ||
        layerId == _regionBorderLabelLayerId) {
      _showBorderInfoDialog();
      return;
    }

    // Coverage cell: open the GRID SUMMARY. Coverage fills sit below the
    // repeaters, so reaching one means no repeater/cluster was hit. Accept ALL
    // coverage fill layers, not just the base overlay: the session patch layer
    // (the user's own freshly-pinged cells) renders ON TOP of the base, so a tap
    // on a patched cell — common when zoomed in near where you've wardriven —
    // returns the patch layer id and would otherwise be a dead tap. The tapped
    // footprint highlight and the repeater coverage cells are likewise tappable.
    // Platforms that don't dispatch fill-layer taps fall back to the
    // queryRenderedFeatures hit-test in _onMapEmptyTap.
    if (layerId == _activeCoverageLayerId ||
        layerId == _patchLayerId ||
        layerId == _cellHighlightLayerId ||
        layerId == _coverageCellsLayerId) {
      _showCellSummary(coordinates);
      return;
    }

    // GPS marker tap: the GPS marker is a non-interactive symbol on the
    // annotation manager layer (which sits ON TOP of all custom layers in
    // paint order). Without intervention, taps on the GPS marker hit the
    // annotation layer first and stop the iOS dispatcher from checking the
    // cluster layers underneath. Detect that case here and re-query the
    // cluster layers at the same screen point so the user can still tap
    // a cluster/repeater that the GPS marker happens to be sitting on top of.
    if (annotation is Symbol) {
      final kind = annotation.data?['kind'] as String?;
      if (kind == 'gps') {
        _fallThroughToRepeaterAt(point, coordinates);
        return;
      }
    }
  }

  /// Handle a tap on a cluster bubble (or its count label). Spiderfy is gated
  /// to max zoom; below that we just zoom in.
  ///
  /// At max zoom, the spider group is computed from the actual MapLibre
  /// cluster's `point_count` (queried back from the rendered feature) — we
  /// take the N nearest repeaters to the tapped coordinate. This deliberately
  /// avoids the transitive single-link clustering used by [_findSpiderGroup],
  /// which could chain across separate visual clusters when markers form a
  /// 42m-spaced trail and pull every chained marker into a single spider.
  Future<void> _handleClusterBubbleTap(
      math.Point<double> point, LatLng coordinates) async {
    if (!mounted) return;

    // Read the tapped cluster's point_count from MapLibre. This is the
    // authoritative count of leaves Supercluster grouped into this bubble —
    // matching it ensures the spider expands exactly the markers represented
    // by the tapped bubble, not a chained connected component.
    const layers = [
      _repeaterClusterHitLayerId,
      _repeaterClusterBubbleLayerId,
      _repeaterClusterDotsLayerId,
      _repeaterClusterCountLayerId,
    ];
    int? pointCount;
    var widened = false;
    try {
      pointCount = _clusterCountIn(
          await _mapController?.queryRenderedFeatures(point, layers, null));
      if (pointCount == null) {
        // Losing the count here is not harmless: the caller then falls back to
        // a BFS group, which can be WIDER than the cluster actually tapped and
        // so answers "zoom" where the real group would have answered "spread".
        // That is what made a tight group of three spread on some taps and
        // zoom on others. Widen to a small box around the finger before
        // giving up.
        widened = true;
        pointCount =
            _clusterCountIn(await _mapController?.queryRenderedFeaturesInRect(
          Rect.fromCenter(
            center: Offset(point.x, point.y),
            width: _clusterTapTolerancePx * 2,
            height: _clusterTapTolerancePx * 2,
          ),
          layers,
          null,
        ));
      }
    } catch (e) {
      debugError('[MAP] cluster point_count query failed: $e');
    }

    if (!mounted) return;
    _resolveClusterTap(coordinates, pointCount, widened: widened);
  }

  /// The `point_count` of the first clustered feature in [features], or null
  /// when none of them is a cluster.
  int? _clusterCountIn(List<dynamic>? features) {
    if (features == null) return null;
    for (final f in features) {
      final props = ((f as Map)['properties'] as Map?) ?? const {};
      if (props['cluster'] == true) {
        final pc = props['point_count'];
        if (pc is num) return pc.toInt();
      }
    }
    return null;
  }

  /// Zooms in on [coordinates], far enough to be worth the tap.
  ///
  /// [target] is the zoom that would actually break the tapped cluster apart;
  /// pass null when that is unknown and the old fixed two-level step is the
  /// best available guess. Either way the result never zooms less than the old
  /// step did, and never past the user's ceiling.
  ///
  /// Returns false when the camera is already as far in as it will go, so the
  /// caller can spend the tap on something else instead of a move the user
  /// cannot see. That dead tap is what made a stacked cluster feel broken:
  /// every press at max zoom animated to the zoom it was already at.
  bool _zoomInOnCluster(LatLng coordinates, {double? target}) {
    if (!_canAnimateCamera ||
        !isValidLatLng(coordinates.latitude, coordinates.longitude)) {
      return false;
    }
    final currentZoom = _mapController?.cameraPosition?.zoom ?? _defaultZoom;
    final step = currentZoom + 2;
    final newZoom = math.min(math.max(target ?? step, step), _maxUserZoom);
    if (newZoom <= currentZoom + 0.01) return false;
    _mapController?.animateCamera(
      CameraUpdate.newLatLngZoom(coordinates, newZoom),
      duration: const Duration(milliseconds: 200),
    );
    return true;
  }

  /// What a tap on a cluster does: zoom in, spread it out, or close the spread
  /// that is already open. Shared by the direct tap path and the GPS-marker
  /// fall-through so the two can never answer differently.
  ///
  /// **One press, one useful outcome.** The old rule was "zoom two levels, and
  /// only spread once you hit max zoom", so a group took three or four presses
  /// before anything useful happened and the presses at the end did nothing at
  /// all. Now the group's own geography decides. If some reachable zoom would
  /// pull it apart, the tap jumps STRAIGHT to that zoom rather than crawling
  /// two levels at a time. If no zoom ever would, because the markers share a
  /// rooftop, it spreads immediately at whatever zoom the user is on.
  void _resolveClusterTap(LatLng coordinates, int? pointCount,
      {bool widened = false}) {
    if (!mounted) return;
    final appState = context.read<AppStateProvider>();
    // If we couldn't read point_count (race with style reload, etc.), fall
    // back to the BFS-based group — better to spiderfy something than nothing.
    final group = pointCount != null
        ? _findSpiderGroupForCluster(coordinates, pointCount, appState)
        : _findSpiderGroup(coordinates, appState);

    // Re-tap on the open spider's own group → collapse instead of churn. This
    // now has to run at every zoom, not just max: a spider can be open lower
    // down since the group's spread, not the zoom, decides when to spread.
    if (_spiderCenter != null) {
      final spiderIds = _spiderRepeaters.map(_repeaterIdentity).toSet();
      if (group.any((r) => spiderIds.contains(_repeaterIdentity(r)))) {
        debugLog('[MAP] cluster tap: count=${pointCount ?? 'unknown'}'
            '${widened ? ' (widened)' : ''} group=${group.length} '
            'zoom=${_mapController?.cameraPosition?.zoom.toStringAsFixed(2) ?? '?'} '
            '-> collapse');
        _collapseSpider();
        return;
      }
      _collapseSpider();
    }

    // The zoom that would actually pull this group apart, or null when no
    // reachable zoom does. Jumping straight there is what turns a three-press
    // zoom crawl into one press.
    final expansionZoom =
        group.length >= 2 ? _clusterExpansionZoom(group) : null;
    final currentZoom = _mapController?.cameraPosition?.zoom;
    void log(String action) => debugLog(
        '[MAP] cluster tap: count=${pointCount ?? 'unknown'}'
        '${widened ? ' (widened)' : ''} group=${group.length} '
        'zoom=${currentZoom?.toStringAsFixed(2) ?? '?'} '
        'expansion=${expansionZoom?.toStringAsFixed(0) ?? 'none'} -> $action');

    if (expansionZoom != null) {
      if (_zoomInOnCluster(coordinates, target: expansionZoom)) {
        log('zoom');
        return;
      }
    }

    if (group.length >= 2) {
      _spiderfy(coordinates, group);
      log('spread');
      return;
    }

    // No group resolved, so there is nothing to spread. A zoom is still the
    // most useful thing a tap can do, and it no-ops harmlessly at max zoom.
    log(_zoomInOnCluster(coordinates) ? 'zoom (no group)' : 'nothing');
  }

  /// The zoom that would pull [group] apart into separate markers, or null
  /// when no reachable zoom does and the tap should spread it instead.
  /// Pure geometry, in `cluster_spread.dart`.
  double? _clusterExpansionZoom(List<Repeater> group) {
    final located = group.where((r) => r.hasLocation).toList();
    return clusterExpansionZoom(
      lats: [for (final r in located) r.lat],
      lons: [for (final r in located) r.lon],
      maxZoom: _maxUserZoom,
      clusterRadiusPx: _clusterRadiusPx,
    );
  }

  /// When a tap hits the GPS marker (which has no detail sheet), try to find
  /// any repeater cluster or individual repeater under the same point and
  /// dispatch THAT instead. We use [queryRenderedFeatures] explicitly scoped
  /// to the cluster source's layers, since the iOS native tap dispatcher
  /// already short-circuited at the GPS marker layer above.
  Future<void> _fallThroughToRepeaterAt(
    math.Point<double> point,
    LatLng coordinates,
  ) async {
    if (_mapController == null) return;
    try {
      // Query the spider symbols FIRST so a tap on a spread marker hidden
      // under the GPS overlay still routes to the spider's detail sheet
      // (rather than the original repeater layer beneath it).
      final features = await _mapController!.queryRenderedFeatures(
        point,
        const [
          _spiderSymbolLayerId,
          _repeaterClusterHitLayerId,
          _repeaterClusterCountLayerId,
          _repeaterClusterDotsLayerId,
          _repeaterClusterBubbleLayerId,
          _repeaterIndividualLayerId,
        ],
        null,
      );
      if (features.isEmpty || !mounted) return;

      // The Dart-side wrapper jsonDecodes each feature into a Map for us
      // (see method_channel_maplibre_gl.dart::queryRenderedFeatures). So we
      // can read properties directly without parsing JSON.
      final feature = features.first as Map;
      final properties = (feature['properties'] as Map?) ?? {};

      // Cluster (auto-tagged by MapLibre when cluster: true is set on source).
      if (properties['cluster'] == true) {
        // We already have the feature in hand here, so read `point_count`
        // directly instead of re-querying, then hand it to the same resolver
        // the direct tap path uses.
        final pcRaw = properties['point_count'];
        _resolveClusterTap(coordinates, pcRaw is num ? pcRaw.toInt() : null);
        return;
      }

      // Individual repeater (cluster or spider symbol). The feature `id`
      // field is the full repeater key we set in our feature builders. Spider
      // symbols never need spiderfy expansion — they ARE the spread; just
      // open the detail sheet and leave the spider open.
      final repeaterId =
          (feature['id'] ?? properties['repeaterId'])?.toString();
      if (repeaterId == null) return;

      // For an individual layer hit (not a spider symbol), apply the same
      // stacked-siblings test as the direct tap path. queryRenderedFeatures
      // doesn't expose layerId per result in 0.25, so we infer: if a spider is
      // open, the original individuals are filtered out, so any individual hit
      // must be a non-stacked marker → just open the detail sheet. Otherwise run
      // the spiderfy test — gated to max zoom in Simplified Mode, but at any
      // zoom in Detailed Mode (un-clustered, so stacked markers overlap at every
      // zoom and have no cluster-bubble "zoom in first" path). Mirrors the
      // direct tap path.
      if (_spiderCenter != null) {
        // User tapped outside the open spider's group — collapse + show
        // detail sheet for the tapped marker.
        _collapseSpider();
      } else {
        final appState = context.read<AppStateProvider>();
        final detailed = appState.preferences.coverageGridSize == 100;
        if (_isAtMaxZoom() || detailed) {
          final group = _findSpiderGroup(coordinates, appState);
          if (group.length >= 2) {
            _spiderfy(coordinates, group);
            return;
          }
        }
      }
      _showRepeaterDetailsById(repeaterId);
    } catch (e) {
      debugError('[MAP] queryRenderedFeatures fall-through failed: $e');
    }
  }

  /// Open the repeater detail sheet for a given [repeaterId]. Looks up the
  /// Repeater object from app state and recomputes its conflict status.
  /// Used by both direct tap dispatch and the GPS fall-through path.
  void _showRepeaterDetailsById(String repeaterId,
      {bool isolate = true, String? contactPreset}) {
    if (!mounted) return;
    final appState = context.read<AppStateProvider>();
    final repeater = RepeaterLookup.fromRepeaters(appState.repeaters)
        .resolveByHex(repeaterId);
    if (repeater == null) return;

    final isDuplicate =
        appState.repeaterConflictHexIds.contains(_repeaterIdentity(repeater));

    _showRepeaterDetails(
      repeater,
      isDuplicate: isDuplicate,
      isolate: isolate,
      expand: contactPreset != null,
      contactPreset: contactPreset,
    );
  }

  /// Restore all repeaters after a repeater isolation (web-parity "click a
  /// repeater hides the rest"). No-op if nothing is isolated. No setState —
  /// nothing in build() reads [_isolatedRepeaterId]; the source is pushed
  /// imperatively, matching the focus/spider resyncs.
  void _clearRepeaterIsolation() {
    if (_isolatedRepeaterId == null) return;
    _isolatedRepeaterId = null;
    // Tear down any Feature B coverage cells/lines drawn for the selection and
    // restore the base coverage tiles it dimmed.
    _clearCoverageLines();
    _clearCoverageCells();
    _restoreCoverageBackdropForRepeater();
    if (!mounted) return;
    _syncRepeaterSymbols(context.read<AppStateProvider>());
    // Restore the shared focus camera if no focus view remains (no-op during a
    // switch, where the incoming view is already marked active).
    _exitFocusCameraIfDone();
  }

  /// Restore the base coverage overlay opacity dimmed by a Feature B repeater
  /// coverage draw (honours ping focus, which keeps the overlay hidden at 0).
  /// No-op when not dimmed.
  void _restoreCoverageBackdropForRepeater() {
    if (!_coverageDimmedForRepeater) return;
    _coverageDimmedForRepeater = false;
    if (!mounted) return;
    final restore = _focusedPingLocation != null
        ? 0.0
        : context.read<AppStateProvider>().preferences.coverageOverlayOpacity;
    _applyCoverageOverlayOpacity(restore);
  }

  void _handleStyleLoadedCallback(AppStateProvider appState) {
    if (!mounted) return;
    runAsyncCallbackSafely(
      () => _onStyleLoaded(appState),
      onError: (error, stackTrace) {
        debugError('[MAP] Style restoration failed: $error', stackTrace);
      },
    );
  }

  Future<void> _onStyleLoaded(AppStateProvider appState) {
    if (!mounted) return Future<void>.value();
    if (_styleLoadRunner.isRunning) {
      debugLog(
          '[MAP] _onStyleLoaded re-entered while already running, scheduling one follow-up');
    }
    return _styleLoadRunner.run(() => _restoreStyle(appState));
  }

  bool _canContinueStyleRestore() =>
      mounted && !_styleLoadRunner.isCancelled && _mapController != null;

  Future<void> _restoreStyle(AppStateProvider appState) async {
    // Defensive guard for any direct nested invocation. The callback boundary
    // above coalesces normal plugin re-entry before reaching this method.
    if (!_canContinueStyleRestore()) return;
    if (_styleLoadInProgress) {
      debugLog(
          '[MAP] _onStyleLoaded re-entered while already running, skipping');
      return;
    }
    _styleLoadInProgress = true;
    final isStyleReload = _hasStyleLoadedOnce;
    // This restore supersedes any deferred re-sync armed by the previous style
    // load. Bumping here (as well as when the reload begins in _buildMap, which
    // a programmatic style swap may not route through) makes that stale
    // callback bail rather than push into a style this pass is still building.
    _androidStyleResyncGen++;
    // Whether the Android GL pipeline workaround at the end of this pass will
    // arm a deferred re-sync. Read before the annotation sync below, which
    // hands the data-version stamp over to the re-sync when it is true.
    final androidResyncPending = !kIsWeb && Platform.isAndroid && isStyleReload;
    try {
      _styleLoaded = true;
      _isMapReady = true;

      // Let the GL surface render one frame before allowing camera animations.
      // Without this, constrainCameraAndZoomToBounds can produce NaN on the
      // very first flyTo/easeTo after style load (the viewport may be
      // zero-sized or the projection matrix degenerate).
      _cameraAnimationReady = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _cameraAnimationReady = true;
        }
      });

      // CRITICAL: clear stale Symbol references from any previous style load.
      // Style reloads cause maplibre_gl to construct a brand-new SymbolManager
      // with empty internal _idToAnnotation maps. Our _coverageSymbols /
      // _distanceLabelSymbols still reference the OLD
      // Symbol objects whose IDs are not in the new manager — calling
      // updateSymbol on them throws "you can only set existing annotations".
      // Clearing them now means the next sync will call addSymbol (which
      // creates fresh symbols in the new manager) instead of updateSymbol.
      // The dedicated GPS-puck source/layer is wiped by the style reload too;
      // reset the guard so _ensureGpsPuckLayer recreates it (topmost) below.
      _gpsPuckLayerInstalled = false;
      _registeredGpsImages.clear();
      _scopePulse?.cancel();
      _coverageSymbols.clear();
      _coverageSymbolSig.clear();
      // The native SymbolManager is rebuilt empty here, so the next sync re-adds
      // every symbol via addSymbol. Drop the stale z-order map so re-added keys
      // get fresh (higher) counter values and stay monotonic with re-creation
      // order — but keep _coverageZCounter climbing (never reset it).
      _coverageZIndex.clear();
      _distanceLabelSymbols.clear();
      // Distance-label companions: the native side wipes registered images on
      // style reload, so the "already registered" cache must be cleared too or
      // the next focus mode will skip addImage() and reference a non-existent
      // image. The size/repeater-position maps are cleared for consistency.
      _distanceLabelImageSize.clear();
      _distanceLabelRepeaterPos.clear();
      _registeredDistanceLabelImages.clear();
      _registeredDistanceLabelImageSizes.clear();
      // Detailed-mode baked repeater chips are dropped by the native side on
      // style reload too — clear the cache so the next sync re-registers them.
      _registeredChipImages.clear();
      _registeredDotImages.clear();
      // Mark cluster layers as not-ready until _setupRepeaterClusterLayers
      // creates them on the new style. This gates build()-driven post-frame
      // syncs from racing ahead of source creation.
      _clusterLayersReady = false;

      // Style reload wipes the native layer stack, so any tracked coverage
      // overlay IDs now reference layers that no longer exist. Reset them so
      // the next refresh treats this as a fresh add.
      _activeCoverageSourceId = null;
      _activeCoverageLayerId = null;
      // Same reasoning for the focus-lines source/layers — gone with the
      // style. Clear the flag so _updateFocusLines won't try to remove
      // already-gone layers next time it's called.
      _focusLinesInstalled = false;
      // The tap cell-highlight overlay is likewise gone; _addCoverageOverlay
      // re-installs it below.
      _cellHighlightReady = false;
      // Community coverage line/cell layers + their tracked symbols/images are
      // also gone with the style; reset so the next draw treats it as fresh.
      _coverageLinesInstalled = false;
      _coverageCellsInstalled = false;
      _repeaterCoverageLines = null;
      _coverageHeardRepeaterIds = null;
      _coverageDistanceLabelSymbols.clear();
      _registeredCoverageLabelImages.clear();
      _registeredCoverageLabelImageSizes.clear();

      // Disable symbol decluttering on the annotation manager. By default,
      // MapLibre symbol layers hide overlapping icons/labels at lower zoom to
      // reduce visual clutter — but for wardriving we want every coverage
      // marker visible regardless of density. (Repeaters are now in their own
      // cluster-enabled GeoJSON layer with its own per-layer overlap settings.)
      if (!_canContinueStyleRestore()) return;
      await _configureSymbolDecluttering();
      if (!_canContinueStyleRestore()) return;

      // Pre-render and register all marker bitmaps for native annotations.
      // Style reloads (e.g., user switches dark→liberty) wipe registered images,
      // so we always re-register on every style load. Awaited so the cluster
      // layer (which references icon image names) sees them when it's created.
      _imagesRegistered = false;
      if (!_canContinueStyleRestore()) return;
      await _registerMapImages(appState);
      if (!_canContinueStyleRestore()) return;

      // Set up the repeater source + layers. Must run AFTER images are
      // registered, since the individual symbol layer's iconImage expression
      // looks up names registered by _registerMapImages. Clustering follows the
      // Grid Mode pref: Detailed (gsize 100) renders every repeater individually.
      if (!_canContinueStyleRestore()) return;
      await _setupRepeaterClusterLayers(
          clustered: appState.preferences.coverageGridSize != 100);
      if (!_canContinueStyleRestore()) return;

      // Re-add coverage overlay AFTER cluster layers exist so _addCoverageOverlay
      // can target the bottom repeater layer as its belowLayerId reference. This
      // keeps the insertion point consistent with the host watcher path:
      // both end up with raster at the bottom of the repeater stack, not above it.
      if (!_canContinueStyleRestore()) return;
      await _refreshCoverageOverlay(appState);
      if (!_canContinueStyleRestore()) return;
      _lastOverlayHostCode = _overlayHostKey(appState);

      // Regional boundary layer — style reload wipes custom sources/layers.
      // Reset the revision so the build()-driven watcher will repaint even
      // if the polygon list hasn't changed (it almost always hasn't).
      _lastRegionBorderRevision = -1;
      if (!_canContinueStyleRestore()) return;
      await _refreshRegionBorders(appState);
      if (!_canContinueStyleRestore()) return;

      // GPS puck: dedicated top-most source+layer. Install AFTER coverage +
      // repeaters + borders so it sits above them all (always-on-top by layer
      // order). Idempotent; _syncGpsSymbol also ensures it before its first push.
      if (!_canContinueStyleRestore()) return;
      await _ensureGpsPuckLayer();
      if (!_canContinueStyleRestore()) return;

      // Start tile-load timeout. If onMapIdle doesn't fire within N seconds,
      // we assume tiles are failing to load (network down, server error, etc.)
      // and surface a banner. Cleared as soon as onMapIdle fires.
      // When tiles are disabled (cache-only mode), suppress the warning — cached
      // tiles load instantly or not at all; a timeout would be misleading.
      _tileLoadTimeoutTimer?.cancel();
      final tilesEnabled = appState.preferences.mapTilesEnabled;
      _lastMapTilesEnabled = tilesEnabled;
      // Ensure MapLibre offline mode matches the user's preference.
      _setOfflineIfSupported(!tilesEnabled);
      if (tilesEnabled) {
        _tileLoadTimeoutTimer =
            Timer(const Duration(seconds: _tileLoadTimeoutSeconds), () {
          if (!mounted) return;
          _consecutiveTileLoadFailures++;
          debugWarn(
              '[MAP] Tile load timeout — tiles did not finish loading within ${_tileLoadTimeoutSeconds}s ($_consecutiveTileLoadFailures/$_tileLoadFailureThreshold)');
          if (_consecutiveTileLoadFailures >= _tileLoadFailureThreshold) {
            appState.logError(
              'Map tiles unavailable — check connection',
              severity: ErrorSeverity.warning,
              autoSwitch: false,
            );
            setState(() {});
          }
        });
      } else {
        _consecutiveTileLoadFailures = 0;
      }

      // First-load-only setup: center on GPS and register camera listener.
      // On subsequent style switches, preserve the user's pan position.
      if (!_hasStyleLoadedOnce) {
        _hasStyleLoadedOnce = true;

        // Center on GPS if available (initial centering). Skip on invalid
        // coords — an out-of-range/NaN LatLng aborts the app in MapLibre.
        final stylePos = appState.currentPosition;
        if (stylePos != null &&
            isValidLatLng(stylePos.latitude, stylePos.longitude) &&
            _canAnimateCamera &&
            _canContinueStyleRestore()) {
          final center = LatLng(stylePos.latitude, stylePos.longitude);
          _mapController!.animateCamera(
            CameraUpdate.newLatLngZoom(center, _defaultZoom),
          );
        }

        // Register camera listener ONCE so marker overlay positions update on pan/zoom
        _mapController!.addListener(_onCameraChanged);
      }

      // Force an initial annotation sync now that images are registered AND the
      // cluster source/layers exist. This pushes the current app state into the
      // newly-created native annotations on first style load (and again whenever
      // the style is reloaded, since style reloads wipe everything).
      if (_canContinueStyleRestore()) {
        await _syncAllAnnotations(appState);
        if (!_canContinueStyleRestore()) return;
        // Update the data version to match what we just synced. Without this,
        // the build()-driven post-frame sync would fire AGAIN with the same
        // data because _lastMarkerDataVersion still holds the previous value
        // — that double-sync was racing the first sync's symbol refs and
        // throwing "you can only set existing annotations" errors twice.
        //
        // On an Android style RELOAD the push above may have been swallowed by
        // the GL commit (see the deferred re-sync below), so the stamp is left
        // to the re-sync, once its own push has landed. Until then the old
        // value stands and a build-driven post-frame sync is free to retry the
        // pins, which is the point: stamping here for a dropped sync is what
        // left the coverage pins missing until the next marker change.
        if (!androidResyncPending) {
          _lastMarkerDataVersion = _computeMarkerDataVersion(appState);
        }
        // The GPS-only sync gate needs no capture here: _syncAllAnnotations
        // ran _syncGpsSymbol, which records the version itself when its push
        // lands (and deliberately doesn't when it bails, so the build-driven
        // sync retries).
        if (mounted) setState(() {});
      }

      // Android GL pipeline workaround: on style RELOADS (user cycling the
      // basemap), the MapLibre Android SDK can silently drop layer data that
      // is pushed immediately during onStyleLoaded. The native style object
      // is valid and the method channel calls succeed, but the GL render
      // thread has not committed the new style yet, so the data is accepted
      // but never drawn. A short delay lets the GL pipeline finish, then
      // re-pushing everything this pass wrote makes it all appear. This
      // mirrors what a manual toggle-off-then-on does. Skipped on first load
      // (no issue there) and on iOS/web. The generation guard ensures a rapid
      // style cycle cancels the stale re-sync.
      if (androidResyncPending && mounted && _canContinueStyleRestore()) {
        final gen = ++_androidStyleResyncGen;
        Future.delayed(const Duration(milliseconds: 250), () {
          runAsyncCallbackSafely(
            () => _runAndroidStyleResync(appState, gen),
            onError: (error, stackTrace) => debugError(
                '[MAP] Android deferred style re-sync failed: $error',
                stackTrace),
          );
        });
      }
    } finally {
      _styleLoadInProgress = false;
    }
  }

  /// Android-only: re-pushes everything the style-loaded pass wrote, a short
  /// delay after it ran. See the arming site in [_restoreStyle] for why the
  /// first push can be accepted natively yet never drawn.
  ///
  /// This mirrors the style-loaded pass push for push: coverage overlay,
  /// region borders, then the full annotation sync (repeaters, coverage ping
  /// symbols including deferred pins, GPS puck, focus lines, distance labels).
  /// [gen] is the generation captured when the callback was armed; a newer
  /// style load, or the start of the next restore, bumps the counter and this
  /// run bails rather than pushing into a style it does not belong to.
  Future<void> _runAndroidStyleResync(
      AppStateProvider appState, int gen) async {
    if (!_androidResyncStillValid(gen)) {
      _abandonAndroidResync('superseded before it started');
      return;
    }
    debugLog('[MAP] Android deferred style re-sync (gen=$gen)');

    // Coverage overlay: source + fill layer + the tap cell-highlight layers.
    try {
      await _refreshCoverageOverlay(appState);
    } catch (e) {
      debugError('[MAP] Android re-sync: coverage overlay failed: $e');
    }
    if (!_androidResyncStillValid(gen)) {
      _abandonAndroidResync('superseded after the coverage overlay');
      return;
    }

    // Region borders. Reset the revision first so the build-driven watcher
    // repaints them too if this push is the one that gets dropped.
    try {
      _lastRegionBorderRevision = -1;
      await _refreshRegionBorders(appState);
    } catch (e) {
      debugError('[MAP] Android re-sync: region borders failed: $e');
    }
    // Re-check immediately before the annotation leg, not only after the legs
    // above: a style load that started while they ran makes every sub-sync of
    // _syncAllAnnotations bail at its own _styleLoaded guard, and stamping the
    // data version for that push would recreate the very bug this re-sync
    // exists to fix.
    if (!_androidResyncStillValid(gen)) {
      _abandonAndroidResync('superseded before the annotation sync');
      return;
    }

    // Repeaters, coverage ping symbols, GPS puck, focus lines, distance
    // labels: the same set _syncAllAnnotations pushed during the style-loaded
    // pass.
    if (_syncInFlight) {
      // A build-driven sync owns the symbol maps right now. Running a second
      // pass alongside it would have each cleanup loop remove what the other
      // just added, so let it finish and leave the data version unclaimed:
      // the rebuild re-syncs once it is done.
      _abandonAndroidResync('annotation sync already in flight');
      return;
    }
    _syncInFlight = true;
    try {
      await _syncAllAnnotations(appState);
      // The annotation manager mirrors every symbol into one GeoJSON source
      // and only rewrites it on an add/update, so a sync that finds nothing
      // changed (the usual case 250 ms after a style load) pushes nothing at
      // all. Force the rewrite, or the coverage pins the swallowed push
      // dropped would stay invisible.
      await _repushCoverageSymbols();
      // Claim the data version ONLY if this run is still the current one after
      // its own awaits. A style load that landed during them means nothing was
      // pushed, so -1 sends the next build back for another sync.
      _lastMarkerDataVersion = _androidResyncStillValid(gen)
          ? _computeMarkerDataVersion(appState)
          : -1;
    } catch (e) {
      debugError('[MAP] Android re-sync: annotation sync failed: $e');
      // Unstamped, so the next build retries the pins.
      _lastMarkerDataVersion = -1;
    } finally {
      _syncInFlight = false;
    }
    if (mounted) setState(() {});
  }

  /// Gives up on a deferred re-sync without claiming the marker data version.
  ///
  /// Leaving the previous value in place is NOT enough: the style-loaded pass
  /// hands the stamp to this re-sync, so when nothing about the marker data
  /// changed across the style load the old value still matches what build()
  /// computes and the build-driven sync never fires. Resetting to -1 (and
  /// asking for a rebuild, since the map only rebuilds when something notifies
  /// it) is what gets the next build back into the sync at all.
  ///
  /// What that retry recovers is narrower than a full re-push. It rewrites the
  /// repeater source and the GPS puck, and it repaints the region borders
  /// because the border revision was reset to -1 on the way in. The coverage
  /// ping symbols are NOT re-pushed: nothing about them changed, so the
  /// annotation manager takes its unchanged branch and skips them. Those pins
  /// come back only from the concurrent sync that superseded this one, or from
  /// the next real marker change.
  void _abandonAndroidResync(String why) {
    debugLog('[MAP] Android deferred style re-sync abandoned: $why');
    _lastMarkerDataVersion = -1;
    if (mounted) setState(() {});
  }

  /// True while the deferred re-sync armed at generation [gen] is still the
  /// current one and the map can take pushes.
  bool _androidResyncStillValid(int gen) =>
      mounted &&
      _mapController != null &&
      _styleLoaded &&
      _clusterLayersReady &&
      gen == _androidStyleResyncGen;

  /// Rewrites the annotation manager's whole symbol source.
  ///
  /// Updating a single symbol is enough: the symbol manager has no per-layer
  /// selector, so its set path rewrites every feature at once. One native
  /// round trip re-pushes the coverage pins and the distance labels together.
  Future<void> _repushCoverageSymbols() async {
    final controller = _mapController;
    final symbol = _coverageSymbols.values.firstOrNull;
    if (controller == null || symbol == null) return;
    try {
      // Empty options: nothing about the symbol changes, only the push.
      await controller.updateSymbol(symbol, const SymbolOptions());
    } catch (e) {
      debugError('[MAP] Android re-sync: coverage symbol re-push failed: $e');
    }
  }

  /// Fires when the map finishes loading visible tiles and the camera is idle.
  /// We use this as the "tiles loaded successfully" signal — clears the failure
  /// timer and hides any tile-load warning banner. Also releases any pending
  /// coverage-overlay swap waiter so the previous buffer can be retired now
  /// that the new tiles have rendered.
  void _onMapIdle() {
    _tileLoadTimeoutTimer?.cancel();

    // First idle = the GL surface has rendered → the native viewport is now
    // valid and camera animations are safe (see _mapHasRenderedOnce). Nudge a
    // rebuild so the deferred one-shot initial zoom (held while the map was not
    // yet rendered) re-attempts via build()'s _handleGpsPosition safety-net.
    if (!_mapHasRenderedOnce && mounted) {
      _mapHasRenderedOnce = true;
      debugLog('[MAP] First map idle — camera animations enabled');
      setState(() {});
    }

    if (_consecutiveTileLoadFailures > 0 && mounted) {
      if (_consecutiveTileLoadFailures >= _tileLoadFailureThreshold) {
        debugLog(
            '[MAP] Tiles recovered after $_consecutiveTileLoadFailures consecutive load failures');
      }
      _consecutiveTileLoadFailures = 0;
      setState(() {});
    }
  }

  /// Fires when the camera stops moving — after both gestures and
  /// programmatic animations. Auto-follow uses [_autoFollowDesiredZoom] as
  /// a *one-shot* zoom target: tap-to-follow sets it to [_maxUserZoom],
  /// the resulting animateCamera lands at that zoom, and this idle handler
  /// then clears it. Subsequent GPS ticks fall through to the camera's
  /// current zoom (line ~1005), so the user can pinch-zoom freely while
  /// auto-follow is on without each tick snapping the zoom back.
  void _onCameraIdle() {
    if (_mapController == null) return;
    _rememberCameraZoom();
    // Left the opening world view (the first zoom-in, or the user zoomed in):
    // restore the normal min zoom. Only once the camera is back above it, so
    // tightening the limit cannot snap the camera.
    if (_worldViewActive && _zoomRestoreSettled) {
      final zoom = _mapController?.cameraPosition?.zoom;
      if (zoom != null && zoom >= MapViewState.minZoom && mounted) {
        setState(() => _worldViewActive = false);
      }
    }
    if (!_autoFollow) return;
    _autoFollowDesiredZoom = null;
  }

  /// The zoom a startup camera move should land at: the one the user last left
  /// the map at, else [firstLaunchZoom]. Read live from the provider, because
  /// the GPS listener can run this before the widget has rebuilt.
  double _startupZoom(AppStateProvider appState, double firstLaunchZoom) =>
      appState.mapViewState.zoom ?? firstLaunchZoom;

  /// Record the settled camera zoom so the next launch opens at it. Skipped
  /// for transient cameras: a focus view (tapped ping, cell or repeater) and
  /// the history session fit. The provider drops repeats and debounces writes.
  void _rememberCameraZoom() {
    if (!mounted) return;
    final zoom = _mapController?.cameraPosition?.zoom;
    if (zoom == null || !zoom.isFinite) return;
    final appState = context.read<AppStateProvider>();
    if (!appState.preferencesLoaded) return;
    if (_cameraFocusActive || appState.viewingHistorySession) {
      _transientZoomHeld = zoom;
      return;
    }
    // A transient view leaves its zoom behind when it closes (the history
    // fit stays put). That is not the user's until they zoom away from it.
    final held = _transientZoomHeld;
    if (held != null) {
      if (!MapViewState.zoomWorthSaving(held, zoom)) return;
      _transientZoomHeld = null;
    }
    if (!_zoomRestoreSettled) {
      final created = _initialCameraZoom;
      if (created == null || !MapViewState.zoomWorthSaving(created, zoom)) {
        return;
      }
      // The user zoomed before any startup zoom ran: theirs wins.
      _zoomRestoreSettled = true;
    }
    appState.rememberMapZoom(zoom);
  }

  /// Add MeshMapper coverage raster overlay as a MapLibre source+layer.
  /// Allocates fresh suffixed IDs each call to avoid native collisions.
  /// Gated entry point; see [_coverageGate].
  Future<void> _addCoverageOverlay(AppStateProvider appState) =>
      _coverageGate.run(() => _addCoverageOverlayLocked(appState));

  Future<void> _addCoverageOverlayLocked(AppStateProvider appState) async {
    if (_mapController == null || !_showMeshMapperOverlay) {
      debugLog(
          '[MAP] Coverage overlay add skipped: controller=${_mapController != null}, showOverlay=$_showMeshMapperOverlay');
      return;
    }
    if (!appState.preferences.mapTilesEnabled) {
      debugLog('[MAP] Coverage overlay add skipped: mapTilesEnabled=false');
      return;
    }
    if (appState.coverageHostCode == null ||
        appState.coverageHostCode!.isEmpty) {
      debugLog('[MAP] Coverage overlay add skipped: '
          'coverageHostCode=${appState.coverageHostCode}');
      return;
    }

    final prefs = appState.preferences;
    // The region's site, or the group's when the zone belongs to one: the
    // group's site merges every member's coverage.
    final zone = appState.coverageHostCode!.toLowerCase();
    final gridSize = prefs.coverageGridSize;
    final recentDays = appState.coverageOverlayDays;
    // Display every recent result. Only the Smart Pinging lookup filters types.
    final recentSuffix = recentDays == null ? '' : '&f_days=$recentDays';
    // The preset filter (f_freq, f_bw, f_sf; never f_cr) so the overlay
    // paints the preset the radio is on, or was last on. Values are digits
    // and dots, so no encoding. Absent = the region's default layer.
    final radioFilter = appState.radioFilterQuery;
    final radioSuffix = radioFilter == null
        ? ''
        : '&f_freq=${radioFilter['f_freq']}&f_bw=${radioFilter['f_bw']}&f_sf=${radioFilter['f_sf']}';

    // Replace, never stack: if an overlay is already up (double-triggered
    // add, resume racing a rebuild), tear it down first or the old
    // source+layer pair leaks untracked on the map.
    if (_activeCoverageSourceId != null) {
      await _removeCoverageOverlayLocked();
    }

    final sourceId = _nextCoverageSourceId();
    final layerId = _coverageLayerIdFor(sourceId);

    try {
      // Target the bottom of the repeater cluster stack when it exists, so the
      // overlay lands beneath ALL marker layers (repeater clusters + symbol
      // annotations). Fallback to the symbol annotation layer if cluster layers
      // haven't been created yet.
      final belowLayer = _clusterLayersReady
          ? _repeaterIndividualLayerId
          : _symbolAnnotationLayerId();
      // While ping focus mode is active, force the newly added layer to
      // opacity 0 so an overlay rebuild (zone/grid/palette change) doesn't
      // make the overlay pop back into view in the middle of focus mode.
      // Dismissing focus restores the preference value via
      // _applyCoverageOverlayOpacity in _dismissPingFocus.
      final opacity =
          _focusedPingLocation != null ? 0.0 : prefs.coverageOverlayOpacity;

      // The server emits an integer status category per cell (st); colour
      // happens HERE via match expressions, so colour-vision palettes apply
      // without any server param and a tile carries data, not pixels.
      // cf declares the tile format this build understands (blocks carrying
      // `k`); only send it while the decoder, the patch filter and the paint
      // all handle blocks.
      final graph = appState.overlayGraph;
      final suffix = coverageGraphSuffix(graph, zone,
          squareRevision: _squareRevision);
      final url =
          '${ServerConfig.regionUrl(zone)}/vector_tile.php?z={z}&x={x}&y={y}&gsize=$gridSize&cf=$kCoverageTileFormat$radioSuffix$recentSuffix$suffix';
      debugLog(
          '[MAP] Coverage overlay source: gsize=$gridSize preset=${appState.radioFilterKey ?? 'any'}');
      // minzoom 2: the server answers z2 and up, zoomed-out tiles as blocks
      // of 300 m cells (each carrying `k`). Blocks and cells share paint.
      await _mapController!.addSource(
        sourceId,
        VectorSourceProperties(tiles: [url], minzoom: 2, maxzoom: 14),
      );
      await _mapController!.addFillLayer(
        sourceId,
        layerId,
        FillLayerProperties(
          fillColor:
              CoverageTilePalette.fillColorExpression(prefs.colorVisionType,
                  dynamicCoverage: appState.overlayGraph != null),
          fillOutlineColor:
              CoverageTilePalette.borderColorExpression(prefs.colorVisionType,
                  dynamicCoverage: appState.overlayGraph != null),
          fillOpacity: opacity,
        ),
        sourceLayer: 'coverage',
        belowLayerId: belowLayer,
      );
      _activeCoverageSourceId = sourceId;
      _activeCoverageLayerId = layerId;

      // The session patch rides directly above the base layer (same anchor,
      // added later = higher) with identical styling. Creation is
      // self-healing: if it fails here, the next patch update retries it.
      // The base-layer filter is only applied once the patch layer exists —
      // hiding cells the patch can't draw would punch holes in the overlay.
      _patchLayerReady = false;
      if (await _ensureCoveragePatchLayer(appState)) {
        _lastAppliedPatchVersion = appState.coveragePatchVersion;
        await _applyBasePatchFilter(appState, layerId);
      }

      // Tap-to-highlight overlay: installed empty here (renders nothing until a
      // cell tap pushes a block into it). Self-heals on first tap if this fails.
      _cellHighlightReady = false;
      await _ensureCellHighlightLayer();

      _lastAppliedCoverageOpacity = opacity;
      _lastAppliedGridSize = gridSize;
      _lastAppliedCvd = prefs.colorVisionType;
      _lastAppliedRadioKey = appState.radioFilterKey;
      _lastAppliedRecentDays = recentDays;
      appState.reportVectorOverlayActive(true);
      _watchGraph(appState);
      debugLog(
          '[MAP] Coverage overlay added as $layerId (grid $gridSize, below ${belowLayer ?? "top"}, opacity ${opacity.toStringAsFixed(2)})');
    } catch (e) {
      // No overlay on the map — the post-wardrive fresh-tile flow must not
      // keep fetching for it.
      appState.reportVectorOverlayActive(false);
      debugLog('[MAP] Failed to add coverage overlay: $e');
    }
  }

  String _nextCoverageSourceId() =>
      'meshmapper-overlay-${++_coverageBufferCounter}';

  String _coverageLayerIdFor(String sourceId) => '$sourceId-layer';

  /// Apply a new coverage overlay opacity to the live fill layers without
  /// removing/re-adding them. No-op if the layer doesn't exist yet.
  ///
  /// setLayerProperties serializes with skipNulls:false — every property left
  /// null is RESET to its style-spec default on iOS/web (fill-color → black),
  /// so the full colour expressions must be resent alongside the new opacity,
  /// never a partial FillLayerProperties.
  Future<void> _applyCoverageOverlayOpacity(double opacity) async {
    if (_mapController == null || !mounted) return;
    final layerId = _activeCoverageLayerId;
    if (layerId == null) return;
    try {
      final cvd = context.read<AppStateProvider>().preferences.colorVisionType;
      final dynamicCoverage = _patchProviderRef?.overlayGraph != null;
      final props = FillLayerProperties(
        fillColor: CoverageTilePalette.fillColorExpression(cvd,
            dynamicCoverage: dynamicCoverage),
        fillOutlineColor: CoverageTilePalette.borderColorExpression(cvd,
            dynamicCoverage: dynamicCoverage),
        fillOpacity: opacity,
      );
      if (_patchLayerReady) {
        await _mapController!.setLayerProperties(_patchLayerId, props);
      }
      await _mapController!.setLayerProperties(layerId, props);
      _lastAppliedCoverageOpacity = opacity;
      debugLog(
          '[MAP] Coverage overlay opacity updated to ${opacity.toStringAsFixed(2)}');
    } catch (e) {
      // Layer may not exist yet (e.g. before first style load or when the
      // overlay is hidden). Safe to ignore — next _addCoverageOverlay call
      // will pick up the current preference value.
      debugLog('[MAP] Coverage overlay opacity update skipped: $e');
    }
  }

  /// Empty FeatureCollection — used to clear a GeoJSON source without removing
  /// its layer (an empty source renders nothing, costs nothing).
  Map<String, dynamic> _emptyFeatureCollection() =>
      <String, dynamic>{'type': 'FeatureCollection', 'features': <dynamic>[]};

  /// Filled FeatureCollection for the tapped cell's (2·blob+1)² block — one
  /// Polygon per cell (nine in Detailed, one in Simplified), centred on the
  /// tapped tile. Drawn in a single uniform colour to mirror the web's nine
  /// `L.rectangle`s.
  Map<String, dynamic> _buildCellFootprintGeoJson(GridCell cell, int blob) =>
      <String, dynamic>{
        'type': 'FeatureCollection',
        'features': [
          for (final ring in cell.blockCellPolygons(blob))
            {
              'type': 'Feature',
              'properties': <String, dynamic>{},
              'geometry': {
                'type': 'Polygon',
                'coordinates': [ring],
              },
            },
        ],
      };

  /// Idempotently (re)create the tap cell-highlight source + fill layer. Nothing
  /// renders while the source is empty (the idle state); colours are set per tap
  /// in [_showCellFootprint]. Self-healing like the patch layer.
  Future<bool> _ensureCellHighlightLayer() async {
    if (_cellHighlightReady) return true;
    if (_mapController == null) return false;
    try {
      final belowLayer = _clusterLayersReady
          ? _repeaterIndividualLayerId
          : _symbolAnnotationLayerId();
      try {
        await _mapController!.removeLayer(_cellHighlightLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_cellHighlightSourceId);
      } catch (_) {}
      await _mapController!
          .addGeoJsonSource(_cellHighlightSourceId, _emptyFeatureCollection());
      await _mapController!.addFillLayer(
        _cellHighlightSourceId,
        _cellHighlightLayerId,
        // Placeholder colours; the per-tap dominant colour is pushed in
        // _showCellFootprint. Full opacity so the footprint pops over the
        // dimmed coverage backdrop.
        const FillLayerProperties(
          fillColor: '#bd2130',
          fillOutlineColor: '#8b101b',
          fillOpacity: 1.0,
        ),
        belowLayerId: belowLayer,
      );
      _cellHighlightReady = true;
      return true;
    } catch (e) {
      debugLog('[COVERAGE] cell-highlight layer create failed: $e');
      return false;
    }
  }

  /// Fill the tapped [cell]'s block in the [st] dominant colour and dim the
  /// coverage backdrop so the footprint stands out (web `highlightSpotCoverage`
  /// parity). [blob] = 1 in Detailed (3×3), 0 in Simplified (single cell).
  Future<void> _showCellFootprint(GridCell cell, int blob, int st) async {
    if (_mapController == null || !mounted) return;
    // Read the palette before any await so context isn't used across an async gap.
    final cvd = context.read<AppStateProvider>().preferences.colorVisionType;
    final colors = CoverageTilePalette.colorsForStatus(cvd, st);
    final generation = _cellGeneration;
    if (!await _coverageGate.run(_ensureCellHighlightLayer)) return;
    bool stale() => !mounted || !_cellPopupActive || generation != _cellGeneration;
    if (stale()) return;
    try {
      // setLayerProperties serializes with skipNulls:false (resets omitted
      // fields to spec defaults), so resend all three fill props together.
      await _mapController!.setLayerProperties(
        _cellHighlightLayerId,
        FillLayerProperties(
          fillColor: colors[0],
          fillOutlineColor: colors[1],
          fillOpacity: 1.0,
        ),
      );
      if (stale()) return;
      await _mapController!.setGeoJsonSource(
          _cellHighlightSourceId, _buildCellFootprintGeoJson(cell, blob));
      if (stale()) return;
      // Dim the coverage backdrop (base + patch) beneath the bright footprint.
      _coverageDimmedForCell = true;
      await _applyCoverageOverlayOpacity(_kCellHighlightFadeOpacity);
    } catch (e) {
      debugLog('[COVERAGE] cell-highlight set failed: $e');
    }
  }

  /// Clear the tap highlight (summary sheet closed): empty the source so the
  /// layer renders nothing, and restore the dimmed coverage backdrop. The layer
  /// stays installed (cheap, no churn).
  Future<void> _clearCellHighlight() async {
    _cellPopupActive = false;
    _cellGeneration++;
    _refreshOpenSquare = null;
    // Tear down the Feature A fan-out (lines + distance labels) and restore any
    // repeaters faded to the heard set whenever the cell summary closes. Also
    // drop any Feature B cells defensively (cheap no-op when none).
    _restoreFadedRepeaters();
    _clearCoverageLines();
    _clearCoverageCells();
    _clearCoverageDistanceLabels();
    _exitFocusCameraIfDone();
    await _clearCellFootprint();
  }

  Future<void> _clearCellFootprint() async {
    if (_coverageDimmedForCell) {
      _coverageDimmedForCell = false;
      // Restore the backdrop, honouring ping-focus mode (which keeps it hidden).
      if (mounted) {
        final restore = _focusedPingLocation != null
            ? 0.0
            : context
                .read<AppStateProvider>()
                .preferences
                .coverageOverlayOpacity;
        await _applyCoverageOverlayOpacity(restore);
      }
    }
    if (_mapController == null || !_cellHighlightReady) return;
    try {
      await _mapController!
          .setGeoJsonSource(_cellHighlightSourceId, _emptyFeatureCollection());
    } catch (e) {
      debugLog('[COVERAGE] cell-highlight clear failed: $e');
    }
  }

  /// Returns the layer ID of the symbol annotation manager's first (and only)
  /// layer, or `null` if the manager isn't initialized yet. Used as a
  /// `belowLayerId` reference to insert other layers (coverage overlay, focus
  /// lines) BENEATH the marker symbols so markers always render on top.
  String? _symbolAnnotationLayerId() {
    final manager = _mapController?.symbolManager;
    if (manager == null) return null;
    return '${manager.id}_0';
  }

  /// Disables MapLibre's default symbol-collision behavior for our marker
  /// annotations. Without this, repeater markers fade out as you zoom out
  /// because the symbol layer hides overlapping icons + labels to reduce
  /// visual clutter — undesirable for a wardriving app where every marker
  /// matters. Called once per style load, before any symbols are added.
  Future<void> _configureSymbolDecluttering() async {
    if (_mapController == null) return;
    try {
      await _mapController!.setSymbolIconAllowOverlap(true);
      await _mapController!.setSymbolIconIgnorePlacement(true);
      await _mapController!.setSymbolTextAllowOverlap(true);
      await _mapController!.setSymbolTextIgnorePlacement(true);
    } catch (e) {
      debugError('[MAP] Failed to configure symbol decluttering: $e');
    }
  }

  /// Remove the active coverage overlay source and layer (if any) and clear
  /// the tracked IDs. Called by the mapTilesEnabled-toggle teardown and on
  /// style reload — it does NOT participate in the double-buffer swap path.
  /// Gated entry point; see [_coverageGate].
  Future<void> _removeCoverageOverlay() =>
      _coverageGate.run(_removeCoverageOverlayLocked);

  Future<void> _removeCoverageOverlayLocked() async {
    final layerId = _activeCoverageLayerId;
    final sourceId = _activeCoverageSourceId;
    _activeCoverageLayerId = null;
    _activeCoverageSourceId = null;
    // No live layer means nothing is applied. Leaving this set would keep
    // _onCoverageOpacityNotify calling into a guaranteed no-op on every notify
    // while the overlay is off. _addCoverageOverlay sets it again.
    _lastAppliedCoverageOpacity = null;
    if (layerId != null && sourceId != null) {
      await _removeCoverageLayerById(layerId, sourceId);
    }
    await _removeCoveragePatchLayer();
  }

  /// Remove a specific coverage source+layer pair without touching the
  /// active-ID tracking.
  Future<void> _removeCoverageLayerById(String layerId, String sourceId) async {
    if (_mapController == null) return;
    try {
      await _mapController!.removeLayer(layerId);
    } catch (_) {}
    try {
      await _mapController!.removeSource(sourceId);
    } catch (_) {}
  }

  /// Remove the session-patch source+layer (vector overlay companion).
  Future<void> _removeCoveragePatchLayer() async {
    _patchLayerReady = false;
    if (_mapController == null) return;
    try {
      await _mapController!.removeLayer(_patchLayerId);
    } catch (_) {}
    try {
      await _mapController!.removeSource(_patchSourceId);
    } catch (_) {}
  }

  /// GeoJSON FeatureCollection of the session patch: one rectangle per cell,
  /// corners computed from grid indices exactly like the server's tiles.
  Map<String, dynamic> _buildPatchGeoJson(AppStateProvider appState) {
    final gridSize = appState.preferences.coverageGridSize;
    final features = <Map<String, dynamic>>[];
    for (final cell in appState.coveragePatchCells.values) {
      final b = cell.bounds(gridSize);
      final lat0 = b[0];
      final lon0 = b[1];
      final steps = [b[2], b[3]];
      // No feature id: nothing reads it on the patch layer, and 42-bit ids
      // don't survive Android's float32 JSON bridge anyway (see
      // _applyBasePatchFilter).
      features.add({
        'type': 'Feature',
        'properties': {'st': cell.st, if (cell.dc) 'dc': 1},
        'geometry': {
          'type': 'Polygon',
          'coordinates': [
            [
              [lon0, lat0],
              [lon0 + steps[1], lat0],
              [lon0 + steps[1], lat0 + steps[0]],
              [lon0, lat0 + steps[0]],
              [lon0, lat0],
            ]
          ],
        },
      });
    }
    return {'type': 'FeatureCollection', 'features': features};
  }

  /// Hide the BASE layer's copies of patched cells — the patch layer owns
  /// them now; without the filter the translucent fills would stack and the
  /// patched cells would render darker than their neighbours.
  ///
  /// Matched on an "i_j" string built from the small-int grid properties, NOT
  /// on the feature id: Android's filter converter parses every JSON number
  /// as float32, which silently rounds the 42-bit ids so an id-based `in`
  /// never matches. Strings cross the bridge untouched on every platform.
  ///
  /// A zoomed-out block (a feature carrying `k`) is never hidden: its i/j are
  /// block indices, so one that happens to equal a patched cell's indices
  /// would otherwise vanish. See [coveragePatchBaseFilter].
  Future<void> _applyBasePatchFilter(
      AppStateProvider appState, String baseLayerId) async {
    if (_mapController == null || appState.coveragePatchCells.isEmpty) return;
    final keys = [
      for (final cell in appState.coveragePatchCells.values)
        if (!cell.isBlock) '${cell.i}_${cell.j}'
    ];
    try {
      await _mapController!
          .setFilter(baseLayerId, coveragePatchBaseFilter(keys));
    } catch (e) {
      debugLog('[MAP] Coverage base filter failed: $e');
    }
  }

  /// Idempotently (re)create the patch source+layer. Self-healing: if the
  /// creation during overlay add failed, or a style change replaced the
  /// native layers, the next patch application rebuilds it here.
  Future<bool> _ensureCoveragePatchLayer(AppStateProvider appState) async {
    if (_patchLayerReady) return true;
    if (_mapController == null || _activeCoverageLayerId == null) return false;
    try {
      final prefs = appState.preferences;
      final belowLayer = _clusterLayersReady
          ? _repeaterIndividualLayerId
          : _symbolAnnotationLayerId();
      final opacity =
          _focusedPingLocation != null ? 0.0 : prefs.coverageOverlayOpacity;
      await _removeCoveragePatchLayer();
      await _mapController!
          .addGeoJsonSource(_patchSourceId, _buildPatchGeoJson(appState));
      await _mapController!.addFillLayer(
        _patchSourceId,
        _patchLayerId,
        FillLayerProperties(
          fillColor:
              CoverageTilePalette.fillColorExpression(prefs.colorVisionType,
                  dynamicCoverage: appState.overlayGraph != null),
          fillOutlineColor:
              CoverageTilePalette.borderColorExpression(prefs.colorVisionType,
                  dynamicCoverage: appState.overlayGraph != null),
          fillOpacity: opacity,
        ),
        belowLayerId: belowLayer,
      );
      _patchLayerReady = true;
      debugLog('[MAP] Coverage patch layer created');
      return true;
    } catch (e) {
      debugLog('[MAP] Coverage patch layer create failed: $e');
      return false;
    }
  }

  /// Push the latest session patch into the map: update the GeoJSON source
  /// (flash-free, in-place) and extend the base-layer filter. Nothing else on
  /// the map changes — this is the live-update path for the user's own pings.
  /// Gated entry point; see [_coverageGate].
  Future<void> _applyCoveragePatch(AppStateProvider appState) =>
      _coverageGate.run(() => _applyCoveragePatchLocked(appState));

  Future<void> _applyCoveragePatchLocked(AppStateProvider appState) async {
    if (_mapController == null) return;
    final baseLayerId = _activeCoverageLayerId;
    if (baseLayerId == null) {
      debugLog('[MAP] Coverage patch skipped: no active coverage layer');
      return;
    }
    if (!await _ensureCoveragePatchLayer(appState)) return;
    try {
      await _mapController!
          .setGeoJsonSource(_patchSourceId, _buildPatchGeoJson(appState));
      await _applyBasePatchFilter(appState, baseLayerId);
      debugLog(
          '[MAP] Coverage patch applied: ${appState.coveragePatchCells.length} cell(s)');
    } catch (e) {
      debugLog('[MAP] Coverage patch apply failed: $e');
    }
  }

  /// Rebuild the coverage overlay (remove + re-add). Only runs on real
  /// transitions — zone change, grid/palette pref change, style reload —
  /// never as a live-refresh path (that's the session patch's job), so the
  /// brief remove/add gap is acceptable.
  Future<void> _refreshCoverageOverlay(AppStateProvider appState) async {
    // Two gate entries, not one: another queued op landing between them (a
    // patch apply, a toggle) still sees a consistent overlay either way.
    await _removeCoverageOverlay();
    await _addCoverageOverlay(appState);
  }

  /// The ACCENT colour for a repeater status keyword: the left bar, the state
  /// line, the cluster ring. Never a fill. See [RepeaterMarkerStyle].
  ///
  /// One registry, one lookup. A keyword with no entry draws in the active
  /// colour and logs a single warning, because a silent wrong colour is worse
  /// than a loud one.
  Color _repeaterStatusColor(String status) =>
      RepeaterMarkerStyle.colorForKey(status);

  /// Returns the color for a coverage marker (TX/RX/DISC/Trace × success/fail).
  Color _coverageStatusColor(String type, bool success) {
    switch (type) {
      case 'tx':
        return success ? PingColors.txSuccess : PingColors.txFail;
      case 'rx':
        return PingColors.rx;
      case 'deferred':
        return PingColors.deferred;
      case 'disc':
        return success ? PingColors.discSuccess : PingColors.discFail;
      case 'trace':
        return success ? Colors.cyan : Colors.grey;
      default:
        return Colors.grey;
    }
  }

  /// Pre-renders and registers all marker bitmaps that the native MapLibre
  /// symbols reference via `iconImage`. Called from [_onStyleLoaded] after the
  /// style is ready (so addImage can succeed). Idempotent — safe to call again
  /// if a style reload happens; addImage replaces existing entries by name.
  ///
  /// Generates:
  ///   - 15 repeater chip bodies (5 states × 3 hop_byte widths). Width follows
  ///     the hop's hex length so the shared-glyph label always has room right
  ///     of the state bar; a `new` chip is taller than the rest.
  ///   - 5 cluster badge discs, one per dominant state.
  ///   - 8 coverage marker bitmaps for the user's currently-selected style.
  ///
  /// GPS images are baked on first use by [_syncGpsSymbol].
  /// The cluster presence-dot strips are NOT registered here: which ones are
  /// reachable depends on the states actually on screen, so
  /// [_ensureRepeaterDotImages] bakes them from the live repeater set.
  ///
  /// Marker style preference changes are handled separately by
  /// [_reregisterCoverageImages] which only re-runs the coverage section.
  Future<void> _registerMapImages(AppStateProvider appState) async {
    if (_mapController == null) return;

    var stage = 'starting';
    try {
      // 1. Repeater chip bodies: 5 states × 3 hop widths.
      for (final status in RepeaterMarkerStatus.values) {
        final color = _repeaterStatusColor(status.wireKey);
        final isNew = status == RepeaterMarkerStatus.fresh;
        for (final hopBytes in _MapImages.repeaterHopBytes) {
          // The hex is hopBytes * 2 characters wide, which is what sizes the
          // body. displayHexId can fall back to a SHORTER numeric id, never a
          // longer one, so the label always fits.
          final chip = RepeaterMarkerStyle.chipSize(hopBytes * 2, isNew: isNew);
          final painter = _RepeaterShapePainter(
            accent: color,
            borderRadius: RepeaterMarkerStyle.chipCornerRadius,
            isNew: isNew,
          );
          stage = 'rendering ${_MapImages.repeater(status.wireKey, hopBytes)}';
          final bytes = await _renderPainterToPng(
            painter,
            Size(chip.width + repeaterChipGlowMargin * 2,
                chip.height + repeaterChipGlowMargin * 2),
            devicePixelRatio: RepeaterMarkerStyle.bakeDevicePixelRatio,
          );
          stage = 'adding ${_MapImages.repeater(status.wireKey, hopBytes)}';
          await _mapController!.addImage(
            _MapImages.repeater(status.wireKey, hopBytes),
            bytes,
          );
        }
      }

      // 2. Cluster badge discs: one per dominant state.
      for (final status in RepeaterMarkerStatus.values) {
        stage = 'rendering ${_MapImages.repeaterBadge(status.wireKey)}';
        final bytes =
            await _renderRepeaterBadgePng(_repeaterStatusColor(status.wireKey));
        stage = 'adding ${_MapImages.repeaterBadge(status.wireKey)}';
        await _mapController!
            .addImage(_MapImages.repeaterBadge(status.wireKey), bytes);
      }

      // 3. Coverage markers: 8 variants for current style
      stage =
          'registering coverage images (${appState.preferences.markerStyle})';
      await _registerCoverageImages(appState.preferences.markerStyle);

      _imagesRegistered = true;
      debugLog(
          '[MAP] Registered ${_MapImages.repeaterStatuses.length * _MapImages.repeaterHopBytes.length} repeater chip + ${_MapImages.repeaterStatuses.length} cluster badge + coverage images');
      // NOTE: do NOT trigger _syncAllAnnotations here. The repeater cluster
      // source/layers haven't been created yet — _onStyleLoaded calls
      // _setupRepeaterClusterLayers AFTER us, then triggers the initial sync
      // once everything is in place.
    } catch (e) {
      debugError('[MAP] Failed to register marker images while $stage: $e');
    }
  }

  /// Generates and registers the 8 coverage marker bitmaps for [styleName].
  /// Called from [_registerMapImages] on initial setup, and from the
  /// preference-change handler when the user picks a different marker shape.
  Future<void> _registerCoverageImages(String styleName) async {
    if (_mapController == null) return;
    // 40×40 canvas with the 24×24 glyph centered inside it — the transparent
    // padding enlarges the native symbol hit target (~40×40 px) without
    // changing the visual marker size. Fixes finicky taps on small markers.
    const coverageSize = Size(40, 40);
    for (final type in _MapImages.coverageTypes) {
      for (final success in [true, false]) {
        final painter = ServerConfig.isAlpha
            ? PingSymbolPainter(PingSymbol.forMarker(type, success))
            : _CoverageMarkerPainter(
          style: type == 'deferred' ? 'outline' : styleName,
          color: _coverageStatusColor(type, success),
        );
        final bytes = await _renderPainterToPng(painter, coverageSize);
        await _mapController!.addImage(
          _MapImages.coverage(type, success),
          bytes,
        );
      }
    }
    if (ServerConfig.isAlpha) {
      for (final hollow in [false, true]) {
        final bytes = await _renderPainterToPng(
            ScopeMarkerPainter(hollow: hollow), coverageSize);
        await _mapController!.addImage(_MapImages.coverage('scope', !hollow), bytes);
      }
    }
    _registeredCoverageStyle = styleName;
  }

  /// Returns the status keyword used as the iconImage suffix for a repeater.
  /// Mirrors the priority logic in [_getRepeaterMarkerColor]: duplicate > dead
  /// > new > backbone > active.
  ///
  /// Backbone sits just above active and never stacks with anything: it
  /// REPLACES the active colour, and a stale or ambiguous repeater keeps its
  /// own even when the server marks it. `Repeater.isBackbone` already folds
  /// the active requirement in.
  String _repeaterStatusKey(Repeater repeater, bool isDuplicate) {
    if (isDuplicate) return RepeaterMarkerStatus.excluded.wireKey;
    if (repeater.isDead) return RepeaterMarkerStatus.stale.wireKey;
    if (repeater.isNew) return RepeaterMarkerStatus.fresh.wireKey;
    if (repeater.isBackbone) return RepeaterMarkerStatus.backbone.wireKey;
    return RepeaterMarkerStatus.active.wireKey;
  }

  /// Ensures every baked repeater-chip image referenced by [featureCollection]
  /// (Detailed grid mode) is registered via addImage. Deduped by image name —
  /// each distinct `repchip_{status}_{hop}_{hex}` chip is baked at most once and
  /// cached in [_registeredChipImages] (cleared on style reload). Driven off the
  /// FeatureCollection itself so the registered set can't drift from what the
  /// layer actually references. The status/hop/hex are parsed back out of the
  /// (controlled, underscore-free) image name to re-derive colour + radius.
  Future<void> _ensureRepeaterChipImages(
      Map<String, dynamic> featureCollection) async {
    if (_mapController == null) return;
    final features =
        (featureCollection['features'] as List?) ?? const <dynamic>[];
    var baked = 0;
    for (final f in features) {
      final props = (f as Map)['properties'] as Map?;
      final name = props?['iconImage'] as String?;
      if (name == null ||
          !name.startsWith('repchip_') ||
          _registeredChipImages.contains(name)) {
        continue;
      }
      // repchip_{status}_{hop}_{hex} — status/hex are underscore-free.
      final parts = name.split('_');
      if (parts.length != 4) continue;
      final status = parts[1];
      final hex = parts[3];
      try {
        final bytes = await _renderRepeaterChipPng(
          hex,
          _repeaterStatusColor(status),
          RepeaterMarkerStyle.chipCornerRadius,
          isNew: status == RepeaterMarkerStatus.fresh.wireKey,
        );
        await _mapController!.addImage(name, bytes);
        _registeredChipImages.add(name);
        baked++;
      } catch (e) {
        debugError('[MAP] render/addImage(repeater chip $name) failed: $e');
      }
    }
    if (baked > 0) {
      debugLog('[MAP] Baked $baked new repeater chip image(s); '
          '${_registeredChipImages.length} total registered');
    }
  }

  /// The distinct repeater states carried by [featureCollection].
  ///
  /// Read back off the pushed collection rather than recomputed from app
  /// state, so the bitmaps registered can never name a different set from the
  /// one the layer will ask for.
  Set<RepeaterMarkerStatus> _statusesInCollection(
      Map<String, dynamic> featureCollection) {
    final present = <RepeaterMarkerStatus>{};
    final features =
        (featureCollection['features'] as List?) ?? const <dynamic>[];
    for (final f in features) {
      final props = (f as Map)['properties'] as Map?;
      final key = props?[RepeaterMarkerStyle.statusProperty];
      if (key is! String) continue;
      final status = RepeaterMarkerStyle.statusForKey(key);
      if (status != null) present.add(status);
    }
    return present;
  }

  /// Ensures a presence-dot strip exists for every combination of states the
  /// cluster badges can actually show, given the states [present] on screen.
  ///
  /// The badge layer's `step` expression names all 32 masks, but only subsets
  /// of what is visible are reachable: a zone showing active, new and stale
  /// needs 8 strips, not 32. Mask 0 is always baked as the expression's
  /// fallback, though a cluster never has zero points.
  ///
  /// Deduped by image name in [_registeredDotImages], cleared on style reload
  /// alongside the chip cache.
  Future<void> _ensureRepeaterDotImages(
      Set<RepeaterMarkerStatus> present) async {
    if (_mapController == null) return;
    final presentMask = present.fold<int>(
      0,
      (mask, status) =>
          mask | (1 << RepeaterMarkerStatus.values.indexOf(status)),
    );
    var baked = 0;
    for (var mask = 0; mask < RepeaterMarkerStyle.presenceMaskCount; mask++) {
      // Only masks that are subsets of what is on screen can ever be selected.
      if (mask & ~presentMask != 0) continue;
      final name = _MapImages.repeaterDots(mask);
      if (_registeredDotImages.contains(name)) continue;
      try {
        final bytes = await _renderRepeaterDotsPng([
          for (final status in RepeaterMarkerStyle.statusesInMask(mask))
            _repeaterStatusColor(status.wireKey),
        ]);
        await _mapController!.addImage(name, bytes);
        _registeredDotImages.add(name);
        baked++;
      } catch (e) {
        debugError('[MAP] render/addImage(cluster dots $name) failed: $e');
      }
    }
    if (baked > 0) {
      debugLog('[MAP] Baked $baked new cluster presence-dot strip(s); '
          '${_registeredDotImages.length} total registered');
    }
  }

  /// Converts a Flutter [Color] to a `#RRGGBB` (or `#RRGGBBAA`) hex string
  /// for MapLibre symbol/line properties (which take CSS-style color strings).
  String _colorToHex(Color color, {bool includeAlpha = false}) {
    final argb = color.toARGB32() & 0xFFFFFFFF;
    final rr = ((argb >> 16) & 0xFF).toRadixString(16).padLeft(2, '0');
    final gg = ((argb >> 8) & 0xFF).toRadixString(16).padLeft(2, '0');
    final bb = (argb & 0xFF).toRadixString(16).padLeft(2, '0');
    if (includeAlpha) {
      final aa = ((argb >> 24) & 0xFF).toRadixString(16).padLeft(2, '0');
      return '#$rr$gg$bb$aa';
    }
    return '#$rr$gg$bb';
  }

  /// Builds a GeoJSON FeatureCollection of all repeaters in app state, with
  /// per-feature properties used by the data-driven symbol layer expressions
  /// (iconImage, color, opacity, hex). Re-pushed to the cluster source whenever
  /// the marker data version changes — MapLibre handles re-clustering natively.
  Map<String, dynamic> _buildRepeaterFeatureCollection(
      AppStateProvider appState) {
    final visible = _mapVisibleRepeaters(appState);
    final conflicts = appState.repeaterConflictHexIds;
    // Detailed (gsize 100) is un-clustered, so each feature references a baked
    // chip image (hex baked in). Simplified reuses the 12 shared shape images
    // + a text-field hex label. See _setupRepeaterClusterLayers.
    final detailed = appState.preferences.coverageGridSize == 100;
    final focusActive = _focusedPingLocation != null;
    // While a spider is open, repeaters in the spread set are tagged with
    // `inSpider:true`. The individual symbol layer's filter excludes those
    // features so the spread markers from `_spiderSourceId` render in their
    // place. Cluster aggregation is not affected — the cluster bubble keeps
    // its full point_count.
    final spiderIds = _spiderRepeaters.map(_repeaterIdentity).toSet();

    final features = <Map<String, dynamic>>[];
    for (final repeater in visible) {
      final identity = _repeaterIdentity(repeater);
      // Repeater isolation: while a repeater is focused/selected, hide every
      // other repeater entirely (skip the feature, so they also drop out of
      // cluster counts) — same approach as focus mode below. Restored on close
      // by _clearRepeaterIsolation.
      if (_isolatedRepeaterId != null && identity != _isolatedRepeaterId) {
        continue;
      }
      // Feature A (tile fan-out): when a tapped cell's heard-repeater set is
      // active and no single repeater is isolated, hide every repeater that did
      // NOT hear the cell's pings (the web fades-but-keeps; we hide, matching
      // focus/isolation). Cleared by _restoreFadedRepeaters. The set holds
      // cleaned full keys from RepeaterLookup.
      if (_coverageHeardRepeaterIds != null &&
          _isolatedRepeaterId == null &&
          !_coverageHeardRepeaterIds!.contains(identity)) {
        continue;
      }
      final isDuplicate = conflicts.contains(identity);
      final statusKey = _repeaterStatusKey(repeater, isDuplicate);
      final isConnected = focusActive &&
          _focusedRepeaters
              .any((r) => _repeaterIdentity(r.repeater) == identity);
      // In focus mode, hide repeaters not involved in the focused ping entirely
      // (skip the feature) rather than dimming — cleaner focus view and prevents
      // them from contributing to clusters.
      if (focusActive && !isConnected) continue;
      final effectiveBytes = repeater.advertBytes;
      // Clamp to the 1/2/3 hop_byte image variants we registered
      final shapeBytes = effectiveBytes >= 3
          ? 3
          : effectiveBytes == 2
              ? 2
              : 1;
      final hex = repeater.displayHexId();
      // Detailed: per-(status,hop,hex) baked chip (hex baked in); Simplified:
      // shared shape image + a text-field hex label. _ensureRepeaterChipImages
      // registers the chip lazily before the source is pushed.
      final iconImage = detailed
          ? _MapImages.repeaterChip(statusKey, shapeBytes, hex)
          : _MapImages.repeater(statusKey, shapeBytes);
      final colorHex = _colorToHex(_repeaterStatusColor(statusKey));

      features.add({
        'type': 'Feature',
        'id': identity,
        'properties': {
          'repeaterId': identity,
          'iconImage': iconImage,
          'color': colorHex,
          'hex': hex,
          // The cluster source sums one running count per state off this, so
          // a badge can name its dominant state and the states present in it.
          RepeaterMarkerStyle.statusProperty: statusKey,
          'isDuplicate': isDuplicate,
          if (spiderIds.contains(identity)) 'inSpider': true,
        },
        'geometry': {
          'type': 'Point',
          // GeoJSON convention: [longitude, latitude]
          'coordinates': [repeater.lon, repeater.lat],
        },
      });
    }

    return {'type': 'FeatureCollection', 'features': features};
  }

  /// Creates the repeater GeoJSON source and its rendering layers (individual
  /// symbols, cluster bubble circles, cluster count text, spider line/symbols).
  /// Called once per style load AFTER images are registered, and again whenever
  /// Grid Mode changes (the `cluster` flag is fixed at source creation, so the
  /// source must be rebuilt to toggle it).
  ///
  /// [clustered] follows Grid Mode: Simplified (gsize 300) clusters; Detailed
  /// (gsize 100) does NOT — every repeater renders individually. The bubble /
  /// count / spider layers are still created when un-clustered, but stay inert
  /// (no `point_count` features ever exist, the spider source stays empty) so
  /// the layer ids that other code paths reference — `queryRenderedFeatures`,
  /// the region-border `belowLayerId` — remain valid in both modes.
  ///
  /// Styling differs by mode: clustered uses the cheap shared-glyph `textField`
  /// hex label (clustering guarantees ≥50px spacing, so labels never overlap);
  /// un-clustered uses the baked-in-icon chip (no `textField`) so an overlapping
  /// chip's label can't detach onto a neighbour's box.
  Future<void> _setupRepeaterClusterLayers({required bool clustered}) async {
    if (_mapController == null) return;

    // Idempotent: tear down any existing source/layers from a previous style load.
    // Spider layers are torn down first because they reference `_spiderSourceId`.
    for (final layerId in [
      _spiderSymbolLayerId,
      _spiderLineLayerId,
      _repeaterClusterHitLayerId,
      _repeaterClusterCountLayerId,
      _repeaterClusterDotsLayerId,
      _repeaterClusterBubbleLayerId,
      _repeaterIndividualLayerId,
    ]) {
      try {
        await _mapController!.removeLayer(layerId);
      } catch (_) {}
    }
    try {
      await _mapController!.removeSource(_repeaterSourceId);
    } catch (_) {}
    try {
      await _mapController!.removeSource(_spiderSourceId);
    } catch (_) {}

    // Shared symbol styling for the individual layer AND the spider symbol
    // layer (the spider comment requires they look identical). Selected once by
    // mode: Simplified draws the chip BODY as a shared image and lets MapLibre
    // place the hex as a shared-glyph label; Detailed bakes the hex into the
    // chip image (no text-field) so overlapping un-clustered chips can't have a
    // label detach onto a neighbour's box.
    //
    // No iconColor: the chip is neutral by design and the state rides its edge,
    // so there is nothing left to tint. Both modes render at the same
    // iconScale, so a Grid Mode switch no longer changes marker size.
    //
    // The Simplified label is nudged right by half the state bar, because it is
    // centred in the space RIGHT of the bar rather than in the whole chip.
    // text-offset is in ems, so that is barWidth / 2 over the font size. The
    // halo is the body colour, not black: it only exists to keep a glyph
    // legible if it overhangs the body, and a black one would smear the chip.
    const labelNudgeEm =
        RepeaterMarkerStyle.barWidth / 2 / RepeaterMarkerStyle.chipFontSize;
    final labelInk = _colorToHex(
        RepeaterMarkerStyle.labelInkFor(RepeaterMarkerStyle.bodyColor));
    final SymbolLayerProperties repeaterSymbolProps = clustered
        ? SymbolLayerProperties(
            iconImage: const ['get', 'iconImage'],
            iconSize: RepeaterMarkerStyle.iconScale,
            iconAllowOverlap: true,
            iconIgnorePlacement: true,
            textField: const ['get', 'hex'],
            textColor: labelInk,
            textHaloColor: _colorToHex(RepeaterMarkerStyle.bodyColor),
            textHaloWidth: 1,
            // A newly discovered repeater gets the taller chip and the larger
            // label. Data-driven, so one layer still covers every state.
            textSize: [
              'case',
              [
                '==',
                ['get', RepeaterMarkerStyle.statusProperty],
                RepeaterMarkerStatus.fresh.wireKey
              ],
              RepeaterMarkerStyle.chipFontSizeNew,
              RepeaterMarkerStyle.chipFontSize,
            ],
            textOffset: const [labelNudgeEm, 0],
            textAllowOverlap: true,
            textIgnorePlacement: true,
            textFont: _defaultFontStack,
          )
        : const SymbolLayerProperties(
            iconImage: ['get', 'iconImage'],
            iconSize: RepeaterMarkerStyle.iconScale,
            iconAllowOverlap: true,
            iconIgnorePlacement: true,
          );

    // Empty source. We'll push real data via setGeoJsonSource from
    // _syncRepeaterSymbols whenever the marker data version changes. `cluster`
    // is fixed at creation, so a Grid Mode change rebuilds this whole source.
    //
    // IMPORTANT: pass `data` as a Dart Map (NOT jsonEncode-d string). The iOS
    // plugin's `buildShapeSource` assumes that if `data` is a String, it must be
    // a URL — and crashes via JSONSerialization.data() if a non-URL string is
    // passed and the URL parse fails. Maps are handled correctly.
    try {
      await _mapController!.addSource(
        _repeaterSourceId,
        GeojsonSourceProperties(
          data: const <String, dynamic>{
            'type': 'FeatureCollection',
            'features': <dynamic>[]
          },
          // Simplified clusters; Detailed shows every repeater individually.
          cluster: clustered,
          clusterRadius: _clusterRadiusPx,
          // Cluster at every reachable zoom (max user zoom is 17). Stacked
          // markers — those within `clusterRadius` pixels at the current
          // zoom — stay as a cluster bubble + count instead of degenerating
          // into a pile of overlapping individual symbols when the user is
          // zoomed all the way in. Tap a cluster → spiderfy. Markers far
          // enough apart that they exceed `clusterRadius` pixels at higher
          // zooms still separate into individuals naturally on zoom. Inert
          // when cluster is false.
          clusterMaxZoom: 17,
          // One running count per state, summed natively as points merge. The
          // badge reads them for its ring (which state DOMINATES) and its dots
          // (which states are PRESENT). Clustering happens inside MapLibre, so
          // there is no Dart-side view of a cluster's members to derive this
          // from. Unimplemented on iOS and absent on Android before the
          // MapLibre upgrade, which is what this badge waited on.
          clusterProperties: RepeaterMarkerStyle.clusterProperties(),
        ),
      );

      // Place all three layers BELOW the symbol annotation manager so coverage
      // markers / GPS / distance labels still render on top of repeater clusters.
      final belowLayer = _symbolAnnotationLayerId();

      // Layer 1: individual repeater markers (when not part of a cluster).
      // Data-driven properties read from each feature's `properties` map.
      // Filter excludes both clustered features AND any feature tagged
      // `inSpider` (spiderfy hides the originals so the spread markers from
      // _spiderSourceId render in their place).
      await _mapController!.addSymbolLayer(
        _repeaterSourceId,
        _repeaterIndividualLayerId,
        repeaterSymbolProps,
        filter: [
          'all',
          [
            '!',
            ['has', 'point_count']
          ],
          [
            '!=',
            ['get', 'inSpider'],
            true
          ],
        ],
        belowLayerId: belowLayer,
      );

      // Layer 2: the cluster badge disc, picked by the cluster's DOMINANT
      // state. A fixed radius, unlike the old bubble that grew with the count:
      // the count is already written across it, so growth said nothing extra.
      //
      // Layers 2-4 are added in bottom-to-top order: each goes directly below
      // `belowLayer`, so a later one lands above its predecessor. Disc, then
      // dots, then count.
      await _mapController!.addSymbolLayer(
        _repeaterSourceId,
        _repeaterClusterBubbleLayerId,
        SymbolLayerProperties(
          iconImage: RepeaterMarkerStyle.dominantStatusExpression(
              (status) => _MapImages.repeaterBadge(status.wireKey)),
          iconSize: RepeaterMarkerStyle.iconScale,
          iconAllowOverlap: true,
          iconIgnorePlacement: true,
        ),
        filter: ['has', 'point_count'],
        belowLayerId: belowLayer,
      );

      // Layer 3: the presence dots, one per state PRESENT, picked by a bitmask
      // of the states in the cluster. icon-offset is multiplied by icon-size,
      // so the row lands on the badge at the same scale as the badge itself.
      await _mapController!.addSymbolLayer(
        _repeaterSourceId,
        _repeaterClusterDotsLayerId,
        SymbolLayerProperties(
          iconImage: RepeaterMarkerStyle.presenceMaskImageExpression(
              (mask) => _MapImages.repeaterDots(mask)),
          iconSize: RepeaterMarkerStyle.iconScale,
          iconOffset: const [0, RepeaterMarkerStyle.dotRowCenterY],
          iconAllowOverlap: true,
          iconIgnorePlacement: true,
        ),
        filter: ['has', 'point_count'],
        belowLayerId: belowLayer,
      );

      // Layer 4: cluster count text (uses MapLibre's built-in
      // 'point_count_abbreviated' property — automatically formatted as
      // "1.2k" for large counts). Sits above the disc's centre, leaving the
      // dot row its own band underneath. Ink derived from the body, like every
      // other label on these markers.
      await _mapController!.addSymbolLayer(
        _repeaterSourceId,
        _repeaterClusterCountLayerId,
        SymbolLayerProperties(
          textField: const ['get', 'point_count_abbreviated'],
          textColor: labelInk,
          textSize: RepeaterMarkerStyle.countFontSize,
          textOffset: const [
            0,
            RepeaterMarkerStyle.countCenterY / RepeaterMarkerStyle.countFontSize
          ],
          textAllowOverlap: true,
          textIgnorePlacement: true,
          textFont: _defaultFontStack,
        ),
        filter: ['has', 'point_count'],
        belowLayerId: belowLayer,
      );

      // Device experiment: a circle hit target avoids symbol placement in the
      // badge's touch path. Its radius is half the existing image canvas (24
      // logical pixels), with no change to the visible badge or merge radius.
      // Keep it above the badge, but below spider and annotation symbols.
      await _mapController!.addCircleLayer(
        _repeaterSourceId,
        _repeaterClusterHitLayerId,
        const CircleLayerProperties(
          circleRadius: RepeaterMarkerStyle.badgeCanvas *
              RepeaterMarkerStyle.iconScale /
              2,
          circleOpacity: 0,
          circleStrokeWidth: 0,
          circlePitchAlignment: 'viewport',
          circlePitchScale: 'viewport',
        ),
        filter: ['has', 'point_count'],
        belowLayerId: belowLayer,
      );

      // Spider shadow source + layers, non-clustered. Carries spread Point
      // features (one per spiderfied repeater) and LineString features for
      // leader lines from the cluster centre to each spread position.
      // Cluster on this source MUST stay false; we want every Point to render
      // verbatim where _computeSpiderRing placed it.
      await _mapController!.addSource(
        _spiderSourceId,
        const GeojsonSourceProperties(
          data: <String, dynamic>{
            'type': 'FeatureCollection',
            'features': <dynamic>[]
          },
        ),
      );

      // Layer 4: spider leader lines (LineString features). Inserted just
      // below the individual repeater layer so lines render BENEATH every
      // repeater layer — the cluster bubble (which sits above individuals)
      // visually contains the lines' inner endpoints, and the spread markers
      // (added next, above the annotation manager's siblings) hide the outer
      // endpoints. Static filter selects LineString geometry only so Point
      // features in the same source don't try to render as zero-length lines.
      await _mapController!.addLineLayer(
        _spiderSourceId,
        _spiderLineLayerId,
        const LineLayerProperties(
          lineColor: '#888888',
          lineWidth: 1.0,
          lineOpacity: 0.7,
          lineCap: 'round',
        ),
        filter: [
          '==',
          ['geometry-type'],
          'LineString'
        ],
        belowLayerId: _repeaterIndividualLayerId,
      );

      // Layer 5: spider symbols (Point features). Same icon/text styling as
      // the individual repeater layer so spread markers look identical to the
      // originals. Inserted just below the symbol annotation manager — that
      // puts it ABOVE the individual repeater layer (so spread markers win
      // hit-tests against the now-hidden originals) but BELOW the GPS marker
      // / coverage symbols on the annotation manager. iconAllowOverlap +
      // iconIgnorePlacement are critical: without them MapLibre's collision
      // detector hides adjacent spread markers and defeats the spread.
      await _mapController!.addSymbolLayer(
        _spiderSourceId,
        _spiderSymbolLayerId,
        repeaterSymbolProps,
        filter: [
          '==',
          ['geometry-type'],
          'Point'
        ],
        belowLayerId: belowLayer,
      );

      // All 3 layers + source + spider source/layers created successfully —
      // mark ready so the build()-triggered post-frame sync can run, and so
      // _syncRepeaterSymbols is allowed to push data via setGeoJsonSource.
      _clusterLayersReady = true;
    } catch (e) {
      debugError('[MAP] Failed to set up repeater cluster layers: $e');
    }
  }

  /// Pushes the current repeater state into the cluster source. MapLibre
  /// re-clusters natively whenever the source data changes. Replaces the
  /// previous per-symbol addSymbol/updateSymbol/removeSymbol diff loop.
  ///
  /// When a spider is open, also schedules a post-frame push of the spider
  /// shadow source. Deferring one frame avoids an iOS race where the main
  /// source's reclustering and the spider source's symbol render arrive in
  /// different frames, briefly showing originals + spread together.
  Future<void> _syncRepeaterSymbols(AppStateProvider appState) async {
    if (_mapController == null ||
        !_styleLoaded ||
        !_imagesRegistered ||
        !_clusterLayersReady) {
      return;
    }
    try {
      // When repeaters are toggled off, push an empty collection so the pins
      // clear without removing/recreating the styled layers (see #347).
      final geojson = _showRepeaters
          ? _buildRepeaterFeatureCollection(appState)
          : _emptyFeatureCollection();
      // Detailed mode references baked per-chip images — make sure every one is
      // registered before pushing, or the symbol layer would reference a
      // missing icon. No-op in Simplified (features use the pre-registered
      // shape images). Driven off the FeatureCollection, so it can't drift.
      if (appState.preferences.coverageGridSize == 100) {
        await _ensureRepeaterChipImages(geojson);
      } else {
        // Simplified clusters, so the badges need a presence-dot strip for
        // every combination of the states actually on screen. Read off the
        // same collection for the same reason.
        await _ensureRepeaterDotImages(_statusesInCollection(geojson));
      }
      await _mapController!.setGeoJsonSource(_repeaterSourceId, geojson);
    } catch (e) {
      debugError('[MAP] Failed to update repeater source: $e');
    }
    // Also push the spider source. Empty FeatureCollection if no spider open.
    final currentZoom = _mapController?.cameraPosition?.zoom ?? _defaultZoom;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncSpiderSymbols(appState, currentZoom);
    });
    // A post-frame callback does not schedule a frame of its own, and the
    // setState frame from _spiderfy/_collapseSpider has usually already run by
    // the time the await above returns. Map gestures and GPS do not rebuild
    // this widget, so without this the spider push waited for an unrelated
    // frame: opening a spider hid the originals and showed nothing, and
    // closing one left the spread drawn over the restored originals.
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  // ---------------------------------------------------------------------------
  // Spiderfy helpers — see plan: stacked repeaters fan out around the centroid
  // when a tap can't be resolved by zooming further.
  // ---------------------------------------------------------------------------

  /// Web-Mercator metres-per-pixel at the given latitude and zoom.
  double _metersPerPxAtZoom(double latDeg, num zoom) =>
      metersPerPixelAtZoom(latDeg, zoom);

  /// Great-circle distance between two LatLngs in metres (haversine).
  /// Used for the spider candidate / connectivity tests — accurate at any
  /// latitude, including the poles.
  double _haversineMeters(LatLng a, LatLng b) =>
      haversineMeters(a.latitude, a.longitude, b.latitude, b.longitude);

  /// MapLibre Native (Android SDK 12.3.1 / iOS 6.19.1, both bound by
  /// maplibre_gl 0.25.0) blinks symbol-layer labels for one frame when an
  /// `animateCamera` call ends on an exact integer zoom level (15.0, 16.0,
  /// 17.0, …). Tracking issue:
  /// https://github.com/maplibre/maplibre-native/issues/2477
  ///
  /// Workaround until upstream fix: nudge every programmatic zoom value
  /// in this file by this epsilon so the camera never settles on an
  /// integer. Visually identical (~0.001 zoom is sub-pixel at any scale)
  /// but avoids the bug. When it's resolved upstream, set this to 0.0
  /// (or remove the subtractions).
  static const double _zoomEpsilon = 0.001;

  /// Maximum zoom the camera can reach (matches `minMaxZoomPreference`).
  /// Subtracted by [_zoomEpsilon] to dodge the integer-zoom label-blink
  /// bug described above.
  static const double _maxUserZoom = MapViewState.maxZoom;

  /// How far a tap may land from a cluster badge and still count as hitting
  /// it. The native tap dispatcher is more forgiving than an exact-point
  /// feature query, so a tap can route to the cluster handler and then find
  /// nothing under that one pixel.
  static const double _clusterTapTolerancePx = 22.0;

  /// True when the camera is at (or floating-point close to) the user's
  /// hard zoom cap. Spider expansion is gated on this — at any lower zoom
  /// taps just zoom in further so the user has a chance to separate the
  /// stack visually before falling back to the spider UI.
  bool _isAtMaxZoom() {
    final z = _mapController?.cameraPosition?.zoom;
    if (z == null) return false;
    // Small epsilon: zoom can settle at e.g. 16.997 even when the user has
    // pinched all the way in; treat that as max.
    return z >= _maxUserZoom - 0.05;
  }

  /// Find the connected component of repeaters around [anchor] that would
  /// still visually overlap at [_maxUserZoom] (the "won't break apart by
  /// more zoom" group).
  ///
  /// Two repeaters are linked when their geographic distance is ≤ the
  /// "stick threshold" — `_clusterRadiusPx × metres-per-pixel at the max
  /// zoom`. At lat 45° this is ~42 m. Markers within this distance of
  /// each other are within the cluster radius even at the user's deepest
  /// zoom, so zooming will not separate them visually.
  ///
  /// BFS seed: repeater closest to [anchor]. Returns at least the seed when
  /// any repeater is within the broad search disc; caller should treat a
  /// result of length < 2 as "no spiderfy needed".
  List<Repeater> _findSpiderGroup(LatLng anchor, AppStateProvider appState) {
    final mPerPxMaxZoom = _metersPerPxAtZoom(anchor.latitude, _maxUserZoom);
    final stickThresholdM = _clusterRadiusPx * mPerPxMaxZoom;

    // Broad initial radius: 10× the stick threshold so we don't miss an
    // indirect CC member that's near another member but far from the anchor.
    // Bounded fixed multiplier — keeps the candidate set small even when a
    // user taps a continent-scale cluster at low zoom.
    final broadRadiusM = stickThresholdM * 10;
    final candidates = <Repeater>[];
    for (final r in _mapVisibleRepeaters(appState)) {
      if (_haversineMeters(anchor, LatLng(r.lat, r.lon)) <= broadRadiusM) {
        candidates.add(r);
      }
    }
    if (candidates.isEmpty) return const [];

    // Pick the closest-to-anchor as the BFS seed.
    Repeater seed = candidates.first;
    var bestD = double.infinity;
    for (final r in candidates) {
      final d = _haversineMeters(anchor, LatLng(r.lat, r.lon));
      if (d < bestD) {
        bestD = d;
        seed = r;
      }
    }

    // Connected component (single-link clustering at stick threshold).
    final visited = <String>{_repeaterIdentity(seed)};
    final queue = <Repeater>[seed];
    final result = <Repeater>[seed];
    while (queue.isNotEmpty) {
      final cur = queue.removeAt(0);
      final curPos = LatLng(cur.lat, cur.lon);
      for (final r in candidates) {
        final identity = _repeaterIdentity(r);
        if (visited.contains(identity)) continue;
        if (_haversineMeters(curPos, LatLng(r.lat, r.lon)) <= stickThresholdM) {
          visited.add(identity);
          result.add(r);
          queue.add(r);
        }
      }
    }
    return result;
  }

  /// Find the [pointCount] repeaters nearest to [anchor], used when expanding
  /// a tapped MapLibre cluster bubble.
  ///
  /// Unlike [_findSpiderGroup] (transitive BFS connected component), this is
  /// a non-transitive proximity query — it cannot chain across separate
  /// visual clusters. The count comes from Supercluster's `point_count` on
  /// the tapped feature, so the result matches the bubble exactly in every
  /// realistic case (centroid drift in extreme layouts may shuffle a 1–2
  /// marker boundary, but the spider count is always correct).
  List<Repeater> _findSpiderGroupForCluster(
      LatLng anchor, int pointCount, AppStateProvider appState) {
    if (pointCount <= 0) return const [];
    // Bound the candidate set with a generous radius. Supercluster's max
    // cluster diameter at maxZoom is ~2× the cluster radius (centroid
    // drift); pointCount × stickThreshold is a comfortable upper bound for
    // any plausible cluster size.
    final mPerPxMaxZoom = _metersPerPxAtZoom(anchor.latitude, _maxUserZoom);
    final stickThresholdM = _clusterRadiusPx * mPerPxMaxZoom;
    final broadRadiusM = stickThresholdM * math.max(10, pointCount);
    final candidates = <MapEntry<Repeater, double>>[];
    for (final r in _mapVisibleRepeaters(appState)) {
      final d = _haversineMeters(anchor, LatLng(r.lat, r.lon));
      if (d <= broadRadiusM) {
        candidates.add(MapEntry(r, d));
      }
    }
    candidates.sort((a, b) => a.value.compareTo(b.value));
    return candidates.take(pointCount).map((e) => e.key).toList();
  }

  /// Layout the [n] spread positions around [center]. Uses a single ring up to
  /// 8 markers, two concentric rings up to 20, and a Fermat / golden-angle
  /// spiral past 20.
  List<LatLng> _computeSpiderRing(LatLng center, int n, double currentZoom) {
    final mPerPx = _metersPerPxAtZoom(center.latitude, currentZoom);
    final lat0 = center.latitude;
    final lon0 = center.longitude;
    final cosLat = math.cos(lat0 * math.pi / 180);

    // Convert (dx_px, dy_px) — screen-space offset from centre — back to a
    // geographic LatLng. Screen y grows downward; flip dy so positive screen-y
    // maps to a southward (lower-latitude) offset.
    LatLng offset(double dxPx, double dyPx) {
      final dxM = dxPx * mPerPx;
      final dyM = dyPx * mPerPx;
      final dLat = -dyM / 111320;
      final dLon = dxM / (111320 * cosLat);
      return LatLng(lat0 + dLat, lon0 + dLon);
    }

    final positions = <LatLng>[];
    if (n <= 8) {
      // Single ring at the inner radius, evenly spaced from top (-π/2).
      for (var i = 0; i < n; i++) {
        final angle = -math.pi / 2 + 2 * math.pi * i / n;
        positions.add(offset(
          _spiderInnerRadiusPx * math.cos(angle),
          _spiderInnerRadiusPx * math.sin(angle),
        ));
      }
    } else if (n <= 20) {
      // Two concentric rings: 7 inner + (n−7) outer with a half-angle stagger
      // so outer markers don't sit directly behind inner ones.
      const innerCount = 7;
      final outerCount = n - innerCount;
      for (var i = 0; i < innerCount; i++) {
        final angle = -math.pi / 2 + 2 * math.pi * i / innerCount;
        positions.add(offset(
          _spiderInnerRadiusPx * math.cos(angle),
          _spiderInnerRadiusPx * math.sin(angle),
        ));
      }
      for (var i = 0; i < outerCount; i++) {
        final angle =
            -math.pi / 2 + math.pi / outerCount + 2 * math.pi * i / outerCount;
        positions.add(offset(
          _spiderOuterRadiusPx * math.cos(angle),
          _spiderOuterRadiusPx * math.sin(angle),
        ));
      }
    } else {
      // Golden-angle spiral — markers self-space without overlap.
      const goldenAngle = 137.508 * math.pi / 180;
      for (var i = 0; i < n; i++) {
        final angle = i * goldenAngle - math.pi / 2;
        final r = 30 + 9 * math.sqrt(i + 1);
        positions.add(offset(
          r * math.cos(angle),
          r * math.sin(angle),
        ));
      }
    }
    return positions;
  }

  /// Build the spider shadow source's FeatureCollection — Point features for
  /// every spread marker plus LineString features for the leader lines.
  /// Returns an empty collection when no spider is open.
  Map<String, dynamic> _buildSpiderFeatureCollection(
      AppStateProvider appState, double currentZoom) {
    if (_spiderCenter == null || _spiderRepeaters.isEmpty) {
      return {
        'type': 'FeatureCollection',
        'features': <Map<String, dynamic>>[]
      };
    }
    final center = _spiderCenter!;
    final positions =
        _computeSpiderRing(center, _spiderRepeaters.length, currentZoom);
    final mPerPx = _metersPerPxAtZoom(center.latitude, currentZoom);
    final cosLat = math.cos(center.latitude * math.pi / 180);

    final conflicts = appState.repeaterConflictHexIds;
    // Match the individual layer: Detailed (gsize 100) bakes the hex into the
    // chip image (the spider layer reuses the same no-text-field props, so a
    // generic shape would render as an empty box); Simplified uses the shared
    // shape + text-field hex. See _buildRepeaterFeatureCollection.
    final detailed = appState.preferences.coverageGridSize == 100;

    final features = <Map<String, dynamic>>[];
    for (var i = 0; i < _spiderRepeaters.length; i++) {
      final repeater = _spiderRepeaters[i];
      final pos = positions[i];

      final identity = _repeaterIdentity(repeater);
      final isDuplicate = conflicts.contains(identity);
      final statusKey = _repeaterStatusKey(repeater, isDuplicate);
      final effectiveBytes = repeater.advertBytes;
      final shapeBytes = effectiveBytes >= 3
          ? 3
          : effectiveBytes == 2
              ? 2
              : 1;
      final hex = repeater.displayHexId();
      final iconImage = detailed
          ? _MapImages.repeaterChip(statusKey, shapeBytes, hex)
          : _MapImages.repeater(statusKey, shapeBytes);
      final colorHex = _colorToHex(_repeaterStatusColor(statusKey));

      features.add({
        'type': 'Feature',
        'id': identity,
        'properties': {
          'repeaterId': identity,
          'iconImage': iconImage,
          'color': colorHex,
          'hex': hex,
          RepeaterMarkerStyle.statusProperty: statusKey,
          'isDuplicate': isDuplicate,
        },
        'geometry': {
          'type': 'Point',
          'coordinates': [pos.longitude, pos.latitude],
        },
      });

      // Leader line — shortened by `_leaderLineEndShortenPx` at the marker
      // end so it doesn't punch through the icon / label halo. Compute the
      // shortening in screen-pixel space, then convert back to lat/lon.
      final dxM = (pos.longitude - center.longitude) * 111320 * cosLat;
      final dyM = (pos.latitude - center.latitude) * 111320;
      final dxPx = dxM / mPerPx;
      final dyPx = dyM / mPerPx;
      final lenPx = math.sqrt(dxPx * dxPx + dyPx * dyPx);
      if (lenPx <= _leaderLineEndShortenPx) continue;
      final scale = (lenPx - _leaderLineEndShortenPx) / lenPx;
      final endLon =
          center.longitude + (pos.longitude - center.longitude) * scale;
      final endLat = center.latitude + (pos.latitude - center.latitude) * scale;
      features.add({
        'type': 'Feature',
        'properties': {'repeaterId': identity},
        'geometry': {
          'type': 'LineString',
          'coordinates': [
            [center.longitude, center.latitude],
            [endLon, endLat],
          ],
        },
      });
    }

    return {'type': 'FeatureCollection', 'features': features};
  }

  /// Push the current spider state to the spider GeoJSON source. Called from
  /// `_syncRepeaterSymbols` (post-frame) and after spider state mutations.
  Future<void> _syncSpiderSymbols(
      AppStateProvider appState, double currentZoom) async {
    if (_mapController == null || !_clusterLayersReady) return;
    try {
      final geojson = _buildSpiderFeatureCollection(appState, currentZoom);
      // Detailed mode references baked per-chip images. The main collection
      // usually registers them first, but a spidered repeater that the main
      // builder filtered out (focus / isolation / heard-repeater fade) would
      // reference an unregistered chip — bake any missing ones here too.
      if (appState.preferences.coverageGridSize == 100) {
        await _ensureRepeaterChipImages(geojson);
      }
      await _mapController!.setGeoJsonSource(_spiderSourceId, geojson);
    } catch (e) {
      debugError('[MAP] Failed to update spider source: $e');
    }
  }

  /// Open the spider — fan out [repeaters] around [center]. No-op for groups
  /// of fewer than 2 (caller should fall through to detail-sheet/zoom paths).
  void _spiderfy(LatLng center, List<Repeater> repeaters) {
    if (repeaters.length < 2 || _mapController == null || !mounted) return;
    setState(() {
      _spiderCenter = center;
      _spiderRepeaters = List.unmodifiable(repeaters);
      _spiderOpenedAtZoom = _mapController!.cameraPosition?.zoom;
    });
    debugLog(
        '[MAP] Spider opened with ${repeaters.length} markers at ${center.latitude.toStringAsFixed(5)},${center.longitude.toStringAsFixed(5)}');
    // Resync the main source (so the inSpider tag hides originals on the
    // individual layer) and the spider source (post-frame inside the sync).
    _syncRepeaterSymbols(context.read<AppStateProvider>());
  }

  /// Close the spider — clears state and resyncs both sources.
  void _collapseSpider() {
    if (_spiderCenter == null || !mounted) return;
    setState(() {
      _spiderCenter = null;
      _spiderRepeaters = const [];
      _spiderOpenedAtZoom = null;
    });
    debugLog('[MAP] Spider collapsed');
    _syncRepeaterSymbols(context.read<AppStateProvider>());
  }

  // One scope request can be in flight. Only resize its existing symbol.
  void _pulseScopeMarker(ScopeMarker marker, String key, Symbol symbol) {
    _scopePulse?.cancel();
    var busy = false;
    _scopePulse = Timer.periodic(const Duration(milliseconds: 400), (timer) async {
      final controller = _mapController;
      if (!mounted || !marker.pending || controller == null ||
          !identical(_coverageSymbols[key], symbol)) {
        timer.cancel();
        return;
      }
      if (busy) return;
      busy = true;
      try {
        await controller.updateSymbol(
          symbol, SymbolOptions(iconSize: timer.tick.isOdd ? 1.25 : 1.0),
        );
      } catch (e) {
        timer.cancel();
        debugError('[MAP] Scope pulse stopped: $e');
      } finally {
        busy = false;
      }
    });
  }

  /// Composite key for a coverage marker symbol — kind + timestamp ms + lat/lon.
  /// Used as the map key in [_coverageSymbols] and to detect updates/removals.
  /// Lat/lon at 5-decimal precision (~1.1m) is included so two distinct pings
  /// that happen to land in the same millisecond (possible under heavy RX
  /// traffic) don't collide on a shared key.
  String _coverageKey(String type, DateTime ts, double lat, double lon) =>
      '${type}_${ts.millisecondsSinceEpoch}_'
      '${lat.toStringAsFixed(5)}_${lon.toStringAsFixed(5)}';

  /// Render/tap z-order for a coverage marker: a monotonic counter assigned
  /// once per [_coverageKey], so a newer symbol always renders on top of (and
  /// wins the topmost-first tap hit-test over) an older overlapping one.
  ///
  /// The annotation manager's symbol layer uses `symbol-sort-key: ["get",
  /// "zIndex"]`; with `icon-allow-overlap = true` a higher sort key overlaps a
  /// lower one (and flips `symbol-z-order: auto` off its `viewport-y` default).
  ///
  /// Assign-once → an existing symbol's key never changes value, so the
  /// incremental-sync skip path never needs to re-push it. The counter stays
  /// well under 2^24, the exact-integer limit of the native float32 sort-key —
  /// the previous timestamp-in-seconds key had grown to ~46M, where float32
  /// quantizes to multiples of 4, so pings within ~4s collided on one sort key
  /// and stacked in undefined order (the RX burst bug this replaces).
  ///
  /// NOTE: within a single sync, brand-new keys are numbered in iteration order
  /// (TX→RX→DISC→Trace, each oldest→newest); cross-type ties in the same ~250ms
  /// window are cosmetic (different icons) and intentionally not pre-sorted.
  int _zIndexFor(String key) =>
      _coverageZIndex.putIfAbsent(key, () => ++_coverageZCounter);

  // Object identity preserves separate deferrals even at identical fixes/times.
  final _deferredMarkerIds = Expando<int>('deferred marker');
  int _deferredMarkerSequence = 0;

  int _deferredMarkerId(PingEventMarker marker) =>
      _deferredMarkerIds[marker] ??= ++_deferredMarkerSequence;

  /// Diff-syncs native coverage symbols (TX/RX/DISC/Trace) against app state.
  /// One symbol per ping, image varies by type/success state, opacity reflects
  /// focus mode (faded if focus active and this isn't the focused ping).
  ///
  /// Marker style preference changes are NOT handled here — when the user
  /// switches between circle/pin/diamond/dot, the caller must first call
  /// [_handleMarkerStyleChange] to re-register the bitmap variants.
  Future<void> _syncCoverageSymbols(AppStateProvider appState) async {
    if (_mapController == null || !_styleLoaded || !_imagesRegistered) return;

    // Re-register coverage images if the user changed their style preference
    final currentStyle = appState.preferences.markerStyle;
    if (_registeredCoverageStyle != currentStyle) {
      await _registerCoverageImages(currentStyle);
      // After re-registering, all existing coverage symbols still reference
      // the same image names — but the underlying bitmaps have changed shape.
      // The native side picks up the new bitmaps automatically. No need to
      // update each symbol.
    }

    final wantedKeys = <String>{};
    final focusActive = _focusedPingLocation != null;
    // Diagnostics so the O(n)-per-event regression stays measurable on-device:
    // a healthy steady-state sync should be mostly "unchanged".
    int added = 0, updated = 0, skipped = 0;

    Future<void> syncOne({
      required String type,
      required double lat,
      required double lon,
      required DateTime ts,
      required bool success,
      required int idForMetadata,
      String? iconImageOverride,
      String? keyOverride,
      bool pending = false,
    }) async {
      final key = keyOverride ?? _coverageKey(type, ts, lat, lon);
      final isFocused = _isFocusedPing(lat, lon, ts);
      // In focus mode, hide every coverage marker except the focused ping.
      // Skipping wantedKeys lets the cleanup loop remove them entirely so the
      // map is uncluttered. Dismissing focus re-syncs and restores them.
      if (focusActive && !isFocused) return;
      wantedKeys.add(key);

      final iconImage = iconImageOverride ?? _MapImages.coverage(type, success);
      final iconSize = isFocused ? 1.2 : 1.0;
      // Everything that can change for an existing symbol (geometry is fixed by
      // the key). If unchanged, skip the native round-trip entirely.
      // Reset the size after a pending pulse even if the image is unchanged.
      final sig = '$iconImage|$iconSize|$pending';

      final existing = _coverageSymbols[key];
      if (existing == null) {
        try {
          final symbol = await _mapController!.addSymbol(
            SymbolOptions(
              geometry: LatLng(lat, lon),
              iconImage: iconImage,
              iconSize: iconSize,
              // Recency-ordered sort key: the most recent ping renders on top
              // and wins the native topmost-first tap hit-test, so an older
              // overlapping marker is never selected in its place.
              zIndex: _zIndexFor(key),
            ),
            {'kind': type, 'id': idForMetadata},
          );
          _coverageSymbols[key] = symbol;
          _coverageSymbolSig[key] = sig;
          added++;
        } catch (e) {
          debugError('[MAP] addSymbol($type) failed at $ts: $e');
        }
      } else if (_coverageSymbolSig[key] != sig) {
        try {
          await _mapController!.updateSymbol(
            existing,
            SymbolOptions(
              geometry: LatLng(lat, lon),
              iconImage: iconImage,
              iconSize: iconSize,
            ),
          );
          _coverageSymbolSig[key] = sig;
          updated++;
        } catch (e) {
          debugError('[MAP] updateSymbol($type) failed at $ts: $e');
        }
      } else {
        skipped++;
      }
    }

    _scopePulse?.cancel();
    // When viewing a history session, show only those markers
    if (appState.viewingHistorySession &&
        appState.historySessionMarkers != null) {
      // The live branch below hides deferred pins when the preference is off,
      // so a history session answers the same preference. Toggling it re-syncs
      // (the marker data version reads it), and the cleanup loop at the end
      // takes the now-unwanted pins off the map.
      final showDeferred = appState.preferences.showDeferredMarkers;
      for (final marker in appState.historySessionMarkers!) {
        if (marker.latitude == null || marker.longitude == null) continue;
        final isDeferred = marker.type == PingEventType.deferred;
        if (isDeferred && !showDeferred) continue;
        final mapping = PingSymbol.historyMarker(marker.type);
        await syncOne(
          type: 'history_${mapping.type}',
          keyOverride: isDeferred
              ? 'history_deferred_${_deferredMarkerId(marker)}'
              : null,
          lat: marker.latitude!,
          lon: marker.longitude!,
          ts: marker.timestamp,
          success: mapping.success,
          idForMetadata: isDeferred
              ? _deferredMarkerId(marker)
              : marker.timestamp.millisecondsSinceEpoch,
          iconImageOverride: _MapImages.coverage(mapping.type, mapping.success),
        );
      }
    } else {
      // TX pings
      for (final ping in appState.txPings) {
        if (ServerConfig.isAlpha && appState.isLiveMarkerHidden(ping.timestamp)) continue;
        final hasDirectEcho =
            ping.heardRepeaters.any((r) => r.pathHops == null);
        final hasMultiHopOnly =
            !hasDirectEcho && ping.heardRepeaters.isNotEmpty;
        await syncOne(
          type: 'tx',
          lat: ping.latitude,
          lon: ping.longitude,
          ts: ping.timestamp,
          success: ping.heardRepeaters.isNotEmpty,
          idForMetadata: ping.timestamp.millisecondsSinceEpoch,
          iconImageOverride:
              hasMultiHopOnly ? _MapImages.coverage('rx', true) : null,
        );
      }

      // RX pings
      for (final ping in appState.rxPings) {
        if (ServerConfig.isAlpha && appState.isLiveMarkerHidden(ping.timestamp)) continue;
        await syncOne(
          type: 'rx',
          lat: ping.latitude,
          lon: ping.longitude,
          ts: ping.timestamp,
          success: true,
          idForMetadata: ping.timestamp.millisecondsSinceEpoch,
        );
      }

      // DISC entries (success = received node responses; drop = treat as TX fail)
      for (final entry in appState.discLogEntries) {
        if (ServerConfig.isAlpha && appState.isLiveMarkerHidden(entry.timestamp)) continue;
        final received = entry.nodeCount > 0;
        if (ServerConfig.isAlpha &&
            !received &&
            identical(entry, appState.pendingDiscovery)) {
          continue;
        }
        final renderAsTxFail = !received && appState.discDropEnabled;
        await syncOne(
          type: 'disc',
          lat: entry.latitude,
          lon: entry.longitude,
          ts: entry.timestamp,
          success: received,
          idForMetadata: entry.timestamp.millisecondsSinceEpoch,
          iconImageOverride:
              renderAsTxFail ? _MapImages.coverage('tx', false) : null,
        );
      }

      final deferredMarkersToShow = appState.preferences.showDeferredMarkers
          ? appState.deferredPingMarkers
          : const <PingEventMarker>[];
      for (final marker in deferredMarkersToShow) {
        if (ServerConfig.isAlpha && appState.isLiveMarkerHidden(marker.timestamp)) continue;
        final id = _deferredMarkerId(marker);
        await syncOne(
          type: 'deferred',
          keyOverride: 'deferred_$id',
          lat: marker.latitude!,
          lon: marker.longitude!,
          ts: marker.timestamp,
          success: true,
          idForMetadata: id,
        );
      }

      // Trace entries
      for (final entry in appState.traceLogEntries) {
        if (ServerConfig.isAlpha && appState.isLiveMarkerHidden(entry.timestamp)) continue;
        await syncOne(
          type: 'trace',
          lat: entry.latitude,
          lon: entry.longitude,
          ts: entry.timestamp,
          success: entry.success,
          idForMetadata: entry.timestamp.millisecondsSinceEpoch,
        );
      }
    }

    if (ServerConfig.isAlpha && appState.preferences.showScopeDiscoveryMarkers) {
      final history = appState.viewingHistorySession;
      final type = history ? 'history_scope' : 'scope';
      final scopes = history ? appState.historyScopeMarkers : appState.scopeMarkers;
      for (final marker in scopes) {
        if (!marker.visible) continue;
        final id = marker.sentAt.microsecondsSinceEpoch;
        final key = '${type}_$id';
        await syncOne(
          type: type,
          iconImageOverride: _MapImages.coverage('scope', !marker.timedOut),
          keyOverride: key,
          lat: marker.latitude,
          lon: marker.longitude,
          ts: marker.sentAt,
          success: !marker.timedOut,
          pending: marker.pending,
          idForMetadata: id,
        );
        final symbol = _coverageSymbols[key];
        if (mounted && marker.pending && wantedKeys.contains(key) &&
            symbol != null && !MediaQuery.disableAnimationsOf(context)) {
          _pulseScopeMarker(marker, key, symbol);
        }
      }
    }

    // Remove symbols for pings that no longer exist (e.g., user cleared markers)
    final toRemove =
        _coverageSymbols.keys.where((k) => !wantedKeys.contains(k)).toList();
    for (final key in toRemove) {
      final sym = _coverageSymbols.remove(key);
      _coverageSymbolSig.remove(key);
      _coverageZIndex.remove(key);
      if (sym != null) {
        try {
          await _mapController!.removeSymbol(sym);
        } catch (_) {}
      }
    }

    // Only log when work actually happened — a healthy sync over a large
    // session should read "+0 added, 0 updated, N unchanged" (no native churn).
    if (added > 0 || updated > 0 || toRemove.isNotEmpty) {
      debugLog('[MAP] Coverage sync: +$added added, $updated updated, '
          '$skipped unchanged, ${toRemove.length} removed');
    }
  }

  /// Returns true if the given GPS marker style should rotate to face the
  /// user's heading (vs staying screen-aligned). Arrow/walk/pacman face the
  /// heading; car/bike/boat icons stay upright on a rotated map.
  bool _gpsStyleFacesHeading(String style) =>
      style == 'arrow' || style == 'walk' || style == 'chomper';

  /// Computes the iconRotate value for the GPS marker.
  ///
  /// MapLibre annotation symbols use the default `icon-rotation-alignment: auto`
  /// which resolves to `viewport` for point symbols — meaning iconRotate is
  /// applied in screen space, not map space. That has two consequences:
  ///
  ///  - Rotating styles (arrow/walk/chomper) must point in the direction of
  ///    travel both in always-north mode (where bearing = 0, so iconRotate
  ///    = heading) AND in heading mode (where the map is rotated so that
  ///    direction-of-travel is screen-up — so iconRotate should be 0).
  ///    The single formula that works for both is `heading - bearing`.
  ///
  ///  - Non-rotating styles (car/bike/boat) should always be drawn upright
  ///    on screen. With viewport alignment that's iconRotate = 0 regardless
  ///    of bearing; the icon is already screen-aligned by default.
  double _gpsIconRotate(String style, double heading) {
    final bearing = _mapController?.cameraPosition?.bearing ?? 0;
    if (_gpsStyleFacesHeading(style)) {
      final rotated = heading - bearing;
      // Normalize to 0..360 so MapLibre doesn't take the "long way around"
      // when iconRotate crosses the ±180° seam during interpolation.
      return (rotated % 360 + 360) % 360;
    }
    return 0;
  }

  /// Pushes the single GPS position feature into the dedicated puck source to
  /// match [appState.currentPosition]. Called from the post-frame sync trigger.
  /// The puck lives in its own top-most layer (see [_ensureGpsPuckLayer]), so
  /// this only ever rewrites a one-feature source — it never touches the shared
  /// coverage-pin source, which is what eliminated the blink.
  Future<void> _syncGpsSymbol(AppStateProvider appState) async {
    if (_mapController == null || !_styleLoaded || !_imagesRegistered) return;

    // Ensure the dedicated puck source+layer exists (idempotent). On style
    // reload _gpsPuckLayerInstalled is reset so this recreates it topmost.
    if (!await _ensureGpsPuckLayer()) return;

    final pos = appState.currentPosition;
    if (pos == null) {
      // No GPS lock — clear the puck by pushing an empty collection. Keeps the
      // styled layer in place (no remove/recreate).
      try {
        await _mapController!
            .setGeoJsonSource(_gpsPuckSourceId, _emptyFeatureCollection());
        _recordGpsSyncVersion(appState, null);
      } catch (e) {
        debugError('[MAP] clear gps puck failed: $e');
      }
      return;
    }

    // Register only the requested marker, avoiding 70 image uploads on
    // every map style change. Rotation updates reuse the registered image.
    final style = appState.preferences.gpsMarkerStyle;
    final color = appState.preferences.gpsMarkerColor;
    final name = _MapImages.gps(style, color);
    if (!_registeredGpsImages.contains(name)) {
      final painter = gpsMarkerPainters[style] ?? gpsMarkerPainters['arrow']!;
      final bytes = await _renderPainterToPng(
          painter(GpsMarkerColors.forStyle(style, color)), const Size.square(48));
      if (!mounted || !_gpsPuckLayerInstalled) return;
      await _mapController!.addImage(name, bytes);
      if (!mounted || !_gpsPuckLayerInstalled) return;
      _registeredGpsImages.add(name);
      if (appState.preferences.gpsMarkerStyle != style ||
          appState.preferences.gpsMarkerColor != color) {
        return;
      }
    }
    // Use the derived heading (updated by _computeHeading in build()) so the
    // arrow/walk/chomper markers actually point in the direction of travel
    // even when pos.heading is stale or unset.
    final iconRotate = _gpsIconRotate(style, _computedHeading ?? 0);

    try {
      await _mapController!.setGeoJsonSource(
        _gpsPuckSourceId,
        _buildGpsPuckFeatureCollection(pos.latitude, pos.longitude, style,
            color, iconRotate),
      );
      _recordGpsSyncVersion(appState, pos);
    } catch (e) {
      debugError('[MAP] update gps puck failed: $e');
    }
  }

  /// Mark the puck as in sync with [pos] (null = cleared). Only called once a
  /// push has actually landed; a bailed or failed sync leaves the version
  /// unrecorded so the next provider notify retries it (#482).
  void _recordGpsSyncVersion(AppStateProvider appState, Position? pos) {
    _lastGpsSyncVersion = Object.hash(
      pos?.latitude,
      pos?.longitude,
      _computedHeading,
      appState.preferences.gpsMarkerStyle,
      appState.preferences.gpsMarkerColor,
    );
  }

  /// One-Point FeatureCollection for the GPS puck source. `iconImage` and
  /// `iconRotate` are read by the puck symbol layer's data-driven expressions.
  Map<String, dynamic> _buildGpsPuckFeatureCollection(
      double lat, double lon, String style, String color, double iconRotate) {
    return {
      'type': 'FeatureCollection',
      'features': [
        {
          'type': 'Feature',
          'properties': {
            'iconImage': _MapImages.gps(style, color),
            'iconRotate': iconRotate,
          },
          'geometry': {
            'type': 'Point',
            // GeoJSON convention: [longitude, latitude]
            'coordinates': [lon, lat],
          },
        },
      ],
    };
  }

  /// Idempotently (re)create the dedicated GPS-puck source + symbol layer.
  /// The layer is added with NO belowLayerId so it sits on TOP of every other
  /// layer (coverage fills/pins, repeaters) — the puck is always-on-top by layer
  /// order, with no symbol-sort-key contention. enableInteraction:false so taps
  /// pass through to the repeaters/clusters underneath. Mirrors
  /// [_ensureCoverageLinesLayer].
  /// Gated entry point; see [_coverageGate]. Skips the gate entirely once
  /// installed so a slow coverage mutation cannot stall the per-tick GPS sync.
  Future<bool> _ensureGpsPuckLayer() => _gpsPuckLayerInstalled
      ? Future.value(true)
      : _coverageGate.run(_ensureGpsPuckLayerLocked);

  Future<bool> _ensureGpsPuckLayerLocked() async {
    if (_gpsPuckLayerInstalled) return true;
    if (_mapController == null) return false;
    try {
      try {
        await _mapController!.removeLayer(_gpsPuckLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_gpsPuckSourceId);
      } catch (_) {}
      // "Already exists" on either add means a previous install's native
      // object survived a silently-failed teardown. Adopt it PER OBJECT: the
      // layer's paint properties are constant data-driven expressions, so an
      // existing object is identical to the one the add would have created,
      // and the caller's setGeoJsonSource repositions it. Reporting failure
      // here left the installed-flag false for the life of the map session
      // while the stale layer kept rendering the last pushed position (#482).
      // The adopt must not cover both adds at once: removeLayer succeeding
      // while removeSource fails would otherwise adopt the surviving source
      // and never re-add the layer, leaving no arrow at all.
      try {
        await _mapController!
            .addGeoJsonSource(_gpsPuckSourceId, _emptyFeatureCollection());
      } catch (e) {
        if (!mapStyleObjectAlreadyExists(e)) rethrow;
        debugWarn('[MAP] gps-puck source already present, adopting it: $e');
      }
      try {
        await _mapController!.addSymbolLayer(
          _gpsPuckSourceId,
          _gpsPuckLayerId,
          const SymbolLayerProperties(
            iconImage: ['get', 'iconImage'],
            iconRotate: ['get', 'iconRotate'],
            iconAllowOverlap: true,
            iconIgnorePlacement: true,
          ),
          // No belowLayerId => topmost, above all coverage pings and repeaters.
          enableInteraction: false,
        );
      } catch (e) {
        if (!mapStyleObjectAlreadyExists(e)) rethrow;
        debugWarn('[MAP] gps-puck layer already present, adopting it: $e');
      }
      _gpsPuckLayerInstalled = true;
      return true;
    } catch (e) {
      debugError('[MAP] gps-puck layer create failed: $e');
      return false;
    }
  }

  /// Updates only the GPS symbol's iconRotate. Called from the camera-change
  /// listener when the bearing changes — under viewport alignment, rotating
  /// styles (arrow/walk/chomper) are the ones whose iconRotate depends on the
  /// bearing (iconRotate = heading - bearing), so they need refreshing as the
  /// bearing animates. Non-rotating styles use iconRotate = 0 and don't care.
  /// Cheaper than calling [_syncGpsSymbol] which also updates position.
  Future<void> _updateGpsSymbolRotation() async {
    if (!_gpsPuckLayerInstalled || _mapController == null) return;
    final appState = context.read<AppStateProvider>();
    final pos = appState.currentPosition;
    if (pos == null) return;
    final style = appState.preferences.gpsMarkerStyle;
    if (!_gpsStyleFacesHeading(style) ||
        !_registeredGpsImages.contains(
            _MapImages.gps(style, appState.preferences.gpsMarkerColor))) {
      return;
    }
    try {
      await _mapController!.setGeoJsonSource(
        _gpsPuckSourceId,
        _buildGpsPuckFeatureCollection(
            pos.latitude,
            pos.longitude,
            style,
            appState.preferences.gpsMarkerColor,
            _gpsIconRotate(style, _computedHeading ?? 0)),
      );
    } catch (_) {}
  }

  // Source/layer ID constants for the focus-mode dotted lines
  static const _focusLinesSourceId = 'focus-lines-source';
  static const _focusLinesLayerId = 'focus-lines-layer';
  static const _focusLinesAmbiguousLayerId = 'focus-lines-ambiguous-border';
  static const _focusLinesAmbiguousLabelId = 'focus-lines-ambiguous-label';

  // Source/layer IDs for the community coverage connection lines (shared by the
  // tile fan-out and the repeater coverage view — mutually exclusive in time,
  // per-feature `color`) and the repeater coverage cells (per-feature fill).
  static const _coverageLinesSourceId = 'coverage-lines-source';
  static const _coverageLinesLayerId = 'coverage-lines-layer';
  static const _coverageCellsSourceId = 'coverage-cells-source';
  static const _coverageCellsLayerId = 'coverage-cells-layer';

  /// Builds and applies the focus-mode dotted polylines that visually connect
  /// a focused ping to each repeater that heard it. Color-coded by SNR;
  /// ambiguous matches get a wider white outline drawn underneath.
  ///
  /// Implementation uses a GeoJSON source + line layer (rather than the
  /// annotation-level addLine API) because LineOptions does not expose
  /// `lineDasharray`, but LineLayerProperties does.
  ///
  /// Idempotent: removes any existing source/layers first, then re-adds with
  /// the latest focus state.
  Future<void> _updateFocusLines() async {
    if (_mapController == null || !_styleLoaded) return;

    final hasFocus =
        _focusedPingLocation != null && _focusedRepeaters.isNotEmpty;

    // No focus → no install. Skip the platform calls entirely when there's
    // nothing on the map to begin with; only run the remove block when a
    // previous activation actually installed the layers.
    if (!hasFocus) {
      if (!_focusLinesInstalled) return;
      try {
        await _mapController!.removeLayer(_focusLinesLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeLayer(_focusLinesAmbiguousLabelId);
      } catch (_) {}
      try {
        await _mapController!.removeLayer(_focusLinesAmbiguousLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_focusLinesSourceId);
      } catch (_) {}
      _focusLinesInstalled = false;
      return;
    }

    // Focus is active — remove any prior install before re-adding with the
    // current focus state. Order matters: layers BEFORE their source.
    if (_focusLinesInstalled) {
      try {
        await _mapController!.removeLayer(_focusLinesLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeLayer(_focusLinesAmbiguousLabelId);
      } catch (_) {}
      try {
        await _mapController!.removeLayer(_focusLinesAmbiguousLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_focusLinesSourceId);
      } catch (_) {}
      _focusLinesInstalled = false;
    }

    // Build a FeatureCollection with one LineString per connected repeater.
    // Per-feature properties carry the line color (data-driven styling) and
    // ambiguous flag (used as a layer filter for the border line).
    final features = <Map<String, dynamic>>[];
    for (final r in _focusedRepeaters) {
      final color = r.snr != null ? PingColors.snrColor(r.snr!) : Colors.grey;
      features.add({
        'type': 'Feature',
        'properties': {
          'color': _colorToHex(color),
          'ambiguous': r.ambiguous,
        },
        'geometry': {
          'type': 'LineString',
          'coordinates': [
            [_focusedPingLocation!.longitude, _focusedPingLocation!.latitude],
            [r.repeater.lon, r.repeater.lat],
          ],
        },
      });
    }

    // Pass the FeatureCollection as a Dart Map (NOT a jsonEncode-d string).
    // The iOS plugin's buildShapeSource crashes if `data` is a string that's
    // not a URL — see fix in _setupRepeaterClusterLayers for the same gotcha.
    final geojson = <String, dynamic>{
      'type': 'FeatureCollection',
      'features': features,
    };

    try {
      await _mapController!.addSource(
        _focusLinesSourceId,
        GeojsonSourceProperties(data: geojson),
      );

      // Insert focus line layers BELOW the individual repeater layer so
      // repeater boxes (and the cluster bubbles/count text above them, plus
      // the symbol annotation markers on top of those) all render on top of
      // the connecting lines. This is especially important at the repeater
      // end of each line, where the dotted stroke would otherwise draw over
      // the repeater box.
      const belowLayer = _repeaterIndividualLayerId;

      // Border line (amber, wider, only for ambiguous matches) — added FIRST
      // so it renders BENEATH the colored line on top.
      await _mapController!.addLineLayer(
        _focusLinesSourceId,
        _focusLinesAmbiguousLayerId,
        const LineLayerProperties(
          lineColor: '#F59E0B',
          lineOpacity: 0.8,
          lineWidth: 6.5,
          lineDasharray: [2, 4],
          lineCap: 'round',
        ),
        filter: [
          '==',
          ['get', 'ambiguous'],
          true
        ],
        belowLayerId: belowLayer,
      );

      // "DUPLICATE ID" text along ambiguous lines — only renders when the
      // line is long enough for the label to fit without collision.
      await _mapController!.addSymbolLayer(
        _focusLinesSourceId,
        _focusLinesAmbiguousLabelId,
        const SymbolLayerProperties(
          symbolPlacement: 'line',
          textField: 'DUP',
          textSize: 11,
          textColor: '#F59E0B',
          textHaloColor: '#FFFFFF',
          textHaloWidth: 1.5,
          textKeepUpright: true,
          textFont: _defaultFontStack,
          symbolSpacing: 200,
          textAllowOverlap: false,
          textOptional: true,
        ),
        filter: [
          '==',
          ['get', 'ambiguous'],
          true
        ],
        belowLayerId: belowLayer,
      );

      // Main colored line (color from feature property via data-driven expression)
      await _mapController!.addLineLayer(
        _focusLinesSourceId,
        _focusLinesLayerId,
        const LineLayerProperties(
          lineColor: ['get', 'color'],
          lineOpacity: 0.9,
          lineWidth: 3.5,
          lineDasharray: [2, 4],
          lineCap: 'round',
        ),
        belowLayerId: belowLayer,
      );
      _focusLinesInstalled = true;
    } catch (e) {
      debugError('[MAP] Failed to add focus lines: $e');
    }
  }

  // ===========================================================================
  // Community coverage connection lines + cells (Features A & B)
  // ===========================================================================

  /// Volume cap shared by both coverage features (user choice: keep the
  /// FARTHEST). When [items] exceeds [cap], sorts by [dist] DESCENDING and keeps
  /// the first [cap] (so the longest-reach lines/cells always survive); logs the
  /// truncation. Returns [items] unchanged when within the cap.
  List<T> _capByFarthest<T>(
      List<T> items, double Function(T) dist, int cap, String logTag) {
    if (items.length <= cap) return items;
    final sorted = [...items]..sort((a, b) => dist(b).compareTo(dist(a)));
    debugLog('$logTag truncated ${items.length}->$cap (kept farthest)');
    return sorted.take(cap).toList();
  }

  /// Idempotently (re)create the empty coverage connection-line layer
  /// (data-driven dashed lines, below the repeater chips). Modeled on
  /// [_ensureCellHighlightLayer].
  Future<bool> _ensureCoverageLinesLayer() async {
    if (_coverageLinesInstalled) return true;
    if (_mapController == null) return false;
    try {
      final belowLayer = _clusterLayersReady
          ? _repeaterIndividualLayerId
          : _symbolAnnotationLayerId();
      try {
        await _mapController!.removeLayer(_coverageLinesLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_coverageLinesSourceId);
      } catch (_) {}
      await _mapController!
          .addGeoJsonSource(_coverageLinesSourceId, _emptyFeatureCollection());
      await _mapController!.addLineLayer(
        _coverageLinesSourceId,
        _coverageLinesLayerId,
        const LineLayerProperties(
          lineColor: ['get', 'color'],
          lineOpacity: 0.9,
          // Per-feature width: the tile fan-out (Feature A) and the repeater
          // coverage (Feature B) share this layer but use different widths.
          lineWidth: ['get', 'width'],
          lineDasharray: [2, 4],
          lineCap: 'round',
        ),
        belowLayerId: belowLayer,
      );
      _coverageLinesInstalled = true;
      return true;
    } catch (e) {
      debugLog('[COVERAGE] coverage-lines layer create failed: $e');
      return false;
    }
  }

  /// Idempotently (re)create the empty coverage cells fill layer (Feature B),
  /// anchored BELOW the lines layer so the lines read on top of the cells.
  Future<bool> _ensureCoverageCellsLayer() async {
    if (_coverageCellsInstalled) return true;
    if (_mapController == null) return false;
    try {
      final belowLayer = _coverageLinesInstalled
          ? _coverageLinesLayerId
          : (_clusterLayersReady
              ? _repeaterIndividualLayerId
              : _symbolAnnotationLayerId());
      try {
        await _mapController!.removeLayer(_coverageCellsLayerId);
      } catch (_) {}
      try {
        await _mapController!.removeSource(_coverageCellsSourceId);
      } catch (_) {}
      await _mapController!
          .addGeoJsonSource(_coverageCellsSourceId, _emptyFeatureCollection());
      await _mapController!.addFillLayer(
        _coverageCellsSourceId,
        _coverageCellsLayerId,
        const FillLayerProperties(
          fillColor: ['get', 'fill'],
          fillOutlineColor: ['get', 'border'],
          fillOpacity: 0.8,
        ),
        belowLayerId: belowLayer,
      );
      _coverageCellsInstalled = true;
      return true;
    } catch (e) {
      debugLog('[COVERAGE] coverage-cells layer create failed: $e');
      return false;
    }
  }

  /// Draw one dashed connection line per [segments] entry from
  /// ([startLat],[startLon]) out to each segment's endpoint, coloured by the
  /// segment's `color` (blue for the tile fan-out, status colour for a repeater).
  /// Empty list clears the layer.
  Future<void> _updateCoverageLines(
      List<({double lat, double lon, String color})> segments,
      double startLat,
      double startLon,
      {double width = 2.5}) async {
    if (_mapController == null || !_styleLoaded) return;
    if (segments.isEmpty) {
      await _clearCoverageLines();
      return;
    }
    if (!await _ensureCoverageLinesLayer()) return;
    final features = <Map<String, dynamic>>[
      for (final s in segments)
        {
          'type': 'Feature',
          'properties': {'color': s.color, 'width': width},
          'geometry': {
            'type': 'LineString',
            'coordinates': [
              [startLon, startLat],
              [s.lon, s.lat],
            ],
          },
        },
    ];
    try {
      await _mapController!.setGeoJsonSource(_coverageLinesSourceId,
          {'type': 'FeatureCollection', 'features': features});
    } catch (e) {
      debugLog('[COVERAGE] coverage-lines set failed: $e');
    }
  }

  /// Empty the coverage-lines source so it renders nothing (layer stays).
  Future<void> _clearCoverageLines() async {
    if (_mapController == null || !_coverageLinesInstalled) return;
    try {
      await _mapController!
          .setGeoJsonSource(_coverageLinesSourceId, _emptyFeatureCollection());
    } catch (e) {
      debugLog('[COVERAGE] coverage-lines clear failed: $e');
    }
  }

  /// Draw the selected repeater's coverage [cells] as status-coloured fills
  /// (Feature B). [latStep]/[lonStep] size each cell's ring. Empty list clears.
  Future<void> _updateCoverageCells(List<RepeaterCoverageCell> cells,
      String cvd, double latStep, double lonStep) async {
    if (_mapController == null || !_styleLoaded) return;
    if (cells.isEmpty) {
      await _clearCoverageCells();
      return;
    }
    if (!await _ensureCoverageCellsLayer()) return;
    final features = <Map<String, dynamic>>[];
    for (final c in cells) {
      final colors = CoverageTilePalette.colorsForStatus(cvd, c.st);
      final ring = GridCell(c.li, c.lj, latStep, lonStep).blockRing(0);
      features.add({
        'type': 'Feature',
        'properties': {'fill': colors[0], 'border': colors[1]},
        'geometry': {
          'type': 'Polygon',
          'coordinates': [ring],
        },
      });
    }
    try {
      await _mapController!.setGeoJsonSource(_coverageCellsSourceId,
          {'type': 'FeatureCollection', 'features': features});
    } catch (e) {
      debugLog('[COVERAGE] coverage-cells set failed: $e');
    }
  }

  /// Empty the coverage-cells source so it renders nothing (layer stays).
  /// Also forgets the selected repeater's kept lines: with no cells under them
  /// the Repeater Coverage Lines switch must not draw them back.
  Future<void> _clearCoverageCells() async {
    _repeaterCoverageLines = null;
    if (_mapController == null || !_coverageCellsInstalled) return;
    try {
      await _mapController!
          .setGeoJsonSource(_coverageCellsSourceId, _emptyFeatureCollection());
    } catch (e) {
      debugLog('[COVERAGE] coverage-cells clear failed: $e');
    }
  }

  /// Place a distance-pill label at the midpoint of each coverage fan-out line
  /// (Feature A). Mirrors [_syncDistanceLabels] but with its own tracking keyed
  /// by endpoint lat/lon (6dp). Empty list removes all coverage labels.
  /// Screen-space rotation (degrees, clockwise) so a horizontal distance label
  /// runs ALONG the line from ([startLat],[startLon]) to ([endLat],[endLon])
  /// instead of staying flat. Annotation symbols rotate in viewport space, so
  /// this is the line's on-screen angle — the geographic bearing minus the
  /// camera bearing, minus 90° (a horizontal label already lies along an
  /// east-west line) — flipped 180° when it would otherwise read upside-down.
  double _lineLabelRotation(
      double startLat, double startLon, double endLat, double endLon) {
    final bearing =
        Geolocator.bearingBetween(startLat, startLon, endLat, endLon);
    final cam = _mapController?.cameraPosition?.bearing ?? 0;
    var angle = bearing - cam - 90;
    angle = (angle + 180) % 360 - 180; // normalize to [-180, 180)
    if (angle > 90) angle -= 180; // keep upright (text never reads inverted)
    if (angle < -90) angle += 180;
    return angle;
  }

  Future<void> _syncCoverageDistanceLabels(
      List<({double lat, double lon, String color})> segments,
      double startLat,
      double startLon,
      bool isImperial) async {
    if (_mapController == null || !_styleLoaded) return;
    if (segments.isEmpty) {
      await _clearCoverageDistanceLabels();
      return;
    }
    final wanted = <String>{};
    for (final s in segments) {
      final key = '${s.lat.toStringAsFixed(6)},${s.lon.toStringAsFixed(6)}';
      wanted.add(key);
      final midLat = (startLat + s.lat) / 2;
      final midLon = (startLon + s.lon) / 2;
      final meters =
          GpsService.distanceBetween(startLat, startLon, s.lat, s.lon);
      final labelText = meters < 1000
          ? formatMeters(meters, isImperial: isImperial)
          : formatKilometers(meters / 1000, isImperial: isImperial);
      final imageName = 'cov-dist-${labelText.hashCode}';
      if (!_registeredCoverageLabelImages.contains(imageName)) {
        try {
          final rendered = await _renderDistanceLabelPng(labelText);
          await _mapController!.addImage(imageName, rendered.bytes);
          _registeredCoverageLabelImages.add(imageName);
          _registeredCoverageLabelImageSizes[imageName] = rendered.size;
        } catch (e) {
          debugError('[MAP] render/addImage(coverage label) failed: $e');
        }
      }
      final options = SymbolOptions(
        geometry: LatLng(midLat, midLon),
        iconImage: imageName,
        iconSize: 1.0,
        iconAnchor: 'center',
        // Rotate the pill to follow its line (kept upright) instead of staying
        // flat across the fan-out.
        iconRotate: _lineLabelRotation(startLat, startLon, s.lat, s.lon),
      );
      final existing = _coverageDistanceLabelSymbols[key];
      if (existing == null) {
        try {
          _coverageDistanceLabelSymbols[key] = await _mapController!
              .addSymbol(options, {'kind': 'cov-distance'});
        } catch (e) {
          debugError('[MAP] addSymbol(coverage distance) failed: $e');
        }
      } else {
        try {
          await _mapController!.updateSymbol(existing, options);
        } catch (e) {
          debugError('[MAP] updateSymbol(coverage distance) failed: $e');
        }
      }
    }
    final toRemove = _coverageDistanceLabelSymbols.keys
        .where((k) => !wanted.contains(k))
        .toList();
    for (final k in toRemove) {
      final sym = _coverageDistanceLabelSymbols.remove(k);
      if (sym != null) {
        try {
          await _mapController!.removeSymbol(sym);
        } catch (_) {}
      }
    }
  }

  /// Remove all coverage distance-label pills.
  Future<void> _clearCoverageDistanceLabels() async {
    if (_mapController == null) return;
    final toRemove = List.of(_coverageDistanceLabelSymbols.values);
    _coverageDistanceLabelSymbols.clear();
    for (final sym in toRemove) {
      try {
        await _mapController!.removeSymbol(sym);
      } catch (_) {}
    }
  }

  /// Restore all repeaters hidden by a Feature A fan-out (clears the heard set
  /// and re-pushes the repeater source). No-op when no fade is active. No
  /// setState — the source is pushed imperatively, like [_clearRepeaterIsolation].
  void _restoreFadedRepeaters() {
    if (_coverageHeardRepeaterIds == null) return;
    _coverageHeardRepeaterIds = null;
    if (!mounted) return;
    _syncRepeaterSymbols(context.read<AppStateProvider>());
  }

  /// Tear down ALL community coverage visuals (lines, cells, labels, fade).
  /// The single funnel used by every entry/exit path.
  Future<void> _clearCoverageConnections() async {
    _restoreFadedRepeaters();
    _restoreCoverageBackdropForRepeater();
    await _clearCoverageLines();
    await _clearCoverageCells();
    await _clearCoverageDistanceLabels();
  }

  /// Feature B draw: render [matched] (the points that heard [repeater]) as
  /// deduped status-coloured coverage cells plus a status-coloured dashed line
  /// from the repeater to each cell centre. The lines only draw while the
  /// Repeater Coverage Lines switch is on, but are kept either way so a flip
  /// can redraw them (_onRepeaterCoverageLinesNotify). The lines layer is
  /// ensured BEFORE the cells layer (switch on or off) so the lines read on
  /// top. Returns every cell so the caller can frame them with the repeater.
  Future<List<RepeaterCoverageCell>> _drawRepeaterCoverage(Repeater repeater,
      List<Map<String, dynamic>> matched, String cvd, int gridSize) async {
    final steps = kCoverageGridSteps[gridSize] ?? const [0.0009, 0.00128];
    final blob = gridSize == 100 ? 1 : 0;
    // Every cell draws (web parity: it draws all). Only the lines are capped:
    // capping the cells farthest-first dropped the ones nearest a busy
    // repeater and left a pale hole round it.
    final cells = repeaterCoverageCells(matched, repeater,
        latStep: steps[0], lonStep: steps[1], blob: blob);
    debugLog('[COVERAGE] repeater ${repeater.id} coverage: '
        '${cells.length} cells');
    if (cells.isEmpty) {
      await _clearCoverageCells();
      await _clearCoverageLines();
      return cells;
    }
    await _ensureCoverageLinesLayer();
    await _updateCoverageCells(cells, cvd, steps[0], steps[1]);
    // Bounded (farthest-first, so the longest-reach lines survive) to protect
    // against pathological volumes.
    final lineCells = _capByFarthest(
      cells,
      (c) => c.distanceMeters,
      5000,
      '[COVERAGE] repeater coverage lines',
    );
    final lines = RepeaterCoverageLines(
      repeaterId: _repeaterIdentity(repeater),
      lat: repeater.lat,
      lon: repeater.lon,
      segments: [
        for (final c in lineCells)
          (
            lat: c.centerLat,
            lon: c.centerLon,
            color: CoverageTilePalette.colorsForStatus(cvd, c.st)[0],
          ),
      ],
    );
    _repeaterCoverageLines = lines;
    final show =
        _patchProviderRef?.preferences.showRepeaterCoverageLines ?? false;
    // Skinnier than the tile fan-out — a repeater draws many lines at once.
    // Switch off: an empty list clears any lines already drawn.
    await _updateCoverageLines(lines.visible(show), repeater.lat, repeater.lon,
        width: 1.5);
    // Dim the base coverage tiles so the repeater's coloured cells + lines pop
    // (web `drawRepeaterCoverageFromCache` tile-dim parity). Restored in
    // _clearRepeaterIsolation. Skip while ping focus already hid the overlay.
    if (_focusedPingLocation == null) {
      _coverageDimmedForRepeater = true;
      await _applyCoverageOverlayOpacity(_kCellHighlightFadeOpacity);
    }
    return cells;
  }

  /// Rebuilds the regional boundary layer from `appState.regionBorders`.
  /// Remove the previous outlines first, including when the user has hidden
  /// borders or left the zone while a refresh was queued.
  ///
  /// One rebuild runs at a time. Calls that arrive while one is running
  /// coalesce into a single follow-up rebuild, which reads the borders and
  /// layer state as they are by then; every caller's future completes after
  /// that follow-up.
  Future<void> _refreshRegionBorders(AppStateProvider appState) =>
      _regionBorderRunner.run(() => _rebuildRegionBorders(appState));

  Future<void> _rebuildRegionBorders(AppStateProvider appState) async {
    if (!mounted || _mapController == null || !_styleLoaded) return;

    // Remove existing layers (label, line) and source. Order matters: layers
    // reference the source, so they must go first. Each try/catch tolerates
    // a missing layer on the first call.
    try {
      await _mapController!.removeLayer(_regionBorderLabelLayerId);
    } catch (_) {}
    try {
      await _mapController!.removeLayer(_regionBorderLineLayerId);
    } catch (_) {}
    try {
      await _mapController!.removeSource(_regionBorderSourceId);
    } catch (_) {}

    if (!mounted || !_showRegionBorders || !_styleLoaded) return;
    final borders = appState.regionBorders;
    if (borders.isEmpty) return;

    // Build a FeatureCollection. API sends `[lat, lon]` pairs; GeoJSON wants
    // `[lon, lat]` — flip during conversion. Polygon rings must be closed,
    // so append the first point if the last doesn't already match.
    final features = <Map<String, dynamic>>[];
    for (final entry in borders) {
      final code = entry['code']?.toString() ?? '';
      final raw = entry['polygon'];
      if (raw is! List || raw.length < 3) continue;

      final ring = <List<double>>[];
      for (final pt in raw) {
        if (pt is! List || pt.length < 2) continue;
        final lat = (pt[0] as num).toDouble();
        final lon = (pt[1] as num).toDouble();
        ring.add([lon, lat]);
      }
      if (ring.length < 3) continue;
      if (ring.first[0] != ring.last[0] || ring.first[1] != ring.last[1]) {
        ring.add([ring.first[0], ring.first[1]]);
      }

      features.add({
        'type': 'Feature',
        'properties': {
          'iata': code,
          'label': '$code BOUNDARY',
        },
        'geometry': {
          'type': 'Polygon',
          'coordinates': [ring],
        },
      });
    }

    if (features.isEmpty) return;

    final geojson = <String, dynamic>{
      'type': 'FeatureCollection',
      'features': features,
    };

    try {
      await _mapController!.addSource(
        _regionBorderSourceId,
        GeojsonSourceProperties(data: geojson),
      );

      // Render beneath the repeater cluster so repeaters stay tappable on top.
      // Fallback gracefully if cluster layer isn't ready yet.
      final belowLayer =
          _clusterLayersReady ? _repeaterClusterBubbleLayerId : null;

      await _mapController!.addLineLayer(
        _regionBorderSourceId,
        _regionBorderLineLayerId,
        const LineLayerProperties(
          lineColor: '#FF6A00',
          lineOpacity: 0.9,
          lineWidth: 3.0,
          lineCap: 'round',
          lineJoin: 'round',
        ),
        belowLayerId: belowLayer,
      );

      await _mapController!.addSymbolLayer(
        _regionBorderSourceId,
        _regionBorderLabelLayerId,
        const SymbolLayerProperties(
          symbolPlacement: 'line',
          textField: ['get', 'label'],
          textSize: 12,
          textColor: '#FF6A00',
          textHaloColor: '#FFFFFF',
          textHaloWidth: 1.5,
          textKeepUpright: true,
          textFont: _defaultFontStack,
        ),
        minzoom: 13,
        belowLayerId: belowLayer,
      );
    } catch (e) {
      debugError('[MAP] Failed to add region border layer: $e');
    }
  }

  /// Shows the dialog explaining how to expand the regional boundary.
  void _showBorderInfoDialog() {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Region Boundary'),
        content: const Text(
          'To expand the boundary, talk to your MeshMapper regional admin.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  /// Diff-syncs the distance label symbols shown in focus mode. Each label is
  /// a bitmap pill (white text on a dark rounded rectangle background, baked
  /// into an addImage icon) placed at the midpoint of the ping→repeater line.
  ///
  /// A later pass ([_reflowDistanceLabelsForCollisions]) may slide individual
  /// labels along their lines after the zoom-to-fit animation settles, to
  /// prevent them from overlapping on screen.
  Future<void> _syncDistanceLabels(AppStateProvider appState) async {
    if (_mapController == null || !_styleLoaded) return;

    // No focus → remove all existing labels and wipe the tracking maps.
    //
    // Order matters here: snapshot the symbols to remove and clear the
    // tracking maps SYNCHRONOUSLY before awaiting any removeSymbol call.
    //
    // Why: removeSymbol is async. If we cleared after the await loop, a
    // concurrent _syncDistanceLabels call (triggered by e.g. the user
    // tapping a new ping and its focus activating during the yield) would
    // see the old tracking data — populate new symbols for the new focus
    // into the still-populated map — and then our late `.clear()` would
    // wipe the new-focus entries from tracking, leaving orphaned native
    // symbols on the map and causing the NEXT sync to double-add them.
    // By clearing first, any concurrent sync starts from a clean slate.
    if (_focusedPingLocation == null || _focusedRepeaters.isEmpty) {
      final toRemove = List.of(_distanceLabelSymbols.values);
      _distanceLabelSymbols.clear();
      _distanceLabelImageSize.clear();
      _distanceLabelRepeaterPos.clear();
      for (final sym in toRemove) {
        try {
          await _mapController!.removeSymbol(sym);
        } catch (_) {}
      }
      return;
    }

    final isImperial = appState.preferences.isImperial;
    final ping = _focusedPingLocation!;
    final wantedKeys = <String>{};

    for (final r in _focusedRepeaters) {
      final key = _repeaterIdentity(r.repeater);
      wantedKeys.add(key);
      final midLat = (ping.latitude + r.repeater.lat) / 2;
      final midLon = (ping.longitude + r.repeater.lon) / 2;
      final meters = GpsService.distanceBetween(
        ping.latitude,
        ping.longitude,
        r.repeater.lat,
        r.repeater.lon,
      );
      final labelText = meters < 1000
          ? formatMeters(meters, isImperial: isImperial)
          : formatKilometers(meters / 1000, isImperial: isImperial);

      // Dedup the bitmap image by label text — identical distances reuse one
      // registered image. addImage is idempotent by name, so re-registering
      // the same name is a no-op on subsequent calls.
      final imageName = 'distance-label-${labelText.hashCode}';
      Size? imageSize;
      if (!_registeredDistanceLabelImages.contains(imageName)) {
        try {
          final rendered = await _renderDistanceLabelPng(labelText);
          await _mapController!.addImage(imageName, rendered.bytes);
          _registeredDistanceLabelImages.add(imageName);
          _registeredDistanceLabelImageSizes[imageName] = rendered.size;
          imageSize = rendered.size;
        } catch (e) {
          debugError('[MAP] render/addImage(distance label) failed: $e');
        }
      }
      imageSize ??=
          _registeredDistanceLabelImageSizes[imageName] ?? const Size(60, 18);
      _distanceLabelImageSize[key] = imageSize;
      _distanceLabelRepeaterPos[key] = LatLng(r.repeater.lat, r.repeater.lon);

      final options = SymbolOptions(
        geometry: LatLng(midLat, midLon),
        iconImage: imageName,
        iconSize: 1.0,
        iconAnchor: 'center',
        // Rotate the pill to follow its ping→repeater line (kept upright), so
        // ping focus matches the tile/repeater coverage labels.
        iconRotate: _lineLabelRotation(
            ping.latitude, ping.longitude, r.repeater.lat, r.repeater.lon),
      );

      final existing = _distanceLabelSymbols[key];
      if (existing == null) {
        try {
          _distanceLabelSymbols[key] = await _mapController!.addSymbol(
            options,
            {'kind': 'distance'},
          );
        } catch (e) {
          debugError('[MAP] addSymbol(distance) failed: $e');
        }
      } else {
        try {
          await _mapController!.updateSymbol(existing, options);
        } catch (e) {
          debugError('[MAP] updateSymbol(distance) failed: $e');
        }
      }
    }

    // Remove labels for repeaters no longer in focus
    final toRemove = _distanceLabelSymbols.keys
        .where((k) => !wantedKeys.contains(k))
        .toList();
    for (final key in toRemove) {
      final sym = _distanceLabelSymbols.remove(key);
      _distanceLabelImageSize.remove(key);
      _distanceLabelRepeaterPos.remove(key);
      if (sym != null) {
        try {
          await _mapController!.removeSymbol(sym);
        } catch (_) {}
      }
    }
  }

  /// After the focus zoom-to-fit animation settles, walks the placed distance
  /// labels and slides any that overlap on screen to a different position
  /// along their ping→repeater line. Uses toScreenLocationBatch to sample
  /// candidate t values (0.5, 0.4, 0.6, 0.3, 0.7, 0.25, 0.75) for each label
  /// and greedily picks the first non-colliding slot.
  Future<void> _reflowDistanceLabelsForCollisions() async {
    if (_mapController == null || !mounted) return;
    if (_focusedPingLocation == null) return;
    if (_distanceLabelSymbols.isEmpty) return;

    final ping = _focusedPingLocation!;
    // Deterministic order: iterate focused repeaters in the list order we got
    // them in (SNR-ranked upstream), so the "primary" label wins t=0.5.
    final orderedIds = _focusedRepeaters
        .map((r) => _repeaterIdentity(r.repeater))
        .where(_distanceLabelSymbols.containsKey)
        .toList();
    if (orderedIds.isEmpty) return;

    // Candidate t values to try, in preference order.
    const candidateTs = [0.5, 0.4, 0.6, 0.3, 0.7, 0.25, 0.75];

    // Step 1: compute all candidate LatLngs for every label so we can batch
    // the toScreenLocation calls (one round-trip instead of N×T).
    final candidateLatLngs = <LatLng>[];
    for (final id in orderedIds) {
      final repeaterPos = _distanceLabelRepeaterPos[id];
      if (repeaterPos == null) continue;
      for (final t in candidateTs) {
        candidateLatLngs.add(LatLng(
          ping.latitude + (repeaterPos.latitude - ping.latitude) * t,
          ping.longitude + (repeaterPos.longitude - ping.longitude) * t,
        ));
      }
    }

    List<math.Point<num>> screenPoints;
    try {
      screenPoints =
          await _mapController!.toScreenLocationBatch(candidateLatLngs);
    } catch (e) {
      debugError('[MAP] toScreenLocationBatch(distance labels) failed: $e');
      return;
    }
    if (!mounted || _focusedPingLocation == null) return;

    // Step 2: greedily place each label at the first candidate t whose
    // screen rect doesn't overlap any already-placed label rect.
    const gap = 4.0; // extra spacing between pills in logical pixels
    final placedRects = <Rect>[];
    var cursor = 0;
    for (final id in orderedIds) {
      final repeaterPos = _distanceLabelRepeaterPos[id];
      final labelSize = _distanceLabelImageSize[id] ?? const Size(60, 18);
      if (repeaterPos == null) {
        cursor += candidateTs.length;
        continue;
      }

      int bestIdx = 0;
      Rect? bestRect;
      for (var i = 0; i < candidateTs.length; i++) {
        final sp = screenPoints[cursor + i];
        final rect = Rect.fromCenter(
          center: Offset(sp.x.toDouble(), sp.y.toDouble()),
          width: labelSize.width + gap,
          height: labelSize.height + gap,
        );
        final collides = placedRects.any((r) => r.overlaps(rect));
        if (!collides) {
          bestIdx = i;
          bestRect = rect;
          break;
        }
        // Fallback: keep the first candidate rect so we still place somewhere
        // if every slot collides.
        bestRect ??= rect;
      }

      final tChosen = candidateTs[bestIdx];
      final targetLatLng = LatLng(
        ping.latitude + (repeaterPos.latitude - ping.latitude) * tChosen,
        ping.longitude + (repeaterPos.longitude - ping.longitude) * tChosen,
      );
      placedRects.add(bestRect!);

      final symbol = _distanceLabelSymbols[id];
      if (symbol != null) {
        try {
          await _mapController!.updateSymbol(
            symbol,
            // Re-assert the line rotation (unchanged — sliding along the same
            // line) alongside the new position.
            SymbolOptions(
              geometry: targetLatLng,
              iconRotate: _lineLabelRotation(ping.latitude, ping.longitude,
                  repeaterPos.latitude, repeaterPos.longitude),
            ),
          );
        } catch (e) {
          debugError('[MAP] updateSymbol(distance reflow) failed: $e');
        }
      }

      cursor += candidateTs.length;
    }
  }

  /// Single entry point that syncs all native annotations against current
  /// app state. Called from the post-frame callback in [build] when the
  /// marker data version changes (so we don't sync on every camera tick).
  Future<void> _syncAllAnnotations(AppStateProvider appState) async {
    await _syncRepeaterSymbols(appState);
    await _syncCoverageSymbols(appState);
    await _syncGpsSymbol(appState);
    if (!_focusSyncDeferred) {
      await _updateFocusLines();
      await _syncDistanceLabels(appState);
    }
  }

  /// Fit camera to show all history session markers
  void _fitCameraToHistoryMarkers(
      List<PingEventMarker> markers, List<ScopeMarker> scopes) {
    final pts = <LatLng>[
      for (final m in markers)
        if (m.latitude != null && m.longitude != null &&
            isValidLatLng(m.latitude!, m.longitude!))
          LatLng(m.latitude!, m.longitude!),
      for (final m in scopes)
        if (isValidLatLng(m.latitude, m.longitude))
          LatLng(m.latitude, m.longitude),
    ];
    if (pts.isEmpty) return;

    if (pts.length == 1) {
      _animateToPositionWithZoom(
        pts.first,
        16.0 - _zoomEpsilon,
      );
      return;
    }

    double minLat = pts.first.latitude;
    double maxLat = pts.first.latitude;
    double minLon = pts.first.longitude;
    double maxLon = pts.first.longitude;
    for (final p in pts) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLon) minLon = p.longitude;
      if (p.longitude > maxLon) maxLon = p.longitude;
    }

    _animateFitBounds(
      minLat: minLat,
      maxLat: maxLat,
      minLon: minLon,
      maxLon: maxLon,
    );
  }

  /// Compute a version hash of all data that affects the marker list.
  /// When this changes, the cached marker list is rebuilt; otherwise it's reused
  /// across camera-change rebuilds (which happen at ~60Hz during pan/zoom).
  ///
  /// Captures **in-place** mutations too: TX pings grow `heardRepeaters` during
  /// the 7s echo window, and DISC entries grow `discoveredNodes` as late
  /// responses land. Summing counts makes the hash sensitive to these additions
  /// even though the parent list length doesn't change.
  int _computeMarkerDataVersion(AppStateProvider appState) {
    int txEchoTotal = 0;
    for (final p in appState.txPings) {
      txEchoTotal += p.heardRepeaters.length;
    }
    int discNodeTotal = 0;
    for (final e in appState.discLogEntries) {
      discNodeTotal += e.discoveredNodes.length;
    }
    final deferredMarkers = appState.deferredPingMarkers;
    int traceSuccessTotal = 0;
    for (final t in appState.traceLogEntries) {
      if (t.success) traceSuccessTotal++;
    }

    // Each capped list contributes its length plus the identity of both ends,
    // so add-one/evict-one at the 500 cap still moves the version.
    return Object.hashAll([
      if (ServerConfig.isAlpha) appState.markerClearRevision,
      if (ServerConfig.isAlpha) appState.pendingDiscovery,
      if (ServerConfig.isAlpha) appState.scopeMarkerRevision,
      if (ServerConfig.isAlpha) appState.preferences.showScopeDiscoveryMarkers,
      cappedListSignature(appState.txPings),
      cappedListSignature(appState.rxPings),
      cappedListSignature(appState.discLogEntries),
      cappedListSignature(appState.traceLogEntries),
      deferredMarkers.length,
      deferredMarkers.lastOrNull,
      appState.repeaters.length,
      appState.discDropEnabled,
      _focusedPingLocation,
      _focusedPingTimestamp,
      _focusedRepeaters.length,
      appState.preferences.gpsMarkerStyle,
      appState.preferences.gpsMarkerColor,
      appState.preferences.markerStyle,
      txEchoTotal,
      discNodeTotal,
      traceSuccessTotal,
      appState.preferences.showDeferredMarkers,
      appState.viewingHistorySession,
      // The history list is replaced wholesale per session, so its identity
      // (not just its length) tells two same-sized sessions apart.
      identityHashCode(appState.historySessionMarkers),
    ]);
  }

  /// Color for the overlay ping-type dot
  static Color _overlayTypeColor(OverlayPingType type) {
    return switch (type) {
      OverlayPingType.tx => PingColors.txSuccess,
      OverlayPingType.disc => PingColors.discSuccess,
      OverlayPingType.trace => PingColors.traceSuccess,
      OverlayPingType.rx => PingColors.rx,
    };
  }

  /// Build a single overlay table row with colored dot, label, and SNR.
  /// [label] is the user's nickname when the row resolves to one repeater
  /// that has one, else its server name (with Repeater Names in Top Heard on),
  /// else the repeater's hex ID.
  TableRow _overlayRow(String label, double snr, Color dotColor,
      {bool isLarge = false}) {
    final dotSize = isLarge ? 9.0 : 6.0;
    final fontSize = isLarge ? 17.0 : 11.0;
    final rowVerticalPadding = isLarge ? 1.5 : 1.0;
    return TableRow(
      children: [
        TableCell(
          verticalAlignment: TableCellVerticalAlignment.middle,
          child: Padding(
            padding: EdgeInsets.only(right: isLarge ? 6 : 4),
            child: Container(
              width: dotSize,
              height: dotSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: dotColor,
              ),
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.symmetric(vertical: rowVerticalPadding),
          child: Text(
            label,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
              color: Colors.white,
            ),
          ),
        ),
        const SizedBox(),
        Padding(
          padding: EdgeInsets.symmetric(vertical: rowVerticalPadding),
          child: Text(
            snr.toStringAsFixed(1),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w600,
              fontFamily: 'monospace',
              color: _snrColor(snr),
            ),
          ),
        ),
      ],
    );
  }

  /// Top heard repeaters overlay (top-left of map, under the GPS chip)
  Widget _buildTopRepeatersOverlay(AppStateProvider appState) {
    final topRepeaters = appState.topRepeatersBySnr;
    final rxSlot = appState.rxOverlaySlot;
    final isEmpty = topRepeaters.isEmpty && rxSlot == null;
    final isLarge = appState.preferences.largerTopRepeaters;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: isLarge ? 15 : 10,
        vertical: isLarge ? 9 : 6,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(isLarge ? 12 : 8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Top Heard',
            style: TextStyle(
              fontSize: isLarge ? 14 : 9,
              fontWeight: FontWeight.w500,
              color: Colors.white54,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 2),
          if (isEmpty)
            Text(
              '---',
              style: TextStyle(
                fontSize: isLarge ? 17 : 11,
                fontFamily: 'monospace',
                color: Colors.white38,
              ),
            ),
          if (!isEmpty)
            Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              columnWidths: {
                0: const IntrinsicColumnWidth(), // dot
                1: const IntrinsicColumnWidth(), // label
                2: FixedColumnWidth(isLarge ? 12 : 8), // spacer
                3: const IntrinsicColumnWidth(), // SNR
              },
              children: [
                for (final r in topRepeaters)
                  _overlayRow(appState.topHeardLabel(r.repeaterId), r.snr,
                      _overlayTypeColor(r.type),
                      isLarge: isLarge),
                if (rxSlot != null)
                  _overlayRow(appState.topHeardLabel(rxSlot.repeaterId),
                      rxSlot.snr, _overlayTypeColor(OverlayPingType.rx),
                      isLarge: isLarge),
              ],
            ),
        ],
      ),
    );
  }

  /// SNR color (delegates to active palette)
  static Color _snrColor(double snr) => PingColors.snrColor(snr);

  /// Map controls. Single vertical column in portrait; in landscape the taller
  /// set is split into two columns so the lower icons don't run off the short
  /// viewport (hidden under the bottom edge) — see issue #329 follow-up.
  Widget _buildMapControls(AppStateProvider appState) {
    final mapStyle =
        MapStyleExtension.fromString(appState.preferences.mapStyle);

    // Collect the active control buttons (conditionals preserved); dividers are
    // interleaved later by _stackControlButtons so the two-column split is clean.
    final buttons = <Widget>[
      // Map style toggle
      _buildControlButton(
        icon: mapStyle.icon,
        tooltip: 'Map Style: ${mapStyle.label}',
        onPressed: () => _cycleMapStyle(appState),
      ),
      // MeshMapper overlay toggle (only show when a coverage host is known)
      if (appState.coverageHostCode != null)
        _buildControlButton(
          icon: Icons.layers,
          tooltip: _showMeshMapperOverlay
              ? 'Hide Coverage Overlay'
              : 'Show Coverage Overlay',
          onPressed: _toggleMeshMapperOverlay,
          isActive: _showMeshMapperOverlay,
        ),
      // Repeater pins toggle (only show when repeaters are present)
      if (appState.repeaters.isNotEmpty)
        _buildControlButton(
          icon: Icons.cell_tower,
          tooltip: _showRepeaters ? 'Hide Repeaters' : 'Show Repeaters',
          onPressed: () => _toggleRepeaters(appState),
          isActive: _showRepeaters,
        ),
      // Region boundary toggle (only show when borders available)
      if (appState.regionBorders.isNotEmpty)
        _buildControlButton(
          icon: Icons.fence,
          tooltip: _showRegionBorders
              ? 'Hide Region Boundary'
              : 'Show Region Boundary',
          onPressed: () => _toggleRegionBorders(appState),
          isActive: _showRegionBorders,
        ),
      // Center on position / toggle auto-follow
      _buildControlButton(
        icon: _autoFollow ? Icons.my_location : Icons.location_searching,
        tooltip: _autoFollow ? 'Following GPS' : 'Center on Position',
        onPressed: appState.currentPosition != null ? _centerOnPosition : null,
        isActive: _autoFollow,
      ),
      // Always North toggle
      _buildControlButton(
        icon: _alwaysNorth ? Icons.navigation : Icons.explore,
        tooltip: _alwaysNorth
            ? 'Always North (Click to Rotate with Heading)'
            : 'Rotating with Heading (Click for Always North)',
        onPressed: _toggleNorthMode,
        isActive: !_alwaysNorth,
      ),
      // Rotation lock toggle
      _buildControlButton(
        icon: _rotationLocked ? Icons.sync_disabled : Icons.rotate_right,
        tooltip: _rotationLocked ? 'Unlock Rotation' : 'Lock Rotation',
        onPressed: _toggleRotationLock,
        isActive: _rotationLocked,
      ),
      // Legend button
      _buildControlButton(
        icon: Icons.info_outline,
        tooltip: 'Legend & Info',
        onPressed: _showLegendPopup,
      ),
    ];

    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    final Widget body;
    if (isLandscape && buttons.length > 4) {
      // Split into two side-by-side columns so the set fits vertically.
      final half = (buttons.length / 2).ceil();
      body = Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _stackControlButtons(buttons.sublist(0, half)),
          Container(width: 1, color: Colors.white24),
          _stackControlButtons(buttons.sublist(half)),
        ],
      );
    } else {
      body = _stackControlButtons(buttons);
    }

    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.7),
        // Controls are below the toggle button, so rounded bottom only
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
      ),
      child: body,
    );
  }

  /// Stack control buttons vertically with a divider between each (no leading or
  /// trailing divider), matching the original single-column look.
  Widget _stackControlButtons(List<Widget> buttons) {
    final children = <Widget>[];
    for (var i = 0; i < buttons.length; i++) {
      if (i > 0) children.add(_buildControlDivider());
      children.add(buttons[i]);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  /// Divider between control buttons
  Widget _buildControlDivider() {
    return Container(
      height: 1,
      width: 32,
      color: Colors.white24,
    );
  }

  Widget _buildControlButton({
    required IconData icon,
    required String tooltip,
    VoidCallback? onPressed,
    bool isActive = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(
            icon,
            size: 22,
            color: onPressed == null
                ? Colors.white38
                : isActive
                    ? Colors.blue
                    : Colors.white,
          ),
        ),
      ),
    );
  }

  void _cycleMapStyle(AppStateProvider appState) {
    const styles = MapStyle.values;
    final currentStyle =
        MapStyleExtension.fromString(appState.preferences.mapStyle);
    final currentIndex = styles.indexOf(currentStyle);
    final newStyle = styles[(currentIndex + 1) % styles.length];
    appState.setMapStyle(newStyle.name);
  }

  void _centerOnPosition() {
    final appState = context.read<AppStateProvider>();
    // If already following, toggle off
    if (_autoFollow) {
      setState(() {
        _autoFollow = false;
        _autoFollowDesiredZoom = null;
      });
      appState.setMapAutoFollow(false);
      return;
    }

    // Otherwise, enable auto-follow and center on position at street level
    if (appState.currentPosition != null) {
      final targetPosition = LatLng(
        appState.currentPosition!.latitude,
        appState.currentPosition!.longitude,
      );
      const targetZoom =
          _maxUserZoom; // Street-level zoom when enabling follow (already nudged off integer)
      setState(() {
        _autoFollow = true;
        _lastGpsPosition = targetPosition;
        _autoFollowDesiredZoom = targetZoom;
      });
      appState.setMapAutoFollow(true);
      // Bundle target + zoom + bearing into one animation so the
      // initial centering can't be half-cancelled by a racing GPS tick.
      final double targetBearing =
          (!_alwaysNorth && _computedHeading != null) ? _computedHeading! : 0.0;
      final adjustedPosition = _offsetPositionForPadding(
        targetPosition,
        widget.bottomPaddingPixels,
        widget.rightPaddingPixels,
        targetZoom,
        targetBearing,
      );
      _animateAutoFollowCamera(
        target: adjustedPosition,
        zoom: targetZoom,
        bearing: targetBearing,
        durationMs: 500,
      );
    }
  }

  void _toggleMeshMapperOverlay() {
    setState(() {
      _showMeshMapperOverlay = !_showMeshMapperOverlay;
    });
    if (_showMeshMapperOverlay) {
      _addCoverageOverlay(context.read<AppStateProvider>());
    } else {
      _removeCoverageOverlay();
      context.read<AppStateProvider>().reportVectorOverlayActive(false);
    }
  }

  void _toggleRegionBorders(AppStateProvider appState) {
    setState(() {
      _showRegionBorders = !_showRegionBorders;
    });
    // Keep removal in the same queue as redraws so a pending load cannot
    // put the layer back after the user hides it.
    _refreshRegionBorders(appState);
  }

  void _toggleRepeaters(AppStateProvider appState) {
    setState(() {
      _showRepeaters = !_showRepeaters;
    });
    // Re-push the repeater source: real features when shown, empty when hidden.
    _syncRepeaterSymbols(appState);
  }

  void _toggleNorthMode() {
    final appState = context.read<AppStateProvider>();
    setState(() {
      _alwaysNorth = !_alwaysNorth;

      // If switching to Always North mode, smoothly rotate map back to north
      if (_alwaysNorth && _isMapReady && _mapController != null) {
        _lastHeading = null;
        final currentBearing = _mapController!.cameraPosition?.bearing ?? 0;
        if (currentBearing.abs() > 2 && _canAnimateCamera) {
          _mapController!.animateCamera(
            CameraUpdate.bearingTo(0),
            duration: const Duration(milliseconds: 500),
          );
        }
      } else if (!_alwaysNorth && appState.currentPosition != null) {
        // If switching to heading mode, immediately start rotating to current heading
        _lastHeading = null; // Force initial rotation
        // Prefer our derived heading; fall back to whatever GPS reports (may
        // be 0 if we haven't moved yet — better than no rotation at all).
        final initialHeading =
            _computedHeading ?? appState.currentPosition!.heading;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_alwaysNorth && appState.currentPosition != null) {
            _animateToRotation(initialHeading);
          }
        });
      }
    });
    appState.setMapAlwaysNorth(_alwaysNorth);
  }

  void _toggleRotationLock() {
    final appState = context.read<AppStateProvider>();
    setState(() {
      _rotationLocked = !_rotationLocked;

      // When enabling lock in "Always North" mode, rotate back to north
      if (_rotationLocked &&
          _isMapReady &&
          _alwaysNorth &&
          _mapController != null) {
        final currentBearing = _mapController!.cameraPosition?.bearing ?? 0;
        if (currentBearing.abs() > 2 && _canAnimateCamera) {
          _mapController!.animateCamera(
            CameraUpdate.bearingTo(0),
            duration: const Duration(milliseconds: 500),
          );
        }
      }
    });
    appState.setMapRotationLocked(_rotationLocked);
  }

  Widget _coverageLegend({required Widget child}) {
    if (!ServerConfig.dynamicCoverage) return child;
    return ValueListenableBuilder(
      valueListenable: _coverageView,
      child: child,
      builder: (_, view, legacy) => view == null
          ? legacy!
          : DynamicCoverageLegend(
              supportsSightings: view.graph.supportsSightings),
    );
  }

  /// Show map legend popup explaining marker colors and types
  void _showLegendPopup() {
    final recentDays = context.read<AppStateProvider>().coverageOverlayDays;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SizedBox(
        height: MediaQuery.of(context).size.height * 0.92,
        child: Column(
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(12),
                      border:
                          Border.all(color: Colors.blue.withValues(alpha: 0.4)),
                    ),
                    child: const Icon(Icons.map, color: Colors.blue, size: 24),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Legend & Info',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),

            // Scrollable content with fade indicator
            Expanded(
              child: Stack(
                children: [
                  SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 140),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Map Markers section
                        Text(
                          ServerConfig.isAlpha ? 'Ping Markers' : 'Map Markers',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (ServerConfig.isAlpha) ...[
                          const Text('Markers show what your radio recorded. '
                              'Coloured squares show coverage on the shared map.'),
                          const SizedBox(height: 8),
                          for (final symbol in PingSymbol.values)
                            _legendRow(
                              context: context,
                              swatch: ExcludeSemantics(child: symbol.sample),
                              label: symbol.label,
                              description: symbol.description,
                            ),
                          for (final hollow in [false, true])
                            _legendRow(
                              context: context,
                              swatch: CustomPaint(
                                size: const Size.square(24),
                                painter: ScopeMarkerPainter(hollow: hollow),
                              ),
                              label: hollow ? 'Scope Discovery · No reply' : 'Scope Discovery',
                              description: hollow
                                  ? 'No reply. This does not affect coverage.'
                                  : 'Pulses while waiting. Stays solid after a reply.',
                            ),
                        ] else
                        Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outline
                                    .withValues(alpha: 0.3)),
                          ),
                          child: Column(
                            children: [
                              _buildLegendItem(
                                context: context,
                                color: PingColors.txSuccessLegend,
                                label: 'TX',
                                description:
                                    'Location where you sent a ping and heard a repeater',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.txFail,
                                label: 'TX',
                                description:
                                    'Location where you sent a ping but no repeater was heard',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.rx,
                                label: 'RX',
                                description:
                                    'Location where you received a message from the mesh',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.discSuccess,
                                label: 'DISC',
                                description:
                                    'Location where you sent a discovery request and a repeater responded',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.traceSuccess,
                                label: 'TRC',
                                description:
                                    'Location where a trace reached the repeater',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.2)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.discFail,
                                label: 'DISC',
                                description:
                                    'Location where you sent a discovery request but no repeater responded',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.2)),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.noResponse,
                                label: 'TRC',
                                description:
                                    'Location where a trace got no response',
                              ),
                              const Divider(height: 1),
                              _buildLegendItem(
                                context: context,
                                color: PingColors.deferred,
                                label: 'Deferred',
                                outlined: true,
                                description:
                                    'Ping held because this square already has recent coverage',
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 20),

                        // Coverage Layer section
                        Text(
                          'Coverage Layer',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (recentDays != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              'Showing all coverage results from the last '
                              '$recentDays ${recentDays == 1 ? 'day' : 'days'}.',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        const SizedBox(height: 8),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outline
                                    .withValues(alpha: 0.3)),
                          ),
                          child: _coverageLegend(child: Column(
                            children: [
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageBidir,
                                label: 'BIDIR',
                                description:
                                    'Heard repeats from the mesh AND successfully routed through it',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageDisc,
                                label: 'DISC',
                                description:
                                    'Wardriving app sent a discovery packet and heard a reply',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageTx,
                                label: 'TX',
                                description:
                                    'Successfully routed through, but no repeats heard back',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageRx,
                                label: 'RX',
                                description:
                                    'Heard mesh traffic but did not transmit',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageDead,
                                label: 'DEAD',
                                description:
                                    'Repeater heard it, but no other radio received the repeat',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildLayerItem(
                                context: context,
                                color: PingColors.coverageDrop,
                                label: 'DROP',
                                description:
                                    'No repeats heard AND no successful route',
                              ),
                            ],
                          )),
                        ),
                        const SizedBox(height: 20),

                        // Repeaters section
                        Text(
                          'Repeaters',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.only(top: 4),
                          child: Text(
                            'The state is on the marker edge, so the coverage '
                            'underneath stays readable.',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outline
                                    .withValues(alpha: 0.3)),
                          ),
                          child: Column(
                            children: [
                              _buildRepeaterLegendItem(
                                context: context,
                                status: RepeaterMarkerStatus.active,
                                label: 'Active',
                                description: 'Heard recently',
                              ),
                              _legendDivider(context),
                              _buildRepeaterLegendItem(
                                context: context,
                                status: RepeaterMarkerStatus.fresh,
                                label: 'New',
                                description: 'Added in the last few days',
                              ),
                              _legendDivider(context),
                              _buildRepeaterLegendItem(
                                context: context,
                                status: RepeaterMarkerStatus.stale,
                                label: 'Stale',
                                description:
                                    'Not heard for a while in this region',
                              ),
                              _legendDivider(context),
                              _buildRepeaterLegendItem(
                                context: context,
                                status: RepeaterMarkerStatus.excluded,
                                label: 'Overlap',
                                description:
                                    'Its ID matches another repeater at this '
                                    'ID length',
                              ),
                              _legendDivider(context),
                              _buildRepeaterLegendItem(
                                context: context,
                                status: RepeaterMarkerStatus.backbone,
                                label: 'Backbone',
                                description:
                                    "Carries a large share of this region's "
                                    'traffic',
                              ),
                              _legendDivider(context),
                              _buildRepeaterGroupLegendItem(context),
                            ],
                          ),
                        ),
                        const SizedBox(height: 20),

                        // Sound Notifications section
                        Text(
                          'Sound Notifications',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outline
                                    .withValues(alpha: 0.3)),
                          ),
                          child: Column(
                            children: [
                              _buildSoundItem(
                                context: context,
                                icon: Icons.cell_tower,
                                label: 'TX Sound',
                                description:
                                    'Plays when sending a ping or discovery request',
                                onPlay: () {
                                  final appState =
                                      context.read<AppStateProvider>();
                                  appState.audioService.playTransmitSound();
                                },
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildSoundItem(
                                context: context,
                                icon: Icons.hearing,
                                label: 'RX Sound',
                                description:
                                    'Plays when a repeater echo or mesh message is received',
                                onPlay: () {
                                  final appState =
                                      context.read<AppStateProvider>();
                                  appState.audioService.playReceiveSound();
                                },
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 20),

                        // Map Controls section
                        Text(
                          'Map Controls',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outline
                                    .withValues(alpha: 0.3)),
                          ),
                          child: Column(
                            children: [
                              _buildHelpItem(
                                context: context,
                                icon: Icons.dark_mode,
                                label: 'Map Style',
                                description:
                                    'Cycle between Dark, Light, and Satellite map styles',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.layers,
                                label: 'Coverage Overlay',
                                description:
                                    'Toggle MeshMapper coverage overlay showing community-reported mesh coverage',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.my_location,
                                label: 'Center/Follow',
                                description:
                                    'Center map on GPS position. Tap again to toggle auto-follow mode',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.navigation,
                                label: 'Always North',
                                description:
                                    'Toggle between always-north orientation or rotate with heading',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.sync_disabled,
                                label: 'Lock Rotation',
                                description:
                                    'Prevent accidental rotation of the map',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.fence,
                                label: 'Region Boundary',
                                description:
                                    'Toggle the regional boundary outline and labels on the map',
                              ),
                              Divider(
                                  height: 1,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .outline
                                      .withValues(alpha: 0.3)),
                              _buildHelpItem(
                                context: context,
                                icon: Icons.info_outline,
                                label: 'Legend & Info',
                                description:
                                    'Show this help popup with legend and control explanations',
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Bottom fade gradient to indicate scrollable content
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: IgnorePointer(
                      child: Container(
                        height: 120,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerHighest
                                  .withValues(alpha: 0),
                              Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerHighest,
                            ],
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.keyboard_arrow_down,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          size: 20,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Build a sound item row with play button, label, and description
  Widget _buildSoundItem({
    required BuildContext context,
    required IconData icon,
    required String label,
    required String description,
    required VoidCallback onPlay,
  }) {
    return _SoundItemWidget(
      icon: icon,
      label: label,
      description: description,
      onPlay: onPlay,
    );
  }

  /// Build a legend item row with colored circle, label, and description
  /// The hairline rule the legend puts between rows.
  Widget _legendDivider(BuildContext context) => Divider(
        height: 1,
        color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.3),
      );

  /// A miniature of the real marker: neutral body, state on the edge. Drawn
  /// rather than reduced to a colour dot, because the whole point of the
  /// design is WHERE the colour sits.
  Widget _repeaterChipSwatch(Color accent) => Container(
        width: 30,
        height: 18,
        alignment: Alignment.centerLeft,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: RepeaterMarkerStyle.bodyColor,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: accent, width: 1.5),
        ),
        child: Container(width: 5, color: accent),
      );

  /// One repeater-state row in the legend.
  Widget _buildRepeaterLegendItem({
    required BuildContext context,
    required RepeaterMarkerStatus status,
    required String label,
    required String description,
  }) =>
      _legendRow(
        context: context,
        swatch: _repeaterChipSwatch(RepeaterMarkerStyle.colorFor(status)),
        label: label,
        description: description,
      );

  /// The group-marker row. Its ring and dots answer two different questions,
  /// so the description has to say both.
  Widget _buildRepeaterGroupLegendItem(BuildContext context) => _legendRow(
        context: context,
        swatch: SizedBox(
          width: 30,
          height: 18,
          child: Center(
            child: Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                color: RepeaterMarkerStyle.bodyColor,
                shape: BoxShape.circle,
                border: Border.all(
                    color: RepeaterMarkerStyle.colorFor(
                        RepeaterMarkerStatus.active),
                    width: 2),
              ),
            ),
          ),
        ),
        label: 'Group',
        description: 'Several repeaters too close to separate. The ring is '
            'the most common state among them, and there is one dot for each '
            'state inside.',
      );

  /// Shared row layout for the legend: swatch, fixed-width label, description.
  Widget _legendRow({
    required BuildContext context,
    required Widget swatch,
    required String label,
    required String description,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          swatch,
          const SizedBox(width: 12),
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              description,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLegendItem({
    required BuildContext context,
    required Color color,
    required String label,
    required String description,
    bool outlined = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          // Colored circle indicator
          Container(
            width: 16,
            height: 16,
            decoration: BoxDecoration(
              color: outlined ? Colors.transparent : color,
              shape: BoxShape.circle,
              border: Border.all(
                  color: outlined ? color : colorScheme.surface,
                  width: outlined ? 2.5 : 1.5),
            ),
          ),
          const SizedBox(width: 12),
          // Label
          SizedBox(
            width: 64,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Description
          Expanded(
            child: Text(
              description,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Build a layer item row with colored square, label, and description
  Widget _buildLayerItem({
    required BuildContext context,
    required Color color,
    required String label,
    required String description,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          // Colored square indicator
          Container(
            width: 16,
            height: 16,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
              border: Border.all(color: colorScheme.surface, width: 1.5),
            ),
          ),
          const SizedBox(width: 12),
          // Label
          SizedBox(
            width: 48,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Description
          Expanded(
            child: Text(
              description,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Build a help item row with icon, label, and description for map controls
  Widget _buildHelpItem({
    required BuildContext context,
    required IconData icon,
    required String label,
    required String description,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          // Icon indicator
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: colorScheme.onSurface.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(icon, size: 16, color: colorScheme.onSurfaceVariant),
          ),
          const SizedBox(width: 12),
          // Label
          SizedBox(
            width: 100,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Description
          Expanded(
            child: Text(
              description,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Build a coverage marker child widget based on the user's marker style preference.
  /// Check if a ping at given lat/lon/timestamp is the currently focused ping.
  /// Used by the native annotation sync to apply focus-mode styling (size,
  /// opacity) to the focused ping vs other pings.
  bool _isFocusedPing(double lat, double lon, DateTime timestamp) {
    return _focusedPingLocation != null &&
        _focusedPingTimestamp == timestamp &&
        _focusedPingLocation!.latitude == lat &&
        _focusedPingLocation!.longitude == lon;
  }

  void _minimizeScope(ScopeMarker marker) {
    _minimizedInfoPopup?.onClose();
    _dismissPingFocus();
    _setMinimizedInfoPopup(_MinimizedInfoPopup(
      title: Row(children: [
        Icon(Icons.travel_explore, size: 18,
            color: PingColors.scopesFor(Theme.of(context).brightness)),
        const SizedBox(width: 8),
        Expanded(child: Wrap(spacing: 8, children: [
          const Text('Scope Discovery',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          Text(scopeTime(marker), style: TextStyle(fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ])),
      ]),
      statsBuilder: (_) => ScopeMarkerSummary(marker),
      onReshow: () {
        _clearMinimizedInfoPopup();
        _showScopeDetails(marker);
      },
      onClose: _clearMinimizedInfoPopup,
    ));
  }

  Widget _scrollPingDetails(BuildContext context, Widget child) =>
      !ServerConfig.dynamicCoverage ? child : ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .75),
        child: SingleChildScrollView(child: child),
      );

  Widget _pingCoverage(double lat, double lon) => PingCoverageSection(
    key: ValueKey((lat, lon)),
    lat: lat,
    lon: lon,
    coverage: _coverageView,
    enabled: _showMeshMapperOverlay,
    openRepeater: (id, preset) => _showRepeaterDetailsById(id, contactPreset: preset),
  );

  Future<void> _showScopeDetails(ScopeMarker marker) async {
    _minimizedInfoPopup?.onClose();
    _dismissPingFocus();
    final minimize = await showModalBottomSheet<bool>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.75),
        child: ScopeMarkerDetails(marker, coverage: ServerConfig.dynamicCoverage
            ? _pingCoverage(marker.latitude, marker.longitude) : null),
      ),
    );
    if (mounted && minimize == true) _minimizeScope(marker);
  }

  void _showTraceDetails(TraceLogEntry entry, {bool fromMinimized = false}) {
    // Outside the preview, default to the pill. The full sheet opens only
    // on expand (fromMinimized: true). _activatePingFocus engages focus for a
    // successful trace's target or clears any prior focus / community view (empty
    // list for a failed trace); set _focusedPingSource AFTER it (its missed branch
    // dismisses a prior ping, which would otherwise clear the source).
    if (!fromMinimized) {
      final resolved = entry.success
          ? _resolveRepeatersByHexIds(
              [entry.targetRepeaterId],
              snrValues: [entry.localSnr],
            )
          : const <_ResolvedRepeater>[];
      _activatePingFocus(
          LatLng(entry.latitude, entry.longitude), entry.timestamp, resolved);
      _focusedPingSource = entry;
      _presentPingFocus(entry.timestamp);
      return;
    }

    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      // Transparent barrier so the map stays fully bright during focus mode —
      // the default Colors.black54 scrim would defeat the purpose of focus.
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.75,
        ),
        child: SingleChildScrollView(
          child: Container(
            padding: EdgeInsets.fromLTRB(
                20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ServerConfig.dynamicCoverage) const PingSectionHeading(),
                // Header with icon badge
                Row(
                  children: [
                    _activityBadge(context, PingSymbol.trace),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Trace',
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          Text(
                            _formatTime(entry.timestamp),
                            style: TextStyle(
                              fontSize: 13,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                      onPressed: () => Navigator.pop(context, 'minimized'),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: 'Minimize',
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // Location chip
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.location_on,
                          size: 16,
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${entry.latitude.toStringAsFixed(5)}, ${entry.longitude.toStringAsFixed(5)}',
                          style: TextStyle(
                            fontSize: 13,
                            fontFamily: 'monospace',
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Target repeater section header
                Text(
                  entry.success
                      ? 'Target Repeater'
                      : 'No response from target repeater',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    letterSpacing: 0.5,
                  ),
                ),

                if (entry.success) ...[
                  const SizedBox(height: 12),
                  // Table with headers — reserve a sliver of node-column
                  // width for the inline `location_off` indicator when the
                  // target repeater has no GPS on file.
                  Builder(builder: (context) {
                    final chipWidth = _nodeColumnWidth();
                    final lacksLocation =
                        _hexIdLacksLocation(entry.targetRepeaterId);
                    final iconReserve = lacksLocation ? 18.0 : 0.0;
                    final nodeColWidth = chipWidth + iconReserve;
                    return Container(
                      decoration: BoxDecoration(
                        color:
                            Theme.of(context).colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withValues(alpha: 0.5)),
                      ),
                      child: Column(
                        children: [
                          // Header row
                          Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 10),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: nodeColWidth,
                                  child: Text(
                                    'Node',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'RX SNR',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'RX RSSI',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'TX SNR',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Divider(
                              height: 1, color: Theme.of(context).dividerColor),
                          // Data row
                          Builder(builder: (context) {
                            final localSnr = entry.localSnr ?? 0;
                            final localRssi = entry.localRssi ?? 0;
                            final remoteSnr = entry.remoteSnr ?? 0;

                            final rxSnrColor = PingColors.snrColor(localSnr);
                            final rssiColor = PingColors.rssiColor(localRssi);
                            final txSnrColor =
                                PingColors.snrColor(remoteSnr.toDouble());

                            return InkWell(
                              onTap: () => RepeaterIdChip.showRepeaterPopup(
                                  context, entry.targetRepeaterId, fromLatLng: (
                                lat: entry.latitude,
                                lon: entry.longitude
                              )),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                child: Row(
                                  children: [
                                    // Repeater ID + optional no-location icon,
                                    // pinned to the node column width so the
                                    // SNR/RSSI/TX columns stay aligned.
                                    SizedBox(
                                      width: nodeColWidth,
                                      child: Row(
                                        children: [
                                          RepeaterIdChip(
                                              repeaterId:
                                                  entry.targetRepeaterId,
                                              fontSize: 13,
                                              width: chipWidth),
                                          if (lacksLocation)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                  left: 4),
                                              child: _noLocationIndicator(),
                                            ),
                                        ],
                                      ),
                                    ),
                                    // RX SNR
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value: ServerConfig.isAlpha && entry.localSnr == null
                                              ? '-'
                                              : localSnr.toStringAsFixed(1),
                                          color: rxSnrColor,
                                        ),
                                      ),
                                    ),
                                    // RX RSSI
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value: ServerConfig.isAlpha && entry.localRssi == null
                                              ? '-'
                                              : '$localRssi',
                                          color: rssiColor,
                                        ),
                                      ),
                                    ),
                                    // TX SNR
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value: ServerConfig.isAlpha && entry.remoteSnr == null
                                              ? '-'
                                              : remoteSnr.toStringAsFixed(1),
                                          color: txSnrColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],
                      ),
                    );
                  }),
                ],
                if (ServerConfig.dynamicCoverage)
                  _pingCoverage(entry.latitude, entry.longitude),
              ],
            ),
          ),
        ),
      ),
    ).then((result) {
      if (!mounted) return;
      if (result == 'minimized') {
        setState(() => _focusPanelMinimized = true);
      } else {
        _dismissPingFocus();
      }
    });
  }

  /// Repeater marker color - Active (delegates to active palette)
  static Color get _repeaterMarkerColor => PingColors.repeaterActive;

  /// Duplicate repeater marker color (delegates to active palette)
  static Color get _repeaterDuplicateColor => PingColors.repeaterDuplicate;

  /// New repeater marker color (delegates to active palette)
  static Color get _repeaterNewColor => PingColors.repeaterNew;

  /// Dead repeater marker color (delegates to active palette)
  static Color get _repeaterDeadColor => PingColors.repeaterDead;

  /// Backbone repeater marker color (delegates to active palette). Gold, and
  /// deliberately LIGHT: the same hue any darker reads as brown.
  static Color get _repeaterBackboneColor => PingColors.repeaterBackbone;

  /// The backbone share as a short suffix, or empty when the server did not
  /// send one. A share that rounds to zero reads as "<1%" rather than "0%",
  /// which would look like the repeater carries nothing.
  /// The antenna row: the antenna and how high it is mounted read as one fact,
  /// so they share a row rather than taking one each. Either half can be
  /// missing, and the height follows the imperial preference like every other
  /// distance in this sheet. Null when the administrator gave neither.
  static String? _antennaLine(Repeater repeater, bool isImperial) {
    final antenna = repeater.antenna;
    final height = repeater.heightMeters;
    final atHeight = height == null
        ? null
        : formatCoverageDistance(height, isImperial: isImperial);
    if (antenna != null && atHeight != null) return '$antenna @ $atHeight';
    if (antenna != null) return antenna;
    if (atHeight != null) return 'Antenna at $atHeight';
    return null;
  }

  /// The power row: transmit power and how the site is fed, one fact per half
  /// and either can be missing. Null when the administrator gave neither.
  static String? _powerLine(Repeater repeater) {
    final parts = [repeater.displayPower, repeater.displayPowerSource]
        .whereType<String>()
        .toList();
    return parts.isEmpty ? null : parts.join(' · ');
  }

  static String _backboneShareSuffix(Repeater repeater) {
    final share = repeater.backboneShare;
    if (share == null || !share.isFinite || share <= 0) return '';
    final percent = (share * 100).round();
    return percent < 1 ? ' · <1%' : ' · $percent%';
  }

  /// Get set of duplicate repeater IDs
  /// Resolve heard repeater hex IDs to Repeater objects with GPS coordinates.
  /// Marks matches as ambiguous when a single hex ID matches multiple repeaters.
  /// [snrValues] provides the SNR for each hex ID (same index) for line coloring.
  List<_ResolvedRepeater> _resolveRepeatersByHexIds(
    List<String> hexIds, {
    List<String?> fullHexIds = const [],
    List<double?> snrValues = const [],
  }) {
    final allRepeaters = context.read<AppStateProvider>().repeaters;
    final resolved = <_ResolvedRepeater>[];
    for (int i = 0; i < hexIds.length; i++) {
      final fullHex = i < fullHexIds.length ? fullHexIds[i] : null;
      final snr = i < snrValues.length ? snrValues[i] : null;
      final matchKey =
          rcCleanHex(fullHex?.isNotEmpty == true ? fullHex : hexIds[i]);
      if (matchKey.isEmpty) continue;
      final matches = allRepeaters
          .where((r) => _repeaterIdentity(r).startsWith(matchKey))
          .toList();
      final ambiguous = matches.length > 1;
      resolved.addAll(matches.map((r) => _ResolvedRepeater(r, snr, ambiguous)));
    }
    return resolved;
  }

  /// Look up a [Repeater] by an exact full key or an unambiguous hex prefix.
  /// Used by focus bottom-sheet rows to decide whether to surface the
  /// `location_off` indicator. Returns null when no match is found — callers
  /// treat that as "no location" too, since we have no coordinates.
  Repeater? _lookupRepeaterByHexId(String hexId) {
    if (hexId.isEmpty) return null;
    final appState = context.read<AppStateProvider>();
    return RepeaterLookup.fromRepeaters(appState.repeaters).resolveByHex(hexId);
  }

  /// True when we should show a "no location" hint for the given hex ID,
  /// either because the matched repeater is at `(0, 0)` or because there is
  /// no match at all.
  bool _hexIdLacksLocation(String hexId) {
    final r = _lookupRepeaterByHexId(hexId);
    return r == null || !r.hasLocation;
  }

  /// Small grey [Icons.location_off] used inline next to repeater chips in
  /// the focus bottom sheets to signal "we heard this repeater but don't
  /// know where it is". Tooltip explains on long-press.
  Widget _noLocationIndicator() {
    return Tooltip(
      message: 'No location on file',
      child: Icon(
        Icons.location_off,
        size: 14,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  /// Activate ping focus mode — draw lines, fade markers, zoom to fit.
  void _activatePingFocus(LatLng pingLocation, DateTime timestamp,
      List<_ResolvedRepeater> repeaters) {
    // Repeaters lacking GPS would draw lines off to (0, 0); the bottom-sheet row
    // builder still surfaces them with a no-location icon.
    final located =
        repeaters.where((r) => r.repeater.hasLocation).toList(growable: false);

    // "Dead" ping (nothing to focus): don't enter focus (north-up + hiding every
    // marker over an empty map is jarring). Tear down any PRIOR ping focus first
    // (its lines / hidden markers / overlay-dim — else they'd linger under this
    // ping's pill); _dismissPingFocus no-ops when no ping is active. It also
    // clears _focusedPingSource, so the caller re-sets it for THIS ping AFTER
    // _activatePingFocus returns. Then close any open community view so the pill
    // isn't shown over a stale fan-out (req: tapping a ping closes coverage).
    if (located.isEmpty) {
      _dismissPingFocus();
      _clearMinimizedInfoPopup();
      _clearCellHighlight();
      _clearRepeaterIsolation();
      _clearCoverageConnections();
      return;
    }

    final alreadyInFocus = _focusedPingLocation != null;
    // Claim ping focus as the active view FIRST, so the community teardowns below
    // see a focus view active and don't restore the shared camera mid-switch
    // (then ping re-fits) — switching from a coverage view to a ping animates once.
    _focusedPingLocation = pingLocation;

    // Close any open community coverage view (pill + footprint + dim + isolation +
    // lines/cells/fade). Each teardown's _exitFocusCameraIfDone no-ops because
    // ping focus is now the active view.
    _clearMinimizedInfoPopup();
    _clearCellHighlight();
    _clearRepeaterIsolation();
    _clearCoverageConnections();

    // Engage the shared focus camera (saves the pre-focus snapshot once,
    // north-up, stop follow). isFocusModeActive is a PING-only flag (it gates the
    // home-screen map Selector); set it only for ping focus, only on first entry.
    _enterFocusCamera();
    if (!alreadyInFocus) {
      context.read<AppStateProvider>().isFocusModeActive = true;
    }

    _focusPanelMinimized = false;

    // Defer focus lines and distance labels so the 500ms zoom-to-fit
    // animation runs without contention from heavy native platform calls.
    _focusSyncDeferred = true;

    setState(() {
      _focusedPingTimestamp = timestamp;
      _focusedRepeaters = located;
    });

    // Hide the MeshMapper coverage raster overlay for a clean focus view.
    // Uses opacity=0 rather than removing the layer to avoid a tile refetch
    // on dismiss. No-ops gracefully if the layer isn't present.
    _applyCoverageOverlayOpacity(0.0);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _focusedPingLocation != null) {
        _fitCameraToPoints([
          pingLocation,
          ...located.map((r) => LatLng(r.repeater.lat, r.repeater.lon)),
        ]);
      }
    });

    // Once the 500ms zoom-to-fit animation settles, run the deferred focus
    // line and distance label sync, then reflow labels for collisions.
    final appState = context.read<AppStateProvider>();
    Future.delayed(const Duration(milliseconds: 600), () async {
      if (!mounted || _focusedPingLocation == null) return;
      _focusSyncDeferred = false;
      await _updateFocusLines();
      await _syncDistanceLabels(appState);
      _reflowDistanceLabelsForCollisions();
    });
  }

  /// Dismiss ping focus mode — restore map state.
  void _dismissPingFocus() {
    // Key off the SOURCE, not the location: a "missed" ping has a source but no
    // focus location, and must still be torn down (clear isFocusModeActive so the
    // control bar returns, clear the pill state, etc.).
    if (_focusedPingSource == null || !mounted) return;

    context.read<AppStateProvider>().isFocusModeActive = false;

    // Clear focus state first so _anyFocusViewActive sees ping focus gone.
    setState(() {
      _focusedPingLocation = null;
      _focusedPingTimestamp = null;
      _focusedRepeaters = [];
      _focusPanelMinimized = false;
      _focusedPingSource = null;
    });

    // Restore the MeshMapper coverage raster overlay opacity. Safe if the
    // layer was hidden via the toggle during focus — setLayerProperties is
    // wrapped in try/catch inside the helper.
    final appState = context.read<AppStateProvider>();
    _applyCoverageOverlayOpacity(appState.preferences.coverageOverlayOpacity);

    // Restore the shared focus camera (center/zoom + follow/rotation) now that no
    // focus view remains. A no-op if a community view is somehow still open
    // (can't happen — ping focus tears them down on entry).
    _exitFocusCameraIfDone();
  }

  /// Present a tapped ping. The preview opens the combined sheet directly.
  /// Other builds keep the minimized 2-row pill. Run right after
  /// [_activatePingFocus]: for a HEARD ping that engaged focus this just flips the
  /// panel to minimized; for a MISSED ping (no focus location) it also sets
  /// isFocusModeActive so the control bar hides under the pill — without any of
  /// the focus VISUALS (those key off _focusedPingLocation, which stays null).
  void _presentPingFocus(DateTime timestamp) {
    context.read<AppStateProvider>().isFocusModeActive = true;
    setState(() {
      _focusedPingTimestamp = timestamp;
      _focusPanelMinimized = !ServerConfig.dynamicCoverage;
    });
    if (ServerConfig.dynamicCoverage) _reshowFocusPanel();
  }

  void _reshowFocusPanel() {
    setState(() => _focusPanelMinimized = false);
    final source = _focusedPingSource;
    if (source is TxPing) {
      _showTxPingDetails(source, fromMinimized: true);
    } else if (source is RxPing) {
      _showRxPingDetails(source, fromMinimized: true);
    } else if (source is DiscLogEntry) {
      _showDiscPingDetails(source, fromMinimized: true);
    } else if (source is TraceLogEntry) {
      _showTraceDetails(source, fromMinimized: true);
    }
  }

  /// Show the minimized info pill and hide the control panel (the focus/history
  /// pills do the same — they share the bottom area). [infoPopupMinimized] zeroes
  /// the map's bottom padding and removes the control panel in home_screen.
  void _setMinimizedInfoPopup(_MinimizedInfoPopup popup) {
    setState(() => _minimizedInfoPopup = popup);
    context.read<AppStateProvider>().infoPopupMinimized = true;
  }

  /// Hide the minimized info pill and restore the control panel.
  void _clearMinimizedInfoPopup() {
    if (_minimizedInfoPopup == null) return;
    setState(() => _minimizedInfoPopup = null);
    context.read<AppStateProvider>().infoPopupMinimized = false;
  }

  /// Pill for a minimized cell-summary / repeater-detail popup (parity with
  /// [_buildMinimizedFocusPanel]). Tap (or the up-arrow) re-opens it; the X
  /// closes it and runs its cleanup.
  /// A minimized-pill control (↑ expand / ✕ close) with a generous ~44px hit
  /// target so it's hard to mis-tap. Opaque so the tap never falls through to the
  /// map (or the pill body's tap-swallow).
  Widget _pillIconButton(IconData icon, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Icon(icon,
            semanticLabel: icon == Icons.close ? 'Close' : 'Expand',
            size: 22, color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }

  Widget _buildMinimizedInfoPill(_MinimizedInfoPopup popup) {
    final theme = Theme.of(context);
    return GestureDetector(
      // Swallow body taps: tapping the pill body must NOT expand (too easy to hit
      // when reaching for close) and must NOT fall through to the map. Expand is
      // only via the ↑ button; close only via the ✕ button.
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 2, 4, 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: theme.colorScheme.outline.withValues(alpha: 0.5),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.2),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Row 1: identity + expand/close controls (each ~44px hit target).
            Row(
              children: [
                Expanded(child: popup.title),
                const SizedBox(width: 4),
                _pillIconButton(Icons.keyboard_arrow_up, popup.onReshow),
                _pillIconButton(Icons.close, popup.onClose),
              ],
            ),
            // Row 2: stat chips (wraps if the row is too narrow).
            popup.statsBuilder(context),
          ],
        ),
      ),
    );
  }

  /// One icon+value stat chip for the minimized pill's row 2. [iconColor] tints
  /// the icon; [valueColor] tints the value (defaults to onSurface).
  Widget _pillStat(IconData icon, String value,
      {Color? iconColor, Color? valueColor}) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon,
            size: 14, color: iconColor ?? theme.colorScheme.onSurfaceVariant),
        const SizedBox(width: 3),
        Text(
          value,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: valueColor ?? theme.colorScheme.onSurface,
          ),
        ),
      ],
    );
  }

  // Web GRID SUMMARY / repeater palette colours reused for the pill chips.
  static const Color _pillGood = Color(0xFF1E7E34);
  static const Color _pillBad = Color(0xFFBD2130);
  static const Color _pillDistBlue = Color(0xFF007BFF);

  /// Row-1 identity for the cell pill: grid icon + "Grid Summary".
  Widget _cellPillTitle() {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.grid_on, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Text('Grid Summary',
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.onSurface)),
      ],
    );
  }

  /// Row-2 stats for the cell pill: Max Dist · Avg SNR · Avg Noise · Total Pings.
  Widget _cellPillStats(BuildContext context,
      Future<GridSummary?> summaryFuture, bool isImperial) {
    return FutureBuilder<GridSummary?>(
      future: summaryFuture,
      builder: (context, snap) {
        final loading = snap.connectionState != ConnectionState.done;
        final s = snap.data;
        final dist = loading
            ? '…'
            : (s?.maxDistMeters != null
                ? formatCoverageDistance(s!.maxDistMeters!,
                    isImperial: isImperial)
                : 'N/A');
        final noise = loading
            ? '…'
            : (s?.avgNoise != null ? '${s!.avgNoise} dBm' : 'N/A');
        final total = loading ? '…' : s == null ? 'N/A' : '${s.total}';
        return Wrap(
          spacing: 14,
          runSpacing: 6,
          children: [
            _pillStat(Icons.straighten, dist, iconColor: _pillDistBlue),
            _snrPillStat(loading ? null : s),
            _pillStat(Icons.graphic_eq, noise),
            _pillStat(Icons.tag, total),
          ],
        );
      },
    );
  }

  /// Avg-SNR pill chip — a signal-bar icon coloured by quality bucket + the
  /// averaged value (mirrors CellSummarySheet._snrCell). [s] null = still loading.
  Widget _snrPillStat(GridSummary? s) {
    final bucket = s?.snrBucket;
    if (s == null || bucket == null || s.avgSnr == null) {
      return _pillStat(Icons.signal_cellular_alt, s == null ? '…' : 'N/A');
    }
    final IconData icon;
    final Color color;
    switch (bucket) {
      case 'good':
        icon = Icons.signal_cellular_4_bar;
        color = _pillGood;
        break;
      case 'medium':
        icon = Icons.signal_cellular_alt;
        color = const Color(0xFF856404);
        break;
      default:
        icon = Icons.signal_cellular_alt_1_bar;
        color = _pillBad;
    }
    return _pillStat(icon, s.avgSnr!.toStringAsFixed(1),
        iconColor: color, valueColor: color);
  }

  /// Row-1 identity for the repeater pill: a status-coloured dot + the name,
  /// then the user's nickname tag when it has one (edited from the sheet).
  Widget _repeaterPillTitle(Repeater repeater, Color statusColor) {
    final theme = Theme.of(context);
    return Row(
      children: [
        // Status as a coloured tower (green = online, grey = stale/offline, plus
        // the new/ambiguous palette colours). Carries the status that used to be
        // a word in the stats row, so that row now fits on a single line.
        Icon(Icons.cell_tower, size: 16, color: statusColor),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            repeater.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.onSurface),
          ),
        ),
        // Selected rather than read once: the pill can outlive an edit.
        Selector<AppStateProvider, String?>(
          selector: (_, s) => s.nicknameForRepeater(repeater),
          builder: (context, nickname, _) => nickname == null
              ? const SizedBox.shrink()
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(width: 6),
                    RepeaterNicknameTag(nickname: nickname),
                  ],
                ),
        ),
      ],
    );
  }

  /// The repeater sheet's Nickname button beside Manage: "Nickname" until
  /// one is set, then the nickname. Opens the nickname dialog. Only built for
  /// a repeater with a full key.
  Widget _nicknameButton(AppStateProvider appState, Repeater repeater) {
    return Selector<AppStateProvider, String?>(
      selector: (_, s) => s.nicknameForRepeater(repeater),
      builder: (context, nickname, _) => RepeaterNicknameButton(
        nickname: nickname,
        onPressed: () => editRepeaterNickname(context, appState, repeater),
      ),
    );
  }

  /// Row-2 stats for the repeater pill: Max Range · Hop Bytes · Clock Sync ·
  /// Last Heard. (Online/offline status is the coloured tower in the title.)
  /// Max Range comes from the lazy [statsFuture].
  Widget _repeaterPillStats(
      BuildContext context,
      Repeater repeater,
      Future<RepeaterStats?> statsFuture,
      RepeaterClock clock,
      bool isImperial) {
    final clockColor =
        !clock.current ? null : (clock.skew == null ? _pillGood : _pillBad);
    final lastHeard = repeater.heardAt > 0 ? daysAgo(repeater.heardAt) : 'N/A';
    return FutureBuilder<RepeaterStats?>(
      future: statsFuture,
      builder: (context, snap) {
        final loading = snap.connectionState != ConnectionState.done;
        final stats = snap.data;
        // '?' rather than 'N/A' when the fetch could not be answered: 'N/A'
        // means we asked and there is nothing. Tapping the pill opens the sheet,
        // which explains it properly.
        final String range;
        if (loading) {
          range = '…';
        } else if (stats == null) {
          range = '?';
        } else if (stats.maxRangeMeters != null) {
          range = formatCoverageDistance(stats.maxRangeMeters!,
              isImperial: isImperial);
        } else {
          range = 'N/A';
        }
        return Wrap(
          spacing: 14,
          runSpacing: 6,
          children: [
            _pillStat(Icons.open_in_full, range, iconColor: _pillDistBlue),
            _pillStat(Icons.swap_horiz,
                formatRepeaterHopBytes(repeater, compact: true)),
            _pillStat(Icons.schedule, clock.status,
                iconColor: clockColor, valueColor: clockColor),
            _pillStat(Icons.history, lastHeard),
          ],
        );
      },
    );
  }

  /// Show the cell GRID SUMMARY as a minimized pill (the default a tile tap
  /// opens in). Tapping it expands to the full sheet; closing clears the
  /// footprint. Reused on the initial tap and when the sheet is minimized.
  void _minimizeCellSummary({
    required GridCell cell,
    required int blob,
    required Future<GridSummary?> Function() summaryFuture,
    required bool isImperial,
  }) {
    _setMinimizedInfoPopup(_MinimizedInfoPopup(
      title: !ServerConfig.dynamicCoverage ? _cellPillTitle() : ValueListenableBuilder(
        valueListenable: _squareDetails,
        builder: (_, future, child) => FutureBuilder<CoverageJson?>(
          future: future,
          builder: (_, snap) {
            final square = snap.data?['square'];
            if (snap.connectionState == ConnectionState.done && square is CoverageJson) {
              return Semantics(liveRegion: true, child: CoverageResult(square, compact: true));
            }
            return _cellPillTitle();
          },
        ),
      ),
      statsBuilder: (ctx) => ValueListenableBuilder(
        valueListenable: _squareDetails,
        builder: (_, details, child) => _cellPillStats(ctx, summaryFuture(), isImperial),
      ),
      onReshow: () {
        _clearMinimizedInfoPopup();
        _presentCellSummarySheet(
          cell: cell,
          blob: blob,
          summaryFuture: summaryFuture,
          isImperial: isImperial,
        );
      },
      onClose: () {
        _clearMinimizedInfoPopup();
        _clearCellHighlight();
      },
    ));
  }

  Widget _activityBadge(BuildContext context, PingSymbol symbol) {
    final legacyTrace = !ServerConfig.isAlpha && symbol == PingSymbol.trace;
    final color = legacyTrace ? Colors.cyan : symbol.accent(context);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Icon(legacyTrace ? Icons.gps_fixed : symbol.icon,
          color: color, size: 24),
    );
  }

  Widget _buildMinimizedFocusPanel() {
    final source = _focusedPingSource;
    final symbol = switch (source) {
      TxPing() => PingSymbol.flood,
      RxPing() => PingSymbol.received,
      DiscLogEntry() => PingSymbol.discovery,
      TraceLogEntry() => PingSymbol.trace,
      _ => null,
    };
    if (symbol == null) return const SizedBox.shrink();
    final title = ServerConfig.isAlpha ? symbol.label : switch (symbol) {
      PingSymbol.flood => 'TX Ping',
      PingSymbol.received => 'RX Ping',
      PingSymbol.discovery => 'Disc Request',
      _ => symbol.label,
    };
    final legacyTrace = !ServerConfig.isAlpha && symbol == PingSymbol.trace;
    final icon = legacyTrace ? Icons.gps_fixed : symbol.icon;
    final color = legacyTrace ? Colors.cyan : symbol.accent(context);

    final theme = Theme.of(context);
    final timeStr = _focusedPingTimestamp != null
        ? _formatTime(_focusedPingTimestamp!)
        : '';

    return GestureDetector(
      // Swallow body taps (no accidental expand / no fall-through to the map).
      // Expand only via ↑, close only via ✕ — parity with _buildMinimizedInfoPill.
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 2, 4, 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: theme.colorScheme.outline.withValues(alpha: 0.5),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.2),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Row 1: type icon + title + timestamp + expand/close (each ~44px hit).
            Row(
              children: [
                Icon(icon, color: color, size: 18),
                const SizedBox(width: 8),
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    timeStr,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                _pillIconButton(Icons.keyboard_arrow_up, _reshowFocusPanel),
                _pillIconButton(Icons.close, _dismissPingFocus),
              ],
            ),
            // Row 2: summary stat chips computed synchronously from the source.
            _buildFocusPingStats(source),
          ],
        ),
      ),
    );
  }

  /// Row-2 summary chips for the minimized ping pill, computed synchronously from
  /// the focused ping [source] (parity with the cell/repeater pill's stats row).
  /// Best-of (max) SNR/RSSI across all heard repeaters for multi-repeater TX/DISC;
  /// the single value for RX/TRACE. "Missed" pings show a short miss label.
  Widget _buildFocusPingStats(Object source) {
    final missColor = ServerConfig.isAlpha
        ? PingSymbol.noReply.accent(context)
        : Theme.of(context).colorScheme.onSurfaceVariant;
    final chips = <Widget>[];

    Widget snrChip(double snr) => _pillStat(
          Icons.signal_cellular_alt,
          '${snr.toStringAsFixed(1)} SNR',
          iconColor: PingColors.snrColor(snr),
          valueColor: PingColors.snrColor(snr),
        );
    Widget rssiChip(int rssi) => _pillStat(
          Icons.cell_tower,
          '$rssi dBm',
          iconColor: PingColors.rssiColor(rssi),
          valueColor: PingColors.rssiColor(rssi),
        );

    if (source is TxPing) {
      final reps = source.heardRepeaters;
      if (reps.isEmpty) {
        chips.add(_pillStat(PingSymbol.noReply.icon, 'Not heard', iconColor: missColor));
      } else {
        final direct = reps.where((r) => r.pathHops == null).length;
        final multi = reps.length - direct;
        if (direct > 0) {
          chips.add(_pillStat(Icons.arrow_upward, '$direct direct'));
        }
        if (multi > 0) {
          chips.add(_pillStat(Icons.alt_route, '$multi multi'));
        }
        final snrs = reps.map((r) => r.snr).whereType<double>();
        if (snrs.isNotEmpty) chips.add(snrChip(snrs.reduce(math.max)));
        final rssis = reps.map((r) => r.rssi).whereType<int>();
        if (rssis.isNotEmpty) chips.add(rssiChip(rssis.reduce(math.max)));
      }
    } else if (source is RxPing) {
      chips.add(snrChip(source.snr));
      chips.add(rssiChip(source.rssi));
      if (source.pathHops.isNotEmpty) {
        chips.add(_pillStat(Icons.alt_route, '${source.pathHops.length} hops'));
      }
    } else if (source is DiscLogEntry) {
      final nodes = source.discoveredNodes;
      if (nodes.isEmpty) {
        chips.add(_pillStat(PingSymbol.noReply.icon, 'No response', iconColor: missColor));
      } else {
        chips.add(_pillStat(PingSymbol.discovery.icon,
            '${nodes.length} node${nodes.length != 1 ? 's' : ''}'));
        chips.add(snrChip(nodes.map((n) => n.localSnr).reduce(math.max)));
        chips.add(rssiChip(nodes.map((n) => n.localRssi).reduce(math.max)));
      }
    } else if (source is TraceLogEntry) {
      if (!source.success) {
        chips.add(_pillStat(PingSymbol.noReply.icon, 'No response', iconColor: missColor));
      } else {
        chips.add(_pillStat(Icons.check_circle, 'Success',
            iconColor: PingColors.txSuccess));
        if (source.localSnr != null) chips.add(snrChip(source.localSnr!));
        if (source.remoteSnr != null) {
          chips.add(_pillStat(Icons.arrow_upward,
              'TX ${source.remoteSnr!.toStringAsFixed(1)}'));
        }
        if (source.localRssi != null) chips.add(rssiChip(source.localRssi!));
      }
    }

    if (chips.isEmpty) return const SizedBox.shrink();
    return Wrap(spacing: 14, runSpacing: 6, children: chips);
  }

  /// Show deferred (Smart Pinging) marker details. Same bottom-sheet shape as
  /// the TX/RX/DISC/Trace sheets, minus the minimize control: a deferred ping
  /// heard nothing, so there is no focus mode to fall back to.
  void _showDeferredPingDetails(PingEventMarker marker) {
    final lat = marker.latitude;
    final lon = marker.longitude;

    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: ServerConfig.dynamicCoverage,
      // Transparent barrier so the map stays fully bright, matching the other
      // marker sheets.
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => _scrollPingDetails(context, Container(
        padding: EdgeInsets.fromLTRB(
            20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ServerConfig.dynamicCoverage) const PingSectionHeading(),
            // Header with icon badge
            Row(
              children: [
                _activityBadge(context, PingSymbol.skipped),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        ServerConfig.isAlpha ? PingSymbol.skipped.label : 'Deferred',
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      Text(
                        _formatTime(marker.timestamp),
                        style: TextStyle(
                          fontSize: 13,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => Navigator.pop(context),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            const SizedBox(height: 20),

            // Location chip
            if (lat != null && lon != null) ...[
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.5)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.location_on,
                        size: 16,
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}',
                        style: TextStyle(
                          fontSize: 13,
                          fontFamily: 'monospace',
                          color: Theme.of(context).colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],

            // Why the ping was held
            Text(
              ServerConfig.isAlpha ? 'Auto Skip' : 'Smart Pinging',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                    color: Theme.of(context)
                        .colorScheme
                        .outline
                        .withValues(alpha: 0.5)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(ServerConfig.isAlpha ? PingSymbol.skipped.icon : Icons.pause_circle_outline,
                      size: 16, color: PingSymbol.skipped.accent(context)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ServerConfig.isAlpha
                          ? 'This square already had recent coverage, so no ping was sent.'
                          : 'Ping held because this square already has recent '
                      'coverage. It goes out at the first fix in a square '
                      'with nothing recent.',
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.4,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (ServerConfig.dynamicCoverage && lat != null && lon != null)
              _pingCoverage(lat, lon),
          ],
        ),
      )),
    );
  }

  void _showHistoryMarkerAsLive(PingEventMarker marker) {
    if (marker.latitude == null || marker.longitude == null) return;
    final lat = marker.latitude!;
    final lon = marker.longitude!;
    final repeaters = marker.repeaters ?? [];

    switch (marker.type) {
      case PingEventType.deferred:
        _showDeferredPingDetails(marker);
      case PingEventType.txSuccess:
      case PingEventType.txFail:
      case PingEventType.txMultiHopOnly:
        _showTxPingDetails(TxPing(
          latitude: lat,
          longitude: lon,
          timestamp: marker.timestamp,
          power: 0,
          deviceId: '',
          heardRepeaters: repeaters
              .map((r) => HeardRepeater(
                    repeaterId: r.repeaterId,
                    snr: r.snr,
                    rssi: r.rssi,
                    pathHops: r.pathHops,
                  ))
              .toList(),
        ));
      case PingEventType.rx:
        final r = repeaters.isNotEmpty ? repeaters.first : null;
        _showRxPingDetails(RxPing(
          latitude: lat,
          longitude: lon,
          timestamp: marker.timestamp,
          repeaterId: r?.repeaterId ?? '',
          snr: r?.snr ?? 0,
          rssi: r?.rssi ?? 0,
        ));
      case PingEventType.discSuccess:
      case PingEventType.discFail:
        _showDiscPingDetails(DiscLogEntry(
          timestamp: marker.timestamp,
          latitude: lat,
          longitude: lon,
          noiseFloor: marker.noiseFloor,
          discoveredNodes: repeaters
              .map((r) => DiscoveredNodeEntry(
                    repeaterId: r.repeaterId,
                    nodeType: 'REPEATER',
                    localSnr: r.snr,
                    localRssi: r.rssi,
                    remoteSnr: 0,
                    pubkeyHex: r.pubkeyHex,
                  ))
              .toList(),
        ));
      case PingEventType.traceSuccess:
      case PingEventType.traceFail:
        final r = repeaters.isNotEmpty ? repeaters.first : null;
        _showTraceDetails(TraceLogEntry(
          timestamp: marker.timestamp,
          latitude: lat,
          longitude: lon,
          targetRepeaterId: r?.repeaterId ?? '',
          noiseFloor: marker.noiseFloor,
          localSnr: r?.snr,
          localRssi: r?.rssi,
          success: marker.type == PingEventType.traceSuccess,
        ));
    }
  }

  /// Repeaters eligible for map rendering — excludes anything not heard in
  /// the past 30 days so long-stale entries don't appear, contribute to
  /// clusters, or get pulled into spider expansions. All map-rendering
  /// paths route through this; non-map consumers (log, picker) keep using
  /// `appState.repeaters` directly.
  List<Repeater> _mapVisibleRepeaters(AppStateProvider appState) =>
      appState.repeaters.where((r) => r.isHeardRecently).toList();

  /// The accent colour for a repeater, by the one status priority chain in
  /// [_repeaterStatusKey]: duplicate > dead > new > backbone > active.
  ///
  /// Deliberately not a second copy of that chain. The two drifting apart
  /// would show a marker in one colour and its detail sheet in another.
  Color _getRepeaterMarkerColor(Repeater repeater, bool isDuplicate) =>
      _repeaterStatusColor(_repeaterStatusKey(repeater, isDuplicate));

  /// Compute node column width based on hop byte count.
  /// [extraPadding] adds space for additional content (e.g. nodeTypeLabel in DISC popup).
  double _nodeColumnWidth({double extraPadding = 0}) {
    final appState = context.read<AppStateProvider>();
    final hopBytes = appState.enforceHopBytes
        ? appState.effectiveHopBytes
        : appState.hopBytes;
    switch (hopBytes) {
      case 2:
        return 70 + extraPadding;
      case 3:
        // 3-byte (6-char) hex needs extra room or the last digit clips (#383)
        return 88 + extraPadding;
      default:
        return 60 + extraPadding;
    }
  }

  /// Show all ambiguous (duplicate-ID) repeaters in a dialog.
  void _showDuplicateRepeaterPopup(
    List<_ResolvedRepeater> resolved, {
    ({double lat, double lon})? fromLatLng,
  }) {
    final ambiguous = resolved.where((r) => r.ambiguous).toList();
    if (ambiguous.isEmpty) return;

    showDialog(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.3),
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.warning_amber_rounded,
                        size: 18, color: Color(0xFFF59E0B)),
                    const SizedBox(width: 8),
                    Text(
                      'Duplicate Repeater IDs',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Divider(height: 1, color: Theme.of(context).dividerColor),
                const SizedBox(height: 8),
                Text(
                  'Multiple repeaters share the same short ID. '
                  'We can\'t determine which one heard your ping.',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                ...ambiguous.map((r) => RepeaterIdChip.buildRepeaterRow(
                      context,
                      r.repeater,
                      refLat: fromLatLng?.lat,
                      refLon: fromLatLng?.lon,
                    )),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Show TX ping details popup
  void _showTxPingDetails(TxPing ping, {bool fromMinimized = false}) {
    // Use the heardRepeaters directly from the TxPing
    final heardRepeaters = ping.heardRepeaters;

    // Resolve all repeaters (direct + multi-hop) for focus-mode lines
    final resolved = heardRepeaters.isNotEmpty
        ? _resolveRepeatersByHexIds(
            heardRepeaters.map((r) => r.repeaterId).toList(),
            snrValues: heardRepeaters.map((r) => r.snr).toList(),
          )
        : <_ResolvedRepeater>[];
    final hasAmbiguous = resolved.any((r) => r.ambiguous);

    // Outside the preview, default to the pill. The full sheet opens only
    // on expand (fromMinimized: true, via _reshowFocusPanel). _activatePingFocus
    // engages focus when the ping was heard, or clears any prior focus / open
    // community view when it wasn't; set _focusedPingSource AFTER it (its missed
    // branch dismisses a prior ping, which would otherwise clear a source set
    // earlier).
    if (!fromMinimized) {
      _activatePingFocus(
          LatLng(ping.latitude, ping.longitude), ping.timestamp, resolved);
      _focusedPingSource = ping;
      _presentPingFocus(ping.timestamp);
      return;
    }

    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      // Transparent barrier so the map stays fully bright during focus mode —
      // the default Colors.black54 scrim would defeat the purpose of focus.
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.75,
        ),
        child: SingleChildScrollView(
          child: Container(
            padding: EdgeInsets.fromLTRB(
                20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ServerConfig.dynamicCoverage) const PingSectionHeading(),
                // Header with icon badge
                Row(
                  children: [
                    // Icon badge
                    _activityBadge(context, PingSymbol.flood),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ServerConfig.isAlpha ? PingSymbol.flood.label : 'TX Ping',
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          Text(
                            _formatTime(ping.timestamp),
                            style: TextStyle(
                              fontSize: 13,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                      onPressed: () => Navigator.pop(context, 'minimized'),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: 'Minimize',
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // Location chip
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.location_on,
                          size: 16,
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${ping.latitude.toStringAsFixed(5)}, ${ping.longitude.toStringAsFixed(5)}',
                          style: TextStyle(
                            fontSize: 13,
                            fontFamily: 'monospace',
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Split repeaters into direct and multi-hop
                ..._buildTxRepeaterSections(
                    context, ping, heardRepeaters, resolved, hasAmbiguous),
                if (ServerConfig.dynamicCoverage)
                  _pingCoverage(ping.latitude, ping.longitude),
              ],
            ),
          ),
        ),
      ),
    ).then((result) {
      if (!mounted) return;
      if (result == 'minimized') {
        setState(() => _focusPanelMinimized = true);
      } else {
        _dismissPingFocus();
      }
    });
  }

  List<Widget> _buildTxRepeaterSections(
    BuildContext context,
    TxPing ping,
    List<HeardRepeater> allRepeaters,
    List<_ResolvedRepeater> resolved,
    bool hasAmbiguous,
  ) {
    final directRepeaters =
        allRepeaters.where((r) => r.pathHops == null).toList();
    final multiHopRepeaters =
        allRepeaters.where((r) => r.pathHops != null).toList();

    if (directRepeaters.isEmpty && multiHopRepeaters.isEmpty) {
      return [
        Text(
          'No repeaters heard',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            letterSpacing: 0.5,
          ),
        ),
      ];
    }

    final widgets = <Widget>[];

    // --- Direct echoes section ---
    widgets.add(Text(
      directRepeaters.isEmpty
          ? 'No direct repeats heard'
          : 'Direct Repeats (${directRepeaters.length})',
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        letterSpacing: 0.5,
        fontStyle:
            directRepeaters.isEmpty ? FontStyle.italic : FontStyle.normal,
      ),
    ));

    if (hasAmbiguous) {
      widgets.add(GestureDetector(
        onTap: () => _showDuplicateRepeaterPopup(
          resolved,
          fromLatLng: (lat: ping.latitude, lon: ping.longitude),
        ),
        child: const Padding(
          padding: EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded,
                  size: 14, color: Color(0xFFF59E0B)),
              SizedBox(width: 4),
              Flexible(
                child: Text(
                  'Duplicate repeater ID — lines shown to all possible matches',
                  style: TextStyle(fontSize: 11, color: Color(0xFFF59E0B)),
                ),
              ),
              SizedBox(width: 4),
              Icon(Icons.info_outline, size: 14, color: Color(0xFFF59E0B)),
            ],
          ),
        ),
      ));
    }

    if (directRepeaters.isNotEmpty) {
      widgets.add(const SizedBox(height: 12));
      widgets.add(_buildRepeaterTable(context, ping, directRepeaters));
    }

    // --- Multi-hop echoes section ---
    if (multiHopRepeaters.isNotEmpty) {
      widgets.add(const SizedBox(height: 16));
      widgets.add(Row(
        children: [
          Icon(Icons.route, size: 14, color: PingColors.rx),
          const SizedBox(width: 6),
          Text(
            'Multi-hop Repeats (${multiHopRepeaters.length})',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ));
      widgets.add(const SizedBox(height: 12));
      widgets
          .add(_buildMultiHopRepeaterTable(context, ping, multiHopRepeaters));
    }

    return widgets;
  }

  Widget _buildRepeaterTable(
      BuildContext context, TxPing ping, List<HeardRepeater> repeaters) {
    final chipWidth = _nodeColumnWidth();
    final anyLacksLocation =
        repeaters.any((hr) => _hexIdLacksLocation(hr.repeaterId));
    final iconReserve = anyLacksLocation ? 18.0 : 0.0;
    final nodeColWidth = chipWidth + iconReserve;

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color:
                Theme.of(context).colorScheme.outline.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: nodeColWidth,
                  child: Text('Node',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ),
                Expanded(
                    child: Text('SNR',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant))),
                Expanded(
                    child: Text('RSSI',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant))),
              ],
            ),
          ),
          Divider(height: 1, color: Theme.of(context).dividerColor),
          ...repeaters.map((repeater) {
            final snrColor = repeater.snr != null
                ? PingColors.snrColor(repeater.snr!)
                : Colors.grey;
            final rssiColor = repeater.rssi != null
                ? PingColors.rssiColor(repeater.rssi!)
                : Colors.grey;
            final lacksLocation = _hexIdLacksLocation(repeater.repeaterId);

            return InkWell(
              onTap: () => RepeaterIdChip.showRepeaterPopup(
                  context, repeater.repeaterId,
                  fromLatLng: (lat: ping.latitude, lon: ping.longitude)),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: nodeColWidth,
                      child: Row(
                        children: [
                          RepeaterIdChip(
                              repeaterId: repeater.repeaterId,
                              fontSize: 13,
                              width: chipWidth),
                          if (lacksLocation)
                            Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: _noLocationIndicator(),
                            ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: _buildStatChip(
                          value: repeater.snr?.toStringAsFixed(1) ?? '-',
                          color: snrColor,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: _buildStatChip(
                          value:
                              repeater.rssi != null ? '${repeater.rssi}' : '-',
                          color: rssiColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildMultiHopRepeaterTable(
      BuildContext context, TxPing ping, List<HeardRepeater> repeaters) {
    final chipWidth = _nodeColumnWidth();
    final anyLacksLocation =
        repeaters.any((hr) => _hexIdLacksLocation(hr.repeaterId));
    final iconReserve = anyLacksLocation ? 18.0 : 0.0;
    final nodeColWidth = chipWidth + iconReserve;

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color:
                Theme.of(context).colorScheme.outline.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                SizedBox(
                  width: nodeColWidth,
                  child: Text('Node',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ),
                Expanded(
                    child: Text('SNR',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant))),
                Expanded(
                    child: Text('RSSI',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant))),
              ],
            ),
          ),
          Divider(height: 1, color: Theme.of(context).dividerColor),
          ...repeaters.map((repeater) {
            final snrColor = repeater.snr != null
                ? PingColors.snrColor(repeater.snr!)
                : Colors.grey;
            final rssiColor = repeater.rssi != null
                ? PingColors.rssiColor(repeater.rssi!)
                : Colors.grey;
            final lacksLocation = _hexIdLacksLocation(repeater.repeaterId);

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  onTap: () => RepeaterIdChip.showRepeaterPopup(
                      context, repeater.repeaterId,
                      fromLatLng: (lat: ping.latitude, lon: ping.longitude)),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      children: [
                        SizedBox(
                          width: nodeColWidth,
                          child: Row(
                            children: [
                              RepeaterIdChip(
                                  repeaterId: repeater.repeaterId,
                                  fontSize: 13,
                                  width: chipWidth),
                              if (lacksLocation)
                                Padding(
                                  padding: const EdgeInsets.only(left: 4),
                                  child: _noLocationIndicator(),
                                ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: Center(
                            child: _buildStatChip(
                              value: repeater.snr?.toStringAsFixed(1) ?? '-',
                              color: snrColor,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Center(
                            child: _buildStatChip(
                              value: repeater.rssi != null
                                  ? '${repeater.rssi}'
                                  : '-',
                              color: rssiColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (repeater.pathHops != null && repeater.pathHops!.isNotEmpty)
                  Padding(
                    padding:
                        const EdgeInsets.only(left: 12, right: 12, bottom: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Icon(Icons.route,
                              size: 12,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: RxPathChain(
                              hops: repeater.pathHops!, fontSize: 11),
                        ),
                      ],
                    ),
                  ),
              ],
            );
          }),
        ],
      ),
    );
  }

  /// Show RX ping details popup
  void _showRxPingDetails(RxPing ping, {bool fromMinimized = false}) {
    final snrColor = PingColors.snrColor(ping.snr);
    final rssiColor = PingColors.rssiColor(ping.rssi);

    // Activate focus mode for the RX ping's repeater
    final resolved = _resolveRepeatersByHexIds(
      [ping.repeaterId],
      snrValues: [ping.snr],
    );

    // Outside the preview, default to the pill. The full sheet opens only
    // on expand (fromMinimized: true). Set _focusedPingSource AFTER
    // _activatePingFocus (its missed branch dismisses a prior ping, clearing the
    // source). RX is always a reception, so it always has located repeater data.
    if (!fromMinimized) {
      _activatePingFocus(
          LatLng(ping.latitude, ping.longitude), ping.timestamp, resolved);
      _focusedPingSource = ping;
      _presentPingFocus(ping.timestamp);
      return;
    }

    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: ServerConfig.dynamicCoverage,
      // Transparent barrier so the map stays fully bright during focus mode —
      // the default Colors.black54 scrim would defeat the purpose of focus.
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => _scrollPingDetails(context, Container(
        padding: EdgeInsets.fromLTRB(
            20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ServerConfig.dynamicCoverage) const PingSectionHeading(),
            // Header with icon badge
            Row(
              children: [
                // Icon badge
                _activityBadge(context, PingSymbol.received),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        ServerConfig.isAlpha ? PingSymbol.received.label : 'RX Ping',
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      Text(
                        _formatTime(ping.timestamp),
                        style: TextStyle(
                          fontSize: 13,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                  onPressed: () => Navigator.pop(context, 'minimized'),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  tooltip: 'Minimize',
                ),
                const SizedBox(width: 4),
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => Navigator.pop(context),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            const SizedBox(height: 20),

            // Location chip
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                    color: Theme.of(context)
                        .colorScheme
                        .outline
                        .withValues(alpha: 0.5)),
              ),
              child: Row(
                children: [
                  Icon(Icons.location_on,
                      size: 16,
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${ping.latitude.toStringAsFixed(5)}, ${ping.longitude.toStringAsFixed(5)}',
                      style: TextStyle(
                        fontSize: 13,
                        fontFamily: 'monospace',
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Repeater info section
            Text(
              'Repeater',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                letterSpacing: 0.5,
              ),
            ),
            const SizedBox(height: 12),

            // Repeater table (single row). When the repeater has no GPS on
            // file, surface a small grey location_off icon next to the chip
            // so the user knows the focus map deliberately skipped it.
            Builder(builder: (context) {
              final chipWidth = _nodeColumnWidth();
              final lacksLocation = _hexIdLacksLocation(ping.repeaterId);
              final iconReserve = lacksLocation ? 18.0 : 0.0;
              final nodeColWidth = chipWidth + iconReserve;
              return Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.5)),
                ),
                child: Column(
                  children: [
                    // Header row
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      child: Row(
                        children: [
                          SizedBox(
                            width: nodeColWidth,
                            child: Text(
                              'Node',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              'SNR',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              'RSSI',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: Theme.of(context).dividerColor),
                    // Data row
                    InkWell(
                      onTap: () => RepeaterIdChip.showRepeaterPopup(
                          context, ping.repeaterId, fromLatLng: (
                        lat: ping.latitude,
                        lon: ping.longitude
                      )),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        child: Row(
                          children: [
                            // Repeater ID + optional no-location icon, pinned
                            // to the node column width so SNR/RSSI stay aligned.
                            SizedBox(
                              width: nodeColWidth,
                              child: Row(
                                children: [
                                  RepeaterIdChip(
                                      repeaterId: ping.repeaterId,
                                      fontSize: 13,
                                      width: chipWidth),
                                  if (lacksLocation)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 4),
                                      child: _noLocationIndicator(),
                                    ),
                                ],
                              ),
                            ),
                            // SNR
                            Expanded(
                              child: Center(
                                child: _buildStatChip(
                                  value: ping.snr.toStringAsFixed(1),
                                  color: snrColor,
                                ),
                              ),
                            ),
                            // RSSI
                            Expanded(
                              child: Center(
                                child: _buildStatChip(
                                  value: '${ping.rssi}',
                                  color: rssiColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),

            // Path section (origin → ... → us). Skipped when the path is
            // unavailable, e.g. RxPings reloaded from Hive (transient field).
            if (ping.pathHops.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                'Path',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  letterSpacing: 0.5,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.5)),
                ),
                child: RxPathChain(
                  hops: ping.pathHops,
                  fromLatLng: (lat: ping.latitude, lon: ping.longitude),
                  fontSize: 13,
                ),
              ),
            ],
            if (ServerConfig.dynamicCoverage)
              _pingCoverage(ping.latitude, ping.longitude),
          ],
        ),
      )),
    ).then((result) {
      if (!mounted) return;
      if (result == 'minimized') {
        setState(() => _focusPanelMinimized = true);
      } else {
        _dismissPingFocus();
      }
    });
  }

  /// Show DISC ping details popup
  void _showDiscPingDetails(DiscLogEntry entry, {bool fromMinimized = false}) {
    // Outside the preview, default to the pill. The full sheet opens only
    // on expand (fromMinimized: true). _activatePingFocus engages focus for
    // located nodes or clears any prior focus / community view (empty list when
    // nothing was discovered); set _focusedPingSource AFTER it (its missed branch
    // dismisses a prior ping, which would otherwise clear the source).
    if (!fromMinimized) {
      final resolved = entry.discoveredNodes.isNotEmpty
          ? _resolveRepeatersByHexIds(
              entry.discoveredNodes.map((n) => n.repeaterId).toList(),
              fullHexIds:
                  entry.discoveredNodes.map((n) => n.pubkeyHex).toList(),
              snrValues: entry.discoveredNodes
                  .map((n) => n.localSnr as double?)
                  .toList(),
            )
          : const <_ResolvedRepeater>[];
      _activatePingFocus(
          LatLng(entry.latitude, entry.longitude), entry.timestamp, resolved);
      _focusedPingSource = entry;
      _presentPingFocus(entry.timestamp);
      return;
    }

    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      // Transparent barrier so the map stays fully bright during focus mode —
      // the default Colors.black54 scrim would defeat the purpose of focus.
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.75,
        ),
        child: SingleChildScrollView(
          child: Container(
            padding: EdgeInsets.fromLTRB(
                20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ServerConfig.dynamicCoverage) const PingSectionHeading(),
                // Header with icon badge
                Row(
                  children: [
                    // Icon badge
                    _activityBadge(context, PingSymbol.discovery),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ServerConfig.isAlpha ? PingSymbol.discovery.label : 'Disc Request',
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          Text(
                            _formatTime(entry.timestamp),
                            style: TextStyle(
                              fontSize: 13,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                      onPressed: () => Navigator.pop(context, 'minimized'),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      tooltip: 'Minimize',
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // Location chip
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.location_on,
                          size: 16,
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${entry.latitude.toStringAsFixed(5)}, ${entry.longitude.toStringAsFixed(5)}',
                          style: TextStyle(
                            fontSize: 13,
                            fontFamily: 'monospace',
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Discovered nodes section header
                Text(
                  entry.discoveredNodes.isEmpty
                      ? 'No nodes discovered'
                      : 'Discovered Nodes (${entry.discoveredNodes.length})',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    letterSpacing: 0.5,
                  ),
                ),

                if (entry.discoveredNodes.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  // Table with headers — reserve a sliver of node-column
                  // width for the inline `location_off` indicator when any
                  // discovered node has no GPS on file, so the RX/RSSI/TX
                  // columns stay aligned row-to-row.
                  Builder(builder: (context) {
                    // History stores the local signal only. The adapter's zero
                    // for remote SNR is not an observation.
                    final missingRemoteSnr = ServerConfig.isAlpha &&
                        context.read<AppStateProvider>().viewingHistorySession;
                    final anyLacksLocation = entry.discoveredNodes
                        .any((n) => _hexIdLacksLocation(n.repeaterId));
                    final nodeExtra = 20.0 + (anyLacksLocation ? 18.0 : 0.0);
                    // Alpha Discovery IDs always display six digits, even on legacy radios.
                    final nodeWidth = ServerConfig.isAlpha
                        ? 88.0 + nodeExtra
                        : _nodeColumnWidth(extraPadding: nodeExtra);
                    return Container(
                      decoration: BoxDecoration(
                        color:
                            Theme.of(context).colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withValues(alpha: 0.5)),
                      ),
                      child: Column(
                        children: [
                          // Header row
                          Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 10),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: nodeWidth,
                                  child: Text(
                                    'Node',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'RX SNR',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'RX RSSI',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'TX SNR',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Divider(
                              height: 1, color: Theme.of(context).dividerColor),
                          // Data rows
                          ...entry.discoveredNodes.map((node) {
                            final rxSnrColor =
                                PingColors.snrColor(node.localSnr);
                            final rssiColor =
                                PingColors.rssiColor(node.localRssi);
                            final txSnrColor =
                                PingColors.snrColor(node.remoteSnr.toDouble());
                            final lacksLocation =
                                _hexIdLacksLocation(node.repeaterId);

                            return InkWell(
                              onTap: () => RepeaterIdChip.showRepeaterPopup(
                                  context, node.repeaterId,
                                  fullHexId: node.pubkeyHex,
                                  fromLatLng: (
                                    lat: entry.latitude,
                                    lon: entry.longitude
                                  )),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                child: Row(
                                  children: [
                                    // Node ID with type (+ optional no-loc icon)
                                    SizedBox(
                                      width: nodeWidth,
                                      child: Row(
                                        children: [
                                          RepeaterIdChip(
                                              repeaterId: node.repeaterId,
                                              fontSize: 13),
                                          Text(
                                            node.nodeTypeLabel,
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w500,
                                              color: PingSymbol.discovery.accent(context),
                                            ),
                                          ),
                                          if (lacksLocation)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                  left: 4),
                                              child: _noLocationIndicator(),
                                            ),
                                        ],
                                      ),
                                    ),
                                    // RX SNR
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value:
                                              node.localSnr.toStringAsFixed(1),
                                          color: rxSnrColor,
                                        ),
                                      ),
                                    ),
                                    // RSSI
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value: '${node.localRssi}',
                                          color: rssiColor,
                                        ),
                                      ),
                                    ),
                                    // TX SNR
                                    Expanded(
                                      child: Center(
                                        child: _buildStatChip(
                                          value: missingRemoteSnr
                                              ? '-'
                                              : node.remoteSnr.toStringAsFixed(1),
                                          color: txSnrColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],
                      ),
                    );
                  }),
                ],
                if (ServerConfig.dynamicCoverage)
                  _pingCoverage(entry.latitude, entry.longitude),
              ],
            ),
          ),
        ),
      ),
    ).then((result) {
      if (!mounted) return;
      if (result == 'minimized') {
        setState(() => _focusPanelMinimized = true);
      } else {
        _dismissPingFocus();
      }
    });
  }

  /// Show repeater details. Opens minimized as a stats pill by default; tapping
  /// the pill re-enters with [expand] true to show the full detail sheet, and
  /// the sheet's minimize re-enters with [expand] false. [cachedStats] carries
  /// the lazily-fetched stats across those toggles so they aren't re-fetched.
  void _showRepeaterDetails(Repeater repeater,
      {bool isDuplicate = false,
      bool isolate = true,
      bool expand = false,
      String? contactPreset,
      Future<RepeaterStats?>? cachedStats}) {
    // Focus this repeater: hide every OTHER repeater while its detail sheet/pill
    // is open (web setSoloCircle parity) and track it as the active selection
    // (Feature B draw guard + teardown). Claim it as the active view BEFORE
    // tearing down any prior view, so the shared focus camera isn't restored
    // mid-switch (it stays engaged and re-fits to this repeater below). Restored
    // by _clearRepeaterIsolation on sheet/pill close or empty-map tap.
    final wasCell = _cellPopupActive;
    final prevRepeater = _isolatedRepeaterId;
    final repeaterIdentity = _repeaterIdentity(repeater);
    if (isolate) _isolatedRepeaterId = repeaterIdentity;
    _clearMinimizedInfoPopup(); // drop the prior pill widget only
    if (wasCell) {
      // Switching from a tile view: tear down its footprint/dim/fade/lines.
      _clearCellHighlight();
    } else if (prevRepeater != null && prevRepeater != repeaterIdentity) {
      // Switching repeater->repeater: tear down the old cells/lines/dim WITHOUT
      // clearing the (now new) _isolatedRepeaterId via _clearRepeaterIsolation.
      _clearCoverageLines();
      _clearCoverageCells();
      _restoreCoverageBackdropForRepeater();
    }
    // Drop any lingering Feature A fade so it doesn't reappear when this
    // repeater's isolation is later cleared.
    _restoreFadedRepeaters();
    // Switching from a minimized ping focus: tear it down so its pill doesn't
    // linger and overlap this repeater view's pill at the shared bottom slot
    // (symmetric to _enterPingFocus). When isolating, the repeater view is
    // already claimed (_isolatedRepeaterId set above), so this dismiss's
    // _exitFocusCameraIfDone no-ops and the shared focus camera stays engaged.
    _dismissPingFocus();
    if (isolate) {
      _enterFocusCamera(); // save the pre-focus snapshot once; north-up, stop follow
      _syncRepeaterSymbols(context.read<AppStateProvider>());
    }

    // Determine icon badge color based on primary status
    final iconColor = _getRepeaterMarkerColor(repeater, isDuplicate);

    // Determine status label and color (web labels, generateRepeaterPopup).
    // The label is a row inside the details card, where every row is already
    // about this repeater, so it drops the redundant noun the web chip carried
    // ('New Repeater' -> 'New') and reads as a fact like the rows around it.
    // The duplicate case says it once: it used to draw a 'Duplicate' chip and
    // an 'Ambiguous' chip side by side, both in the same colour.
    String statusLabel;
    Color statusColor;
    if (isDuplicate) {
      statusLabel = 'Ambiguous ID';
      statusColor = _repeaterDuplicateColor;
    } else if (repeater.enabled == 0) {
      statusLabel = 'Disabled';
      statusColor = _repeaterDeadColor;
    } else if (repeater.isNew) {
      statusLabel = 'New';
      statusColor = _repeaterNewColor;
    } else if (repeater.isBackbone) {
      // The server's verdict, never worked out here: it ranks a whole region's
      // repeaters by their share of its traffic, which this app never sees.
      // The share rides along on the label when the server sent one.
      statusLabel = 'Backbone${_backboneShareSuffix(repeater)}';
      statusColor = _repeaterBackboneColor;
    } else if (repeater.isActive) {
      statusLabel = 'Online';
      statusColor = _repeaterMarkerColor;
    } else {
      statusLabel = 'Stale';
      statusColor = _repeaterDeadColor;
    }

    // Lazily fetch this repeater's coverage points for the BIDIR/TX/RX/DISC/DEAD
    // totals + max range, then aggregate client-side (renderRepeaterChart parity).
    final appState = context.read<AppStateProvider>();
    final lookup = RepeaterLookup.fromRepeaters(appState.repeaters);
    final isImperial = appState.preferences.isImperial;
    final cvd = appState.preferences.colorVisionType;
    final gridSize = appState.preferences.coverageGridSize;
    final Future<RepeaterStats?> statsFuture = cachedStats ??
        appState
            .fetchRepeaterCoveragePoints(
                prefix: repeaterIdentity.substring(
                    0, math.min(40, repeaterIdentity.length)))
            .then<RepeaterStats?>((pts) {
          // null means the points could not be fetched at all. Keep it null so
          // the sheet can say so, rather than aggregating an empty list into a
          // zeroed RepeaterStats that reads as "this repeater heard nothing"
          // (MeshMapper_Server#109). An EMPTY list still aggregates normally:
          // that is a real answer.
          if (pts == null) {
            debugWarn('[COVERAGE] repeater ${repeater.id} coverage '
                'unavailable, not rendering it as zero coverage');
            return null;
          }
          final res =
              RepeaterStats.fromCoverageWithPoints(pts, repeater, lookup);
          // Feature B: draw this repeater's coverage cells + status-coloured
          // connection lines (web `drawRepeaterCoverageFromCache` parity). Only
          // on the first fetch (cachedStats == null reaches here), and only if
          // this repeater is still the isolated selection — guards a fast
          // repeater switch during the network fetch — and has a known location.
          if (mounted &&
              _isolatedRepeaterId == repeaterIdentity &&
              repeater.hasLocation) {
            _drawRepeaterCoverage(repeater, res.matched, cvd, gridSize)
                .then((cells) {
              if (!mounted || _isolatedRepeaterId != repeaterIdentity) return;
              // Match ping focus: frame the repeater + its whole coverage
              // footprint (no-op when it heard nothing — single point).
              _fitCameraToPoints([
                LatLng(repeater.lat, repeater.lon),
                for (final c in cells) LatLng(c.centerLat, c.centerLon),
              ]);
            });
          }
          return res.stats;
        }).catchError((Object e) {
          debugWarn('[COVERAGE] repeater stats failed: $e');
          return null;
        });

    final fingerprintShort = repeater.displayHexId();
    final clock = repeaterClock(repeater.timeOffset, repeater.clockMeasuredAt);

    // Open minimized by default — a compact stats pill; tap it to expand to the
    // full detail sheet. Isolation (others hidden) persists across pill<->sheet.
    if (!expand) {
      _setMinimizedInfoPopup(_MinimizedInfoPopup(
        title: _repeaterPillTitle(repeater, statusColor),
        statsBuilder: (ctx) =>
            _repeaterPillStats(ctx, repeater, statsFuture, clock, isImperial),
        onReshow: () {
          _clearMinimizedInfoPopup();
          _showRepeaterDetails(repeater,
              isDuplicate: isDuplicate,
              isolate: false,
              expand: true,
              cachedStats: statsFuture);
        },
        onClose: () {
          _clearMinimizedInfoPopup();
          _clearRepeaterIsolation();
        },
      ));
      return;
    }

    bool? connectivityExpanded;
    final expandedPeers = <(String, String)>{};
    CoverageRefreshContext? evaluated;
    CoverageGraph? evaluatedGraph;
    Future<CoverageJson?>? evaluation;
    showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      // Scroll-controlled so the sheet can grow to its whole content (the
      // default sheet caps at ~9/16 of the screen and cut the card off);
      // the constraint keeps a sliver of map visible above it.
      isScrollControlled: true,
      constraints:
          BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.92),
      // Transparent barrier so the map stays bright (like focus mode).
      barrierColor: Colors.transparent,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => Container(
        padding: EdgeInsets.fromLTRB(
            20, 24, 20, 32 + MediaQuery.of(context).viewPadding.bottom),
        // Still scrollable for the rare card taller than the 92% cap.
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header: the repeater's own map chip, then its name. The chip is
              // drawn by the map's painter at a larger size, so this header and
              // the marker the user just tapped are the same object. It used to
              // be a white-bordered pill filled solid with the state colour,
              // which is the treatment the marker redesign deliberately moved
              // away from, so the two no longer matched.
              Row(
                children: [
                  MapRepeaterChip(
                    hex: repeater.displayHexId(),
                    accent: iconColor,
                    bodyRadius: RepeaterMarkerStyle.chipCornerRadius,
                    isNew: repeater.isNew,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      repeater.name,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                    onPressed: () => Navigator.pop(context, 'minimized'),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    tooltip: 'Minimize',
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => Navigator.pop(context),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              // Manage: opens the admin sheet for this repeater. Disabled with
              // the reason when the key is short or the app cannot manage now.
              // Beside it, for a repeater with a full key, the Nickname button
              // (the nickname itself once one is set). A repeater without one
              // can take no nickname, so Manage keeps the full width and its
              // "Full key unknown" covers both. The reason spans the whole
              // row: under a half-width Manage it wrapped to two lines beside
              // empty space.
              Builder(builder: (context) {
                final block = appState.repeaterAdminBlockReason;
                final hasKey = isFullPublicKey(repeater.hexId);
                final hint = !hasKey ? 'Full key unknown' : block;
                final manage = FilledButton.tonalIcon(
                  style: ServerConfig.isAlpha ? FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4)) : null,
                  icon:
                      const Icon(Icons.admin_panel_settings_outlined, size: 18),
                  label: const Text(ServerConfig.isAlpha ? 'Admin' : 'Manage'),
                  onPressed: hint == null
                      ? () {
                          Navigator.pop(context);
                          showRepeaterAdminSheet(this.context,
                              RepeaterTarget.fromRepeater(repeater));
                        }
                      : null,
                );
                return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (hasKey)
                        Row(
                          children: [
                            if (ServerConfig.isAlpha && !appState.autoPingEnabled &&
                                appState.isConnected && !appState.isRepeaterAdminActive) ...[
                              Expanded(child: FilledButton.tonal(
                                style: FilledButton.styleFrom(padding: EdgeInsets.zero),
                                onPressed: () {
                                  Navigator.pop(context);
                                  showDrivePicker(this.context, initial: repeater);
                                },
                                child: const Text('Trace'))),
                              const SizedBox(width: 8),
                            ],
                            Expanded(child: manage),
                            const SizedBox(width: 8),
                            Expanded(
                                child: _nicknameButton(appState, repeater)),
                          ],
                        )
                      else
                        manage,
                      if (hint != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(hint,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                        ),
                    ]);
              }),
              const SizedBox(height: 14),

              // Details card. Its contents scroll inside a fixed cap rather
              // than growing the whole sheet: a repeater carrying the full set
              // of admin-entered site details pushed the sheet from about 58%
              // of the screen to 81%, which buried the map and scrolled the
              // close button away with everything else. Capping here keeps the
              // header, the Manage button and the totals row on screen at all
              // times, and a card shorter than the cap is untouched, which is
              // most of them.
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.5)),
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height *
                          _repeaterCardMaxHeightFraction),
                  child: Scrollbar(
                    child: SingleChildScrollView(
                      child: Column(
                        children: [
                          // Status. This used to be a chip floating on its own row
                          // between the Manage button and this card, the only
                          // left-aligned element in a column of full-width blocks.
                          // It is a fact about the repeater like every other row
                          // here, so it reads as one, tinted by the status colour
                          // the way the clock-skew row below is. The tower icon
                          // matches the minimized pill's status tower.
                          _repRow(
                            context,
                            Icons.cell_tower,
                            Text(
                              'Status: $statusLabel',
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            color: statusColor,
                          ),
                          if (ServerConfig.dynamicCoverage &&
                              isRepeaterKey(repeaterIdentity))
                            ValueListenableBuilder(
                              valueListenable: _coverageView,
                              builder: (_, current, child) {
                                if (current == null) return const SizedBox.shrink();
                                if (current.view != evaluated ||
                                    current.graph != evaluatedGraph) {
                                  evaluated = current.view;
                                  evaluatedGraph = current.graph;
                                  evaluation = appState.fetchOverlayDetails({
                                    'request': 'dynamic_repeater',
                                    'hex_id': repeaterIdentity,
                                  });
                                }
                                return FutureBuilder<CoverageJson?>(
                                  future: evaluation,
                                  builder: (_, snap) {
                                    if (snap.connectionState != ConnectionState.done ||
                                        !snap.hasData) {
                                      return const SizedBox.shrink();
                                    }
                                    return RepeaterCoveragePanel(
                                      data: snap.data!,
                                      contactPreset: contactPreset,
                                      expanded: connectivityExpanded,
                                      expandedPeers: expandedPeers,
                                      onExpanded: (open) => connectivityExpanded = open,
                                    );
                                  },
                                );
                              },
                            ),
                          // Location
                          _repRow(
                            context,
                            Icons.location_on,
                            Text(
                              '${repeater.lat.toStringAsFixed(5)}, ${repeater.lon.toStringAsFixed(5)}',
                              style: const TextStyle(
                                  fontSize: 13, fontFamily: 'monospace'),
                            ),
                          ),
                          // Fingerprint (id / hex)
                          _repRow(
                            context,
                            Icons.fingerprint,
                            Text(
                              fingerprintShort,
                              style: const TextStyle(
                                  fontSize: 13,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600),
                            ),
                          ),
                          // Hop bytes
                          _repRow(
                            context,
                            Icons.swap_horiz,
                            Text(
                              formatRepeaterHopBytes(repeater),
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                          if (repeater.heardAt > 0)
                            _repRow(
                              context,
                              Icons.schedule,
                              Text(
                                  'Last Heard: ${formatDateWithAgo(repeater.heardAt)}',
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          if (repeater.lastActivity != null) ...[
                            _repRow(
                              context,
                              Icons.campaign_outlined,
                              Text(
                                  'Last Advert: ${repeater.lastHeard > 0 ? formatDateWithAgo(repeater.lastHeard) : "N/A"}',
                                  style: const TextStyle(fontSize: 13)),
                            ),
                            _repRow(
                              context,
                              Icons.radar,
                              Text(
                                  'Last Discovery: ${repeater.lastDiscovery != null ? formatDateWithAgo(repeater.lastDiscovery!) : "N/A"}',
                                  style: const TextStyle(fontSize: 13)),
                            ),
                            _repRow(
                              context,
                              Icons.explore_outlined,
                              Text(
                                  'Discovered via: ${repeater.discoveredVia == "wardriver" ? "Wardriver" : repeater.discoveredVia == "share" ? "Companion share" : "Observer"}',
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          ],
                          _repRow(
                            context,
                            clock.skew == null
                                ? Icons.schedule
                                : Icons.warning_amber_rounded,
                            Text(clock.details,
                                style: const TextStyle(fontSize: 13)),
                            color:
                                clock.skew == null ? null : Colors.red.shade400,
                          ),
                          // First heard
                          if (repeater.createdAt != null)
                            _repRow(
                              context,
                              Icons.event,
                              Text(
                                  'First Heard: ${formatDateWithAgo(repeater.createdAt)}',
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          // Max range (lazy)
                          FutureBuilder<RepeaterStats?>(
                            future: statsFuture,
                            builder: (context, snap) {
                              final loading =
                                  snap.connectionState != ConnectionState.done;
                              final stats = snap.data;
                              // Three states: still loading, could not load, and
                              // loaded (where a null range means nothing was heard).
                              final String range;
                              if (loading) {
                                range = '…';
                              } else if (stats == null) {
                                range = 'Unavailable';
                              } else if (stats.maxRangeMeters != null) {
                                range = formatCoverageDistance(
                                    stats.maxRangeMeters!,
                                    isImperial: isImperial);
                              } else {
                                range = 'N/A';
                              }
                              return _repRow(
                                context,
                                Icons.open_in_full,
                                Text('Max Range: $range',
                                    style: const TextStyle(fontSize: 13)),
                              );
                            },
                          ),
                          // The site details an administrator filled in. Each row is
                          // absent unless the server sent that field, which is the
                          // usual case: only a few dozen repeaters in a zone carry
                          // any of them, and an older server sends none.
                          if (repeater.hardware != null)
                            _repRow(
                              context,
                              Icons.memory,
                              Text(repeater.hardware!,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          if (_antennaLine(repeater, isImperial) != null)
                            _repRow(
                              context,
                              Icons.settings_input_antenna,
                              Text(_antennaLine(repeater, isImperial)!,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          if (_powerLine(repeater) != null)
                            _repRow(
                              context,
                              Icons.bolt,
                              Text(_powerLine(repeater)!,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          if (repeater.displayPreset != null)
                            _repRow(
                              context,
                              Icons.radio,
                              Text(repeater.displayPreset!,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                          // The scopes the server has confirmed for this repeater.
                          // A successful check can also return an empty list.
                          if (repeater.scopeChips.isNotEmpty ||
                              RepeaterScopeChips.hasCheck(
                                  repeater.scopesCheckedAt))
                            _repRow(
                              context,
                              Icons.sell_outlined,
                              RepeaterScopeChips(
                                chips: repeater.scopeChips,
                                checkedAt: repeater.scopesCheckedAt,
                              ),
                            ),
                          // Administrators (repeater administrators feature)
                          _repRow(
                            context,
                            Icons.admin_panel_settings_outlined,
                            Text(
                              appState.isRepeaterClaimed(repeater.hexId)
                                  ? 'You administer this repeater'
                                      '${repeater.admins.isNotEmpty ? ' (${repeater.admins.join(', ')})' : ''}'
                                  : repeater.admins.isEmpty
                                      ? 'No administrators listed'
                                      : 'Administrators: ${repeater.admins.join(', ')}',
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                          // The administrator's own description of the site. Last in
                          // the card because it is the only row that runs to a
                          // paragraph; the server caps it, so it is not truncated.
                          if (repeater.siteNotes != null)
                            _repRow(
                              context,
                              Icons.notes,
                              Text(repeater.siteNotes!,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              // A repeater's neighbours are shown only in the Manage sheet, at
              // the moment they are fetched off the radio for upload. This
              // sheet used to echo the server's own `proven_neighbours` back
              // here as well, which was both unwanted and dead: the parser
              // read `hex`/`prefix` and the server has always sent `key`, so
              // every row failed to parse and the section never rendered.
              // BIDIR/TX/RX/DISC/DEAD totals (lazy — filled after the fetch)
              FutureBuilder<RepeaterStats?>(
                future: statsFuture,
                builder: (context, snap) {
                  final loading = snap.connectionState != ConnectionState.done;
                  final stats = snap.data;
                  // Done with no stats means the fetch could not be answered.
                  // Never fall through to the zero row here: that is the bug.
                  if (!loading && stats == null) {
                    // With no zone (Offline Mode, or not connected) there is
                    // nothing to retry against: fetchRepeaterCoveragePoints
                    // answers null without making a request, so a Retry button
                    // would just loop on the same answer. Say why instead.
                    final hasZone =
                        (appState.coverageHostCode ?? '').isNotEmpty;
                    // Pop with our own token: the result handler treats every
                    // other value, a bare pop included, as a real close and
                    // tears the selection down.
                    return _coverageUnavailableRow(
                      context,
                      onRetry: hasZone
                          ? () => Navigator.of(context).pop('retry')
                          : null,
                      message: hasZone
                          ? "Couldn't load coverage"
                          : 'Connect to load coverage',
                    );
                  }
                  String v(int? n) => loading ? '…' : '${n ?? 0}';
                  final nothingRecorded = !loading && stats!.totalMatched == 0;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (appState.overlayGraph != null) ...[
                        const Text('Recorded observations',
                            style: TextStyle(fontWeight: FontWeight.w600)),
                        const SizedBox(height: 8),
                        Wrap(spacing: 16, runSpacing: 8, children: [
                          for (final entry in {
                            'BIDIR': stats?.bidir,
                            'TX': stats?.tx,
                            'RX': stats?.rx,
                            'DISC': stats?.disc,
                            'DEAD': stats?.dead,
                          }.entries)
                            Text('${observationLabels[entry.key]} · ${v(entry.value)}'),
                        ]),
                      ] else Row(
                        children: [
                          _repeaterStatCell(context, 'BIDIR', v(stats?.bidir),
                              const Color(0xFF1E7E34)),
                          _repeaterStatCell(context, 'TX', v(stats?.tx),
                              const Color(0xFFFD7E14)),
                          _repeaterStatCell(context, 'RX', v(stats?.rx),
                              const Color(0xFF6F42C1)),
                          _repeaterStatCell(context, 'DISC', v(stats?.disc),
                              const Color(0xFF17A2B8)),
                          _repeaterStatCell(context, 'DEAD', v(stats?.dead),
                              const Color(0xFF6C757D)),
                        ],
                      ),
                      if (ServerConfig.isAlpha && repeater.hasLocation &&
                          _isolatedRepeaterId == repeaterIdentity &&
                          !loading && !nothingRecorded)
                        Selector<AppStateProvider, bool>(
                          selector: (_, app) => app.preferences.showRepeaterCoverageLines,
                          builder: (_, show, __) => SwitchListTile(
                            title: const Text('Show Coverage Lines'),
                            value: show,
                            onChanged: appState.setShowRepeaterCoverageLines,
                          ),
                        ),
                      if (nothingRecorded) ...[
                        const SizedBox(height: 10),
                        Text(
                          'No coverage recorded yet',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    ).then((result) {
      if (!mounted) return;
      if (result == 'retry') {
        // Re-open expanded with NO cachedStats, which re-runs the fetch. The
        // selection stays isolated throughout, same as the minimize path.
        debugLog('[COVERAGE] retrying coverage fetch for ${repeater.id}');
        _showRepeaterDetails(repeater,
            isDuplicate: isDuplicate, isolate: false, expand: true);
      } else if (result == 'minimized') {
        // Collapse back to the stats pill. The selection (and its coverage
        // cells/lines + tile dim) persists throughout pill<->sheet; it's torn
        // down only on a real close. Reuse the already-fetched stats so the pill
        // doesn't re-fetch (and doesn't redraw the coverage).
        _showRepeaterDetails(repeater,
            isDuplicate: isDuplicate,
            isolate: false,
            expand: false,
            cachedStats: statsFuture);
      } else {
        // Dismissed for real (X / swipe / barrier tap): clear the coverage
        // cells/lines and restore the dimmed coverage tiles.
        _clearRepeaterIsolation();
      }
    });
  }

  /// One labelled icon row in the repeater detail card. A null [icon] leaves the
  /// icon gutter blank (used to indent the clock-skew magnitude under its warning).
  Widget _repRow(BuildContext context, IconData? icon, Widget child,
      {Color? color}) {
    final iconColor = color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    final textColor = color ?? Theme.of(context).colorScheme.onSurface;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 20,
            child: icon == null ? null : Icon(icon, size: 16, color: iconColor),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: DefaultTextStyle.merge(
              style: TextStyle(fontSize: 13, color: textColor),
              child: child,
            ),
          ),
        ],
      ),
    );
  }

  /// One cell of the repeater's BIDIR/TX/RX/DISC/DEAD totals row.
  /// Shown in place of the BIDIR/TX/RX/DISC/DEAD row when the coverage fetch
  /// could not be answered at all. Distinct from a repeater that was looked up
  /// successfully and simply has no coverage, which keeps the zero row plus a
  /// "no coverage recorded yet" caption (MeshMapper_Server#109).
  ///
  /// [onRetry] re-enters the sheet with no cached future. The stats future is
  /// cached per selection and handed to both the pill and the sheet, so
  /// toggling between them would otherwise just re-render the same failure.
  /// A null [onRetry] means there is nothing to retry against, so the row
  /// states the reason rather than offering a button that cannot work.
  Widget _coverageUnavailableRow(
    BuildContext context, {
    required VoidCallback? onRetry,
    required String message,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.cloud_off, size: 16, color: scheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            message,
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
        ),
        if (onRetry != null) ...[
          const SizedBox(width: 8),
          TextButton(
            onPressed: onRetry,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('Retry'),
          ),
        ],
      ],
    );
  }

  Widget _repeaterStatCell(
      BuildContext context, String label, String value, Color color) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value,
              style: TextStyle(
                  fontSize: 18, fontWeight: FontWeight.bold, color: color)),
          const SizedBox(height: 2),
          Text(label,
              style: TextStyle(
                  fontSize: 10,
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  /// Build a status chip matching the status bar theme
  /// Same styling as StatusBar._buildStatChip()
  Widget _buildStatChip({
    required String value,
    required Color color,
  }) {
    if (ServerConfig.isAlpha) return ActivitySignalChip(value, color);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        value,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: color,
          fontFamily: 'monospace',
        ),
      ),
    );
  }

  String _formatTime(DateTime time) {
    if (ServerConfig.isAlpha) return formatActivityTime(time);
    return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';
  }
}

/// Shared by the map image registry and the offline GPS settings sample.
const gpsMarkerPainters = <String, CustomPainter Function(GpsMarkerColors)>{
  'arrow': _ArrowPainter.new,
  'car': _CarMarkerPainter.new,
  'bike': _BikeMarkerPainter.new,
  'boat': _BoatMarkerPainter.new,
  'walk': _WalkMarkerPainter.new,
  'dog': _DogMarkerPainter.new,
  'chomper': _ChomperMarkerPainter.new,
};

/// Paints a crisp directional arrow pointing up
class _ArrowPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _ArrowPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    // Contrasting outline/shadow for visibility
    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.fill;

    final outlinePath = ui.Path()
      ..moveTo(center.dx, center.dy - 11) // Top point
      ..lineTo(center.dx + 8, center.dy + 9) // Bottom right
      ..lineTo(center.dx, center.dy + 4) // Bottom center notch
      ..lineTo(center.dx - 8, center.dy + 9) // Bottom left
      ..close();

    canvas.drawPath(outlinePath, outlinePaint);

    // Coloured arrow on top
    final arrowPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    final arrowPath = ui.Path()
      ..moveTo(center.dx, center.dy - 9) // Top point
      ..lineTo(center.dx + 6, center.dy + 7) // Bottom right
      ..lineTo(center.dx, center.dy + 3) // Bottom center notch
      ..lineTo(center.dx - 6, center.dy + 7) // Bottom left
      ..close();

    canvas.drawPath(arrowPath, arrowPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a car silhouette for GPS position marker
class _CarMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _CarMarkerPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    // Contrasting outline
    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.fill;

    // Car body outline (rounded rect, slightly larger)
    final outlineRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy), width: 14, height: 20),
      const Radius.circular(4),
    );
    canvas.drawRRect(outlineRect, outlinePaint);

    // Car body
    final bodyPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    final bodyRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy), width: 11, height: 17),
      const Radius.circular(3),
    );
    canvas.drawRRect(bodyRect, bodyPaint);

    // Windshield (darker rectangle near top)
    final windshieldPaint = Paint()
      ..color = colors.shade
      ..style = PaintingStyle.fill;
    final windshieldRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy - 3), width: 7, height: 4),
      const Radius.circular(1),
    );
    canvas.drawRRect(windshieldRect, windshieldPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a bicycle silhouette for GPS position marker
class _BikeMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _BikeMarkerPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;

    final bikePaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;

    final fillPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    // Two wheels
    const wheelR = 4.0;
    final leftWheel = Offset(cx - 5, cy + 3);
    final rightWheel = Offset(cx + 5, cy + 3);

    // Contrasting outlines for wheels
    canvas.drawCircle(leftWheel, wheelR + 1, outlinePaint);
    canvas.drawCircle(rightWheel, wheelR + 1, outlinePaint);

    // Frame outline
    final framePath = ui.Path()
      ..moveTo(leftWheel.dx, leftWheel.dy)
      ..lineTo(cx, cy - 5) // Up to handlebars
      ..lineTo(rightWheel.dx, rightWheel.dy) // Down to rear
      ..moveTo(cx, cy - 5)
      ..lineTo(cx + 2, cy - 7); // Handlebar
    canvas.drawPath(
        framePath,
        Paint()
          ..color = colors.outline
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.5
          ..strokeCap = StrokeCap.round);

    // Wheels
    canvas.drawCircle(leftWheel, wheelR, bikePaint);
    canvas.drawCircle(rightWheel, wheelR, bikePaint);

    // Frame
    canvas.drawPath(framePath, bikePaint);

    // Seat dot
    canvas.drawCircle(Offset(cx - 1, cy - 4), 1.5, fillPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a boat silhouette for GPS position marker
class _BoatMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _BoatMarkerPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    // Contrasting outline
    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.fill;

    final fillPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    // Hull outline (wider)
    final hullOutline = ui.Path()
      ..moveTo(cx - 9, cy + 1)
      ..lineTo(cx - 6, cy + 8)
      ..lineTo(cx + 6, cy + 8)
      ..lineTo(cx + 9, cy + 1)
      ..close();
    canvas.drawPath(hullOutline, outlinePaint);

    // Hull fill
    final hull = ui.Path()
      ..moveTo(cx - 7, cy + 2)
      ..lineTo(cx - 5, cy + 7)
      ..lineTo(cx + 5, cy + 7)
      ..lineTo(cx + 7, cy + 2)
      ..close();
    canvas.drawPath(hull, fillPaint);

    // Mast outline
    canvas.drawLine(
        Offset(cx, cy + 2),
        Offset(cx, cy - 9),
        Paint()
          ..color = colors.outline
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round);
    // Mast
    canvas.drawLine(
        Offset(cx, cy + 2),
        Offset(cx, cy - 9),
        Paint()
          ..color = colors.body
          ..strokeWidth = 1.5
          ..strokeCap = StrokeCap.round);

    // Sail outline
    final sailOutline = ui.Path()
      ..moveTo(cx + 1, cy - 8)
      ..lineTo(cx + 7, cy)
      ..lineTo(cx + 1, cy)
      ..close();
    canvas.drawPath(sailOutline, outlinePaint);

    // Sail
    final sail = ui.Path()
      ..moveTo(cx + 1, cy - 7)
      ..lineTo(cx + 6, cy - 0.5)
      ..lineTo(cx + 1, cy - 0.5)
      ..close();
    canvas.drawPath(
        sail,
        Paint()
          ..color = colors.light
          ..style = PaintingStyle.fill);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a walking person silhouette for GPS position marker
class _WalkMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _WalkMarkerPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;

    final personPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;

    final fillPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    // Head outline + fill
    canvas.drawCircle(
        Offset(cx, cy - 7),
        3.5,
        Paint()
          ..color = colors.outline
          ..style = PaintingStyle.fill);
    canvas.drawCircle(Offset(cx, cy - 7), 2.5, fillPaint);

    // Body outline
    canvas.drawLine(Offset(cx, cy - 4), Offset(cx, cy + 3), outlinePaint);
    // Body
    canvas.drawLine(Offset(cx, cy - 4), Offset(cx, cy + 3), personPaint);

    // Arms outline
    canvas.drawLine(
        Offset(cx - 5, cy - 1), Offset(cx + 5, cy - 1), outlinePaint);
    // Arms
    canvas.drawLine(
        Offset(cx - 5, cy - 1), Offset(cx + 5, cy - 1), personPaint);

    // Left leg outline
    canvas.drawLine(Offset(cx, cy + 3), Offset(cx - 4, cy + 10), outlinePaint);
    // Right leg outline
    canvas.drawLine(Offset(cx, cy + 3), Offset(cx + 4, cy + 10), outlinePaint);
    // Left leg
    canvas.drawLine(Offset(cx, cy + 3), Offset(cx - 4, cy + 10), personPaint);
    // Right leg
    canvas.drawLine(Offset(cx, cy + 3), Offset(cx + 4, cy + 10), personPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a Chomper (wedge, cyan by default) GPS position marker — mouth faces up (direction of travel)
class _ChomperMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _ChomperMarkerPainter(this.colors);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    const radius = 10.0;

    // Mouth opening angle: 70° total (35° each side of the top)
    // In canvas coordinates, 0° = 3 o'clock, so "up" = -90° = -π/2.
    // Arc sweeps clockwise. We start at (-90 + 35)° and sweep (360 - 70)°.
    const mouthAngle = 70.0 * (math.pi / 180);
    const startAngle = -math.pi / 2 + mouthAngle / 2; // right edge of mouth
    const sweepAngle = 2 * math.pi - mouthAngle;

    // Contrasting outline for visibility
    final outlinePaint = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.fill;

    final outlinePath = ui.Path()
      ..moveTo(cx, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius + 1.5),
        startAngle,
        sweepAngle,
        false,
      )
      ..close();
    canvas.drawPath(outlinePath, outlinePaint);

    // Body
    final bodyPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.fill;

    final bodyPath = ui.Path()
      ..moveTo(cx, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius),
        startAngle,
        sweepAngle,
        false,
      )
      ..close();
    canvas.drawPath(bodyPath, bodyPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a dog silhouette (side profile, facing right) for GPS position marker
class _DogMarkerPainter extends CustomPainter {
  final GpsMarkerColors colors;
  const _DogMarkerPainter(this.colors);

  /// Body, neck, head and muzzle as one closed silhouette around [cx],[cy].
  ui.Path _bodyPath(double cx, double cy) {
    return ui.Path()
      ..moveTo(cx - 12, cy - 3) // rump
      ..quadraticBezierTo(cx - 7, cy - 5.5, cx - 2, cy - 5) // back
      ..quadraticBezierTo(cx + 1, cy - 5, cx + 2.5, cy - 7) // withers
      ..lineTo(cx + 3.5, cy - 9.5) // nape
      ..quadraticBezierTo(cx + 4, cy - 11.5, cx + 6.5, cy - 11) // skull
      ..quadraticBezierTo(cx + 8.5, cy - 10.5, cx + 8.5, cy - 8.5) // stop
      ..lineTo(cx + 11.5, cy - 7.5) // muzzle
      ..quadraticBezierTo(cx + 12.5, cy - 7, cx + 12, cy - 5.5) // nose
      ..lineTo(cx + 8, cy - 5) // under the muzzle
      ..quadraticBezierTo(cx + 6.5, cy - 4.5, cx + 6, cy - 2.5) // throat
      ..quadraticBezierTo(cx + 5.5, cy, cx + 4, cy + 1.5) // chest
      ..quadraticBezierTo(cx - 2, cy + 3.5, cx - 8, cy + 1.5) // belly
      ..quadraticBezierTo(cx - 12.5, cy + 0.5, cx - 12, cy - 3) // haunch
      ..close();
  }

  /// Tail, sweeping up and back off the rump.
  ui.Path _tailPath(double cx, double cy) {
    return ui.Path()
      ..moveTo(cx - 11.5, cy - 3)
      ..quadraticBezierTo(cx - 14, cy - 6, cx - 12.5, cy - 10);
  }

  /// Floppy ear, hanging down over the cheek.
  ui.Path _earPath(double cx, double cy) {
    return ui.Path()
      ..moveTo(cx + 3.2, cy - 9.5)
      ..quadraticBezierTo(cx + 2.2, cy - 6.5, cx + 3.5, cy - 4.5)
      ..quadraticBezierTo(cx + 5.5, cy - 4, cx + 6, cy - 6)
      ..quadraticBezierTo(cx + 6, cy - 8.5, cx + 5, cy - 10)
      ..close();
  }

  /// Near pair drawn a little ahead of the far pair, for depth.
  static const _legs = <(double, double, double, double)>[
    (4, 0, 4.5, 8), // front near
    (1.5, 0, 1, 7.5), // front far
    (-8, 0, -9, 8), // hind near
    (-5.5, 0, -6, 7.5), // hind far
  ];

  void _drawLegs(Canvas canvas, double cx, double cy, Paint paint) {
    for (final (x1, y1, x2, y2) in _legs) {
      canvas.drawLine(
          Offset(cx + x1, cy + y1), Offset(cx + x2, cy + y2), paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final body = _bodyPath(cx, cy);
    final tail = _tailPath(cx, cy);

    // Every outline goes down before any fill, so the halo around one
    // limb never paints over the fill of the one beside it.
    final legOutline = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round;
    final bodyOutline = Paint()
      ..color = colors.outline
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    _drawLegs(canvas, cx, cy, legOutline);
    canvas.drawPath(tail, legOutline);
    canvas.drawPath(body, bodyOutline);

    final legPaint = Paint()
      ..color = colors.body
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round;

    _drawLegs(canvas, cx, cy, legPaint);
    canvas.drawPath(tail, legPaint);
    canvas.drawPath(body, Paint()..color = colors.body);

    // Ear and nose read as darker shading on top of the body, the way the car
    // marker's windshield does — no outline, so nothing separates limbs.
    canvas.drawPath(_earPath(cx, cy), Paint()..color = colors.shade);
    canvas.drawCircle(
        Offset(cx + 11.3, cy - 6.3), 0.9, Paint()..color = colors.shade);
    canvas.drawCircle(
        Offset(cx + 7, cy - 8.5), 1, Paint()..color = colors.outline);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints a teardrop/pin marker for coverage dots
class _PinMarkerPainter extends CustomPainter {
  final Color color;
  const _PinMarkerPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final outlinePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.15)
      ..style = PaintingStyle.fill
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5);

    const headRadius = 6.0;
    final headCenter = Offset(cx, cy - 2);
    final tipY = cy + 9;

    // Combined shadow
    final pinPath = ui.Path()
      ..addOval(Rect.fromCircle(center: headCenter, radius: headRadius))
      ..moveTo(cx - 4, cy + 1)
      ..lineTo(cx, tipY)
      ..lineTo(cx + 4, cy + 1)
      ..close();
    canvas.drawPath(pinPath, shadowPaint);

    // Triangle point
    final triPath = ui.Path()
      ..moveTo(cx - 4, cy + 1)
      ..lineTo(cx, tipY)
      ..lineTo(cx + 4, cy + 1)
      ..close();
    canvas.drawPath(triPath, fillPaint);

    // Circle head
    canvas.drawCircle(headCenter, headRadius, fillPaint);
    canvas.drawCircle(headCenter, headRadius, outlinePaint);

    // Inner dot
    canvas.drawCircle(
        headCenter, 2.0, Paint()..color = Colors.white.withValues(alpha: 0.9));
  }

  @override
  bool shouldRepaint(covariant _PinMarkerPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Paints a diamond marker for coverage dots
class _DiamondMarkerPainter extends CustomPainter {
  final Color color;
  const _DiamondMarkerPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    final outlinePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.7)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;

    final fillPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.12)
      ..style = PaintingStyle.fill
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5);

    final path = ui.Path()
      ..moveTo(cx, cy - 8) // Top
      ..lineTo(cx + 8, cy) // Right
      ..lineTo(cx, cy + 8) // Bottom
      ..lineTo(cx - 8, cy) // Left
      ..close();

    canvas.drawPath(path, shadowPaint);
    canvas.drawPath(path, fillPaint);
    canvas.drawPath(path, outlinePaint);
  }

  @override
  bool shouldRepaint(covariant _DiamondMarkerPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Paints a repeater marker shape (filled colored rounded box with white border
/// and drop shadow). Used at startup to generate bitmap variants for native
/// MapLibre symbols. The text (hex ID) is rendered separately by the symbol's
/// `textField` property at runtime — this painter only draws the box itself.
/// Draws the Simplified-mode chip BODY (no label). MapLibre places the hex on
/// top as a shared-glyph text label, so this bitmap is shared by every
/// repeater at the same (state, hop) and the atlas stays small.
///
/// Detailed mode bakes the label in instead (see [_renderRepeaterChipPng])
/// because its markers are un-clustered and a shared-glyph label can detach
/// onto an overlapping neighbour's box.
class _RepeaterShapePainter extends CustomPainter {
  final Color accent;
  final double borderRadius;
  final bool isNew;

  const _RepeaterShapePainter({
    required this.accent,
    required this.borderRadius,
    required this.isNew,
  });

  @override
  void paint(Canvas canvas, Size size) {
    paintRepeaterChip(
      canvas,
      Rect.fromLTWH(
        repeaterChipGlowMargin,
        repeaterChipGlowMargin,
        size.width - repeaterChipGlowMargin * 2,
        size.height - repeaterChipGlowMargin * 2,
      ),
      accent,
      borderRadius,
      isNew: isNew,
    );
  }

  @override
  bool shouldRepaint(covariant _RepeaterShapePainter old) =>
      old.accent != accent ||
      old.borderRadius != borderRadius ||
      old.isNew != isNew;
}

/// Paints a coverage ping marker (TX/RX/DISC/Trace) in one of the four user
/// styles. Used at startup to generate bitmap variants for native MapLibre
/// symbols. Reuses _PinMarkerPainter and _DiamondMarkerPainter for those styles.
class _CoverageMarkerPainter extends CustomPainter {
  final String style; // 'circle' / 'pin' / 'diamond' / 'dot'
  final Color color;

  const _CoverageMarkerPainter({required this.style, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    // Visible glyph area — the canvas is typically larger (40×40) so the
    // surrounding pixels stay transparent, giving MapLibre a bigger native
    // tap hit target without enlarging the actual marker visual.
    const innerSize = Size(24, 24);
    final dx = (size.width - innerSize.width) / 2;
    final dy = (size.height - innerSize.height) / 2;
    canvas.save();
    canvas.translate(dx, dy);
    switch (style) {
      case 'pin':
        _PinMarkerPainter(color).paint(canvas, innerSize);
        break;
      case 'diamond':
        _DiamondMarkerPainter(color).paint(canvas, innerSize);
        break;
      case 'outline':
        final center = Offset(innerSize.width / 2, innerSize.height / 2);
        // A dark outer edge keeps the hollow ring visible on pale map styles.
        canvas.drawCircle(
            center,
            9,
            Paint()
              ..color = Colors.black87
              ..style = PaintingStyle.stroke
              ..strokeWidth = 5);
        canvas.drawCircle(
            center,
            9,
            Paint()
              ..color = color
              ..style = PaintingStyle.stroke
              ..strokeWidth = 3);
        break;
      case 'circle':
        _paintCircle(canvas, innerSize, borderAlpha: 1.0, borderWidth: 2.0);
        break;
      case 'dot':
      default:
        _paintCircle(canvas, innerSize, borderAlpha: 0.6, borderWidth: 1.5);
        break;
    }
    canvas.restore();
  }

  void _paintCircle(Canvas canvas, Size size,
      {required double borderAlpha, required double borderWidth}) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 2;

    // Drop shadow (slightly below)
    final shadowPaint = Paint()
      ..color = Colors.black12
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);
    canvas.drawCircle(center.translate(0, 1), radius, shadowPaint);

    // Filled circle
    canvas.drawCircle(center, radius, Paint()..color = color);

    // White border
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = Colors.white.withValues(alpha: borderAlpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderWidth,
    );
  }

  @override
  bool shouldRepaint(covariant _CoverageMarkerPainter old) =>
      old.style != style || old.color != color;
}

/// A stateful widget for sound item with play button visual feedback
class _SoundItemWidget extends StatefulWidget {
  final IconData icon;
  final String label;
  final String description;
  final VoidCallback onPlay;

  const _SoundItemWidget({
    required this.icon,
    required this.label,
    required this.description,
    required this.onPlay,
  });

  @override
  State<_SoundItemWidget> createState() => _SoundItemWidgetState();
}

class _SoundItemWidgetState extends State<_SoundItemWidget> {
  bool _isPlaying = false;

  void _handlePlay() {
    setState(() => _isPlaying = true);
    widget.onPlay();
    // Reset after short delay
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) setState(() => _isPlaying = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          // Play button with visual feedback
          GestureDetector(
            onTap: _handlePlay,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: _isPlaying
                    ? Colors.blue.withValues(alpha: 0.5)
                    : Colors.blue.withValues(alpha: 0.2),
                shape: BoxShape.circle,
                border: Border.all(
                  color: _isPlaying
                      ? Colors.blue
                      : Colors.blue.withValues(alpha: 0.5),
                  width: _isPlaying ? 2 : 1,
                ),
              ),
              child: Icon(
                _isPlaying ? Icons.volume_up : Icons.play_arrow,
                size: 18,
                color: Colors.blue,
              ),
            ),
          ),
          const SizedBox(width: 12),
          // Icon and label
          Icon(widget.icon, size: 16, color: colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          SizedBox(
            width: 70,
            child: Text(
              widget.label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 8),
          // Description
          Expanded(
            child: Text(
              widget.description,
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
