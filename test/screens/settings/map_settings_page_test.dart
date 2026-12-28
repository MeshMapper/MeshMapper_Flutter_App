import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/map_settings_page.dart';
import 'package:mesh_mapper/services/offline_map_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/gps_marker_colors.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/widgets/map_widget.dart'
    show CoverageMarkerPainter, MapRepeaterChip, gpsMarkerPainters;
import 'package:provider/provider.dart';

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences(smartPingDays: 12);
  @override
  int get repeaterNicknameCount => 0;
  @override
  bool get smartPingEnabled => preferences.smartPingEnabled;
  @override
  int get smartPingDays => preferences.smartPingDays;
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
  @override
  bool get initialized => true;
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
    });
    return;
  }

  testWidgets(
      'effective recent window, saved grid and independent marker visibility',
      (tester) async {
    final state = await _open(tester);
    expect(find.text('Show coverage from the last 12 days.'), findsOneWidget);
    await _tap(tester, 'Recent Only');
    await _tap(tester, 'Show Deferred Markers');
    await _tap(tester, 'Grid Mode');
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
    for (final label in ['Recent Only', 'Show Deferred Markers']) {
      expect(
          tester
              .widget<SwitchListTile>(
                  find.widgetWithText(SwitchListTile, label))
              .onChanged,
          isNull);
    }
    expect(state.preferences.smartPingRecentCoverageOnly, true);
  });

  testWidgets('downloaded-only keeps appearance accessible and restores grid',
      (tester) async {
    final state = await _open(tester);
    expect(find.text('No saved areas'), findsOneWidget);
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
  });

  testWidgets('all map samples use the live repeater chip', (tester) async {
    await _open(tester, width: 320);
    for (final page in ['Coverage Appearance', 'GPS Marker', 'Top Heard']) {
      await _tap(tester, page);
      final chips =
          tester.widgetList<MapRepeaterChip>(find.byType(MapRepeaterChip));
      expect(chips.map((c) => c.hex),
          page == 'Coverage Appearance' ? ['3F921A', '8BA7C4'] : ['3F921A']);
      expect(chips.first.accent, ColorPalettes.none.repeaterActive);
      await _back(tester);
    }
  });

  testWidgets('preview uses staged colors and ping shape without saving',
      (tester) async {
    final state = await _open(tester);
    final active = PingColors.repeaterActive;
    await _tap(tester, 'Coverage Appearance');
    await _tap(tester, 'Protanopia');
    await _tap(tester, 'Dot');
    await _tap(tester, 'Diamond');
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
        .whereType<CoverageMarkerPainter>();
    expect(markers.first.style, 'diamond');
    expect(markers.first.color, ColorPalettes.protanopia.rx);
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
    await _tap(tester, 'GPS Marker');
    await _tap(tester, 'Dog');
    final dog = gpsMarkerPainters['dog']!(GpsMarkerColors.blue);
    final sample = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter.runtimeType == dog.runtimeType);
    expect(sample, findsNWidgets(2)); // Shape row and map.
    final original = tester.renderObject(sample.first);
    await _tap(tester, 'Green');
    expect(tester.renderObject(sample.first), isNot(same(original)));
    await _tap(tester, 'Default · Blue');
    await _tap(tester, 'Chomper');
    expect(find.text('Default · Cyan'), findsOneWidget);
    await _tap(tester, 'Green');
    await _tap(tester, 'Boat');
    await _back(tester);
    expect(find.text('Boat · Green'), findsOneWidget);
    expect(state.preferences.markerStyle, 'dot');
  });

  testWidgets('Top Heard previews every setting with the map overlay off',
      (tester) async {
    final state = await _open(tester, width: 320);
    await _tap(tester, 'Top Heard');
    expect(find.text('BF2C08'), findsOneWidget);
    await _tap(tester, 'Show Repeater Names');
    await _tap(tester, 'Larger Overlay');
    for (int i = 3; i < 8; ++i) {
      await tester.tap(find.byTooltip('More rows'));
      await tester.pumpAndSettle();
    }
    expect(find.text('Island'), findsOneWidget);
    expect(find.text('Pine River'), findsOneWidget);
    expect(state.preferences.showTopRepeaters, false);
    await _tap(tester, 'Show on Map');
    await _back(tester);
    expect(find.text('On · 8 rows'), findsOneWidget);
    expect(find.text('Manage your repeater nicknames.'), findsOneWidget);
  });
}
