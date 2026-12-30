part of 'map_settings_page.dart';

class _MapPage extends StatelessWidget {
  const _MapPage({required this.title, required this.children, this.preview});

  final Widget? preview;

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          toolbarHeight: 40,
          title: Text(title, style: const TextStyle(fontSize: 18)),
        ),
        body: SafeArea(
          child: LayoutBuilder(builder: (context, bounds) {
            // Leave room to scroll on short landscape screens.
            final pin = preview != null && bounds.maxHeight >= 440;
            final list = ListView(
              padding: EdgeInsets.fromLTRB(12, pin ? 0 : 8, 12, 24),
              children: [if (!pin && preview != null) preview!, ...children],
            );
            if (!pin) return list;
            return Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: preview,
              ),
              Expanded(child: list),
            ]);
          }),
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

String _gpsColorName(String style, String choice) {
  final name = GpsMarkerColors.resolve(style, choice);
  return name[0].toUpperCase() + name.substring(1);
}

class _GpsColorPicker extends StatelessWidget {
  const _GpsColorPicker({
    required this.style,
    required this.choice,
    required this.onChanged,
  });

  final String style;
  final String choice;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final selected = GpsMarkerColors.resolve(style, choice);
    final name = _gpsColorName(style, choice);
    final isDefault = choice == GpsMarkerColors.defaultChoice;
    final ink = Theme.of(context).colorScheme.onSurface;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Column(children: [
        Row(children: [
          const SizedBox(width: 4),
          Expanded(child: Text(isDefault ? 'Default · $name' : name)),
          TextButton(
            onPressed: isDefault ? null : () => onChanged(GpsMarkerColors.defaultChoice),
            child: const Text('Reset'),
          ),
        ]),
        for (final start in [0, 5])
          Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
            for (final entry in GpsMarkerColors.palette.entries.skip(start).take(5))
              Semantics(
                label: _gpsColorName(style, entry.key),
                button: true,
                selected: selected == entry.key,
                child: Tooltip(
                  message: _gpsColorName(style, entry.key),
                  excludeFromSemantics: true,
                  child: InkResponse(
                    onTap: () => onChanged(entry.key),
                    radius: 24,
                    child: SizedBox.square(
                      dimension: 48,
                      child: Center(
                        child: Container(
                          height: 34,
                          width: 34,
                          decoration: BoxDecoration(
                            color: entry.value.body,
                            shape: BoxShape.circle,
                            border: Border.all(color: ink.withValues(alpha: .3)),
                          ),
                          child: selected == entry.key
                              ? Icon(Icons.check_rounded, color: entry.value.outline)
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ]),
        const SizedBox(height: 6),
      ]),
    );
  }
}

class _MapMarkersPage extends StatelessWidget {
  const _MapMarkersPage();

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppStateProvider>();
    final prefs = app.preferences;
    final style = prefs.gpsMarkerStyle;
    final color = GpsMarkerColors.normalize(prefs.gpsMarkerColor);
    Widget icon(String shape) => _sampleGpsMarker(shape, color);

    final preview = _MapSample(
      height: 144,
      prefs: prefs,
      overlay: Stack(children: [
        Center(child: icon(style)),
        if (prefs.showDeferredMarkers)
          Align(
            alignment: const Alignment(.52, -.38),
            child: PingSymbol.skipped.sample,
          ),
        if (prefs.showScopeDiscoveryMarkers)
          for (final hollow in [true, false])
            Align(
              alignment: hollow
                  ? const Alignment(-.72, .55)
                  : const Alignment(-.38, .28),
              child: CustomPaint(
                size: const Size.square(24),
                painter: ScopeMarkerPainter(hollow: hollow),
              ),
            ),
      ]),
    );

    return _MapPage(title: 'Map Markers', preview: preview, children: [
      SettingsSectionCard(title: 'Mapping Activity', children: [
        SwitchListTile(
          secondary: const Icon(Icons.circle_outlined),
          title: const Text('Show Deferred Markers'),
          subtitle: Text(app.autoPingEnabled
              ? 'Stop wardriving to change this setting.'
              : 'Show a hollow circle when Auto Skip holds a ping.'),
          value: prefs.showDeferredMarkers,
          onChanged: app.autoPingEnabled
              ? null
              : (value) => app.updatePreferences(
                  prefs.copyWith(showDeferredMarkers: value)),
        ),
        SwitchListTile(
          secondary: Icon(Icons.travel_explore,
              color: PingColors.scopesFor(Theme.of(context).brightness)),
          title: const Text('Show Scope Discovery Markers'),
          subtitle: const Text('Show requests and replies. '
              'Checks and logging continue when hidden.'),
          value: prefs.showScopeDiscoveryMarkers,
          onChanged: app.setShowScopeDiscoveryMarkers,
        ),
      ]),
      SettingsSectionCard(title: 'Your Location', children: [
        _GpsColorPicker(
          style: style,
          choice: color,
          onChanged: (value) =>
              app.updatePreferences(prefs.copyWith(gpsMarkerColor: value)),
        ),
      ]),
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

  void _apply() {
    final app = context.read<AppStateProvider>();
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
