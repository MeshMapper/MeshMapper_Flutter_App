import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/map_settings_page.dart';
import 'package:mesh_mapper/services/offline_map_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/gps_marker_colors.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/utils/ping_symbol.dart';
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
  void setColorVisionType(String value) =>
      updatePreferences(preferences.copyWith(colorVisionType: value));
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
    await _tap(tester, 'Map Markers');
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
    await _tap(tester, 'Map Markers');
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
    expect(find.text('Show Deferred Markers'), findsNothing);
    await _tap(tester, 'Map Markers');
    await _tap(tester, 'Show Deferred Markers');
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
    await _tap(tester, 'Map Markers');
    final deferred = find.widgetWithText(SwitchListTile, 'Show Deferred Markers');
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

  testWidgets('downloaded-only keeps appearance accessible and restores grid',
      (tester) async {
    final state = await _open(tester);
    expect(find.text('No saved areas'), findsOneWidget);
    await _tap(tester, 'Recent Only');
    await _tap(tester, 'Offline Maps');
    await _tap(tester, 'Use Downloaded Tiles Only');
    await _tap(tester, 'Manage Storage');
    expect(find.text('Storage Limit'), findsOneWidget);
    await _tap(tester, 'Clear Cache');
    await _tap(tester, 'Cancel');
    await _back(tester);
    await _back(tester);
    expect(state.preferences.mapTilesEnabled, false);
    expect(find.text('Offline tiles only'), findsOneWidget);
    expect(find.text('Coverage Appearance'), findsOneWidget);
    expect(find.text('Grid Mode'), findsNothing);
    expect(find.text('Recent Only'), findsNothing);
    await _tap(tester, 'Offline Maps');
    await _tap(tester, 'Use Downloaded Tiles Only');
    await _back(tester);
    expect(find.text('Grid Mode'), findsOneWidget);
    final recent = find.widgetWithText(SwitchListTile, 'Recent Only');
    expect(tester.widget<SwitchListTile>(recent).value, isTrue);
  });

  testWidgets('all map samples use the live repeater chip', (tester) async {
    await _open(tester, width: 320);
    for (final page in ['Coverage Appearance', 'Map Markers', 'Top Heard']) {
      await _tap(tester, page);
      final chips =
          tester.widgetList<MapRepeaterChip>(find.byType(MapRepeaterChip));
      expect(chips.map((c) => c.hex),
          page == 'Coverage Appearance' ? ['3F921A', '8BA7C4'] : ['3F921A']);
      expect(chips.first.accent, ColorPalettes.none.repeaterActive);
      await _back(tester);
    }
  });

  testWidgets('preview stages colors and uses the shared activity symbols',
      (tester) async {
    final state = await _open(tester);
    final active = PingColors.repeaterActive;
    await _tap(tester, 'Coverage Appearance');
    await _tap(tester, 'Protanopia');
    expect(find.text('Map Marker Style'), findsNothing);
    expect(find.text('Repeater Coverage Lines'), findsNothing);
    await tester.drag(find.byType(ListView), const Offset(0, 550));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<MapRepeaterChip>(find.byType(MapRepeaterChip).first)
            .accent,
        ColorPalettes.protanopia.repeaterActive);
    final markers = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<PingSymbolPainter>();
    expect(markers.map((m) => m.symbol), unorderedEquals(PingSymbol.values));
    expect(PingColors.repeaterActive, active);
    expect(state.preferences.markerStyle, 'dot');
    expect(state.preferences.colorVisionType, 'none');
  });

  testWidgets('coverage changes stay local until Apply', (tester) async {
    final state = await _open(tester, width: 320);
    for (final apply in [false, true]) {
      await _tap(tester, 'Coverage Appearance');
      tester.widget<Slider>(find.byType(Slider)).onChanged!(.9);
      await tester.pump();
      expect(find.text('90%'), findsOneWidget);
      await _tap(tester, 'Tritanopia');
      expect(state.preferences.colorVisionType, 'none');
      expect(state.preferences.coverageOverlayOpacity, .7);
      if (apply) {
        await _tap(tester, 'Apply');
      } else {
        await _back(tester);
        expect(find.text('Default · 70%'), findsOneWidget);
      }
    }
    expect(find.text('Tritanopia · 90%'), findsOneWidget);
  });

  testWidgets('GPS color follows the selected shape unless overridden',
      (tester) async {
    final state = await _open(tester);
    await _tap(tester, 'Map Markers');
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
    expect(find.text('Boat · Green'), findsOneWidget);
    expect(state.preferences.markerStyle, 'dot');
  });

  testWidgets('GPS swatches keep an explicit color across all shapes on narrow screens',
      (tester) async {
    final state = await _open(tester, width: 320);
    await _tap(tester, 'Map Markers');
    for (final color in GpsMarkerColors.palette.keys) {
      final name = color[0].toUpperCase() + color.substring(1);
      final swatch = find.bySemanticsLabel(name);
      expect(tester.getSize(swatch).shortestSide, greaterThanOrEqualTo(48));
      await tester.tap(swatch);
      await tester.pumpAndSettle();
      expect(state.preferences.gpsMarkerColor, color);
      expect(find.text(name), findsOneWidget);
    }
    await tester.tap(find.bySemanticsLabel('Blue'));
    await tester.pumpAndSettle();
    await _tap(tester, 'Chomper');
    expect(state.preferences.gpsMarkerColor, 'blue');
    await _back(tester);
    expect(find.text('Chomper · Blue'), findsOneWidget);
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
