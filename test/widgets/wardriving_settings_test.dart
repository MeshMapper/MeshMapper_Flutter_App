import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/wardriving_settings_page.dart';
import 'package:mesh_mapper/screens/settings_screen.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:provider/provider.dart';

class _Drive extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences();
  @override
  String? floodUnavailableReason;
  @override
  bool get floodRetryAvailable => true;
  @override
  String? regionalFloodScope;
  @override
  Future<bool> setScopedFloods(bool enabled, {String? scope}) async {
    preferences = preferences.copyWith(includeScopedFloods: enabled);
    floodUnavailableReason = 'Radio busy. Try again.';
    notifyListeners();
    return false;
  }

  @override
  String get floodMember => 'YOW';

  @override
  String? currentFloodScope;

  @override
  bool get canChooseFloodScope => true;
  @override
  bool isConnected = true;
  @override
  GrantCoordinator? get grants => null;
  @override
  int get queueSize => 0;
  @override
  int get heldUploadCount => 0;
  @override
  List<OfflineSession> get offlineSessions => const [];
  @override
  int get minimumFloodInterval => 30;
  @override
  int minModeInterval = 15;
  @override
  int get regionalCarpeaterCount => 2;
  @override
  bool supportsMultiBytePaths = false;
  @override
  String? get devicePublicKey => null;
  @override
  int hopBytes = 3;
  @override
  void setHopBytes(int value) {
    hopBytes = value;
    notifyListeners();
  }

  @override
  void updatePreferences(UserPreferences value) {
    preferences = value;
    notifyListeners();
  }

  @override
  int get traceHopBytes => 4;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.isGetter ? false : super.noSuchMethod(invocation);
}

