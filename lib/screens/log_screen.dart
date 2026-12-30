import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/log_entry.dart';
import '../models/repeater.dart';
import '../models/scope_log_entry.dart';
import '../models/scope_marker.dart';
import '../providers/app_state_provider.dart';
import '../services/server_config.dart';
import '../utils/ping_colors.dart';
import '../utils/ping_symbol.dart';
import '../widgets/activity_signal_chip.dart';
import '../widgets/alpha_empty_state.dart';
import '../widgets/log_table_cell_fit.dart';
import '../widgets/repeater_id_chip.dart';
import '../widgets/rx_path_chain.dart';
import '../widgets/scope_result.dart';

({double lat, double lon})? _logOrigin(double lat, double lon) =>
    ServerConfig.isAlpha ? (lat: lat, lon: lon) : null;

/// Log screen with two tabs: All Pings (unified TX+RX+DISC+TRC) and Errors
class LogScreen extends StatefulWidget {
  /// True while the Log tab is the one on screen.
  final bool active;

  const LogScreen({super.key, this.active = false});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final _allPingsKey = GlobalKey<_AllPingsTabState>();

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(_reportErrorTabOnScreen);
    _reportErrorTabOnScreen();
  }

  @override
  void didUpdateWidget(LogScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _reportErrorTabOnScreen();
  }

  @override
  void dispose() {
    _tabController.removeListener(_reportErrorTabOnScreen);
    _tabController.dispose();
    super.dispose();
  }

  /// Tells the provider whether the Errors tab is on screen, which is what
  /// clears the Log tab's dot. After the frame, because the scaffold's tab
  /// change reaches here during a build.
  void _reportErrorTabOnScreen() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context
          .read<AppStateProvider>()
          .setErrorLogOnScreen(widget.active && _tabController.index == 1);
    });
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();

    // Auto-switch to Error tab when requested
    if (appState.requestErrorLogSwitch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _tabController.index != 1) {
          _tabController.animateTo(1); // Switch to Error tab
          setState(() {});
        }
        appState.clearErrorLogSwitchRequest();
      });
    }

    final totalPings = appState.txLogEntries.length +
        appState.rxLogEntries.length +
        appState.discLogEntries.length +
        appState.traceLogEntries.length +
        appState.scopeLogEntries.length;

    final errorCount = appState.errorLogEntries.length;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('Logs', style: TextStyle(fontSize: 18)),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 20),
            padding: EdgeInsets.zero,
            onSelected: (value) {
              if (value == 'copy') _copyCurrentTabToCsv(context, appState);
              if (value == 'clear') _confirmClearLogs(context, appState);
            },
            itemBuilder: (context) => [
              const PopupMenuItem(value: 'copy', child: Text('Copy CSV')),
              const PopupMenuItem(
                  value: 'clear', child: Text('Clear all logs')),
            ],
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(32),
          child: TabBar(
            controller: _tabController,
            indicatorSize: TabBarIndicatorSize.tab,
            dividerHeight: 1,
            labelPadding: EdgeInsets.zero,
            tabs: [
              Tab(
                  height: 32,
                  text: '${ServerConfig.isAlpha ? 'Activity' : 'All Pings'}${totalPings > 0 ? ' ($totalPings)' : ''}'),
              Tab(
                  height: 32,
                  text: 'Errors${errorCount > 0 ? ' ($errorCount)' : ''}'),
            ],
          ),
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          AllPingsTab(
            key: _allPingsKey,
            allEntries: appState.unifiedPingLogEntries,
            repeaters: appState.repeaters,
            txCount: appState.txLogEntries.length,
            scopedFloodsActive: appState.scopedFloodsActive,
            scopeRequests: {
              for (final marker in appState.scopeMarkers)
                if (marker.visible && marker.result != null)
                  marker.result!: marker,
            },
            rxCount: appState.rxLogEntries.length,
            discCount: appState.discLogEntries.length,
            traceCount: appState.traceLogEntries.length,
            scopeCount: appState.scopeLogEntries.length,
          ),
          _ErrorLogTab(entries: appState.errorLogEntries),
        ],
      ),
    );
  }

  void _copyCurrentTabToCsv(BuildContext context, AppStateProvider appState) {
    if (_tabController.index == 0) {
      _copyAllPingsToCsv(context, appState);
    } else {
      _copyErrorLogToCsv(context, appState.errorLogEntries);
    }
  }

  void _copyAllPingsToCsv(BuildContext context, AppStateProvider appState) {
    // If a search filter is active, export only the filtered unified entries
    final tabState = _allPingsKey.currentState;
    final searchQuery = tabState?._searchQuery ?? '';
    if (searchQuery.isNotEmpty && tabState != null) {
      final filtered = tabState._filteredEntries;
      if (filtered.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('No matching entries to copy'),
              duration: Duration(seconds: 2)),
        );
        return;
      }
      final buffer = StringBuffer();
      buffer.writeln('type,data');
      for (final entry in filtered) {
        buffer.writeln(entry.toCsv());
      }
      Clipboard.setData(ClipboardData(text: buffer.toString()));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content:
                Text('${filtered.length} filtered entries copied to clipboard'),
            duration: const Duration(seconds: 2)),
      );
      return;
    }

    final tx = appState.txLogEntries;
    final rx = appState.rxLogEntries;
    final disc = appState.discLogEntries;
    final trace = appState.traceLogEntries;
    final scopes = appState.scopeLogEntries;

    if (tx.isEmpty &&
        rx.isEmpty &&
        disc.isEmpty &&
        trace.isEmpty &&
        scopes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('No ping log entries to copy'),
            duration: Duration(seconds: 2)),
      );
      return;
    }

    final csv = buildAllPingsCsv(
        tx: tx, rx: rx, disc: disc, trace: trace, scopes: scopes);
    Clipboard.setData(ClipboardData(text: csv));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
          content: Text('All ping logs copied to clipboard'),
          duration: Duration(seconds: 2)),
    );
  }

  void _copyErrorLogToCsv(BuildContext context, List<UserErrorEntry> entries) {
    if (entries.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('No error log entries to copy'),
            duration: Duration(seconds: 2)),
      );
      return;
    }

    final buffer = StringBuffer();
    buffer.writeln('timestamp,severity,message');
    for (final entry in entries) {
      buffer.writeln(entry.toCsv());
    }
    Clipboard.setData(ClipboardData(text: buffer.toString()));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
          content: Text('Error log copied to clipboard'),
          duration: Duration(seconds: 2)),
    );
  }

  void _confirmClearLogs(BuildContext context, AppStateProvider appState) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear All Logs?'),
        content: const Text(ServerConfig.isAlpha
            ? 'This clears all ping and error logs on this device.'
            : 'This will clear TX, RX, DISC, TRC, SCP, and error logs.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              appState.clearLogs();
              Navigator.pop(context);
            },
            style: ServerConfig.isAlpha
                ? TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error)
                : null,
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// All Pings Tab — unified chronological view with type filters
// =============================================================================

