import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../utils/alpha_actions.dart';
import 'drive_results.dart';
import '../debug/store_capture.dart';
import '../models/connection_state.dart';
import '../providers/app_state_provider.dart';
import '../services/server_config.dart';
import '../utils/distance_formatter.dart';
import '../utils/ping_colors.dart';
import '../utils/ping_symbol.dart';
import '../widgets/app_toast.dart';
import '../widgets/connection_panel.dart';
import '../widgets/map_widget.dart';
import '../widgets/ping_controls.dart';
import '../widgets/status_bar.dart';
import 'settings/connection_antenna.dart';
import 'settings/server_settings_card.dart';

/// Main wardrive interface
/// Single unified layout with full-screen map and collapsible bottom control panel
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // The panel fold state lives in AppStateProvider.mapViewState so it survives
  // a relaunch; these getters read it live (build watches the provider).
  AppStateProvider get _appState => context.read<AppStateProvider>();

  /// Landscape: the control panel is shown (closed = a small Controls button).
  bool get _showControlPanel => _appState.mapViewState.controlPanelShown;
  set _showControlPanel(bool value) => _appState.setMapControlPanelShown(value);

  // Store capture mode (debug builds) starts with the controls out of the way
  // and keeps its fold state local, so a capture run never rewrites the
  // user's saved layout.
  bool? _storeCaptureControlsMinimized =
      kDebugMode && StoreCaptureConfig.active != null ? true : null;

  bool get _isControlsMinimized =>
      ServerConfig.isAlpha ||
      (_storeCaptureControlsMinimized ?? _appState.mapViewState.controlsMinimized);
  set _isControlsMinimized(bool value) {
    if (_storeCaptureControlsMinimized != null) {
      _storeCaptureControlsMinimized = value;
    } else {
      _appState.setMapControlsMinimized(value);
    }
  }

  /// Landscape mode: map controls expanded state (mutually exclusive with control panel)
  bool get _mapControlsExpanded =>
      _appState.mapViewState.landscapeMapControlsExpanded;
  set _mapControlsExpanded(bool value) =>
      _appState.setLandscapeMapControlsExpanded(value);

  /// Landscape side panel width (220px gives more room for controls)
  static const double _landscapePanelWidth = 220.0;

  // ── Map Selector memoization (overheating fix) ────────────────────────────
  // HomeScreen.build() runs context.watch, so it rebuilds on EVERY provider
  // notify (incl. the 2Hz GPS notify). An inline `Selector(...)` is a NEW widget
  // instance each build, and provider's Selector invalidates its cache whenever
  // `oldWidget != widget` (selector.dart:77) — so a fresh instance forces the
  // cached MapWidget to rebuild BEFORE the value comparison runs, relayouting the
  // iOS platform view (~24ms) every GPS tick. Returning the SAME Selector instance
  // (identity stable) makes Flutter short-circuit the child and lets the value
  // comparison actually gate the map. The instance is keyed only on the State
  // fields its closures capture (isLandscape / _isControlsMinimized /
  // _mapControlsExpanded); provider values (mapRevision/focus/history) are read
  // live inside the closures and handled by the Selector's value comparison.
  Widget? _cachedMapSelector;
  ({bool landscape, bool minimized, bool ctrlExpanded})? _cachedMapSelectorKey;

  Widget _buildMapSelector(bool isLandscape) {
    final key = (
      landscape: isLandscape,
      minimized: _isControlsMinimized,
      ctrlExpanded: _mapControlsExpanded,
    );
    if (_cachedMapSelector != null && _cachedMapSelectorKey == key) {
      return _cachedMapSelector!;
    }
    _cachedMapSelectorKey = key;
    _cachedMapSelector = Selector<AppStateProvider,
        ({int rev, bool focus, bool history, double padH, bool? ctrl})>(
      selector: (_, p) => (
        rev: p.mapRevision,
        focus: p.isFocusModeActive,
        history: p.viewingHistorySession,
        padH: isLandscape ||
                p.isFocusModeActive ||
                p.viewingHistorySession ||
                p.infoPopupMinimized
            ? 0.0
            : _getControlPanelHeight(p),
        ctrl: isLandscape ? _mapControlsExpanded : null,
      ),
      builder: (_, s, __) => MapWidget(
        bottomPaddingPixels: s.padH,
        mapControlsExpanded: s.ctrl,
        onMapControlsToggle: isLandscape ? _toggleMapControls : null,
      ),
    );
    return _cachedMapSelector!;
  }

  /// Toggle control panel in landscape mode (closes map controls if open)
  void _toggleControlPanel() {
    setState(() {
      if (_showControlPanel) {
        // Closing control panel
        _showControlPanel = false;
      } else {
        // Opening control panel - close map controls first
        _mapControlsExpanded = false;
        _showControlPanel = true;
      }
    });
  }

  /// Toggle map controls in landscape mode (closes control panel if open)
  void _toggleMapControls() {
    setState(() {
      if (_mapControlsExpanded) {
        // Closing map controls
        _mapControlsExpanded = false;
      } else {
        // Opening map controls
        _mapControlsExpanded = true;
      }
    });
  }

  /// Calculate the current control panel height for map centering offset (portrait mode)
  double _getControlPanelHeight(AppStateProvider app) {
    // In landscape, panel is on the side, not bottom
    if (MediaQuery.of(context).orientation == Orientation.landscape) {
      return 0;
    }
    if (ServerConfig.isAlpha) {
      return PingControls.portraitHeight(app);
    }
    // Approximate heights including Card margins (8px * 2 = 16px)
    // Minimized: Row padding (12) + content (~32) + margin (16) = ~60px
    // Expanded: ListTile (56) + Divider (1) + ConnectionPanel (~100) + PingControls (~140) + margin (16) = ~320px
    return _isControlsMinimized ? 60 : 320;
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    if (ServerConfig.isAlpha && ModalRoute.of(context)?.isCurrent == true) {
      final ended = appState.takeFinishedDrive();
      if (ended != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && ModalRoute.of(context)?.isCurrent == true) {
            showDriveResults(context, ended);
          }
        });
      }
    }
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    // In landscape: no AppBar, everything on map overlays
    if (isLandscape) {
      return Scaffold(
        body: _buildLayout(appState, isLandscape: true),
      );
    }

    // Portrait: standard AppBar
    return Scaffold(
      appBar: AppBar(
        centerTitle: false,
        title: _buildPortraitAppBarTitle(appState),
        actions: [
          _buildStatIndicator(
            icon: Icons.volume_up,
            value: appState.currentNoiseFloor != null
                ? '${appState.currentNoiseFloor}'
                : '--',
            unit: 'dBm',
            color: appState.currentNoiseFloor != null
                ? _getNoiseFloorColor(appState.currentNoiseFloor!)
                : Colors.grey,
          ),
          _buildStatIndicator(
            icon: appState.currentBatteryPercent != null
                ? _getBatteryIcon(appState.currentBatteryPercent!)
                : Icons.battery_unknown,
            value: appState.currentBatteryPercent != null
                ? '${appState.currentBatteryPercent}'
                : '--',
            unit: '%',
            color: appState.currentBatteryPercent != null
                ? _getBatteryColor(appState.currentBatteryPercent!)
                : Colors.grey,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: _buildLayout(appState, isLandscape: false),
      floatingActionButton: !_showControlPanel
          ? FloatingActionButton.extended(
              heroTag: null,
              onPressed: () => setState(() => _showControlPanel = true),
              icon: const Icon(Icons.tune),
              label: const Text('Controls'),
            )
          : null,
    );
  }

  Widget _buildPortraitAppBarTitle(AppStateProvider appState) {
    if (ServerConfig.isAlpha) return MapRadioHeader(appState);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'MeshMapper',
          style: TextStyle(fontSize: 18),
        ),
        Text(
          appState.headerRadioName ?? 'Disconnected',
          style: TextStyle(
            fontSize: 12,
            color: appState.headerRadioName != null
                ? Theme.of(context).colorScheme.onSurfaceVariant
                : Colors.grey,
          ),
        ),
      ],
    );
  }

  /// Stats row for AppBar/floating status bar (matches StatusBar exactly)
  Widget _buildAppBarStats(AppStateProvider appState,
      {bool withTapHandlers = false}) {
    final slot = ServerConfig.isAlpha
        ? statusBarSharedSlot(
            targetedMode: appState.autoMode == AutoMode.targeted,
            scopeDiscoveryOn: appState.scopeDiscoveryActive,
            scopeCount: appState.pingStats.scopeCount,
          )
        : StatusBarSlot.trace;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showTxCounter(appState)) ...[
          // TX count
          _buildAppBarStatChip(
            PingSymbol.flood.icon,
            appState.pingStats.txCount,
            PingSymbol.flood.accent(context),
            onTap: withTapHandlers ? () => _showInfoPopup('tx', appState) : null,
          ),
          const SizedBox(width: 8),
        ],
        // RX count
        _buildAppBarStatChip(
          PingSymbol.received.icon,
          appState.pingStats.rxCount,
          PingSymbol.received.accent(context),
          onTap: withTapHandlers ? () => _showInfoPopup('rx', appState) : null,
        ),
        const SizedBox(width: 8),
        // DISC count
        _buildAppBarStatChip(
          PingSymbol.discovery.icon,
          ServerConfig.isAlpha ? appState.pingStats.discovery.sent : appState.pingStats.discCount,
          PingSymbol.discovery.accent(context),
          onTap:
              withTapHandlers ? () => _showInfoPopup('disc', appState) : null,
        ),
        const SizedBox(width: 8),
        if (slot != StatusBarSlot.hidden) ...[
          _buildAppBarStatChip(
            slot == StatusBarSlot.trace ? PingSymbol.trace.icon : Icons.travel_explore,
            slot == StatusBarSlot.trace
                ? appState.pingStats.traceCount : appState.pingStats.scopeCount,
            slot == StatusBarSlot.trace
                ? PingSymbol.trace.accent(context) : PingColors.scopesFor(Theme.of(context).brightness),
            onTap: withTapHandlers
                ? () => _showInfoPopup(slot.name, appState) : null,
          ),
          const SizedBox(width: 8),
        ],
        // Upload count
        _buildAppBarStatChip(
          Icons.cloud_done,
          appState.pingStats.successfulUploads,
          ServerConfig.isAlpha ? AlphaActions.positive(context) : Colors.teal.shade400,
          onTap:
              withTapHandlers ? () => _showInfoPopup('upload', appState) : null,
        ),
      ],
    );
  }

  /// Stat chip for AppBar (same style as StatusBar)
  Widget _buildAppBarStatChip(IconData icon, int value, Color color,
      {VoidCallback? onTap}) {
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(
            '$value',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );

    if (onTap != null) {
      return GestureDetector(onTap: onTap, child: chip);
    }
    return chip;
  }

  /// Show info popup as bottom sheet (same as StatusBar)
  void _showInfoPopup(String id, AppStateProvider appState) {
    final (title, description, icon, color) = _getPopupContent(id, appState);

    if (ServerConfig.isAlpha) {
      showMapStatInfo(context, id, title, description);
      return;
    }
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => Padding(
        padding: EdgeInsets.fromLTRB(
            20, 20, 20, 20 + MediaQuery.of(context).viewPadding.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Drag handle
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 16),
              decoration: BoxDecoration(
                color: Colors.grey.shade400,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // Content
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, size: 24, color: color),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: color,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        description,
                        style: TextStyle(
                          fontSize: 14,
                          color: Colors.grey.shade600,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  /// Get content for the popup based on ID
  (String, String, IconData, Color) _getPopupContent(
      String id, AppStateProvider appState) {
    switch (id) {
      case 'gps':
        if (appState.offlineMode) {
          return (
            ServerConfig.isAlpha ? 'Offline' : 'Offline Mode Active',
            'Pings are saved locally. Zone detection is paused until you go back online.',
            Icons.flight,
            Colors.grey
          );
        }
        if (appState.inZone == true && appState.zoneCode != null) {
          if (!appState.isConnected) {
            return (
              '${appState.displayZoneName ?? appState.shortZoneCode} Zone',
              'You\'re in an authorized zone. Connect to a device to start wardriving.',
              Icons.flight,
              Colors.grey
            );
          }
          // The flood policy is independent of the number of open slots.
          if (appState.floodDisabled) {
            return (
              '${appState.displayZoneName ?? appState.shortZoneCode} Zone',
              ServerConfig.isAlpha
                  ? 'This preset has floods turned off. Discovery and Trace still work.'
                  : 'Your regional admin has turned off flood traffic here, so manual pings, Active and Hybrid are unavailable. Discovery and Trace still work.',
              Icons.flight,
              Colors.blue
            );
          }
          if (!zoneHasTxCapacity(appState)) {
            return (
              '${appState.displayZoneName ?? appState.shortZoneCode} Zone',
              ServerConfig.isAlpha
                  ? appState.floodUnavailableReason ?? 'No flood slots are open. Discovery and Trace still work.'
                  : appState.mappingHoldMessage,
              Icons.flight,
              Colors.red
            );
          }
          return (
            '${appState.displayZoneName ?? appState.shortZoneCode} Zone',
            'You\'re in an active zone with ${appState.zoneSlotsAvailable ?? "?"} TX slots available.',
            Icons.flight,
            Colors.green
          );
        }
        if (appState.inZone == false) {
          final nearest = appState.nearestZoneName ?? 'Unknown';
          final distKm = appState.nearestZoneDistanceKm;
          final dist = distKm != null
              ? formatKilometers(distKm,
                  isImperial: appState.preferences.isImperial)
              : '?';
          return (
            'Outside Coverage Area',
            'Nearest zone is $nearest, $dist away. Enter a zone to start wardriving.',
            Icons.flight,
            Colors.orange
          );
        }
        return (
          'Locating...',
          'Acquiring GPS signal and checking your zone status.',
          Icons.gps_not_fixed,
          Colors.blue
        );

      case 'tx':
        return (
          'TX Packets',
          'Mapping pings sent as data packets. They use no radio channel slots and do not appear in chat.',
          PingSymbol.flood.icon,
          PingSymbol.flood.accent(context)
        );

      case 'rx':
        return (
          'RX Packets',
          'RX packets that we have heard from the mesh. These were not initiated by us.',
          PingSymbol.received.icon,
          PingSymbol.received.accent(context)
        );

      case 'disc':
        return (
          'Discovery Requests',
          ServerConfig.isAlpha
              ? 'Discovery requests sent this drive.'
              : 'Discovery request packets we have sent out.',
          PingSymbol.discovery.icon,
          PingSymbol.discovery.accent(context)
        );

      case 'scope':
        return (
          'Scopes',
          'Replies to scope requests this drive. An unanswered scope request does not count as a coverage drop.',
          Icons.travel_explore,
          PingColors.scopesFor(Theme.of(context).brightness)
        );

      case 'trace':
        return (
          'Trace Responses',
          'Trace path requests that received a response from the target repeater.',
          PingSymbol.trace.icon,
          PingSymbol.trace.accent(context)
        );

      case 'upload':
        return (
          'Uploaded',
          'Pings sent to MeshMapper servers. Your data helps build the community coverage map!',
          Icons.cloud_done,
          Colors.teal
        );

      default:
        return ('Info', '', Icons.info, Colors.grey);
    }
  }

  /// Unified layout: single widget tree keeps MapWidget at stable position
  /// across orientation changes, preventing state loss and tile reloads.
  Widget _buildLayout(AppStateProvider appState, {required bool isLandscape}) {
    final safePadding = MediaQuery.of(context).padding;
    final leftInset = safePadding.left + 8;

    return Stack(
      children: [
        // Child[0]: Column — MapWidget always at stable tree position
        // StatusBar swaps with SizedBox.shrink() but MapWidget stays at children[1]
        Column(
          children: [
            if (!isLandscape) const StatusBar() else const SizedBox.shrink(),
            // Always a child here (never inserted or removed), so the map
            // below keeps its place in the tree when the server changes.
            if (appState.devServerActive)
              DevServerBanner(
                serverName: appState.serverName,
                onUpdate: appState.alphaUpdate == null
                    ? null
                    : () async {
                        final link = appState.alphaUpdate;
                        if (link == null) return;
                        try {
                          if (await launchUrl(link.uri,
                              mode: LaunchMode.externalApplication)) {
                            return;
                          }
                        } on Exception {
                          // Keep the drive running if the browser is unavailable.
                        }
                        if (mounted) {
                          AppToast.error(context, 'Could not open the Alpha download.');
                        }
                      },
              )
            else
              const SizedBox.shrink(),
            Expanded(
              // The MapLibre map is the most expensive subtree in the app.
              // Isolate it from the provider's high-frequency UI-only notifies
              // (noise floor, battery, live stats) and the dense-mesh RX-pin
              // storm by rebuilding it ONLY when a map-relevant value changes:
              // AppStateProvider.mapRevision (markers/position/history) or the
              // map's own layout inputs (focus/history/padding/controls). The
              // Selector is MEMOIZED (_buildMapSelector) so its widget identity
              // is stable across HomeScreen's per-notify rebuilds — otherwise a
              // fresh Selector instance defeats its own cache (selector.dart:77,
              // `oldWidget != widget`) and the map rebuilds every GPS tick. This
              // is the core of the overheating fix.
              child: _buildMapSelector(isLandscape),
            ),
          ],
        ),

        // Landscape: floating status bar overlay (hidden during history view)
        if (isLandscape && !appState.viewingHistorySession)
          Positioned(
            top: appState.devServerActive
                ? DevServerBanner.reservedHeight(context) + 16
                : 16,
            left: leftInset + 72,
            right: 60,
            child: Center(
              child: _buildFloatingStatusBar(appState),
            ),
          ),

        // Reconnecting overlay (both orientations)
        if (appState.isAutoReconnecting)
          Positioned.fill(
            child: Container(
              color: Colors.black54,
              child: Center(
                child: _buildReconnectingOverlay(appState),
              ),
            ),
          ),

        // Zone grace period overlay (both orientations)
        if (appState.isInZoneGracePeriod)
          Positioned.fill(
            child: Container(
              color: Colors.black54,
              child: Center(
                child: _buildZoneGraceOverlay(appState),
              ),
            ),
          ),

        // Zone transfer overlay (both orientations)
        if (appState.isZoneTransferInProgress)
          Positioned.fill(
            child: Container(
              color: Colors.black54,
              child: Center(
                child: _buildZoneTransferOverlay(appState),
              ),
            ),
          ),

        // Portrait: bottom control panel (hidden during focus mode, history view,
        // and while a cell/repeater popup is minimized to a pill)
        if (!isLandscape &&
            !appState.isFocusModeActive &&
            !appState.viewingHistorySession &&
            !appState.infoPopupMinimized)
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: _isControlsMinimized
                ? _buildCompactControlPanel()
                : _buildControlPanel(),
          ),

        // Landscape: full side control panel, bottom-left (hidden during focus
        // mode, history view, and while a cell/repeater popup is minimized)
        if (isLandscape &&
            _showControlPanel &&
            !_isControlsMinimized &&
            !appState.isFocusModeActive &&
            !appState.viewingHistorySession &&
            !appState.infoPopupMinimized)
          Positioned(
            bottom: 16,
            left: leftInset,
            right: ServerConfig.isAlpha ? 16 : null,
            child: _buildLandscapeControlPanel(appState),
          ),
        // Landscape: minimized control bar, centered along the bottom of the map
        // (see #329)
        if (isLandscape &&
            _showControlPanel &&
            _isControlsMinimized &&
            !appState.isFocusModeActive &&
            !appState.viewingHistorySession &&
            !appState.infoPopupMinimized)
          Positioned(
            bottom: 16,
            left: 0,
            right: 0,
            child: Center(child: _buildLandscapeCompactControlPanel()),
          ),
        if (isLandscape &&
            !_showControlPanel &&
            !appState.isFocusModeActive &&
            !appState.viewingHistorySession &&
            !appState.infoPopupMinimized)
          Positioned(
            bottom: 16,
            left: leftInset,
            child: FloatingActionButton.small(
              heroTag: null,
              onPressed: _toggleControlPanel,
              child: const Icon(Icons.tune),
            ),
          ),
      ],
    );
  }

  /// Floating status bar for landscape mode (replaces AppBar)
  Widget _buildFloatingStatusBar(AppStateProvider appState) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (ServerConfig.isAlpha)
            Flexible(
              child: IconTheme.merge(
                data: const IconThemeData(color: Colors.white),
                child: DefaultTextStyle.merge(
                  style: const TextStyle(color: Colors.white),
                  child: MapRadioHeader(appState, landscape: true),
                ),
              ),
            )
          else
            Text(
              appState.headerRadioName ?? 'Disconnected',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: appState.headerRadioName != null
                    ? Colors.white
                    : Colors.grey.shade400,
              ),
            ),
          const SizedBox(width: 12),

          // Zone chip (tappable)
          GestureDetector(
            onTap: () => _showInfoPopup('gps', appState),
            child: _buildZoneChip(appState),
          ),
          const SizedBox(width: 8),

          // Stats (with tap handlers in landscape)
          _buildAppBarStats(appState, withTapHandlers: true),
          const SizedBox(width: 12),

          // Noise floor
          _buildFloatingStatIndicator(
            icon: Icons.volume_up,
            value: appState.currentNoiseFloor != null
                ? '${appState.currentNoiseFloor}'
                : '--',
            color: appState.currentNoiseFloor != null
                ? _getNoiseFloorColor(appState.currentNoiseFloor!)
                : Colors.grey,
          ),
          const SizedBox(width: 8),

          // Battery
          _buildFloatingStatIndicator(
            icon: appState.currentBatteryPercent != null
                ? _getBatteryIcon(appState.currentBatteryPercent!)
                : Icons.battery_unknown,
            value: appState.currentBatteryPercent != null
                ? '${appState.currentBatteryPercent}%'
                : '--%',
            color: appState.currentBatteryPercent != null
                ? _getBatteryColor(appState.currentBatteryPercent!)
                : Colors.grey,
          ),
        ],
      ),
    );
  }

  /// Compact stat indicator for floating status bar
  Widget _buildFloatingStatIndicator({
    required IconData icon,
    required String value,
    required Color color,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 3),
        Text(
          value,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: color,
          ),
        ),
      ],
    );
  }

  Widget _wardrivingPanel({bool landscape = false}) => WardrivingPanel(
        landscape: landscape,
        onHide: landscape ? _toggleControlPanel : null,
      );

  /// Landscape floating control panel (compact, top-right corner)
  Widget _buildLandscapeControlPanel(AppStateProvider appState) {
    if (ServerConfig.isAlpha) return _wardrivingPanel(landscape: true);
    return Container(
      width: _landscapePanelWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header with help and close buttons
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Text(
                  'Controls',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: Colors.grey.shade300,
                  ),
                ),
                const Spacer(),
                // Help button - larger touch target
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () => _showControlsHelp(context),
                    borderRadius: BorderRadius.circular(20),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Icon(Icons.help_outline,
                          size: 22, color: Colors.grey.shade400),
                    ),
                  ),
                ),
                // Minimize button - collapse to compact strip (see #329)
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () => setState(() => _isControlsMinimized = true),
                    borderRadius: BorderRadius.circular(20),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Icon(Icons.close_fullscreen,
                          size: 22, color: Colors.grey.shade400),
                    ),
                  ),
                ),
                // Close button - larger touch target
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () => setState(() => _showControlPanel = false),
                    borderRadius: BorderRadius.circular(20),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Icon(Icons.close,
                          size: 22, color: Colors.grey.shade400),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: Colors.grey.withValues(alpha: 0.2)),

          // Controls (no scroll needed, sized to content)
          Padding(
            padding: const EdgeInsets.all(10),
            child: LandscapePingControls(
              onShowHelp: () => _showControlsHelp(context),
            ),
          ),
        ],
      ),
    );
  }

  /// Build minimized landscape control panel — a compact strip mirroring the
  /// portrait compact panel (CompactPingControls + expand button), sized for the
  /// landscape side overlay. Reuses the shared `_isControlsMinimized` flag (see
  /// #329). Status/zone stays visible via the floating status bar, so this only
  /// needs the ping controls + an expand affordance.
  Widget _buildLandscapeCompactControlPanel() {
    if (ServerConfig.isAlpha) return _wardrivingPanel(landscape: true);
    return Container(
      width: _landscapePanelWidth,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            // Compact controls (expands to fill available space)
            const Expanded(
              child: CompactPingControls(),
            ),
            // Vertical divider
            Container(
              height: 24,
              width: 1,
              margin: const EdgeInsets.symmetric(horizontal: 6),
              color: Colors.grey.withValues(alpha: 0.3),
            ),
            // Expand button - restores the full landscape panel
            GestureDetector(
              onTap: () => setState(() => _isControlsMinimized = false),
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  Icons.open_in_full,
                  size: 20,
                  color: Colors.grey.shade500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Compact zone chip for landscape panel
  Widget _buildZoneChip(AppStateProvider appState) {
    IconData icon;
    Color color;
    String text;

    // Offline drives still use GPS.
    if (appState.offlineMode) {
      icon = ServerConfig.isAlpha ? Icons.cloud_off : Icons.flight;
      color = ServerConfig.isAlpha ? AlphaActions.attention(context) : Colors.grey;
      text = ServerConfig.isAlpha ? 'Offline' : '-';
    } else {
      // Show GPS region (e.g., "YOW") when locked and inside a zone
      switch (appState.gpsStatus) {
        case GpsStatus.locked:
          if (appState.inZone == true && appState.zoneCode != null) {
            icon = Icons.flight;
            color = appState.isConnected
                ? (appState.floodDisabled
                    ? Colors.blue // Flood disabled by the region
                    : zoneHasTxCapacity(appState)
                        ? Colors.green
                        : Colors.red)
                : Colors.grey;
            text = appState.shortZoneCode!;
          } else if (appState.inZone == false) {
            icon = Icons.flight;
            color = Colors.orange;
            text = '—';
          } else {
            icon = Icons.flight;
            color = Colors.green;
            text = '...';
          }
          break;
        case GpsStatus.searching:
          icon = Icons.gps_not_fixed;
          color = Colors.orange;
          text = '...';
          break;
        case GpsStatus.outsideGeofence:
          icon = Icons.flight;
          color = Colors.orange;
          text = '—';
          break;
        case GpsStatus.disabled:
          icon = Icons.location_disabled;
          color = Colors.grey;
          text = 'OFF';
          break;
        case GpsStatus.permissionDenied:
          icon = Icons.location_disabled;
          color = Colors.red;
          text = '!';
          break;
      }
    }

    // Same styling as stat chips for consistent height
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(text,
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w600, color: color)),
        ],
      ),
    );
  }

  /// Reconnecting overlay shown centered over the map during auto-reconnect
  Widget _buildReconnectingOverlay(AppStateProvider appState) {
    final deviceName = appState.rememberedDevice?.displayName ?? 'device';

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.4),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              color: Colors.orange.shade400,
            ),
            const SizedBox(height: 20),
            Text(
              'Reconnecting...',
              style: TextStyle(
                color: Colors.grey.shade100,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Attempt ${appState.reconnectAttempt} of 3',
              style: TextStyle(
                color: Colors.grey.shade400,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              deviceName,
              style: TextStyle(
                color: Colors.grey.shade500,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 20),
            OutlinedButton(
              onPressed: () => appState.cancelAutoReconnect(),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.orange.shade400,
                side: BorderSide(color: Colors.orange.shade400),
              ),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }

  /// Zone grace period overlay shown centered over the map when outside zone
  Widget _buildZoneGraceOverlay(AppStateProvider appState) {
    final nearestName = appState.nearestZoneName;
    final nearestDistance = appState.nearestZoneDistanceKm;
    final hasNearestInfo = nearestName != null && nearestDistance != null;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.4),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.location_off,
              color: Colors.orange.shade400,
              size: 36,
            ),
            const SizedBox(height: 16),
            Text(
              'Out of Zone',
              style: TextStyle(
                color: Colors.grey.shade100,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (hasNearestInfo) ...[
              const SizedBox(height: 8),
              Text(
                'Nearest: $nearestName (${nearestDistance.toStringAsFixed(1)} km)',
                style: TextStyle(
                  color: Colors.grey.shade400,
                  fontSize: 14,
                ),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 16),
            Text(
              appState.zoneGraceCountdownFormatted,
              style: TextStyle(
                color: Colors.orange.shade400,
                fontSize: 28,
                fontWeight: FontWeight.bold,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.grey.shade500,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Searching for zone...',
                  style: TextStyle(
                    color: Colors.grey.shade500,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            OutlinedButton(
              onPressed: () => appState.cancelZoneGracePeriod(),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.orange.shade400,
                side: BorderSide(color: Colors.orange.shade400),
              ),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }

  /// Zone transfer overlay shown centered over the map during zone-to-zone transfer
  Widget _buildZoneTransferOverlay(AppStateProvider appState) {
    final from = appState.zoneTransferFrom ?? '?';
    final to = appState.zoneTransferTo ?? '?';

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 260),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.4),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              color: Colors.orange.shade400,
            ),
            const SizedBox(height: 20),
            Text(
              'Changing Zone...',
              style: TextStyle(
                color: Colors.grey.shade100,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '$from → $to',
              style: TextStyle(
                color: Colors.grey.shade400,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.grey.shade500,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Re-authenticating...',
                  style: TextStyle(
                    color: Colors.grey.shade500,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            OutlinedButton(
              onPressed: () => appState.cancelZoneTransfer(),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.orange.shade400,
                side: BorderSide(color: Colors.orange.shade400),
              ),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControlPanel() {
    if (ServerConfig.isAlpha) return _wardrivingPanel();
    return Card(
      margin: const EdgeInsets.all(8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header with help and minimize buttons
          ListTile(
            title: const Text('Controls',
                style: TextStyle(fontWeight: FontWeight.bold)),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.help_outline),
                  onPressed: () => _showControlsHelp(context),
                  tooltip: 'Help',
                ),
                IconButton(
                  icon: const Icon(Icons.close_fullscreen),
                  onPressed: () => setState(() => _isControlsMinimized = true),
                  tooltip: 'Minimize',
                ),
              ],
            ),
          ),
          const Divider(height: 1),

          // Compact connection info
          const Padding(
            padding: EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: ConnectionPanel(compact: true),
          ),

          // Ping controls
          const Padding(
            padding: EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: PingControls(),
          ),
        ],
      ),
    );
  }

  /// Build compact minimized control panel
  Widget _buildCompactControlPanel() {
    if (ServerConfig.isAlpha) return _wardrivingPanel();
    return Card(
      margin: const EdgeInsets.all(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            // Compact controls (expands to fill available space)
            const Expanded(
              child: CompactPingControls(),
            ),
            // Vertical divider
            Container(
              height: 24,
              width: 1,
              margin: const EdgeInsets.symmetric(horizontal: 6),
              color: Colors.grey.withValues(alpha: 0.3),
            ),
            // Expand button
            GestureDetector(
              onTap: () => setState(() => _isControlsMinimized = false),
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  Icons.open_in_full,
                  size: 20,
                  color: Colors.grey.shade500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Show help bottom sheet explaining each control
  void _showControlsHelp(BuildContext context) {
    final prefs =
        Provider.of<AppStateProvider>(context, listen: false).preferences;
    showModalBottomSheet(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.85,
        minChildSize: 0.3,
        maxChildSize: 0.9,
        expand: false,
        builder: (context, scrollController) => SingleChildScrollView(
          controller: scrollController,
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.help_outline, color: Colors.blue),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'Controls Help',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const Divider(height: 24),

              // Antenna
              _buildHelpItem(
                icon: Icons.settings_input_antenna,
                color: Colors.orange,
                title: 'Antenna',
                description:
                    ServerConfig.isAlpha
                        ? 'Choose In the open for a roof antenna or handheld, or Enclosed for an antenna inside the car. MeshMapper remembers the choice for this radio.'
                        : 'Choose External when the antenna isn\'t enclosed by metal or anything that blocks radio, for example a roof mount, a handheld, or the radio in your pocket while walking. Choose Internal when it\'s inside a car cabin, a metal box or another enclosure. We store this with every ping because it makes a big difference to reception.',
              ),

              // Send Ping button
              _buildHelpItem(
                icon: Icons.cell_tower,
                color: const Color(0xFF0EA5E9),
                title: 'Send Ping',
                description:
                    'Send one mapping ping and track which repeaters heard it.',
              ),

              if (ServerConfig.isAlpha)
                _buildHelpItem(
                  icon: Icons.directions_car,
                  color: const Color(0xFF6366F1),
                  title: 'Start Wardriving',
                  description: 'Listen and check nearby repeaters every 30 seconds. '
                      'For optional scoped floods, open Wardriving → Advanced.',
                )
              else ...[
              // Active Mode / Hybrid Mode button
              _buildHelpItem(
                icon: prefs.hybridModeEnabled
                    ? Icons.compare_arrows
                    : Icons.sensors,
                color: const Color(0xFF6366F1),
                title: prefs.hybridModeEnabled ? 'Hybrid Mode' : 'Active Mode',
                description: prefs.hybridModeEnabled
                    ? 'Alternates between sending mapping pings and sending zero-hop discovery pings each interval, tracks repeaters from pings, nearby repeaters, and received mesh traffic.'
                    : 'Sends mapping pings at your set interval, tracks repeaters from pings and received mesh traffic.',
              ),

              // Discovery Mode button
              _buildHelpItem(
                icon: PingSymbol.discovery.icon,
                color: const Color(0xFF6366F1),
                title: 'Discovery Mode',
                description:
                    'Sends zero-hop discovery pings every 30s, tracks nearby repeaters and received mesh traffic.',
              ),

              ],
              // Trace Mode
              _buildHelpItem(
                icon: Icons.gps_fixed,
                color: Colors.cyan,
                title: 'Trace Mode',
                description:
                    ServerConfig.isAlpha
                        ? 'Tap Trace, choose a repeater and tap Start Trace. Tap the ID to change targets.'
                        : 'Sends a zero-hop trace to a specific repeater by its hex ID at your set interval. Shows signal quality (SNR/RSSI) for that one repeater over time — useful for antenna alignment or testing a specific node.',
              ),

              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// Build a single help item
  Widget _buildHelpItem({
    required IconData icon,
    required Color color,
    required String title,
    required String description,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, size: 20, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.grey.shade600,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Build compact stat indicator for app bar
  Widget _buildStatIndicator({
    required IconData icon,
    required String value,
    required String unit,
    required Color color,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
          Text(
            unit,
            style: TextStyle(
              fontSize: 11,
              color: color.withValues(alpha: 0.7),
            ),
          ),
        ],
      ),
    );
  }

  /// Get color based on noise floor value (lower is better)
  Color _getNoiseFloorColor(int noiseFloor) {
    return PingColors.noiseFloorColor(noiseFloor.toDouble());
  }

  /// Get battery icon based on percentage
  IconData _getBatteryIcon(int percent) {
    if (percent >= 90) return Icons.battery_full;
    if (percent >= 70) return Icons.battery_6_bar;
    if (percent >= 50) return Icons.battery_5_bar;
    if (percent >= 30) return Icons.battery_3_bar;
    if (percent >= 15) return Icons.battery_2_bar;
    return Icons.battery_1_bar;
  }

  /// Get battery color based on percentage
  Color _getBatteryColor(int percent) {
    if (percent >= 50) return Colors.green;
    if (percent >= 20) return Colors.orange;
    return Colors.red;
  }
}

/// Radio name and antenna shortcut in the Alpha map header.
class MapRadioHeader extends StatelessWidget {
  const MapRadioHeader(this.app, {super.key, this.landscape = false});

  final AppStateProvider app;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    final connected = app.isConnected;
    final prefs = app.preferences;
    final unset = !prefs.externalAntennaSet;
    final antenna = unset
        ? 'Set Antenna Position'
        : prefs.externalAntenna ? 'In the open' : 'Enclosed';
    final alert = AlphaActions.attention(context);
    final name = connected ? app.headerRadioName ?? 'Connected radio' : 'MeshMapper';
    final position = Container(
      padding: unset ? const EdgeInsets.symmetric(horizontal: 4) : null,
      decoration: unset ? BoxDecoration(
        color: alert.withValues(alpha: .12),
        border: Border.all(color: alert),
        borderRadius: BorderRadius.circular(5),
      ) : null,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.settings_input_antenna, size: 14, color: unset ? alert : null),
        const SizedBox(width: 4),
        Text(antenna, style: TextStyle(fontSize: 12, color: unset ? alert : null,
            fontWeight: unset ? FontWeight.w600 : FontWeight.normal)),
        const SizedBox(width: 2),
        Icon(Icons.expand_more, size: 16, color: unset ? alert : null),
      ]),
    );
    return InkWell(
      onTap: connected ? () => showAntennaPositionPicker(context, app) : null,
      child: SizedBox(
        height: landscape ? 32 : 48,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!landscape || connected)
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: landscape ? 156 : 220),
                  child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: landscape ? 13 : 18)),
                ),
              if (connected)
                position
              else
                const Text('Disconnected', style: TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}
