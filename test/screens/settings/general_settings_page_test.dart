import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/general_settings_page.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/utils/ping_symbol.dart';
import 'package:mesh_mapper/widgets/map_widget.dart' show MapRepeaterChip;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _State extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences();
  @override
  void updatePreferences(UserPreferences value) {
    preferences = value;
    notifyListeners();
  }

  @override
  void setColorVisionType(String value) =>
      updatePreferences(preferences.copyWith(colorVisionType: value));
  @override
  void setThemeMode(String mode) =>
      updatePreferences(preferences.copyWith(themeMode: mode));
  @override
  void setUnitSystem(String system) =>
      updatePreferences(preferences.copyWith(unitSystem: system));
  @override
  void setCloseAppAfterDisconnect(bool value) =>
      updatePreferences(preferences.copyWith(closeAppAfterDisconnect: value));

  bool alwaysAllowed = false;
  Future<bool>? pendingPermission;
  @override
  Future<bool> hasAlwaysLocationPermission() =>
      pendingPermission ?? Future.value(alwaysAllowed);

  @override
  bool isSoundEnabled = false;
  @override
  bool isTxSoundEnabled = true;
  @override
  bool isRxSoundEnabled = true;
  @override
  bool isDisconnectAlertEnabled = false;

  @override
  Future<void> setSoundEnabled(bool value) async {
    isSoundEnabled = value;
    notifyListeners();
  }

  @override
  Future<void> setTxSoundEnabled(bool value) async {
    isTxSoundEnabled = value;
    notifyListeners();
  }

  @override
  Future<void> setRxSoundEnabled(bool value) async {
    isRxSoundEnabled = value;
    notifyListeners();
  }

  @override
  Future<void> setDisconnectAlertEnabled(bool value) async {
    isDisconnectAlertEnabled = value;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Location extends GeolocatorPlatform {
  bool opened = false;
  @override
  Future<bool> openAppSettings() async => opened = true;
}

void main() {
  const alpha = String.fromEnvironment('MESH_MAPPER_BUILD') == 'alpha';

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  Future<void> pump(WidgetTester tester, _State state) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(state.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: state,
      child: const MaterialApp(home: GeneralSettingsPage()),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final row = find.text(label);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
  }

  testWidgets('Android exit preference stays available without iOS rows',
      (tester) async {
    final state = _State();
    await pump(tester, state);
    expect(find.text('Background Location'), findsNothing);
    expect(find.text('Live Activity'), findsNothing);
    expect(state.preferences.closeAppAfterDisconnect, isFalse);
    await tap(tester, 'Close App After Disconnect');
    expect(state.preferences.closeAppAfterDisconnect, isTrue);
  });

  if (!alpha) {
    testWidgets('other builds retain the existing switches', (tester) async {
      await pump(tester, _State());
      expect(find.text('Color Accessibility'), findsNothing);
      expect(find.text('Sound Notifications'), findsOneWidget);
      expect(find.text('Ping Sent'), findsNothing);
      expect(find.text('Repeater Names on Live Activity'), findsOneWidget);
      expect(find.byType(SwitchListTile), findsNWidgets(5));
    }, variant: ios);
    return;
  }

  testWidgets('preview stages colors and uses the shared activity symbols',
      (tester) async {
    final state = _State();
    await pump(tester, state);
    expect(find.text('Adjust colors for color blindness.'), findsOneWidget);
    final active = PingColors.repeaterActive;
    await tap(tester, 'Color Accessibility');
    expect(find.byType(Slider), findsNothing);
    final chips =
        tester.widgetList<MapRepeaterChip>(find.byType(MapRepeaterChip));
    expect(chips.map((chip) => chip.hex), ['3F921A', '8BA7C4']);
    await tap(tester, 'Protanopia');
    expect(find.text('Map Marker Style'), findsNothing);
    expect(find.text('Repeater Coverage Lines'), findsNothing);
    expect(find.text('Preview').hitTestable(), findsOneWidget);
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

  testWidgets('General previews all palettes and only Apply saves a choice',
      (tester) async {
    final state = _State()
      ..preferences = const UserPreferences(
          colorVisionType: 'tritanopia',
          mapTilesEnabled: false,
          coverageOverlayOpacity: .4);
    await pump(tester, state);
    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpAndSettle();
    expect(find.text('Tritanopia'), findsOneWidget);
    await tap(tester, 'Color Accessibility');
    for (final (label, description) in const [
      ('Default', 'Standard colors'),
      ('Protanopia', 'Reduced red sensitivity'),
      ('Deuteranopia', 'Reduced green sensitivity'),
      ('Tritanopia', 'Reduced blue sensitivity'),
      ('Achromatopsia', 'Grayscale'),
    ]) {
      expect(find.text(description), findsOneWidget);
      await tap(tester, label);
      final radio =
          tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>));
      expect(radio.groupValue,
          label == 'Default' ? 'none' : label.toLowerCase());
      expect(state.preferences.colorVisionType, 'tritanopia');
      expect(find.text('Preview').hitTestable(), findsOneWidget);
    }
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Tritanopia'), findsOneWidget);
    await tap(tester, 'Color Accessibility');
    await tap(tester, 'Achromatopsia');
    await tap(tester, 'Apply');
    expect(find.text('Achromatopsia'), findsOneWidget);
    expect(state.preferences.colorVisionType, 'achromatopsia');
    expect(state.preferences.coverageOverlayOpacity, .4);
    expect(state.preferences.mapTilesEnabled, isFalse);
    await tap(tester, 'Color Accessibility');
    final reopened =
        tester.widget<RadioGroup<String>>(find.byType(RadioGroup<String>));
    expect(reopened.groupValue, 'achromatopsia');
  });

  testWidgets('appearance rows show choices and only save selected values',
      (tester) async {
    final state = _State();
    await pump(tester, state);
    expect(find.text('Dark'), findsOneWidget);
    expect(find.text('Metric'), findsOneWidget);
    expect(find.byIcon(Icons.arrow_drop_down), findsNWidgets(2));
    expect(find.byIcon(Icons.chevron_right), findsOneWidget);
    await tap(tester, 'Theme');
    expect(find.text('Follow your device appearance'), findsOneWidget);
    await tap(tester, 'System');
    expect(state.preferences.themeMode, 'system');
    expect(find.text('System'), findsOneWidget);
    await tap(tester, 'Theme');
    await tap(tester, 'Light');
    expect(state.preferences.themeMode, 'light');
    await tap(tester, 'Units');
    expect(find.text('Kilometres and metres'), findsOneWidget);
    await tap(tester, 'Imperial');
    expect(state.preferences.isImperial, isTrue);
    await tap(tester, 'Units');
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.text('Imperial'), findsOneWidget);
    expect(state.preferences.themeMode, 'light');
  });

  testWidgets('saved choices survive opening the page on a narrow screen',
      (tester) async {
    final state = _State()
      ..preferences = const UserPreferences(
          themeMode: 'system',
          unitSystem: 'imperial',
          liveActivityShowNames: false)
      ..isSoundEnabled = true
      ..isRxSoundEnabled = false;
    await pump(tester, state);
    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpAndSettle();
    expect(find.text('System'), findsOneWidget);
    expect(find.text('Imperial'), findsOneWidget);
    expect(
        tester
            .widgetList<SwitchListTile>(find.byType(SwitchListTile))
            .take(3)
            .map((tile) => tile.value),
        [true, false, false]);
    await tap(tester, 'Disconnect Alert');
    expect(state.isTxSoundEnabled, isTrue);
    expect(state.isRxSoundEnabled, isFalse);
    expect(state.isDisconnectAlertEnabled, isTrue);
    await tester.ensureVisible(find.text('Show Repeater Names'));
    expect(find.text('Compact grid fits more repeaters'), findsOneWidget);
  }, variant: ios);

  testWidgets('a muted installation enables only the chosen sound',
      (tester) async {
    final state = _State()..isDisconnectAlertEnabled = true;
    await pump(tester, state);
    expect(find.text('Sound Notifications'), findsNothing);
    expect(
        tester
            .widgetList<SwitchListTile>(find.byType(SwitchListTile))
            .take(3)
            .map((tile) => tile.value),
        [false, false, false]);
    await tap(tester, 'Response Received');
    expect(state.isSoundEnabled, isTrue);
    expect(state.isTxSoundEnabled, isFalse);
    expect(state.isRxSoundEnabled, isTrue);
    expect(state.isDisconnectAlertEnabled, isFalse);
    await tap(tester, 'Ping Sent');
    await tap(tester, 'Disconnect Alert');
    await tap(tester, 'Response Received');
    expect(state.isTxSoundEnabled, isTrue);
    expect(state.isRxSoundEnabled, isFalse);
    expect(state.isDisconnectAlertEnabled, isTrue);
  });

  testWidgets(
      'iOS uses the existing setup, refreshes on resume and opens Settings',
      (tester) async {
    final old = GeolocatorPlatform.instance;
    addTearDown(() => GeolocatorPlatform.instance = old);
    final location = _Location();
    GeolocatorPlatform.instance = location;
    SharedPreferences.setMockInitialValues({'location_disclosure_shown': true});
    final state = _State();
    await pump(tester, state);
    expect(find.text('Required for background mapping'), findsOneWidget);
    await tap(tester, 'Set Up');
    await tap(tester, 'Not Now');
    expect(location.opened, isFalse);
    state.alwaysAllowed = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Required for background mapping'), findsNothing);
    await tap(tester, 'Allowed');
    expect(location.opened, isTrue);
    final pending = Completer<bool>();
    state.pendingPermission = pending.future;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.text('Checking…'), findsOneWidget);
    expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, 'Background Location'))
            .onTap,
        isNull);
    pending.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('Set Up'), findsOneWidget);
    expect(find.text('Exit'), findsNothing);
    await tap(tester, 'Show Repeater Names');
    expect(state.preferences.liveActivityShowNames, isFalse);
    expect(find.text('Compact grid fits more repeaters'), findsOneWidget);
  }, variant: ios);
}