/// The unified TX/RX/DISC/TRC/SCP list, its type filters and its search
/// field. Public (unlike its sibling `_ErrorLogTab`) so a test can pump it
/// directly with a fixed `allEntries`/`repeaters`/counts, without going
/// through `LogScreen` (which needs a live `AppStateProvider` just to reach
/// this widget). Per-type card rendering may still need a `Provider<AppStateProvider>`
/// ancestor for its tap-to-map action (see `_buildScopeCard`'s lazy read), so
/// a test that only ever taps the filter row or the search field, and never a
/// card body, needs no provider at all.
class AllPingsTab extends StatefulWidget {
  final List<UnifiedPingLogEntry> allEntries;
  final List<Repeater> repeaters;
  final int txCount;
  final bool scopedFloodsActive;
  final Map<ScopeLogEntry, ScopeMarker> scopeRequests;
  final int rxCount;
  final int discCount;
  final int traceCount;
  final int scopeCount;

  bool get showTx => !ServerConfig.isAlpha || scopedFloodsActive || txCount > 0;

  const AllPingsTab({
    super.key,
    required this.allEntries,
    required this.repeaters,
    required this.txCount,
    this.scopedFloodsActive = false,
    this.scopeRequests = const {},
    required this.rxCount,
    required this.discCount,
    required this.traceCount,
    required this.scopeCount,
  });

  @override
  State<AllPingsTab> createState() => _AllPingsTabState();
}

class _AllPingsTabState extends State<AllPingsTab> {
  final Set<PingLogType> _activeFilters = {
    PingLogType.tx,
    PingLogType.rx,
    PingLogType.disc,
    PingLogType.trace,
    PingLogType.scopes,
  };

  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();

  /// Its own controller, not the inherited primary one: both log tabs sit in
  /// one TabBarView and would share it, which a Scrollbar refuses.
  final ScrollController _scrollController = ScrollController();

