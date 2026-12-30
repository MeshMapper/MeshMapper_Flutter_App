import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';

import '../utils/alpha_actions.dart';
import '../models/repeater.dart';
import '../providers/app_state_provider.dart';
import '../services/gps_service.dart';
import '../utils/distance_formatter.dart';
import '../utils/ping_colors.dart';
import '../utils/public_key.dart';
import '../utils/repeater_marker_style.dart';
import '../services/repeater_admin/repeater_admin_models.dart';
import 'app_toast.dart';
import 'map_widget.dart' show MapRepeaterChip;
import 'repeater_admin_sheet.dart';

/// Show a bottom sheet repeater picker and return the selected repeater.
/// [include], when given, limits the list to the repeaters it accepts, so a
/// caller never offers one it would then have to refuse.
Future<Repeater?> showRepeaterPicker(
  BuildContext context, {
  bool Function(Repeater repeater)? include,
}) {
  return showModalBottomSheet<Repeater>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (context) => DraggableScrollableSheet(
      initialChildSize: 0.95,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) => _RepeaterPickerBody(
        scrollController: scrollController,
        include: include,
      ),
    ),
  );
}

class _RepeaterPickerBody extends StatefulWidget {
  final ScrollController scrollController;
  final bool Function(Repeater repeater)? include;

  const _RepeaterPickerBody({required this.scrollController, this.include});

  @override
  State<_RepeaterPickerBody> createState() => _RepeaterPickerBodyState();
}

