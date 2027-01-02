import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/noise_floor_session.dart';
import '../providers/app_state_provider.dart';
import '../services/server_config.dart';
import '../utils/activity_details.dart';
import '../utils/alpha_actions.dart';
import 'drive_results.dart';
import '../utils/ping_symbol.dart';
import '../widgets/alpha_empty_state.dart';
import '../widgets/noise_floor_chart.dart';

// Old Discovery recordings and current Wardriving both store "passive".
// Keep the mode visible without inferring a build or a flood setting.
String _driveTitle(NoiseFloorSession session) {
  if (!ServerConfig.isAlpha) return session.modeDisplay;
  return switch (session.mode) {
    'passive' => 'Wardriving',
    'targeted' => 'Trace',
    'active' || 'hybrid' => session.modeDisplay,
    _ => session.mode.trim().isEmpty ? 'Recorded drive' : session.mode,
  };
}

String _recordedAt(BuildContext context, NoiseFloorSession session) {
  final time = session.startTime;
  if (!ServerConfig.isAlpha) {
    return '${time.month}/${time.day} ${time.hour}:${time.minute.toString().padLeft(2, '0')}';
  }
  final date = MaterialLocalizations.of(context).formatShortDate(time);
  return '$date · ${formatActivityTime(time)}';
}

String _driveStats(NoiseFloorSession session) {
  final samples = session.samples.length;
  final events = session.markers.length + session.scopeRecords.length;
  return [
    if (session.mode == 'passive') 'Discovery',
    session.durationDisplay,
    '$samples ${samples == 1 ? 'sample' : 'samples'}',
    '$events ${events == 1 ? 'event' : 'events'}',
  ].join(' · ');
}

Widget _modeIcon(BuildContext context, String mode, Color legacyColor) {
  if (!ServerConfig.isAlpha) {
    return Icon(
        switch (mode) {
          'active' => Icons.send,
          'hybrid' => Icons.swap_horiz,
          'targeted' => Icons.track_changes,
          _ => Icons.radar,
        },
        size: 20,
        color: legacyColor);
  }
  Widget icon(PingSymbol symbol) =>
      Icon(symbol.icon, size: 20, color: symbol.accent(context));
  return switch (mode) {
    'active' => icon(PingSymbol.flood),
    'hybrid' => Row(mainAxisSize: MainAxisSize.min, children: [
        icon(PingSymbol.discovery),
        icon(PingSymbol.flood),
      ]),
    'targeted' => icon(PingSymbol.trace),
    'passive' => icon(PingSymbol.discovery),
    _ => Icon(Icons.history, size: 20, color: legacyColor),
  };
}

Widget _liveBadge(BuildContext context) {
  final color =
      ServerConfig.isAlpha ? AlphaActions.positive(context) : Colors.green;
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.2),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: color),
    ),
    child: Text(ServerConfig.isAlpha ? 'Live' : 'LIVE',
        style:
            TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: color)),
  );
}

/// Screen showing session history with options to view on map or noise floor graph
class GraphScreen extends StatelessWidget {
  const GraphScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final sessions = appState.storedNoiseFloorSessions;
    final currentSession = appState.currentNoiseFloorSession;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text(
            ServerConfig.isAlpha ? 'Drive History' : 'Session History',
            style: TextStyle(fontSize: 18)),
        automaticallyImplyLeading: false,
        actions: [
          if (sessions.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () => _confirmClearSessions(context, appState),
              tooltip: ServerConfig.isAlpha
                  ? 'Clear drive history'
                  : 'Clear all sessions',
            ),
        ],
      ),
      body: _buildBody(context, appState, currentSession, sessions),
    );
  }

  Widget _buildBody(
    BuildContext context,
    AppStateProvider appState,
    NoiseFloorSession? currentSession,
    List<NoiseFloorSession> sessions,
  ) {
    if (currentSession == null && sessions.isEmpty) {
      if (ServerConfig.isAlpha) {
        return const Center(
          child: SingleChildScrollView(
            child: AlphaEmptyState(
              icon: Icons.history,
              title: 'No drives recorded yet',
              message:
                  'Tap Start Wardriving on the map to record your first drive.',
            ),
          ),
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.history,
                size: 64,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 16),
              Text(
                'No sessions recorded yet',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                'Enable Active or Discovery Mode to start recording session data.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      children: [
        if (currentSession != null) ...[
          _SessionCard(
            session: currentSession,
            isActive: true,
            onViewGraph: () =>
                _openFullScreenGraph(context, currentSession, isLive: true),
            onViewMap: null,
          ),
          if (sessions.isNotEmpty) const SizedBox(height: 4),
        ],
        ...sessions.map((session) => _SessionCard(
              session: session,
              isActive: false,
              onViewGraph: () => _openFullScreenGraph(context, session),
              onViewMap: _sessionHasGpsMarkers(session) ||
                      (ServerConfig.isAlpha &&
                          session.scopeRecords.isNotEmpty &&
                          appState.preferences.showScopeDiscoveryMarkers)
                  ? () => appState.viewHistorySessionOnMap(session)
                  : null,
            )),
      ],
    );
  }

  bool _sessionHasGpsMarkers(NoiseFloorSession session) {
    return session.markers
        .any((m) => m.latitude != null && m.longitude != null);
  }

  void _openFullScreenGraph(BuildContext context, NoiseFloorSession session,
      {bool isLive = false}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            _FullScreenGraphPage(session: session, isLive: isLive),
      ),
    );
  }

  void _confirmClearSessions(BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(ServerConfig.isAlpha
            ? 'Clear Drive History?'
            : 'Clear All Sessions?'),
        content: const Text(ServerConfig.isAlpha
            ? 'This deletes saved drive history on this device. Your current drive and offline uploads are unaffected.'
            : 'This will delete all saved session history. The current active session will not be affected.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              appState.clearStoredNoiseFloorSessions();
              Navigator.pop(context);
            },
            style: ServerConfig.isAlpha
                ? TextButton.styleFrom(
                    foregroundColor: Theme.of(context).colorScheme.error)
                : null,
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }
}

