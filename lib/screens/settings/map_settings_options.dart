part of 'map_settings_page.dart';

class _MapPage extends StatelessWidget {
  const _MapPage({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          toolbarHeight: 40,
          title: Text(title, style: const TextStyle(fontSize: 18)),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
            children: children,
          ),
        ),
      );
}

class _MapLink extends StatelessWidget {
  const _MapLink(this.icon, this.title, this.subtitle, this.page);
  final IconData icon;
  final String title;
  final String subtitle;
  final Widget page;

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => Navigator.push(
            context, MaterialPageRoute<void>(builder: (_) => page)),
      );
}

String _gpsColorName(String style, String choice) =>
    choice == GpsMarkerColors.greenChoice
        ? 'Green'
        : style == 'chomper'
            ? 'Cyan'
            : 'Blue';

class _GpsMarkerPage extends StatelessWidget {
  const _GpsMarkerPage();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    final prefs = app.preferences;
    final style = prefs.gpsMarkerStyle;
    final color = GpsMarkerColors.normalize(prefs.gpsMarkerColor);
    Widget icon(String shape) => CustomPaint(
          // Map bitmaps are immutable. Recreate on colour changes too.
          key: ValueKey((shape, color)),
          size: const Size.square(32),
          painter: (gpsMarkerPainters[shape] ?? gpsMarkerPainters['arrow']!)(
              GpsMarkerColors.forStyle(shape, color)),
        );

    return _MapPage(title: 'GPS Marker', children: [
      _MapSample(
        height: 144,
        prefs: prefs,
        overlay: Center(child: icon(style)),
      ),
      SettingsSectionCard(title: 'Shape', children: [
        RadioGroup<String>(
          groupValue: style,
          onChanged: (value) {
            if (value != null) {
              app.updatePreferences(prefs.copyWith(gpsMarkerStyle: value));
            }
          },
          child: Column(children: [
            for (final shape in MapSettingsPage._gpsMarkerStyles)
              RadioListTile<String>(
                controlAffinity: ListTileControlAffinity.trailing,
                secondary: icon(shape),
                title: Text(MapSettingsPage._gpsMarkerLabel(shape)),
                value: shape,
              ),
          ]),
        ),
      ]),
      SettingsSectionCard(title: 'Color', children: [
        RadioGroup<String>(
          groupValue: color,
          onChanged: (value) {
            if (value != null) {
              app.updatePreferences(prefs.copyWith(gpsMarkerColor: value));
            }
          },
          child: Column(children: [
            for (final choice in GpsMarkerColors.choices)
              RadioListTile<String>(
                controlAffinity: ListTileControlAffinity.trailing,
                secondary: Icon(Icons.circle,
                    color: GpsMarkerColors.forStyle(style, choice).body),
                title: Text(choice == GpsMarkerColors.defaultChoice
                    ? 'Default · ${_gpsColorName(style, choice)}'
                    : 'Green'),
                value: choice,
              ),
          ]),
        ),
      ]),
    ]);
  }
}

String _paletteName(String type) => switch (type) {
      'protanopia' => 'Protanopia',
      'deuteranopia' => 'Deuteranopia',
      'tritanopia' => 'Tritanopia',
      'achromatopsia' => 'Achromatopsia',
      _ => 'Default',
    };

class _CoverageAppearance extends StatefulWidget {
  const _CoverageAppearance(this.initial);
  final UserPreferences initial;

  @override
  State<_CoverageAppearance> createState() => _CoverageAppearanceState();
}

class _CoverageAppearanceState extends State<_CoverageAppearance> {
  late double opacity = widget.initial.coverageOverlayOpacity.clamp(0.3, 1.0);
  late String palette = widget.initial.colorVisionType;
  late String shape = widget.initial.markerStyle;
  late bool lines = widget.initial.showRepeaterCoverageLines;