class _RepeaterPickerBodyState extends State<_RepeaterPickerBody> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    final include = widget.include;
    final repeaters = include == null
        ? appState.repeaters
        : appState.repeaters.where(include).toList();
    final position = appState.currentPosition;
    final isImperial = appState.preferences.isImperial;
    final colorScheme = Theme.of(context).colorScheme;

    final filtered = _filterAndSort(repeaters, position, _query.toLowerCase());

    return Column(
      children: [
        // Drag handle
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 4),
          child: Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        // Header
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.cell_tower, size: 20, color: colorScheme.primary),
              const SizedBox(width: 8),
              Text(
                'Select Repeater',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: colorScheme.onSurface,
                ),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => Navigator.pop(context),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
        // Search field
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            controller: _searchController,
            decoration: InputDecoration(
              hintText: 'Search by name or hex ID...',
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _query.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    )
                  : null,
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            onChanged: (value) => setState(() => _query = value),
          ),
        ),
        // Count label
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Showing ${filtered.length} of ${repeaters.length} repeaters',
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const Divider(height: 1),
        // List
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(
                      repeaters.isEmpty
                          ? 'No repeaters available'
                          : 'No repeaters match your search',
                      style: TextStyle(
                        fontSize: 14,
                        fontStyle: FontStyle.italic,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              : ListView.builder(
                  controller: widget.scrollController,
                  itemCount: filtered.length,
                  itemBuilder: (context, index) {
                    final r = filtered[index];
                    return _RepeaterTile(
                      repeater: r,
                      position: position,
                      isImperial: isImperial,
                      onTap: () => Navigator.pop(context, r),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _RepeaterTile extends StatelessWidget {
  final Repeater repeater;
  final Position? position;
  final bool isImperial;
  final VoidCallback onTap;

  const _RepeaterTile({
    required this.repeater,
    required this.position,
    required this.isImperial,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isActive = repeater.isActive;
    final badgeColor =
        isActive ? PingColors.repeaterActive : PingColors.repeaterDead;
    final statusIcon = isActive ? Icons.circle : Icons.circle_outlined;

    // Distance text
    String? distanceText;
    if (position != null) {
      final meters = GpsService.distanceBetween(
        position!.latitude,
        position!.longitude,
        repeater.lat,
        repeater.lon,
      );
      if (meters < 1000) {
        distanceText = formatMeters(meters, isImperial: isImperial);
      } else {
        distanceText = formatKilometers(meters / 1000, isImperial: isImperial);
      }
    }

    // Always show 4-byte (8-char) hex ID for identification
    final displayHex = repeater.hexId.length >= 8
        ? repeater.hexId.substring(0, 8).toUpperCase()
        : repeater.hexId.toUpperCase();

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            // Hex badge
            Container(
              constraints: const BoxConstraints(minWidth: 28),
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 5),
              decoration: BoxDecoration(
                color: badgeColor,
                borderRadius: BorderRadius.circular(14),
              ),
              alignment: Alignment.center,
              child: Text(
                displayHex,
                style: TextStyle(
                  fontSize: displayHex.length > 4 ? 8 : 10,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                  fontFamily: 'monospace',
                ),
              ),
            ),
            const SizedBox(width: 12),
            // Name + distance
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    repeater.name,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: colorScheme.onSurface,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (distanceText != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.near_me,
                            size: 10,
                            color: colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            distanceText,
                            style: TextStyle(
                              fontSize: 11,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            // Active/Stale chip (icon + text for colorblind accessibility)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: badgeColor.withValues(alpha: 0.4)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(statusIcon, size: 8, color: badgeColor),
                  const SizedBox(width: 4),
                  Text(
                    isActive ? 'Active' : 'Stale',
                    style: TextStyle(
                      fontSize: 11,
                      color: badgeColor,
                      fontWeight: FontWeight.w600,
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
}

List<Repeater> _filterAndSort(
    List<Repeater> repeaters, Position? position, String q) {
  List<Repeater> filtered;
  if (q.isNotEmpty) {
    filtered = repeaters
        .where((r) =>
            r.name.toLowerCase().contains(q) ||
            r.hexId.toLowerCase().startsWith(q))
        .toList();
  } else {
    filtered = List.of(repeaters);
  }

  // When searching, a hex-prefix match is almost always the intended result,
  // so it must rank above a repeater that merely has the query somewhere in
  // its name. Without this, an active/closer name match sorts to the top and
  // looks like the search returned the wrong ID (e.g. "6a" surfacing "63"
  // because that node's name contains "6a") (#382).
  int hexRank(Repeater r) =>
      q.isNotEmpty && r.hexId.toLowerCase().startsWith(q) ? 0 : 1;

  // Sort: hex-prefix matches first, then active, then by distance (if GPS),
  // then alphabetically
  filtered.sort((a, b) {
    // Hex-prefix matches first (only affects ordering while searching)
    final byRelevance = hexRank(a).compareTo(hexRank(b));
    if (byRelevance != 0) return byRelevance;
    // Active first
    if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
    // By distance if GPS available
    if (position != null) {
      final distA = GpsService.distanceBetween(
        position.latitude,
        position.longitude,
        a.lat,
        a.lon,
      );
      final distB = GpsService.distanceBetween(
        position.latitude,
        position.longitude,
        b.lat,
        b.lon,
      );
      return distA.compareTo(distB);
    }
    // Alphabetically
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  });

  return filtered;
}

/// A choice stays local to this sheet until the user confirms Trace.
/// Admin always returns a specific full key, never the search text.
typedef _Choice = ({String id, Repeater? repeater});

Future<void> showDrivePicker(BuildContext context,
    {bool admin = false, Repeater? initial}) async {
  final app = context.read<AppStateProvider>();
  final switching = app.isTargetedModeRunning;
  final oldTarget = app.targetRepeaterId;
  final width = app.traceHopBytes * 2;
  final companion = app.antennaSetupConnection;
  final choice = await showModalBottomSheet<_Choice>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).brightness == Brightness.dark
        ? const Color(0xff1e293b)
        : Theme.of(context).colorScheme.surface,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (context) => _DrivePicker(
        app: app,
        admin: admin,
        width: width,
        switching: switching,
        initial: initial),
  );
  if (choice == null || !context.mounted) return;
  final key = choice.repeater?.hexId;
  final local = key == null
      ? null
      : app.repeaters
          .where((r) => r.hexId.toUpperCase() == key.toUpperCase())
          .firstOrNull;
  if (app.antennaSetupConnection != companion ||
      (key != null && local == null) ||
      !app.isConnected) {
    AppToast.error(context, 'Connection or repeater changed. Choose again.');
    return;
  }
  if (admin) {
    if (local != null && isFullPublicKey(local.hexId)) {
      await showRepeaterAdminSheet(context, RepeaterTarget.fromRepeater(local),
          onBack: () => showDrivePicker(context, admin: true));
    }
    return;
  }
  if (width != app.traceHopBytes * 2 ||
      (switching && oldTarget != app.targetRepeaterId) ||
      !await app.applyTraceTarget(choice.id,
          switching: switching, fullKey: key)) {
    if (context.mounted) {
      AppToast.error(
          context, 'Trace unavailable. Check the radio and try again.');
    }
  }
}

class _DrivePicker extends StatefulWidget {
  const _DrivePicker(
      {required this.app,
      required this.admin,
      required this.width,
      required this.switching,
      this.initial});
  final AppStateProvider app;
  final bool admin;
  final int width;
  final bool switching;
  final Repeater? initial;

  @override
  State<_DrivePicker> createState() => _DrivePickerState();
}

class _DrivePickerState extends State<_DrivePicker> {
  String query = '';
  late final List<Repeater> candidates;
  late final Position? position;
  late final String? current;
  _Choice? picked;
  _Choice? recent;

  _Choice choice(Repeater r) => (
        id: widget.admin
            ? r.hexId
            : r.hexId.substring(0, widget.width).toUpperCase(),
        repeater: r
      );

  @override
  void initState() {
    super.initState();
    final app = widget.app;
    position = app.currentPosition;
    current = app.targetRepeaterId?.toUpperCase();
    candidates = app.repeaters
        .where((r) => widget.admin
            ? isFullPublicKey(r.hexId)
            : r.hexId.length >= widget.width &&
                RegExp(r'^[a-fA-F0-9]+$').hasMatch(r.hexId))
        .toList();
    final key = (widget.initial?.hexId ?? app.recentRepeaterKey)?.toUpperCase();
    final last =
        candidates.where((r) => r.hexId.toUpperCase() == key).firstOrNull;
    if (last != null && (!widget.switching || choice(last).id == current)) {
      recent = choice(last);
    } else if (!widget.admin &&
        current != null &&
        current!.length == widget.width) {
      recent = (id: current!, repeater: null);
    }
    picked = recent;
  }

  void search(String text) {
    setState(() {
      query = text.trim().toLowerCase();
      picked = query.isEmpty ? recent : null;
      if (!widget.admin &&
          query.length == widget.width &&
          RegExp(r'^[a-f0-9]+$').hasMatch(query)) {
        picked = (id: query.toUpperCase(), repeater: null);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final tint = AlphaActions.tools(context);
    final admin = widget.admin;
    final switching = widget.switching;
    final top = query.isEmpty ? recent : null;
    final rows = _filterAndSort(candidates, position, query);
    if (top?.repeater != null) rows.remove(top!.repeater);
    final manual =
        query.isNotEmpty && picked != null && picked!.repeater == null;
    final enabled = picked != null && (!switching || picked!.id != current);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final title = admin
        ? 'Repeater admin'
        : switching
            ? 'Change trace target'
            : 'Trace repeater';
    final heading =
        TextStyle(fontSize: 14, color: tint, fontWeight: FontWeight.w600);
    final count = rows.length + (top != null ? 1 : 0);
    final list = ListView.builder(
        shrinkWrap: true,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: count == 0 ? 1 : count,
        itemBuilder: (context, i) {
          if (count == 0) {
            return Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Text(admin
                    ? 'No matching repeaters with a full key.'
                    : manual
                        ? 'Trace ID · ${picked!.id}'
                        : 'Choose a repeater or enter ${widget.width} hex characters.'));
          }
          final first = top != null && i == 0;
          final node = first ? top : choice(rows[i - (top == null ? 0 : 1)]);
          final r = node.repeater;
          final selected = picked == node;
          final group = first
              ? (switching
                  ? 'Tracing now'
                  : widget.initial != null
                      ? 'Selected'
                      : 'Recent')
              : i == (top == null ? 0 : 1) && query.isEmpty
                  ? (position == null ? 'Repeaters' : 'Nearby')
                  : null;
          final distance = r == null || position == null
              ? null
              : GpsService.distanceBetween(
                  position!.latitude, position!.longitude, r.lat, r.lon);
          final imperial = widget.app.preferences.isImperial;
          final detail = distance == null
              ? null
              : distance < 1000
                  ? formatMeters(distance, isImperial: imperial)
                  : formatKilometers(distance / 1000, isImperial: imperial);
          final hex = r?.displayHexId() ?? node.id;
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (group != null)
                  Padding(
                      padding: const EdgeInsets.only(top: 14, bottom: 3),
                      child: Text(group, style: heading))
                else if (i > 0)
                  Divider(height: 1, color: scheme.outline),
                InkWell(
                    onTap: () {
                      if (admin) {
                        Navigator.pop(context, node);
                      } else {
                        setState(() => picked = node);
                      }
                    },
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 58),
                        child: Row(children: [
                          SizedBox(
                              width: 76,
                              child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Semantics(
                                      label: hex,
                                      child: MapRepeaterChip(
                                          hex: hex,
                                          accent: r?.isDead == true
                                              ? PingColors.repeaterDead
                                              : r?.isNew == true
                                                  ? PingColors.repeaterNew
                                                  : PingColors.repeaterActive,
                                          bodyRadius: RepeaterMarkerStyle
                                              .chipCornerRadius,
                                          isNew: r?.isNew ?? false)))),
                          const SizedBox(width: 8),
                          Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                Text(r?.name ?? 'Entered ID',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w500)),
                                if (detail != null)
                                  Text(detail,
                                      style: TextStyle(
                                          fontSize: 13,
                                          color: scheme.onSurfaceVariant)),
                              ])),
                          Semantics(
                              selected: admin ? null : selected,
                              child: Icon(
                                  admin
                                      ? Icons.chevron_right
                                      : selected
                                          ? Icons.check_circle
                                          : Icons.radio_button_unchecked,
                                  size: 21,
                                  color: !admin && selected
                                      ? tint
                                      : scheme.onSurfaceVariant)),
                        ]))),
              ]);
        });
    final action = switching
        ? enabled
            ? 'Switch to ${picked!.id}'
            : 'Change target'
        : manual
            ? 'Start Trace · ${picked!.id}'
            : 'Start Trace';
    return Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SafeArea(
            top: false,
            child: LayoutBuilder(builder: (context, bounds) {
              final short = bounds.maxHeight < 300;
              final content = Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    if (!short) ...[
                      Container(
                          height: 4,
                          width: 36,
                          decoration: BoxDecoration(
                              color: scheme.onSurfaceVariant,
                              borderRadius: BorderRadius.circular(4))),
                      Row(children: [
                        Icon(
                            admin
                                ? Icons.admin_panel_settings_outlined
                                : Icons.route,
                            color: tint,
                            size: 22),
                        const SizedBox(width: 10),
                        Expanded(
                            child: Text(title,
                                style: const TextStyle(
                                    fontSize: 20,
                                    letterSpacing: -.3,
                                    fontWeight: FontWeight.w600))),
                        CloseButton(onPressed: () => Navigator.pop(context)),
                      ]),
                    ],
                    TextField(
                        onChanged: search,
                        autocorrect: false,
                        enableSuggestions: false,
                        textInputAction: TextInputAction.done,
                        decoration: InputDecoration(
                            filled: true,
                            fillColor: dark
                                ? const Color(0xff10192c)
                                : scheme.surfaceContainerHigh,
                            hintText: admin
                                ? 'Search by name or ID'
                                : 'Search by name or enter a hex ID',
                            hintStyle: const TextStyle(fontSize: 14),
                            isDense: true,
                            prefixIcon: const Icon(Icons.search, size: 20),
                            border: OutlineInputBorder(
                                borderSide: BorderSide.none,
                                borderRadius: BorderRadius.circular(12)))),
                    Flexible(
                        child: ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 316),
                            child: list)),
                    if (!admin) ...[
                      Divider(height: 20, color: scheme.outline),
                      SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xff6543a5),
                                  foregroundColor: Colors.white,
                                  minimumSize: const Size(0, 48),
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(13))),
                              icon: const Icon(Icons.route, size: 19),
                              label: FittedBox(fit: BoxFit.scaleDown, child: Text(action)),
                              onPressed: enabled
                                  ? () => Navigator.pop(context, picked)
                                  : null)),
                    ],
                  ]));
              // Landscape keyboards can leave less space than the search field
              // and confirmation button combined. Keep both reachable.
              return bounds.maxHeight < 230
                  ? SingleChildScrollView(child: SizedBox(height: 260, child: content))
                  : content;
            })));
  }
}