  /// Current filtered entries (used by CSV export)
  List<UnifiedPingLogEntry> _filteredEntries = [];

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(AllPingsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showTx && !widget.showTx &&
        _activeFilters.every((type) => type == PingLogType.tx)) {
      _activeFilters.addAll(PingLogType.values);
    }
  }

  void _toggleFilter(PingLogType type) {
    setState(() {
      if (_activeFilters.contains(type)) {
        // Don't allow deselecting the last filter
        if (_activeFilters.any((other) =>
            other != type && (widget.showTx || other != PingLogType.tx))) {
          _activeFilters.remove(type);
        }
      } else {
        _activeFilters.add(type);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Repeater name resolution & search matching
  // ---------------------------------------------------------------------------

  /// Resolve a short repeater ID to known repeater names via prefix matching.
  static ({List<String> names, bool ambiguous}) _resolveRepeaterNames(
    String repeaterId,
    List<Repeater> repeaters,
  ) {
    final idLower = repeaterId.toLowerCase();
    final matches = repeaters
        .where((r) => r.hexId.toLowerCase().startsWith(idLower))
        .map((r) => r.name)
        .toList();
    return (names: matches, ambiguous: matches.length > 1);
  }

  /// Whether a hex ID has ambiguous name matches (maps to multiple repeaters).
  static bool _isAmbiguousId(String repeaterId, List<Repeater> repeaters) {
    return _resolveRepeaterNames(repeaterId, repeaters).ambiguous;
  }

  /// True if the query looks like a hex string (only 0-9, a-f).
  /// Whether an entry matches the current search query.
  bool _matchesSearch(UnifiedPingLogEntry entry, List<Repeater> repeaters) {
    if (_searchQuery.isEmpty) return true;
    final query = _searchQuery.toLowerCase();

    switch (entry.type) {
      case PingLogType.tx:
        final tx = entry.asTx;
        for (final event in tx.events) {
          if (event.repeaterId.toLowerCase().startsWith(query)) return true;
          final resolved = _resolveRepeaterNames(event.repeaterId, repeaters);
          if (resolved.names.any((n) => n.toLowerCase().contains(query))) {
            return true;
          }
        }
        for (final event in tx.multiHopEvents) {
          if (event.repeaterId.toLowerCase().startsWith(query)) return true;
          final resolved = _resolveRepeaterNames(event.repeaterId, repeaters);
          if (resolved.names.any((n) => n.toLowerCase().contains(query))) {
            return true;
          }
        }
        return false;
      case PingLogType.rx:
        final rx = entry.asRx;
        if (rx.repeaterId.toLowerCase().startsWith(query)) return true;
        final resolved = _resolveRepeaterNames(rx.repeaterId, repeaters);
        return resolved.names.any((n) => n.toLowerCase().contains(query));
      case PingLogType.disc:
        final disc = entry.asDisc;
        for (final node in disc.discoveredNodes) {
          if (node.repeaterId.toLowerCase().startsWith(query)) return true;
          if (node.pubkeyHex != null &&
              node.pubkeyHex!.toLowerCase().startsWith(query)) {
            return true;
          }
          final resolved = _resolveRepeaterNames(node.repeaterId, repeaters);
          if (resolved.names.any((n) => n.toLowerCase().contains(query))) {
            return true;
          }
        }
        return false;
      case PingLogType.trace:
        final trace = entry.asTrace;
        if (trace.targetRepeaterId.toLowerCase().startsWith(query)) return true;
        final resolved =
            _resolveRepeaterNames(trace.targetRepeaterId, repeaters);
        return resolved.names.any((n) => n.toLowerCase().contains(query));
      case PingLogType.scopes:
        return scopeEntryMatchesSearch(entry.asScopes, _searchQuery);
    }
  }

  /// Whether an entry should show the ambiguity indicator.
  /// Only shown when searching by name (non-hex query) and a repeater ID is ambiguous.
  bool _shouldShowAmbiguity(
      UnifiedPingLogEntry entry, List<Repeater> repeaters) {
    switch (entry.type) {
      case PingLogType.tx:
        return entry.asTx.events
                .any((e) => _isAmbiguousId(e.repeaterId, repeaters)) ||
            entry.asTx.multiHopEvents
                .any((e) => _isAmbiguousId(e.repeaterId, repeaters));
      case PingLogType.rx:
        return _isAmbiguousId(entry.asRx.repeaterId, repeaters);
      case PingLogType.disc:
        return entry.asDisc.discoveredNodes
            .any((n) => _isAmbiguousId(n.repeaterId, repeaters));
      case PingLogType.trace:
        return _isAmbiguousId(entry.asTrace.targetRepeaterId, repeaters);
      case PingLogType.scopes:
        return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final filtered = filterUnifiedPingLog(widget.allEntries, _activeFilters)
        .where((e) => _matchesSearch(e, widget.repeaters))
        .toList();
    _filteredEntries = filtered;

    final hasEntries = widget.allEntries.isNotEmpty;
    final hasResults = filtered.isNotEmpty;

    return Column(
      children: [
        // Search bar
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child: SizedBox(
            height: 36,
            child: TextField(
              controller: _searchController,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Search by repeater name or ID',
                hintStyle: const TextStyle(fontSize: 13),
                prefixIcon: const Icon(Icons.search, size: 18),
                prefixIconConstraints: const BoxConstraints(minWidth: 36),
                suffixIcon: _searchQuery.isNotEmpty
                    ? GestureDetector(
                        onTap: () {
                          _searchController.clear();
                          setState(() => _searchQuery = '');
                        },
                        child: const Icon(Icons.close, size: 18),
                      )
                    : null,
                suffixIconConstraints: const BoxConstraints(minWidth: 36),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.3)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.3)),
                ),
              ),
              onChanged: (value) => setState(() => _searchQuery = value.trim()),
            ),
          ),
        ),
        // Filter segmented row
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: Theme.of(context)
                      .colorScheme
                      .outline
                      .withValues(alpha: 0.3)),
            ),
            clipBehavior: Clip.antiAlias,
            child: IntrinsicHeight(
              child: Row(
                children: [
                  if (widget.showTx) ...[
                    _buildFilterSegment(PingLogType.tx, 'TX', widget.txCount,
                        PingSymbol.flood.accent(context),
                        isFirst: true),
                    _segmentDivider(context),
                  ],
                  _buildFilterSegment(
                      PingLogType.rx, 'RX', widget.rxCount,
                      PingSymbol.received.accent(context), isFirst: !widget.showTx),
                  _segmentDivider(context),
                  _buildFilterSegment(PingLogType.disc, 'DISC',
                      widget.discCount, PingSymbol.discovery.accent(context)),
                  _segmentDivider(context),
                  _buildFilterSegment(PingLogType.trace, 'TRC',
                      widget.traceCount, PingSymbol.trace.accent(context)),
                  _segmentDivider(context),
                  _buildFilterSegment(
                      PingLogType.scopes,
                      'SCP',
                      widget.scopeCount,
                      PingColors.scopesFor(Theme.of(context).brightness),
                      isLast: true),
                ],
              ),
            ),
          ),
        ),
        // List
        Expanded(
          child: !hasResults
              ? _emptyLog(context, hasEntries)
              : Scrollbar(
                  controller: _scrollController,
                  interactive: true,
                  child: ListView.builder(
                    controller: _scrollController,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                    itemCount: filtered.length,
                    itemBuilder: (context, index) {
                      final unified = filtered[index];
                      final showAmbiguity =
                          _shouldShowAmbiguity(unified, widget.repeaters);
                      return switch (unified.type) {
                        PingLogType.tx => _buildTxCard(context, unified.asTx,
                            showAmbiguity: showAmbiguity),
                        PingLogType.rx => _buildRxCard(context, unified.asRx,
                            showAmbiguity: showAmbiguity),
                        PingLogType.disc => _buildDiscCard(
                            context, unified.asDisc,
                            showAmbiguity: showAmbiguity),
                        PingLogType.trace => _buildTraceCard(
                            context, unified.asTrace,
                            showAmbiguity: showAmbiguity),
                        PingLogType.scopes => _buildScopeCard(
                            context, unified.asScopes,
                            showAmbiguity: showAmbiguity),
                      };
                    },
                  ),
                ),
        ),
      ],
    );
  }

  Widget _emptyLog(BuildContext context, bool hasEntries) {
    if (ServerConfig.isAlpha) {
      final searching = _searchQuery.isNotEmpty;
      return Center(
        child: SingleChildScrollView(
          primary: false,
          child: AlphaEmptyState(
            icon: !hasEntries ? Icons.list_alt : Icons.search_off,
            title: !hasEntries
                ? 'No pings logged yet'
                : searching
                    ? 'No matching pings'
                    : 'No pings match these filters',
            message: !hasEntries
                ? 'Pings you send and mesh traffic you hear will appear here.'
                : searching
                    ? 'Clear the search or try a different repeater ID or name.'
                    : 'Select another ping type above to see more activity.',
          ),
        ),
      );
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            hasEntries ? Icons.search_off : Icons.list_alt,
            size: 48,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 16),
          Text(
            hasEntries && _searchQuery.isNotEmpty
                ? 'No results for \'$_searchQuery\''
                : 'No pings logged yet',
            style: TextStyle(
                color:
                    Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildFilterSegment(
      PingLogType type, String label, int count, Color color,
      {bool isFirst = false, bool isLast = false}) {
    return LogFilterSegment(
      type: type,
      label: label,
      count: count,
      color: color,
      active: _activeFilters.contains(type),
      onTap: () => _toggleFilter(type),
      isFirst: isFirst,
      isLast: isLast,
    );
  }

  static Widget _segmentDivider(BuildContext context) {
    return VerticalDivider(
      width: 1,
      thickness: 1,
      color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.2),
    );
  }

  // ---------------------------------------------------------------------------
  // Type badge
  // ---------------------------------------------------------------------------

  static Widget _buildTypeBadge(BuildContext context, PingLogType type) {
    (String, IconData, Color) badge(PingSymbol symbol, String abbreviation) =>
        (ServerConfig.isAlpha ? symbol.label : abbreviation,
         symbol.icon, symbol.accent(context));

    final (label, icon, color) = switch (type) {
      PingLogType.tx => badge(PingSymbol.flood, 'TX'),
      PingLogType.rx => badge(PingSymbol.received, 'RX'),
      PingLogType.disc => badge(PingSymbol.discovery, 'DISC'),
      PingLogType.trace => badge(PingSymbol.trace, 'TRC'),
      PingLogType.scopes => (ServerConfig.isAlpha ? 'Scope' : 'SCP', Icons.travel_explore,
          PingColors.scopesFor(Theme.of(context).brightness)),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (ServerConfig.isAlpha) ...[
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 3),
        ],
        Text(label, style: TextStyle(
          fontSize: 12, fontWeight: FontWeight.bold, color: color,
        )),
      ]),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared chip builder
  // ---------------------------------------------------------------------------

  static Widget _buildChip(String value, Color color) {
    if (ServerConfig.isAlpha) return ActivitySignalChip(value, color);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        value,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
          fontFamily: 'monospace',
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // TX Card
  // ---------------------------------------------------------------------------

  /// Width of the "Node" column sized from the hex-ID length actually being
  /// rendered. RX paths can carry longer IDs than the global TX hop-byte
  /// setting, so we measure per-card instead of per-session.
  double _nodeColumnWidthForLength(int idLength) {
    if (idLength <= 2) return 60;
    if (idLength <= 4) return 70;
    // 6-char (3-byte) IDs need extra room or the last digit clips on some
    // devices (#383).
    return 88;
  }

  /// DISC rows also show the node type after the ID and info icon.
  double _discNodeColumnWidthForLength(int idLength) {
    if (idLength <= 2) return 70;
    if (idLength <= 4) return 80;
    return 92;
  }

  Widget _noReply(BuildContext context, String message) {
    final text = Text(
      message,
      style: TextStyle(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        fontStyle: FontStyle.italic,
      ),
    );
    if (!ServerConfig.isAlpha) return text;
    return Row(children: [
      Icon(PingSymbol.noReply.icon,
          size: 15, color: PingSymbol.noReply.accent(context)),
      const SizedBox(width: 4),
      Flexible(child: text),
    ]);
  }

  Widget _buildTxCard(BuildContext context, TxLogEntry entry,
      {bool showAmbiguity = false}) {
    final appState = context.read<AppStateProvider>();
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: InkWell(
        onTap: () =>
            appState.navigateToMapCoordinates(entry.latitude, entry.longitude),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildCardHeader(context, PingLogType.tx, entry.timeString,
                  entry.locationString,
                  showAmbiguity: showAmbiguity),
              // Direct echoes table
              if (entry.events.isNotEmpty) ...[
                const SizedBox(height: 10),
                _buildRepeaterTable(context, entry, widget.repeaters),
              ] else if (entry.multiHopEvents.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  'No direct repeats heard',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ],
              // Multi-hop echoes section
              if (entry.multiHopEvents.isNotEmpty) ...[
                const SizedBox(height: 10),
                _buildMultiHopSection(
                    context, entry, widget.repeaters),
              ],
              // No echoes at all
              if (entry.events.isEmpty && entry.multiHopEvents.isEmpty) ...[
                const SizedBox(height: 8),
                _noReply(context, 'No repeaters heard'),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRepeaterTable(
      BuildContext context, TxLogEntry entry, List<Repeater> repeaters) {
    final events = entry.events;
    var maxIdLen = 0;
    for (final e in events) {
      if (e.repeaterId.length > maxIdLen) maxIdLen = e.repeaterId.length;
    }
    final nodeWidth = _nodeColumnWidthForLength(maxIdLen);

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color:
                Theme.of(context).colorScheme.outline.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                SizedBox(
                    width: nodeWidth, child: _tableHeader(context, 'Node')),
                Expanded(child: _tableHeader(context, 'SNR', center: true)),
                Expanded(child: _tableHeader(context, 'RSSI', center: true)),
              ],
            ),
          ),
          Divider(height: 1, color: Theme.of(context).dividerColor),
          ...events.map((event) =>
              _buildTxRepeaterRow(context, entry, event, nodeWidth, repeaters)),
        ],
      ),
    );
  }

  Widget _buildTxRepeaterRow(BuildContext context, TxLogEntry entry, RxEvent event,
      double nodeWidth, List<Repeater> repeaters) {
    final snrColor = _snrColor(event.severity);
    final rssiColor = _rssiColor(event.rssi);
    final isAmbiguous = _isAmbiguousId(event.repeaterId, repeaters);
    return InkWell(
      onTap: () => RepeaterIdChip.showRepeaterPopup(context, event.repeaterId,
          fromLatLng: _logOrigin(entry.latitude, entry.longitude)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            RepeaterIdChip(
                repeaterId: event.repeaterId,
                fontSize: 14,
                width: nodeWidth,
                isAmbiguous: isAmbiguous),
            Expanded(
                child: Center(
                    child: _buildChip(
                        event.snr?.toStringAsFixed(1) ?? '-', snrColor))),
            Expanded(
                child: Center(
                    child: _buildChip(
                        event.rssi != null ? '${event.rssi}' : '-',
                        rssiColor))),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Multi-hop Echo Section (inside TX Card)
  // ---------------------------------------------------------------------------

  Widget _buildMultiHopSection(BuildContext context,
      TxLogEntry entry, List<Repeater> repeaters) {
    final events = entry.multiHopEvents;
    var maxIdLen = 0;
    for (final e in events) {
      if (e.repeaterId.length > maxIdLen) maxIdLen = e.repeaterId.length;
    }
    final nodeWidth = _nodeColumnWidthForLength(maxIdLen);

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
            color:
                Theme.of(context).colorScheme.outline.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(Icons.route, size: 14, color: PingColors.rx),
                const SizedBox(width: 6),
                Text(
                  'Multi-hop Repeats',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: Theme.of(context).dividerColor),
          // Table header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                SizedBox(
                    width: nodeWidth, child: _tableHeader(context, 'Node')),
                Expanded(child: _tableHeader(context, 'SNR', center: true)),
                Expanded(child: _tableHeader(context, 'RSSI', center: true)),
              ],
            ),
          ),
          Divider(height: 1, color: Theme.of(context).dividerColor),
          ...events.map((event) {
            final snrColor = _snrColor(event.severity);
            final rssiColor = _rssiColor(event.rssi);
            final isAmbiguous = _isAmbiguousId(event.repeaterId, repeaters);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  onTap: () => RepeaterIdChip.showRepeaterPopup(
                      context, event.repeaterId,
                      fromLatLng: _logOrigin(entry.latitude, entry.longitude)),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: Row(
                      children: [
                        RepeaterIdChip(
                            repeaterId: event.repeaterId,
                            fontSize: 14,
                            width: nodeWidth,
                            isAmbiguous: isAmbiguous),
                        Expanded(
                            child: Center(
                                child: _buildChip(
                                    event.snr?.toStringAsFixed(1) ?? '-',
                                    snrColor))),
                        Expanded(
                            child: Center(
                                child: _buildChip(
                                    event.rssi != null ? '${event.rssi}' : '-',
                                    rssiColor))),
                      ],
                    ),
                  ),
                ),
                if (event.pathHops.isNotEmpty)
                  Padding(
                    padding:
                        const EdgeInsets.only(left: 10, right: 10, bottom: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Icon(
                            Icons.route,
                            size: 12,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: RxPathChain(
                            hops: event.pathHops,
                            fromLatLng: _logOrigin(entry.latitude, entry.longitude),
                            fontSize: 11,
                          ),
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

  // ---------------------------------------------------------------------------
  // RX Card
  // ---------------------------------------------------------------------------

  Widget _buildRxCard(BuildContext context, RxLogEntry entry,
      {bool showAmbiguity = false}) {
    final appState = context.read<AppStateProvider>();
    final snrColor = _snrColor(entry.severity);
    final rssiColor = _rssiColor(entry.rssi);
    final nodeWidth = _nodeColumnWidthForLength(entry.repeaterId.length);
    final isAmbiguous = _isAmbiguousId(entry.repeaterId, widget.repeaters);

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: InkWell(
        onTap: () =>
            appState.navigateToMapCoordinates(entry.latitude, entry.longitude),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildCardHeader(context, PingLogType.rx, entry.timeString,
                  entry.locationString,
                  showAmbiguity: showAmbiguity),
              const SizedBox(height: 10),
              // Repeater table (single row)
              Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .outline
                          .withValues(alpha: 0.5)),
                ),
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      child: Row(
                        children: [
                          SizedBox(
                              width: nodeWidth,
                              child: _tableHeader(context, 'Node')),
                          Expanded(
                              child:
                                  _tableHeader(context, 'SNR', center: true)),
                          Expanded(
                              child:
                                  _tableHeader(context, 'RSSI', center: true)),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: Theme.of(context).dividerColor),
                    InkWell(
                      onTap: () => RepeaterIdChip.showRepeaterPopup(
                          context, entry.repeaterId,
                          fromLatLng: _logOrigin(entry.latitude, entry.longitude)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        child: Row(
                          children: [
                            RepeaterIdChip(
                                repeaterId: entry.repeaterId,
                                fontSize: 14,
                                width: nodeWidth,
                                isAmbiguous: isAmbiguous),
                            Expanded(
                                child: Center(
                                    child: _buildChip(
                                        entry.snr?.toStringAsFixed(1) ?? '-',
                                        snrColor))),
                            Expanded(
                                child: Center(
                                    child: _buildChip(
                                        entry.rssi != null
                                            ? '${entry.rssi}'
                                            : '-',
                                        rssiColor))),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (entry.pathHops.isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        Icons.route,
                        size: 14,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: RxPathChain(
                        hops: entry.pathHops,
                        fromLatLng: (lat: entry.latitude, lon: entry.longitude),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // DISC Card
  // ---------------------------------------------------------------------------

  Widget _buildDiscCard(BuildContext context, DiscLogEntry entry,
      {bool showAmbiguity = false}) {
    final appState = context.read<AppStateProvider>();
    var maxIdLen = 0;
    for (final node in entry.discoveredNodes) {
      if (node.repeaterId.length > maxIdLen) {
        maxIdLen = node.repeaterId.length;
      }
    }
    final nodeWidth = _discNodeColumnWidthForLength(maxIdLen);

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      child: InkWell(
        onTap: () =>
            appState.navigateToMapCoordinates(entry.latitude, entry.longitude),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildCardHeader(context, PingLogType.disc, entry.timeString,
                  entry.locationString,
                  showAmbiguity: showAmbiguity),
              // Nodes table
              if (entry.discoveredNodes.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  decoration: BoxDecoration(
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.5)),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        child: Row(
                          children: [
                            SizedBox(
                                width: nodeWidth,
                                child: LogTableCellFit(
                                    alignment: Alignment.centerLeft,
                                    child: _tableHeader(context, 'Node'))),
                            Expanded(
                                child: LogTableCellFit(
                                    child: _tableHeader(context, 'RX SNR',
                                        center: true))),
                            Expanded(
                                child: LogTableCellFit(
                                    child: _tableHeader(context, 'RX RSSI',
                                        center: true))),
                            Expanded(
                                child: LogTableCellFit(
                                    child: _tableHeader(context, 'TX SNR',
                                        center: true))),
                          ],
                        ),
                      ),
                      Divider(height: 1, color: Theme.of(context).dividerColor),
                      ...entry.discoveredNodes.map((node) => _buildDiscNodeRow(
                          context, entry, node, nodeWidth, widget.repeaters)),
                    ],
                  ),
                ),
              ] else ...[
                const SizedBox(height: 8),
                _noReply(context, 'No nodes discovered'),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDiscNodeRow(BuildContext context, DiscLogEntry entry, DiscoveredNodeEntry node,
      double nodeWidth, List<Repeater> repeaters) {
    final rxSnrColor = _snrColorFromValue(node.localSnr);
    final rssiColor = _rssiColor(node.localRssi);
    final txSnrColor = PingColors.snrColor(node.remoteSnr.toDouble());
    final isAmbiguous = _isAmbiguousId(node.repeaterId, repeaters);

    return InkWell(
      onTap: () => RepeaterIdChip.showRepeaterPopup(context, node.repeaterId,
          fullHexId: node.pubkeyHex,
          fromLatLng: _logOrigin(entry.latitude, entry.longitude)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            SizedBox(
              width: nodeWidth,
              child: LogTableCellFit(
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RepeaterIdChip(
                        repeaterId: node.repeaterId,
                        fontSize: 14,
                        isAmbiguous: isAmbiguous),
                    Text(
                      node.nodeTypeLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: PingSymbol.discovery.accent(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
                child: LogTableCellFit(
                    child: _buildChip(
                        node.localSnr.toStringAsFixed(1), rxSnrColor))),
            Expanded(
                child: LogTableCellFit(
                    child: _buildChip('${node.localRssi}', rssiColor))),
            Expanded(
                child: LogTableCellFit(
                    child: _buildChip(
                        node.remoteSnr.toStringAsFixed(1), txSnrColor))),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Trace Card
  // ---------------------------------------------------------------------------

  Widget _buildTraceCard(BuildContext context, TraceLogEntry entry,
      {bool showAmbiguity = false}) {
    final colorScheme = Theme.of(context).colorScheme;
    final appState = context.read<AppStateProvider>();

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: colorScheme.surfaceContainerHigh,
      child: InkWell(
        onTap: () =>
            appState.navigateToMapCoordinates(entry.latitude, entry.longitude),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildCardHeader(context, PingLogType.trace, entry.timeString,
                  entry.locationString,
                  showAmbiguity: showAmbiguity),
              // Results table
              if (entry.success) ...[
                const SizedBox(height: 10),
                Container(
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: colorScheme.outline.withValues(alpha: 0.5)),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        child: Row(
                          children: [
                            SizedBox(
                                width: 70,
                                child: _tableHeader(context, 'Node')),
                            Expanded(
                                child: _tableHeader(context, 'RX SNR',
                                    center: true)),
                            Expanded(
                                child: _tableHeader(context, 'RX RSSI',
                                    center: true)),
                            Expanded(
                                child: _tableHeader(context, 'TX SNR',
                                    center: true)),
                          ],
                        ),
                      ),
                      Divider(height: 1, color: Theme.of(context).dividerColor),
                      _buildTraceNodeRow(context, entry, widget.repeaters),
                    ],
                  ),
                ),
              ] else ...[
                const SizedBox(height: 8),
                _noReply(context, 'No response'),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTraceNodeRow(
      BuildContext context, TraceLogEntry entry, List<Repeater> repeaters) {
    final rxSnrColor = _snrColorFromNullableValue(entry.localSnr);
    final rssiColor = _rssiColor(entry.localRssi);
    final txSnrColor = _snrColorFromNullableValue(entry.remoteSnr);
    final isAmbiguous = _isAmbiguousId(entry.targetRepeaterId, repeaters);

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        children: [
          SizedBox(
              width: 70,
              child: RepeaterIdChip(
                  repeaterId: entry.targetRepeaterId,
                  fontSize: 14,
                  isAmbiguous: isAmbiguous)),
          Expanded(
              child: Center(
                  child: _buildChip(
                      entry.localSnr?.toStringAsFixed(1) ?? '-', rxSnrColor))),
          Expanded(
              child: Center(
                  child: _buildChip(
                      entry.localRssi != null ? '${entry.localRssi}' : '-',
                      rssiColor))),
          Expanded(
              child: Center(
                  child: _buildChip(
                      entry.remoteSnr?.toStringAsFixed(1) ?? '-', txSnrColor))),
        ],
      ),
    );
    if (!ServerConfig.isAlpha) return row;
    return InkWell(
      onTap: () => RepeaterIdChip.showRepeaterPopup(
          context, entry.targetRepeaterId,
          fromLatLng: (lat: entry.latitude, lon: entry.longitude)),
      child: row,
    );
  }

  // ---------------------------------------------------------------------------
  // SCP Card
  // ---------------------------------------------------------------------------

  // The AppStateProvider read is deferred into the onTap closure (unlike the
  // other card builders' eager `context.read` at the top of the method) so a
  // widget test that renders only scope entries and never taps a card body
  // needs no Provider ancestor at all.
  Widget _buildScopeCard(BuildContext context, ScopeLogEntry entry,
      {bool showAmbiguity = false}) {
    // Match the exact request, even if the same repeater was queried twice.
    final request = widget.scopeRequests[entry];
    return ScopeLogCard(
      entry: entry,
      request: request,
      showAmbiguity: showAmbiguity,
      onTap: () => context.read<AppStateProvider>().navigateToMapCoordinates(
          request?.latitude ?? entry.latitude,
          request?.longitude ?? entry.longitude,
          scopeRequest: request),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  static Widget _buildCardHeader(BuildContext context, PingLogType type,
      String timeString, String locationString,
      {bool showAmbiguity = false}) {
    final ink = Theme.of(context).colorScheme.onSurfaceVariant;
    final location = <Widget>[
      Icon(Icons.location_on, size: 14, color: ink),
      const SizedBox(width: 2),
      Text(locationString, style: TextStyle(
        fontSize: 12, color: ink, fontFamily: 'monospace',
      )),
    ];
    final leading = <Widget>[
      _buildTypeBadge(context, type),
      if (showAmbiguity) ...[
        const SizedBox(width: 2),
        Tooltip(
          message: 'Repeater ID matches multiple nodes',
          child: Icon(Icons.help_outline,
              size: 14, color: Colors.amber.shade700),
        ),
      ],
      const SizedBox(width: 6),
      Text(
        timeString,
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          fontFamily: 'monospace',
          color: Theme.of(context).colorScheme.onSurface,
        ),
      ),
    ];
    if (!ServerConfig.isAlpha) {
      return Row(children: [...leading, const Spacer(), ...location]);
    }
    return Row(children: [
      Expanded(child: LogTableCellFit(
        alignment: Alignment.centerLeft,
        child: Row(mainAxisSize: MainAxisSize.min, children: leading),
      )),
      const SizedBox(width: 8),
      Expanded(child: LogTableCellFit(
        alignment: Alignment.centerRight,
        child: Row(mainAxisSize: MainAxisSize.min, children: location),
      )),
    ]);
  }

  static Widget _tableHeader(BuildContext context, String text,
      {bool center = false}) {
    return Text(
      text,
      textAlign: center ? TextAlign.center : TextAlign.left,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }

  static Color _snrColor(SnrSeverity? severity) {
    return switch (severity) {
      SnrSeverity.poor => PingColors.signalBad,
      SnrSeverity.fair => PingColors.signalMedium,
      SnrSeverity.good => PingColors.signalGood,
      null => Colors.grey,
    };
  }

  static Color _snrColorFromValue(double snr) => PingColors.snrColor(snr);

  static Color _snrColorFromNullableValue(double? snr) {
    if (snr == null) return Colors.grey;
    return PingColors.snrColor(snr);
  }

  static Color _rssiColor(int? rssi) {
    if (rssi == null) return Colors.grey;
    return PingColors.rssiColor(rssi);
  }
}

// =============================================================================
// Filter/search helpers usable without a live AppStateProvider
// =============================================================================

/// The entries in [entries] whose type is in [activeFilters], in the same
/// order. What toggling a segment on the filter row does to the list.
List<UnifiedPingLogEntry> filterUnifiedPingLog(
        List<UnifiedPingLogEntry> entries, Set<PingLogType> activeFilters) =>
    entries.where((e) => activeFilters.contains(e.type)).toList();

/// Whether a logged scope request matches [query]: the repeater id and the
/// outcome words case-insensitively, a scope name case-sensitively (scope
/// names are case-sensitive on the mesh). An empty query always matches.
bool scopeEntryMatchesSearch(ScopeLogEntry entry, String query) {
  if (query.isEmpty) return true;
  final lower = query.toLowerCase();
  if (entry.repeaterId.toLowerCase().startsWith(lower)) return true;
  if (ServerConfig.isAlpha &&
      (scopeStatus(entry.outcome).toLowerCase().contains(lower) ||
          (entry.scopes ?? const <String>[]).any((name) => scopeLabel(name).contains(query)))) {
    return true;
  }
  if ((entry.scopes ?? const <String>[]).any((name) => name.contains(query))) {
    return true;
  }
  return entry.outcome.label.toLowerCase().contains(lower);
}

/// Assembles the full "Copy CSV" export (the unfiltered path taken when no
/// search is active): one `--- X Log ---` section per non-empty list,
/// blank-line separated. TX/RX/DISC/TRC rows are the bare `LogEntry.toCsv()`
/// (the section header already names the type); SCP rows carry the `SCOPES,`
/// prefix so they read identically to what the searched/filtered export
/// produces through `UnifiedPingLogEntry.toCsv()` for the same entry. Pure
/// and Provider-free so the export format is unit-testable without a live
/// AppStateProvider.
String buildAllPingsCsv({
  required List<TxLogEntry> tx,
  required List<RxLogEntry> rx,
  required List<DiscLogEntry> disc,
  required List<TraceLogEntry> trace,
  required List<ScopeLogEntry> scopes,
}) {
  final buffer = StringBuffer();

  if (tx.isNotEmpty) {
    buffer.writeln('--- TX Log ---');
    buffer.writeln('timestamp,latitude,longitude,power_dbm,events');
    for (final entry in tx) {
      buffer.writeln(entry.toCsv());
    }
    buffer.writeln();
  }

  if (rx.isNotEmpty) {
    buffer.writeln('--- RX Log ---');
    buffer.writeln(
        'timestamp,repeater_id,snr,rssi,path_length,header,latitude,longitude,path_hops');
    for (final entry in rx) {
      buffer.writeln(entry.toCsv());
    }
    buffer.writeln();
  }

  if (disc.isNotEmpty) {
    buffer.writeln('--- DISC Log ---');
    buffer.writeln('timestamp,latitude,longitude,noisefloor,node_count,nodes');
    for (final entry in disc) {
      buffer.writeln(entry.toCsv());
    }
    buffer.writeln();
  }

  if (trace.isNotEmpty) {
    buffer.writeln('--- TRC Log ---');
    buffer.writeln(
        'timestamp,target_repeater,local_snr,local_rssi,remote_snr,latitude,longitude,noisefloor,success');
    for (final entry in trace) {
      buffer.writeln(entry.toCsv());
    }
    buffer.writeln();
  }

  if (scopes.isNotEmpty) {
    buffer.writeln('--- SCP Log ---');
    buffer.writeln(
        'type,timestamp,latitude,longitude,repeater_id,outcome,scopes');
    for (final entry in scopes) {
      buffer.writeln('SCOPES,${entry.toCsv()}');
    }
  }

  return buffer.toString();
}

// =============================================================================
// SCP filter segment and card, Provider-free
// =============================================================================

/// One segment of the TX/RX/DISC/TRC/SCP filter row. Presentational only:
/// [active] and [onTap] are owned by `_AllPingsTabState`, so this renders (and
/// is testable) without a live `AppStateProvider`.
class LogFilterSegment extends StatelessWidget {
  final PingLogType type;
  final String label;
  final int count;
  final Color color;
  final bool active;
  final VoidCallback onTap;
  final bool isFirst;
  final bool isLast;

  const LogFilterSegment({
    super.key,
    required this.type,
    required this.label,
    required this.count,
    required this.color,
    required this.active,
    required this.onTap,
    this.isFirst = false,
    this.isLast = false,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7),
          color: active ? color.withValues(alpha: 0.12) : Colors.transparent,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active
                      ? color
                      : Theme.of(context)
                          .colorScheme
                          .onSurfaceVariant
                          .withValues(alpha: 0.6),
                ),
              ),
              if (count > 0) ...[
                const SizedBox(width: 4),
                Container(
                  constraints:
                      const BoxConstraints(minWidth: 18, minHeight: 16),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                  decoration: BoxDecoration(
                    color: active
                        ? color
                        : Theme.of(context)
                            .colorScheme
                            .onSurfaceVariant
                            .withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    count > 99 ? '99+' : count.toString(),
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: ServerConfig.isAlpha && active &&
                              color.computeLuminance() > 0.18
                          ? Colors.black
                          : Colors.white,
                      height: 1.0,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The SCP card for one logged scope request. Provider-free (unlike the other
/// per-type card builders, which are private methods on `_AllPingsTabState`
/// that read `context.read<AppStateProvider>()` themselves): the whole-card
/// tap is handed in as [onTap] so this renders in a widget test without a
/// live `AppStateProvider`. `_AllPingsTabState._buildScopeCard` supplies the
/// same `navigateToMapCoordinates` tap every other card uses.
class ScopeLogCard extends StatelessWidget {
  final ScopeLogEntry entry;
  final ScopeMarker? request;
  final bool showAmbiguity;
  final VoidCallback onTap;

  const ScopeLogCard({
    super.key,
    required this.entry,
    this.request,
    this.showAmbiguity = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scopes = entry.scopes;
    final lat = request?.latitude ?? entry.latitude;
    final lon = request?.longitude ?? entry.longitude;
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: ServerConfig.isAlpha
          ? colorScheme.surface
          : colorScheme.surfaceContainerHigh,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _AllPingsTabState._buildCardHeader(context, PingLogType.scopes,
                  entry.timeString, '${lat.toStringAsFixed(5)},${lon.toStringAsFixed(5)}',
                  showAmbiguity: showAmbiguity),
              const SizedBox(height: 10),
              if (ServerConfig.isAlpha)
                ScopeResult(entry: entry, repeaterId: entry.repeaterId,
                    latitude: lat, longitude: lon)
              else ...[
                InkWell(
                  onTap: () => RepeaterIdChip.showRepeaterPopup(
                      context, entry.repeaterId,
                      fullHexId: entry.pubkeyHex,
                      fromLatLng: _logOrigin(entry.latitude, entry.longitude)),
                  child:
                      RepeaterIdChip(repeaterId: entry.repeaterId, fontSize: 14),
                ),
                const SizedBox(height: 8),
                Text(
                  entry.outcome.label,
                  style: TextStyle(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                if (scopes != null) ...[
                  const SizedBox(height: 8),
                  if (scopes.isEmpty)
                    Text(
                      'Carries no scopes',
                      style: TextStyle(
                        fontSize: 12,
                        fontStyle: FontStyle.italic,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    )
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: scopes
                          .map((name) => _AllPingsTabState._buildChip(name,
                              PingColors.scopesFor(Theme.of(context).brightness)))
                          .toList(),
                    ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// Error Log Tab (unchanged)
// =============================================================================

class _ErrorLogTab extends StatefulWidget {
  final List<UserErrorEntry> entries;

  const _ErrorLogTab({required this.entries});

  @override
  State<_ErrorLogTab> createState() => _ErrorLogTabState();
}

class _ErrorLogTabState extends State<_ErrorLogTab> {
  /// See [_AllPingsTabState._scrollController].
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    if (entries.isEmpty) {
      if (ServerConfig.isAlpha) {
        return const Center(
          child: SingleChildScrollView(
            primary: false,
            child: AlphaEmptyState(
              icon: Icons.check_circle_outline,
              title: 'No errors logged',
              message: 'Session messages and warnings will appear here.',
            ),
          ),
        );
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.check_circle_outline,
                size: 48, color: Colors.green),
            const SizedBox(height: 16),
            Text('No errors logged',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
        ),
      );
    }

    return Scrollbar(
      controller: _scrollController,
      interactive: true,
      child: ListView.builder(
        controller: _scrollController,
        padding: const EdgeInsets.all(16),
        itemCount: entries.length,
        itemBuilder: (context, index) {
          // Most recent first
          final entry = entries[entries.length - 1 - index];
          return _buildErrorEntry(context, entry);
        },
      ),
    );
  }

  Widget _buildErrorEntry(BuildContext context, UserErrorEntry entry) {
    IconData icon;
    Color color;
    switch (entry.severity) {
      case ErrorSeverity.info:
        icon = Icons.info_outline;
        color = Colors.blue;
      case ErrorSeverity.warning:
        icon = Icons.warning_amber_outlined;
        color = Colors.orange;
      case ErrorSeverity.error:
        icon = Icons.error_outline;
        color = Colors.red;
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(entry.message),
        subtitle: Text(
          entry.timeString,
          style: TextStyle(
            fontSize: 12,
            fontFamily: 'monospace',
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
