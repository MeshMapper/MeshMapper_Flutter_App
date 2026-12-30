import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/map_settings_page.dart';
import 'package:mesh_mapper/services/offline_map_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/gps_marker_colors.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/widgets/gps_info_chip.dart';
import 'package:mesh_mapper/widgets/map_widget.dart'
    show MapRepeaterChip, gpsMarkerPainters;
import 'package:mesh_mapper/widgets/scope_marker.dart';
import 'package:provider/provider.dart';

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences(smartPingDays: 12);
  @override
  int get repeaterNicknameCount => 0;
  @override
  void setShowScopeDiscoveryMarkers(bool value) => updatePreferences(
      preferences.copyWith(showScopeDiscoveryMarkers: value));
  @override
  void setRecentCoverageOnly(bool value) => updatePreferences(
      preferences.copyWith(smartPingRecentCoverageOnly: value));
  @override
  bool autoPingEnabled = false;

  @override
  void updatePreferences(UserPreferences value) {
    preferences = value;
    notifyListeners();
  }

  @override
  void setCoverageOverlayOpacity(double value) =>
      updatePreferences(preferences.copyWith(coverageOverlayOpacity: value));
  @override
  void setShowRepeaterCoverageLines(bool value) =>
      updatePreferences(preferences.copyWith(showRepeaterCoverageLines: value));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Maps extends OfflineMapService {
  bool _ready = true;
  @override
  bool get initialized => _ready;
  void setReady(bool value) {
    _ready = value;
    notifyListeners();
  }

  @override
  Future<void> refreshRegions() async {}
}

Future<_State> _open(WidgetTester tester, {double width = 390}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final state = _State();
  addTearDown(state.dispose);
  await tester.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider<AppStateProvider>.value(value: state),
      ChangeNotifierProvider<OfflineMapService>(create: (_) => _Maps()),
    ],
    child: const MaterialApp(home: MapSettingsPage()),
  ));
  await tester.pumpAndSettle();
  return state;
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(target, label == 'Offline Maps' ? -160 : 160,
        scrollable: find.byType(Scrollable).first);
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.pageBack();
  await tester.pumpAndSettle();
}

