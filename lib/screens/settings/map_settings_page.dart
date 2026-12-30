import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';

import '../../models/user_preferences.dart';
import '../../providers/app_state_provider.dart';
import '../../services/offline_map_service.dart';
import '../../services/server_config.dart';
import '../../utils/coverage_tile_palette.dart';
import '../../utils/gps_marker_colors.dart';
import '../../utils/ping_colors.dart';
import '../../utils/ping_symbol.dart';
import '../../utils/repeater_marker_style.dart';
import '../../widgets/gps_info_chip.dart';
import '../../widgets/map_widget.dart'
    show MapRepeaterChip, gpsMarkerPainters;
import '../offline_maps_screen.dart';
import 'repeater_nicknames_page.dart';
import 'settings_section_card.dart';

part 'map_settings_options.dart';
part 'map_settings_preview.dart';

/// Settings folder: Map.
class MapSettingsPage extends StatelessWidget {
  const MapSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppStateProvider>();
    if (ServerConfig.isAlpha) return _mapOverview(context, appState);
    final prefs = appState.preferences;
    final nicknameCount = appState.repeaterNicknameCount;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 40,
        title: const Text('Map', style: TextStyle(fontSize: 18)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          SettingsSectionCard(title: 'Map Tiles', children: [
            if (!kIsWeb)
              ListTile(
                leading: const Icon(Icons.download_for_offline),
                title: const Text('Offline Maps'),
                subtitle: const Text('Download map areas for offline use'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const OfflineMapsScreen(),
                    ),
                  );
                },
              ),
            SwitchListTile(
              secondary:
                  Icon(prefs.mapTilesEnabled ? Icons.cloud : Icons.cloud_off),
              title: const Text('Use Downloaded Tiles Only'),
              subtitle: Text(prefs.mapTilesEnabled
                  ? 'Online tiles load normally'
                  : 'Only downloaded areas are shown. The coverage overlay is hidden.'),
              value: !prefs.mapTilesEnabled,
              onChanged: (value) {
                appState
                    .updatePreferences(prefs.copyWith(mapTilesEnabled: !value));
              },
            ),
          ]),
          SettingsSectionCard(title: 'Coverage Overlay', children: [
            if (!prefs.mapTilesEnabled)
              const ListTile(
                leading: Icon(Icons.layers_clear),
                subtitle: Text('Hidden while Use Downloaded Tiles Only is on'),
              ),
            if (prefs.mapTilesEnabled)
              ListTile(
                leading: const Icon(Icons.opacity),
                title: const Text('Coverage Overlay Opacity'),
                subtitle: Slider(
                  value: prefs.coverageOverlayOpacity.clamp(0.3, 1.0),
                  min: 0.3,
                  max: 1.0,
                  divisions: 7,
                  label: '${(prefs.coverageOverlayOpacity * 100).round()}%',
                  onChanged: (value) =>
                      appState.setCoverageOverlayOpacity(value),
                ),
                trailing:
                    Text('${(prefs.coverageOverlayOpacity * 100).round()}%'),
              ),
            if (prefs.mapTilesEnabled)
              ListTile(
                leading: const Icon(Icons.grid_on),
                title: const Text('Grid Mode'),
                subtitle: Text(prefs.coverageGridSize == 100
                    ? 'Detailed (More detailed cells, non grouped repeaters)'
                    : 'Simplified (Merged cells, grouped repeaters)'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _showCoverageGridSelector(context, appState),
              ),
            ListTile(
              leading: const Icon(Icons.visibility),
              title: const Text('Color Vision'),
              subtitle: Text(_colorVisionLabel(prefs.colorVisionType)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _showColorVisionSelector(context, appState),
            ),
            // Its own setter, not updatePreferences: the selected repeater's
            // lines update in place, with no map rebuild.
            SwitchListTile(
              secondary: const Icon(Icons.hub),
              title: const Text('Repeater Coverage Lines'),
              subtitle: const Text(
                  'Dashed lines from a selected repeater to the squares that heard it'),
              value: prefs.showRepeaterCoverageLines,
              onChanged: appState.setShowRepeaterCoverageLines,
            ),
          ]),
          SettingsSectionCard(title: 'Markers', children: [
            ListTile(
              leading: const Icon(Icons.place),
              title: const Text('Map Marker Style'),
              subtitle: Text(_markerStyleLabel(prefs.markerStyle)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _showMarkerStyleSelector(context, appState),
            ),
            ListTile(
              leading: const Icon(Icons.my_location),
              title: const Text('GPS Marker'),
              subtitle: Text(_gpsMarkerLabel(prefs.gpsMarkerStyle)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _showGpsMarkerSelector(context, appState),
            ),
            ListTile(
              leading: const Icon(Icons.palette),
              title: const Text('GPS Marker Color'),
              subtitle: Text(_gpsMarkerColorLabel(prefs.gpsMarkerColor)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => _showGpsMarkerColorSelector(context, appState),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.cell_tower),
              title: const Text('Top Heard on Map'),
              subtitle: const Text('Strongest repeaters from the last ping'),
              value: prefs.showTopRepeaters,
              onChanged: (value) {
                appState
                    .updatePreferences(prefs.copyWith(showTopRepeaters: value));
              },
            ),
            if (prefs.showTopRepeaters) ...[
              ListTile(
                leading: const Icon(Icons.format_list_numbered),
                title: const Text('Top Heard Rows'),
                subtitle: Text('${prefs.topHeardRows} rows'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _showTopHeardRowsSelector(context, appState),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.badge_outlined),
                title: const Text('Repeater Names in Top Heard'),
                subtitle: const Text('Names instead of hex IDs'),
                value: prefs.topHeardShowNames,
                onChanged: (value) {
                  appState.updatePreferences(
                      prefs.copyWith(topHeardShowNames: value));
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.text_increase),
                title: const Text('Larger Top Heard Overlay'),
                subtitle: const Text(
                    'Increase the size of the overlay for easier reading'),
                value: prefs.largerTopRepeaters,
                onChanged: (value) {
                  appState.updatePreferences(
                      prefs.copyWith(largerTopRepeaters: value));
                },
              ),
            ],
            ListTile(
              leading: const Icon(Icons.label_outline),
              title: const Text('Repeater Nicknames'),
              subtitle: Text(nicknameCount == 0
                  ? 'Your own short names for Top Heard'
                  : nicknameCount == 1
                      ? '1 nickname'
                      : '$nicknameCount nicknames'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const RepeaterNicknamesPage(),
                  ),
                );
              },
            ),
          ]),
        ],
      ),
    );
  }

  Widget _mapOverview(BuildContext context, AppStateProvider app) {
    final prefs = app.preferences;
    final count = app.repeaterNicknameCount;
    final grid = prefs.coverageGridSize == 100
        ? 'Detailed · 100 m'
        : 'Simplified · 300 m';
    final palette = _paletteName(prefs.colorVisionType);
    final style = prefs.gpsMarkerStyle;
    final gpsColor = _gpsColorName(style, prefs.gpsMarkerColor);

    return _MapPage(title: 'Map', children: [
      SettingsSectionCard(title: 'Map Tiles', children: [
        if (kIsWeb)
          const DownloadedTilesSwitch()
        else
          Selector<OfflineMapService, int?>(
            selector: (_, service) =>
                service.initialized ? service.regions.length : null,
            builder: (_, areas, __) => _MapLink(
              Icons.download_for_offline,
              'Offline Maps',
              !prefs.mapTilesEnabled
                  ? 'Offline tiles only'
                  : switch (areas) {
                      null => 'Manage saved areas',
                      0 => 'No saved areas',
                      1 => '1 saved area',
                      _ => '$areas saved areas',
                    },
              const OfflineMapsScreen(),
            ),
          ),
      ]),
      SettingsSectionCard(title: 'Coverage Overlay', children: [
        if (!prefs.mapTilesEnabled)
          const ListTile(
            leading: Icon(Icons.layers_clear),
            title: Text(kIsWeb
                ? 'Coverage is hidden.'
                : 'Coverage is hidden while using offline tiles.'),
          )
        else ...[
          SwitchListTile(
            secondary: const Icon(Icons.layers_outlined),
            title: const Text('Recent Only'),
            subtitle: const Text(
                'Show coverage from the last ${AppStateProvider.recentOnlyDays} days.'),
            value: prefs.smartPingRecentCoverageOnly,
            onChanged: app.setRecentCoverageOnly,
          ),
          ListTile(
            leading: const Icon(Icons.grid_on),
            title: const Text('Grid Mode'),
            subtitle: Text('$grid\nAuto Skip uses this grid.'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _showCoverageGridSelector(context, app),
          ),
        ],
        _MapLink(
            Icons.visibility,
            'Coverage Appearance',
            '$palette · ${(prefs.coverageOverlayOpacity * 100).round()}%',
            _CoverageAppearance(prefs)),
      ]),
      SettingsSectionCard(title: 'Markers', children: [
        SwitchListTile(
          secondary: const Icon(Icons.circle_outlined),
          title: const Text('Show Deferred Markers'),
          subtitle: Text(app.autoPingEnabled
              ? 'Stop auto-ping to change this setting.'
              : 'Show hollow circles where Auto Skip held a ping.'),
          value: prefs.showDeferredMarkers,
          onChanged: app.autoPingEnabled
              ? null
              : (value) => app.updatePreferences(
                  prefs.copyWith(showDeferredMarkers: value)),
        ),
        if (ServerConfig.isAlpha)
          SwitchListTile(
            secondary: Icon(Icons.travel_explore,
                color: PingColors.scopesFor(Theme.of(context).brightness)),
            title: const Text('Show Scope Discovery Markers'),
            subtitle: const Text('Show requests and replies on the live map. '
                'Hiding them keeps automatic checks and logging on.'),
            value: prefs.showScopeDiscoveryMarkers,
            onChanged: app.setShowScopeDiscoveryMarkers,
          ),
        _MapLink(Icons.my_location, 'GPS Marker',
            '${_gpsMarkerLabel(style)} · $gpsColor', const _GpsMarkerPage()),
        _MapLink(
            Icons.cell_tower,
            'Top Heard',
            prefs.showTopRepeaters ? 'On · ${prefs.topHeardRows} rows' : 'Off',
            const _TopHeardPage()),
        _MapLink(
            Icons.label_outline,
            'Repeater Nicknames',
            switch (count) {
              0 => 'Manage your repeater nicknames.',
              1 => '1 nickname',
              _ => '$count nicknames',
            },
            const RepeaterNicknamesPage()),
      ]),
    ]);
  }

  static String _markerStyleLabel(String style) {
    switch (style) {
      case 'circle':
        return 'Outlined Dot';
      case 'pin':
        return 'Pin';
      case 'diamond':
        return 'Diamond';
      case 'dot':
      default:
        return 'Dot';
    }
  }

  static String _gpsMarkerLabel(String style) {
    switch (style) {
      case 'car':
        return 'Car';
      case 'bike':
        return 'Bike';
      case 'boat':
        return 'Boat';
      case 'walk':
        return 'Walk';
      case 'dog':
        return 'Dog';
      case 'chomper':
        return 'Chomper';
      case 'arrow':
      default:
        return 'Arrow';
    }
  }

  void _showMarkerStyleSelector(
      BuildContext context, AppStateProvider appState) {
    final options = [
      ('dot', 'Dot', Icons.circle),
      ('circle', 'Outlined Dot', Icons.circle_outlined),
      ('pin', 'Pin', Icons.place),
      ('diamond', 'Diamond', Icons.diamond),
    ];
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      // Scrolls: a sheet is capped at 9/16 of the screen, which cuts off the
      // last options on a short Android screen. Same for every picker here.
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('Map Marker Style',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<String>(
                groupValue: appState.preferences.markerStyle,
                onChanged: (v) {
                  if (v != null) {
                    appState.updatePreferences(
                        appState.preferences.copyWith(markerStyle: v));
                  }
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (value, label, icon) in options)
                      RadioListTile<String>(
                        secondary: Icon(icon),
                        title: Text(label),
                        value: value,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  static const _gpsMarkerStyles = [
    'arrow',
    'car',
    'bike',
    'boat',
    'walk',
    'dog',
    'chomper',
  ];

  /// The settings icon for a GPS marker [style].
  static Widget _gpsMarkerIcon(String style) {
    return switch (style) {
      'car' => const Icon(Icons.directions_car),
      'bike' => const Icon(Icons.directions_bike),
      'boat' => const Icon(Icons.directions_boat),
      'walk' => const Icon(Icons.directions_walk),
      'dog' => const FaIcon(FontAwesomeIcons.dog),
      'chomper' => const _ChomperIcon(),
      _ => const Icon(Icons.navigation),
    };
  }

  String _gpsMarkerColorLabel(String color) {
    return switch (GpsMarkerColors.normalize(color)) {
      GpsMarkerColors.greenChoice => 'Green',
      _ => 'Default',
    };
  }

  void _showGpsMarkerSelector(BuildContext context, AppStateProvider appState) {
    final options = <(String, String, Widget)>[
      for (final style in _gpsMarkerStyles)
        (style, _gpsMarkerLabel(style), _gpsMarkerIcon(style)),
    ];
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('GPS Marker',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<String>(
                groupValue: appState.preferences.gpsMarkerStyle,
                onChanged: (v) {
                  if (v != null) {
                    appState.updatePreferences(
                        appState.preferences.copyWith(gpsMarkerStyle: v));
                  }
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (value, label, icon) in options)
                      RadioListTile<String>(
                        secondary: icon,
                        title: Text(label),
                        value: value,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// GPS marker colour picker. Each option shows the current marker style in
  /// that colour, so the choice previews what the map will show.
  void _showGpsMarkerColorSelector(
      BuildContext context, AppStateProvider appState) {
    final style = appState.preferences.gpsMarkerStyle;
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('GPS Marker Color',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<String>(
                groupValue: GpsMarkerColors.normalize(
                    appState.preferences.gpsMarkerColor),
                onChanged: (v) {
                  if (v != null) {
                    appState.updatePreferences(
                        appState.preferences.copyWith(gpsMarkerColor: v));
                  }
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final color in GpsMarkerColors.choices)
                      RadioListTile<String>(
                        secondary: IconTheme.merge(
                          data: IconThemeData(
                            color: GpsMarkerColors.forStyle(style, color).body,
                          ),
                          child: _gpsMarkerIcon(style),
                        ),
                        title: Text(_gpsMarkerColorLabel(color)),
                        value: color,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  String _colorVisionLabel(String type) {
    return switch (type) {
      'protanopia' => 'Protanopia (red-blind)',
      'deuteranopia' => 'Deuteranopia (green-blind)',
      'tritanopia' => 'Tritanopia (blue-blind)',
      'achromatopsia' => 'Achromatopsia (monochrome)',
      _ => 'Default',
    };
  }

  /// How many ping rows the in-app Top Heard box shows. The RX row is extra,
  /// and the Live Activity, CarPlay and watch keep 3 ping rows.
  void _showTopHeardRowsSelector(
      BuildContext context, AppStateProvider appState) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('Top Heard Rows',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<int>(
                groupValue: appState.preferences.topHeardRows,
                onChanged: (v) {
                  if (v != null) {
                    appState.updatePreferences(
                        appState.preferences.copyWith(topHeardRows: v));
                  }
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var n = UserPreferences.topHeardRowsMin;
                        n <= UserPreferences.topHeardRowsMax;
                        n++)
                      RadioListTile<int>(
                        title: Text('$n rows'),
                        value: n,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// Grid Mode preset selector — mirrors the web UI's Grid Mode
  /// (Simplified = 300 m, Detailed = 100 m + blob, applied server-side).
  void _showCoverageGridSelector(
      BuildContext context, AppStateProvider appState) {
    final options = ServerConfig.isAlpha
        ? [
            (300, 'Simplified', '300 m cells, grouped repeaters'),
            (100, 'Detailed', '100 m cells, individual repeaters'),
          ]
        : [
            (300, 'Simplified', 'Merged cells, grouped repeaters'),
            (100, 'Detailed', 'More detailed cells, non grouped repeaters'),
          ];
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('Grid Mode',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<int>(
                groupValue: appState.preferences.coverageGridSize,
                onChanged: (v) {
                  if (v != null) {
                    appState.updatePreferences(
                        appState.preferences.copyWith(coverageGridSize: v));
                  }
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (value, label, subtitle) in options)
                      RadioListTile<int>(
                        secondary: const Icon(Icons.grid_on),
                        title: Text(label),
                        subtitle: Text(subtitle,
                            style: const TextStyle(fontSize: 12)),
                        value: value,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  void _showColorVisionSelector(
      BuildContext context, AppStateProvider appState) {
    final options = [
      ('none', 'Default', 'Standard color palette'),
      (
        'protanopia',
        'Protanopia',
        'Red-blind: difficulty distinguishing red and green'
      ),
      (
        'deuteranopia',
        'Deuteranopia',
        'Green-blind: difficulty distinguishing red and green'
      ),
      (
        'tritanopia',
        'Tritanopia',
        'Blue-blind: difficulty distinguishing blue and yellow'
      ),
      (
        'achromatopsia',
        'Achromatopsia',
        'Total color blindness, sees in greyscale'
      ),
    ];
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('Color Vision',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
              RadioGroup<String>(
                groupValue: appState.preferences.colorVisionType,
                onChanged: (v) {
                  if (v != null) appState.setColorVisionType(v);
                  Navigator.pop(context);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final (value, label, subtitle) in options)
                      RadioListTile<String>(
                        secondary: const Icon(Icons.visibility),
                        title: Text(label),
                        subtitle: Text(subtitle,
                            style: const TextStyle(fontSize: 12)),
                        value: value,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

/// Chomper icon widget for the GPS marker selector
class _ChomperIcon extends StatelessWidget {
  const _ChomperIcon();

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: const Size(24, 24),
      painter: _ChomperIconPainter(
        color: IconTheme.of(context).color ?? Colors.grey,
      ),
    );
  }
}

class _ChomperIconPainter extends CustomPainter {
  final Color color;
  const _ChomperIconPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    const radius = 10.0;

    const mouthAngle = 70.0 * (math.pi / 180);
    // Mouth faces right for the settings icon (natural reading direction)
    const startAngle = mouthAngle / 2;
    const sweepAngle = 2 * math.pi - mouthAngle;

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    final path = Path()
      ..moveTo(cx, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: radius),
        startAngle,
        sweepAngle,
        false,
      )
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _ChomperIconPainter oldDelegate) =>
      color != oldDelegate.color;
}