  void _apply() {
    final app = context.read<AppStateProvider>();
    if (shape != widget.initial.markerStyle) {
      app.updatePreferences(app.preferences.copyWith(markerStyle: shape));
    }
    if (lines != widget.initial.showRepeaterCoverageLines) {
      app.setShowRepeaterCoverageLines(lines);
    }
    if (opacity != widget.initial.coverageOverlayOpacity) {
      app.setCoverageOverlayOpacity(opacity);
    }
    if (palette != widget.initial.colorVisionType) {
      app.setColorVisionType(palette);
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final percent = '${(opacity * 100).round()}%';
    return _MapPage(title: 'Coverage Appearance', children: [
      _MapSample(
        height: 185,
        prefs: widget.initial.copyWith(
          colorVisionType: palette,
          coverageOverlayOpacity: opacity,
          markerStyle: shape,
          showRepeaterCoverageLines: lines,
        ),
        showPings: true,
      ),
      _SampleLegend(palette),
      SettingsSectionCard(children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(children: [
            const Flexible(child: Text('Opacity')),
            Expanded(
              flex: 3,
              child: Semantics(
                label: 'Coverage opacity',
                child: Slider(
                  value: opacity,
                  min: 0.3,
                  max: 1,
                  divisions: 7,
                  label: percent,
                  onChanged: (v) => setState(() => opacity = v),
                ),
              ),
            ),
            Text(percent),
          ]),
        ),
      ]),
      SettingsSectionCard(title: 'Color Vision', children: [
        RadioGroup<String>(
          groupValue: palette,
          onChanged: (v) {
            if (v != null) setState(() => palette = v);
          },
          child: Column(children: [
            for (final (key, description) in const [
              ('none', 'Standard colors'),
              ('protanopia', 'Red-green · red sensitivity'),
              ('deuteranopia', 'Red-green · green sensitivity'),
              ('tritanopia', 'Blue-yellow'),
              ('achromatopsia', 'Grayscale')
            ])
              RadioListTile<String>(
                controlAffinity: ListTileControlAffinity.trailing,
                title: Text(_paletteName(key)),
                subtitle: Text(description),
                value: key,
              ),
          ]),
        ),
      ]),
      // Keep both choices accessible while the map still uses them.
      SettingsSectionCard(children: [
        SwitchListTile(
          secondary: const Icon(Icons.hub),
          title: const Text('Repeater Coverage Lines'),
          subtitle: const Text(
              'Connect a selected repeater to the squares that heard it.'),
          value: lines,
          onChanged: (value) => setState(() => lines = value),
        ),
        ListTile(
          leading: const Icon(Icons.place),
          title: const Text('Map Marker Style'),
          subtitle: DropdownButton<String>(
            isExpanded: true,
            value: const ['dot', 'circle', 'pin', 'diamond'].contains(shape)
                ? shape
                : 'dot',
            items: [
              for (final key in const ['dot', 'circle', 'pin', 'diamond'])
                DropdownMenuItem(
                  value: key,
                  child: Text(MapSettingsPage._markerStyleLabel(key)),
                ),
            ],
            onChanged: (value) {
              if (value != null) setState(() => shape = value);
            },
          ),
        ),
      ]),
      FilledButton(
        onPressed: _apply,
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        child: const Text('Apply'),
      ),
    ]);
  }
}

class _TopHeardPage extends StatelessWidget {
  const _TopHeardPage();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    final prefs = app.preferences;
    final rows = prefs.topHeardRows;
    void changeRows(int delta) =>
        app.updatePreferences(prefs.copyWith(topHeardRows: rows + delta));

    return _MapPage(title: 'Top Heard', children: [
      _MapSample(height: 330, prefs: prefs, overlay: _TopHeardSample(prefs)),
      SettingsSectionCard(children: [
        SwitchListTile(
          secondary: const Icon(Icons.cell_tower),
          title: const Text('Show on Map'),
          subtitle: const Text('Strongest repeaters from the last ping'),
          value: prefs.showTopRepeaters,
          onChanged: (v) =>
              app.updatePreferences(prefs.copyWith(showTopRepeaters: v)),
        ),
      ]),
      SettingsSectionCard(title: 'Display', children: [
        ListTile(
          leading: const Icon(Icons.format_list_numbered),
          title: const Text('Rows'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              tooltip: 'Fewer rows',
              icon: const Icon(Icons.remove_circle_outline),
              onPressed: rows <= UserPreferences.topHeardRowsMin
                  ? null
                  : () => changeRows(-1),
            ),
            Text('$rows'),
            IconButton(
              tooltip: 'More rows',
              icon: const Icon(Icons.add_circle_outline),
              onPressed: rows >= UserPreferences.topHeardRowsMax
                  ? null
                  : () => changeRows(1),
            ),
          ]),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.badge_outlined),
          title: const Text('Show Repeater Names'),
          value: prefs.topHeardShowNames,
          onChanged: (v) =>
              app.updatePreferences(prefs.copyWith(topHeardShowNames: v)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.text_increase),
          title: const Text('Larger Overlay'),
          value: prefs.largerTopRepeaters,
          onChanged: (v) =>
              app.updatePreferences(prefs.copyWith(largerTopRepeaters: v)),
        ),
      ]),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 14),
        child: Text('A recent RX packet appears in an extra row.'),
      ),
    ]);
  }
}