void main() {
  if (ServerConfig.isAlpha) {
    testWidgets('Alpha groups destinations, queue, sessions and radio privacy',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: _Drive(), child: const MaterialApp(home: SettingsScreen())));
      expect(find.text('API Endpoints'), findsNothing);
      expect(find.text('Profile Visibility'), findsOneWidget);
      expect(find.textContaining('color accessibility'), findsOneWidget);
      await tester.tap(find.text('Data'));
      await tester.pumpAndSettle();
      expect(find.text('API Endpoints'), findsOneWidget);
      expect(find.text('MeshMapper only'), findsOneWidget);
      expect(find.text('Clear Ping Markers'), findsOneWidget);
      for (final (title, detail) in [
        ('Upload Queue', 'All caught up'),
        ('Offline Sessions', 'No offline sessions stored'),
      ]) {
        await tester.tap(find.text(title));
        await tester.pumpAndSettle();
        expect(find.text(detail), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Profile Visibility'));
      await tester.pumpAndSettle();
      expect(find.text('Use “Anonymous” on the radio'), findsOneWidget);
      expect(find.text('Private'), findsNothing);
      expect(find.text('Anonymous Mode'), findsNothing);
    });

    testWidgets(
        'disconnected settings keep the radio and Trace options separate',
        (tester) async {
      final drive = _Drive()
        ..isConnected = false
        ..preferences = const UserPreferences(includeScopedFloods: true)
        ..floodUnavailableReason = 'Connect to a radio first.';
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: WardrivingSettingsPage())));
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      for (final label in [
        'Anonymous Mode',
        'Discovery Drop',
        'Trace Bytes',
        'TX Bytes',
        'Resume floods'
      ]) {
        expect(find.text(label), findsNothing);
      }
      expect(find.textContaining('Floods paused'), findsNothing);
      expect(find.text('Strong Signal Filter'), findsOneWidget);
      expect(find.text('Path Bytes'), findsOneWidget);
      expect(find.text('Wardriving scope'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Trace Mode'));
      await tester.pumpAndSettle();
      expect(find.text('Trace Bytes'), findsOneWidget);
      expect(find.text('Trace interval'), findsOneWidget);
      expect(find.text('Path Bytes'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'radio controls preserve region policy and confirm disabling the filter',
        (tester) async {
      final drive = _Drive()
        ..isConnected = true
        ..supportsMultiBytePaths = true
        ..regionalFloodScope = 'yow';
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: WardrivingSettingsPage())));
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      expect(find.text('#yow · Set by YOW'), findsOneWidget);
      expect(find.text('Set Scope'), findsNothing);
      expect(find.text('3 bytes'), findsOneWidget);
      await tester.tap(find.text('Path Bytes'));
      await tester.pumpAndSettle();
      expect(find.text('1 byte'), findsNothing);
      await tester.tap(find.text('2 bytes'));
      await tester.pumpAndSettle();
      expect(drive.hopBytes, 2);
      await tester.ensureVisible(find.text('Strong Signal Filter'));
      await tester.tap(find.text('Strong Signal Filter'));
      await tester.pumpAndSettle();
      expect(drive.preferences.disableRssiFilter, isFalse);
      await tester.tap(find.text('Disable Filter'));
      await tester.pumpAndSettle();
      expect(drive.preferences.disableRssiFilter, isTrue);
      await tester.tap(find.text('Strong Signal Filter'));
      await tester.pumpAndSettle();
      expect(drive.preferences.disableRssiFilter, isFalse);
    });

    testWidgets('Trace rechecks the regional minimum while its picker is open',
        (tester) async {
      final drive = _Drive()
        ..minModeInterval = 30
        ..preferences = const UserPreferences(autoPingInterval: 60);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: WardrivingSettingsPage())));
      await tester.tap(find.text('Trace Mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Trace interval'));
      await tester.pumpAndSettle();
      expect(find.text('15 seconds'), findsNothing);
      drive.minModeInterval = 60;
      await tester.tap(find.text('30 seconds').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Trace interval'));
      await tester.pumpAndSettle();
      expect(drive.preferences.autoPingInterval, 60);
      expect(find.text('30 seconds'), findsNothing);
    });

    testWidgets('failed enable shows one persistent reason with a retry',
        (tester) async {
      final drive = _Drive()..regionalFloodScope = 'yow';
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child:
              const MaterialApp(home: Scaffold(body: ScopedFloodSettings()))));
      await tester.tap(find.text('Include Scoped Floods'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Radio busy'), findsOneWidget);
      expect(find.text('Resume floods'), findsOneWidget);
    });
  }

  testWidgets(
      'drivers can reach scope and radio controls without changing their preferences',
      (tester) async {
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final drive = _Drive();
    addTearDown(drive.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: drive,
        child: const MaterialApp(home: WardrivingSettingsPage())));
    if (!ServerConfig.isAlpha) {
      expect(find.text('Advanced'), findsNothing);
      expect(find.text('Anonymous Mode'), findsOneWidget);
      return;
    }
    expect(find.text('How mapping works'), findsOneWidget);
    expect(find.text('Auto Skip'), findsNothing);
    expect(find.text('Advanced'), findsOneWidget);
    expect(find.textContaining('floods'), findsNothing);
    expect(find.text('Include Scoped Floods'), findsNothing);
    await tester.tap(find.text('How mapping works'));
    await tester.pumpAndSettle();
    expect(find.text('Discovery'), findsOneWidget);
    expect(find.text('Advanced'), findsNothing);
    expect(find.text('Auto Skip'), findsOneWidget);
    expect(find.textContaining('7 days'), findsOneWidget);
    expect(find.textContaining('keeps listening'), findsOneWidget);
    expect(find.textContaining('flood'), findsNothing);
    expect(find.text('Scope Discovery'), findsOneWidget);
    expect(find.textContaining('30 minutes'), findsOneWidget);
    expect(find.textContaining('14 days'), findsOneWidget);
    expect(find.text('No reply'), findsOneWidget);
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.text('Discovery Drop'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Include Scoped Floods'), findsOneWidget);
    expect(find.text('Set Scope'), findsOneWidget);
    expect(find.text('Min Ping Distance'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('CARpeaters'));
    await tester.pumpAndSettle();
    expect(find.text('CARpeater Filter'), findsNothing);
    expect(find.text('My CARpeaters'), findsOneWidget);
    expect(find.text('Add CARpeater'), findsOneWidget);
    expect(find.text('Regional CARpeaters'), findsOneWidget);
    expect(find.text('Strong Signal Filter'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    drive.currentFloodScope = 'yow';
    drive.updatePreferences(drive.preferences);
    await tester.pumpAndSettle();
    expect(find.textContaining('#yow'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