/// Card showing a session with action buttons
class _SessionCard extends StatelessWidget {
  final NoiseFloorSession session;
  final bool isActive;
  final VoidCallback onViewGraph;
  final VoidCallback? onViewMap;

  const _SessionCard({
    required this.session,
    required this.isActive,
    required this.onViewGraph,
    required this.onViewMap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final largeText =
        ServerConfig.isAlpha && MediaQuery.textScalerOf(context).scale(12) > 14;
    final timestamp = Text(
      _recordedAt(context, session),
      style: TextStyle(fontSize: 12, color: colorScheme.onSurfaceVariant),
    );

    final mode = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _modeIcon(context, session.mode,
            isActive ? Colors.green : colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Flexible(
            child: Text(_driveTitle(session),
                style: const TextStyle(
                    fontSize: ServerConfig.isAlpha ? 15 : 14,
                    fontWeight: FontWeight.w600))),
        if (isActive) ...[
          const SizedBox(width: 8),
          _liveBadge(context),
        ],
      ],
    );

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (largeText) ...[
              mode,
              const SizedBox(height: 4),
              timestamp,
            ] else if (ServerConfig.isAlpha)
              SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [mode, timestamp],
                  ))
            else
              Row(children: [Expanded(child: mode), timestamp]),
            const SizedBox(height: 6),
            // Stats row
            Text(
              ServerConfig.isAlpha
                  ? _driveStats(session)
                  : '${session.durationDisplay} duration | '
                      '${session.samples.length} samples | '
                      '${session.markers.length} events',
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            if (ServerConfig.isAlpha && session.activity != null && !isActive)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: SizedBox(width: double.infinity, child: _ActionButton(
                    icon: Icons.sensors, label: 'Drive Results',
                    onPressed: () => showDriveResults(context, session, history: true))),
              ),
            // Action buttons row
            Row(
              children: [
                Expanded(
                  child: _ActionButton(
                    icon: Icons.map_outlined,
                    label: largeText ? 'Map' : 'View on Map',
                    onPressed: onViewMap,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _ActionButton(
                    icon: Icons.show_chart,
                    label: 'Noise Floor',
                    onPressed: onViewGraph,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Styled action button for session cards
class _ActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  const _ActionButton({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return OutlinedButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 16),
      label: Text(label,
          textAlign: TextAlign.center, style: const TextStyle(fontSize: 12)),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        minimumSize: const Size(0, 34),
        foregroundColor: ServerConfig.isAlpha
            ? AlphaActions.positive(context)
            : onPressed != null
                ? colorScheme.primary
                : colorScheme.outline,
        side: BorderSide(
          color: onPressed != null
              ? colorScheme.outline
              : colorScheme.outline.withValues(alpha: 0.4),
        ),
      ),
    );
  }
}

/// Full-screen graph page with pinch-to-zoom and pan
class _FullScreenGraphPage extends StatefulWidget {
  final NoiseFloorSession session;
  final bool isLive;

  const _FullScreenGraphPage({required this.session, this.isLive = false});

  @override
  State<_FullScreenGraphPage> createState() => _FullScreenGraphPageState();
}

class _FullScreenGraphPageState extends State<_FullScreenGraphPage> {
  final GlobalKey<InteractiveNoiseFloorChartState> _chartKey = GlobalKey();
  Timer? _liveTimer;
  late NoiseFloorSession _session;
  bool _sessionEnded = false;

  @override
  void initState() {
    super.initState();
    _session = widget.session;
    if (widget.isLive) {
      _liveTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        final current =
            context.read<AppStateProvider>().currentNoiseFloorSession;
        if (current != null) {
          setState(() {
            _session = current;
          });
        } else {
          _liveTimer?.cancel();
          _liveTimer = null;
          setState(() {
            _sessionEnded = true;
          });
        }
      });
    }
  }

  @override
  void dispose() {
    _liveTimer?.cancel();
    super.dispose();
  }

  bool get _showLiveBadge => widget.isLive && !_sessionEnded;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
                child: Text(_driveTitle(_session),
                    maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (_showLiveBadge) ...[
              const SizedBox(width: 8),
              _liveBadge(context),
            ],
          ],
        ),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.zoom_out_map),
            tooltip: 'Reset zoom',
            onPressed: () {
              _chartKey.currentState?.resetZoom();
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  _modeIcon(context, _session.mode,
                      Theme.of(context).colorScheme.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ServerConfig.isAlpha
                          ? '${_recordedAt(context, _session)}\n${_driveStats(_session)}'
                          : '${_recordedAt(context, _session)} | '
                              '${_session.durationDisplay} | '
                              '${_session.samples.length} samples, '
                              '${_session.markers.length} events',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Text(
                'Pinch to zoom, drag to pan',
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 16, 8),
                child: InteractiveNoiseFloorChart(
                  key: _chartKey,
                  session: _session,
                  isLive: _showLiveBadge,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