void main() {
  if (!ServerConfig.isAlpha) {
    testWidgets('the standalone color sheet uses the same swatches', (tester) async {
      final state = await _open(tester);
      await _tap(tester, 'GPS Marker Color');
      await tester.tap(find.bySemanticsLabel('Purple'));
      await tester.pumpAndSettle();
      expect(state.preferences.gpsMarkerColor, 'purple');
      expect(find.text('Purple'), findsOneWidget);
    });
    testWidgets('other builds retain the original Map controls',
        (tester) async {
      await _open(tester);
      for (final label in [
        'Use Downloaded Tiles Only',
        'Coverage Overlay Opacity',
        'Color Vision',
        'Map Marker Style',
        'GPS Marker Color',
        'Top Heard on Map'
      ]) {
        await tester.scrollUntilVisible(find.text(label), 140);
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('Recent Only'), findsNothing);
      expect(find.text('Show Scope Discovery Markers'), findsNothing);
    });
    return;
  }

  testWidgets('the preview scrolls away in landscape so all shapes are reachable',
      (tester) async {
    final app = await _open(tester);
    await _tap(tester, 'Map Appearance');
    tester.view.physicalSize = const Size(740, 320);
    await tester.pumpAndSettle();
    await _tap(tester, 'Chomper');
    expect(app.preferences.gpsMarkerStyle, 'chomper');
    expect(find.text('Preview').hitTestable(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scope markers default on and can be hidden during a drive', (tester) async {
    final app = await _open(tester);
    app.autoPingEnabled = true;
    app.updatePreferences(UserPreferences.fromJson({}));
    await tester.pumpAndSettle();
    expect(app.preferences.showScopeDiscoveryMarkers, isTrue);
    expect(find.text('Show Scope Discovery Markers'), findsNothing);
    await _tap(tester, 'Map Appearance');
    final scopeMarkers = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is ScopeMarkerPainter);
    expect(scopeMarkers, findsNWidgets(2));
    await _tap(tester, 'Show Scope Discovery Markers');
    expect(scopeMarkers, findsNothing);
    expect(find.bySemanticsLabel('Skipped'), findsOneWidget);
    final restored = UserPreferences.fromJson(app.preferences.toJson());
    expect(restored.showScopeDiscoveryMarkers, isFalse);
    expect(restored.showDeferredMarkers, isTrue);
    expect(app.autoPingEnabled, isTrue);
  });

  testWidgets(
      'seven-day display filter, saved grid and independent marker visibility',
      (tester) async {
    final state = await _open(tester);
    expect(find.text('Show coverage from the last 7 days.'), findsOneWidget);
    await _tap(tester, 'Recent Only');
    expect(find.text('Show Skipped Markers'), findsNothing);
    await _tap(tester, 'Map Appearance');
    await _tap(tester, 'Show Skipped Markers');
    expect(find.bySemanticsLabel('Skipped'), findsNothing);
    await _back(tester);
    await _tap(tester, 'Grid Mode');
    expect(find.textContaining('300 m cells'), findsOneWidget);
    expect(find.textContaining('100 m cells'), findsOneWidget);
    await _tap(tester, 'Detailed');
    expect(state.preferences.smartPingRecentCoverageOnly, true);
    expect(state.preferences.showDeferredMarkers, false);
    expect(state.preferences.smartPingDays, 12);
    expect(state.preferences.coverageGridSize, 100);
    expect(find.textContaining('Detailed · 100 m'), findsOneWidget);
    state.autoPingEnabled = true;
    state
        .updatePreferences(state.preferences.copyWith(smartPingEnabled: false));
    await tester.pumpAndSettle();
    final recent = find.widgetWithText(SwitchListTile, 'Recent Only');
    expect(tester.widget<SwitchListTile>(recent).value, isTrue);
    expect(tester.widget<SwitchListTile>(recent).onChanged, isNotNull);
    await _tap(tester, 'Recent Only');
    expect(state.preferences.smartPingRecentCoverageOnly, isFalse);
    await _tap(tester, 'Recent Only');
    expect(state.preferences.smartPingRecentCoverageOnly, isTrue);
    expect(state.preferences.smartPingEnabled, isFalse);
    expect(state.preferences.smartPingDays, 12);
    expect(state.autoPingEnabled, isTrue);
    await _tap(tester, 'Map Appearance');
    final deferred = find.widgetWithText(SwitchListTile, 'Show Skipped Markers');
    expect(tester.widget<SwitchListTile>(deferred).onChanged, isNull);
  });

  testWidgets('offline area counts wait for initialization', (tester) async {
    await _open(tester);
    final maps = tester
        .element(find.byType(MapSettingsPage))
        .read<OfflineMapService>() as _Maps;
    maps.setReady(false);
    await tester.pumpAndSettle();
    expect(find.text('Manage saved areas'), findsOneWidget);
    expect(find.text('No saved areas'), findsNothing);
    maps.setReady(true);
    await tester.pumpAndSettle();
    expect(find.text('No saved areas'), findsOneWidget);
  });

  testWidgets('downloaded-only keeps opacity accessible and restores grid',
      (tester) async {
    final state = await _open(tester);
    expect(find.text('No saved areas'), findsOneWidget);
    expect(find.byIcon(Icons.arrow_drop_down), findsOneWidget);
    await _tap(tester, 'Recent Only');
    await _tap(tester, 'Offline Maps');
    expect(find.text('No saved areas'), findsOneWidget);
    await _tap(tester, 'Use Downloaded Tiles Only');
    await _tap(tester, 'Manage Storage');
    expect(find.text('Storage Limit'), findsOneWidget);
    await _tap(tester, 'Clear Cache');
    await _tap(tester, 'Cancel');
    await _back(tester);
    await _back(tester);
    expect(state.preferences.mapTilesEnabled, false);
    expect(find.text('Offline tiles only'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);
    expect(find.text('Grid Mode'), findsNothing);
    expect(find.text('Recent Only'), findsNothing);
    await _tap(tester, 'Map Appearance');
    expect(find.text('Coverage Opacity'), findsOneWidget);
    expect(find.text('Preview').hitTestable(), findsOneWidget);
    await _back(tester);
    await _tap(tester, 'Offline Maps');
    await _tap(tester, 'Use Downloaded Tiles Only');
    await _back(tester);
    expect(find.text('Grid Mode'), findsOneWidget);
    final recent = find.widgetWithText(SwitchListTile, 'Recent Only');
    expect(tester.widget<SwitchListTile>(recent).value, isTrue);
  });

  testWidgets('all map samples use the live repeater chip', (tester) async {
    await _open(tester, width: 320);
    for (final page in ['Map Appearance', 'Top Heard']) {
      await _tap(tester, page);
      final chips =
          tester.widgetList<MapRepeaterChip>(find.byType(MapRepeaterChip));
      expect(chips.map((c) => c.hex), ['3F921A']);
      expect(chips.first.accent, ColorPalettes.none.repeaterActive);
      await _back(tester);
    }
  });

  testWidgets('one appearance preview for opacity, GPS and activity markers',
      (tester) async {
    final state = await _open(tester, width: 320);
    expect(find.text('Appearance'), findsOneWidget);
    expect(find.text('Preview'), findsNothing);
    expect(find.byType(Slider), findsNothing);
    expect(find.text('Opacity 70% · Arrow · Blue'), findsOneWidget);
    await _tap(tester, 'Map Appearance');
    expect(find.text('Map Markers'), findsOneWidget);
    expect(find.text('GPS Marker'), findsOneWidget);
    expect(find.bySemanticsLabel('Skipped'), findsOneWidget);
    expect(find.text('Color Accessibility'), findsNothing);
    expect(find.text('Coverage Opacity'), findsOneWidget);
    expect(find.text('70%'), findsOneWidget);
    expect(find.text('Preview').hitTestable(), findsOneWidget);
    final preview = tester.getCenter(find.text('Preview'));
    expect(preview.dy,
        lessThan(tester.getTopLeft(find.text('Coverage Opacity')).dy));
    expect(preview.dy, lessThan(tester.getTopLeft(find.byType(Slider)).dy));
    state.updatePreferences(state.preferences.copyWith(
      colorVisionType: 'deuteranopia',
      smartPingRecentCoverageOnly: true,
      coverageOverlayOpacity: .9,
    ));
    await tester.pumpAndSettle();
    expect(find.text('90%'), findsOneWidget);
    final chip = tester.widget<MapRepeaterChip>(find.byType(MapRepeaterChip));
    expect(chip.accent,
        ColorPalettes.forType(ColorVisionType.deuteranopia).repeaterActive);
    for (var percent = 30; percent <= 100; percent += 10) {
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.divisions, 7);
      expect(slider.semanticFormatterCallback!(percent / 100), '$percent%');
      slider.onChanged!(percent / 100);
      await tester.pumpAndSettle();
      expect(find.text('$percent%'), findsOneWidget);
      expect(state.preferences.coverageOverlayOpacity, percent / 100);
      expect(state.preferences.colorVisionType, 'deuteranopia');
      expect(state.preferences.smartPingRecentCoverageOnly, isTrue);
    }
    await _tap(tester, 'Dog');
    expect(tester.getCenter(find.text('Preview')), preview);
    await _back(tester);
    expect(find.text('Opacity 100% · Dog · Blue'), findsOneWidget);
    expect(find.text('Preview'), findsNothing);
  });

  testWidgets('GPS color follows the selected shape unless overridden',
      (tester) async {
    final state = await _open(tester);
    await _tap(tester, 'Map Appearance');
    await _tap(tester, 'Dog');
    final dog = gpsMarkerPainters['dog']!(GpsMarkerColors.blue);
    final sample = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter.runtimeType == dog.runtimeType);
    expect(sample, findsNWidgets(2)); // Shape row and map.
    final original = tester.renderObject(sample.first);
    await tester.ensureVisible(find.bySemanticsLabel('Green'));
    await tester.tap(find.bySemanticsLabel('Green'));
    await tester.pumpAndSettle();
    expect(tester.renderObject(sample.first), isNot(same(original)));
    await _tap(tester, 'Reset');
    expect(find.text('Default · Blue'), findsOneWidget);
    await _tap(tester, 'Chomper');
    expect(find.text('Default · Cyan'), findsOneWidget);
    await tester.ensureVisible(find.bySemanticsLabel('Green'));
    await tester.tap(find.bySemanticsLabel('Green'));
    await tester.pumpAndSettle();
    await _tap(tester, 'Boat');
    await _back(tester);
    expect(find.text('Opacity 70% · Boat · Green'), findsOneWidget);
    expect(state.preferences.markerStyle, 'dot');
  });

  testWidgets('GPS swatches keep an explicit color across all shapes on narrow screens',
      (tester) async {
    final state = await _open(tester, width: 320);
    await _tap(tester, 'Map Appearance');
    for (final color in GpsMarkerColors.palette.keys) {
      final name = color[0].toUpperCase() + color.substring(1);
      final swatch = find.bySemanticsLabel(name);
      await tester.ensureVisible(swatch);
      await tester.pumpAndSettle();
      expect(tester.getSize(swatch).shortestSide, greaterThanOrEqualTo(48));
      await tester.tap(swatch);
      await tester.pumpAndSettle();
      expect(state.preferences.gpsMarkerColor, color);
      expect(find.text(name), findsOneWidget);
    }
    await tester.ensureVisible(find.bySemanticsLabel('Blue'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Blue'));
    await tester.pumpAndSettle();
    await _tap(tester, 'Chomper');
    expect(state.preferences.gpsMarkerColor, 'blue');
    await _back(tester);
    expect(find.text('Opacity 70% · Chomper · Blue'), findsOneWidget);
  });

  testWidgets('Top Heard previews every setting with the map overlay off',
      (tester) async {
    final state = await _open(tester, width: 320);
    await _tap(tester, 'Top Heard');
    final chip = find.byType(GpsInfoChip);
    expect(chip, findsOneWidget);
    expect(tester.getBottomLeft(chip).dy,
        lessThan(tester.getTopLeft(find.text('BF2C08')).dy));
    expect(find.text('BF2C08'), findsOneWidget);
    await _tap(tester, 'Show Repeater Names');
    await _tap(tester, 'Larger Overlay');
    for (int i = 3; i < 8; ++i) {
      await tester.tap(find.byTooltip('More rows'));
      await tester.pumpAndSettle();
    }
    expect(find.text('Lakeside'), findsOneWidget);
    expect(find.text('Park View'), findsOneWidget);
    expect(state.preferences.showTopRepeaters, false);
    await _tap(tester, 'Show on Map');
    await _back(tester);
    expect(find.text('On · 8 rows'), findsOneWidget);
    expect(find.text('Manage your repeater nicknames.'), findsOneWidget);
  });
}
