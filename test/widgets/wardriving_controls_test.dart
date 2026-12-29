import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/settings/wardriving_settings_page.dart';
import 'package:mesh_mapper/services/countdown_timer_service.dart';
import 'package:mesh_mapper/services/ping_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/status/session_status.dart';
import 'package:mesh_mapper/services/watch/watch_models.dart';
import 'package:mesh_mapper/widgets/ping_controls.dart';
import 'package:mesh_mapper/widgets/status_bar.dart';
import 'package:provider/provider.dart';

class _Drive extends ChangeNotifier implements AppStateProvider {
  @override
  int get antennaSetupConnection => 1;
  @override
  UserPreferences preferences = const UserPreferences();
  @override
  String floodMember = 'YOW';
  @override
  String? regionalFloodScope;
  @override
  String? currentFloodScope;
  @override
  String? floodUnavailableReason;
  @override
  bool floodRetryAvailable = false;
  @override
  bool canChooseFloodScope = true;
  @override
  bool isTargetedModeRunning = false;
  @override
  bool scopedFloodsActive = false;
  @override
  bool autoPingEnabled = false;
  @override
  Future<bool> savePersonalFloodScope(String name) async {
    preferences = preferences.copyWith(
        personalFloodScopes:
            preferences.personalFloodScopes.withScope(floodMember, name));
    notifyListeners();
    return true;
  }

  @override
  final timerListenable = ValueNotifier(0);
  @override
  final cooldownTimer = CooldownTimer();
  @override
  int get traceHopBytes => 2;
  @override
  int get repeaterCount => 0;
  @override
  int get companionFirmwareVersionCode => 13;
  @override
  List<Repeater> get repeaters => const [];
  SessionActivity activity = SessionActivity.idle;

  @override
  SessionStatus get sessionStatus {
    const idle =
        (activity: SessionActivity.idle, deadline: null, isBlocked: false);
    return (
      activity: activity,
      owner: null,
      deadline: null,
      manual: idle,
      txAuto: idle,
      discovery: idle,
      targeted: idle
    );
  }

  @override
  final rxWindowTimer = RxWindowTimer();
  @override
  final discoveryWindowTimer = DiscoveryWindowTimer();
  @override
  int floodCooldownSeconds = 0;
  @override
  bool get wardrivingManualReady => true;
  @override
  int get zoneSlotsAvailable => 10;
  @override
  SessionStartAvailability sessionStartAvailability(AutoMode mode) =>
      (allowed: mode == AutoMode.passive, reason: null);
  @override
  AutoMode get autoMode => AutoMode.passive;
  @override
  ListeningAction get listeningAction => ListeningAction.capacity;
  @override
  PingValidation get pingValidation => PingValidation.valid;
  @override
  PingValidation get manualPingValidation => PingValidation.valid;
  @override
  PingValidation get autoModeValidation => PingValidation.valid;
  @override
  String? get devicePublicKey => null;
  @override
  String? get displayDeviceName => 'T-Deck';
  @override
  void updatePreferences(UserPreferences value) {
    preferences = value;
    notifyListeners();
  }

  int manualSends = 0;
  @override
  Future<bool> sendPing({bool Function()? shouldAbortBeforeTransmit}) async {
    manualSends++;
    return true;
  }

  @override
  Future<bool> toggleAutoPing(AutoMode mode,
      {bool Function()? shouldAbortBeforeTransmit,
      bool restore = false}) async {
    expect(mode, AutoMode.passive);
    autoPingEnabled = !autoPingEnabled;
    notifyListeners();
    return true;
  }

  @override
  int get minimumFloodInterval => 60;
  @override
  bool get floodDisabled => false;
  @override
  bool isConnected = true;
  @override
  String? zoneName;
  @override
  String? targetRepeaterId;
  @override
  bool get offlineMode => false;
  void pauseForTransfer() {
    scopedFloodsActive = false;
    floodMember = 'YGK';
    notifyListeners();
  }

  int admissions = 0;
  @override
  Future<bool> setScopedFloods(bool enabled, {String? scope}) async {
    admissions++;
    currentFloodScope = enabled ? regionalFloodScope ?? scope : null;
    scopedFloodsActive = enabled;
    preferences = preferences.copyWith(includeScopedFloods: enabled);
    notifyListeners();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isGetter) {
      if (invocation.memberName == #targetRepeaterId ||
          invocation.memberName == #deviceModel) {
        return null;
      }
      return false;
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  Future<void> mount(WidgetTester tester, _Drive drive) async {
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: drive,
        child: const MaterialApp(home: Scaffold(body: ScopedFloodSettings()))));
    await tester.pumpAndSettle();
  }

  testWidgets('save a scope without enabling floods or acquiring a slot',
      (tester) async {
    final drive = _Drive();
    await mount(tester, drive);
    await tester.tap(find.text('Set Scope'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '#Yow');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(drive.preferences.personalFloodScopes['YOW'], 'yow');
    expect(drive.admissions, 0);
    expect(drive.scopedFloodsActive, isFalse);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(drive.currentFloodScope, 'yow');
  });

  testWidgets('personal scope validates and binds the member before enabling',
      (tester) async {
    final drive = _Drive();
    await mount(tester, drive);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a scope for YOW'), findsOneWidget);
    for (final bad in ['', '*', '#*', 'bad name', '#a,#b']) {
      await tester.enterText(find.byType(TextFormField), bad);
      await tester.pump();
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull);
    }
    await tester.enterText(find.byType(TextFormField), '#East');
    await tester.pump();
    await tester.tap(find.text('Save and enable'));
    await tester.pumpAndSettle();
    expect(drive.currentFloodScope, 'east');
    expect(find.text('Flood interval'), findsOneWidget);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(drive.scopedFloodsActive, isFalse);
    expect(find.text('Flood interval'), findsNothing);
  });

  testWidgets('cancel and crossing into another member cannot opt in',
      (tester) async {
    final drive = _Drive();
    await mount(tester, drive);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(drive.admissions, 0);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    drive.floodMember = 'YGK';
    await tester.enterText(find.byType(TextFormField), 'east');
    await tester.pump();
    await tester.tap(find.text('Save and enable'));
    await tester.pumpAndSettle();
    expect(drive.admissions, 0);
  });

  testWidgets('disabled presets never offer a personal name', (tester) async {
    final drive = _Drive()
      ..canChooseFloodScope = false
      ..floodUnavailableReason = 'Floods disabled';
    await mount(tester, drive);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsNothing);
    expect(drive.admissions, 0);
  });

  testWidgets(
      'paused flood intent can be cancelled when the preset blocks sending',
      (tester) async {
    final drive = _Drive()
      ..preferences = const UserPreferences(includeScopedFloods: true)
      ..canChooseFloodScope = false
      ..floodUnavailableReason = 'Floods disabled';
    await mount(tester, drive);
    expect(find.textContaining('Floods paused.'), findsOneWidget);
    expect(find.text('Resume floods'), findsNothing);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(drive.preferences.includeScopedFloods, isFalse);
  });

  testWidgets('an explicit retry rechecks a full preset', (tester) async {
    final drive = _Drive()
      ..preferences = const UserPreferences(includeScopedFloods: true)
      ..regionalFloodScope = 'ottawa'
      ..floodRetryAvailable = true
      ..floodUnavailableReason = 'No flood slots available.';
    await mount(tester, drive);
    expect(drive.admissions, 0);
    await tester.tap(find.text('Resume floods'));
    await tester.pumpAndSettle();
    expect(drive.currentFloodScope, 'ottawa');
    expect(drive.admissions, 1);
  });

  testWidgets('fixed names are locked to the region', (tester) async {
    final drive = _Drive()
      ..canChooseFloodScope = false
      ..regionalFloodScope = 'ottawa';
    await mount(tester, drive);
    await tester.tap(find.text('Include Scoped Floods'));
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsNothing);
    expect(drive.currentFloodScope, 'ottawa');
  });

  if (ServerConfig.isAlpha) {
    testWidgets('a deferred direct check shows the reason in both bars',
        (tester) async {
      final drive = _Drive()
        ..autoPingEnabled = true
        ..activity = SessionActivity.deferred;
      for (final compact in [false, true]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: WardrivingPanel(compact: compact)))));
        expect(find.text('Recently mapped · Still listening'), findsOneWidget);
        expect(find.text(compact ? 'Stop' : 'Stop Wardriving'), findsOneWidget);
      }
    });

    testWidgets('first antenna selection never starts a drive', (tester) async {
      final drive = _Drive();
      for (final compact in [false, true]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: WardrivingPanel(compact: compact)))));
        await tester.pumpAndSettle();
        expect(find.text('Start Wardriving'), findsNothing);
        await tester.tap(find.text('Set antenna position'));
        await tester.pumpAndSettle();
        expect(find.text('Where’s the antenna?'), findsOneWidget);
        await tester.tap(compact ? find.text('Enclosed') : find.byType(CloseButton));
        await tester.pumpAndSettle();
        expect(drive.preferences.externalAntennaSet, compact);
        expect(drive.autoPingEnabled, isFalse);
      }
      expect(find.text('Start Wardriving'), findsOneWidget);
    });

    testWidgets('Trace preserves disabled Start and separate Stop Trace', (tester) async {
      final drive = _Drive()
        ..isTargetedModeRunning = true
        ..autoPingEnabled = true;
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: Scaffold(body: WardrivingPanel()))));
      await tester.pumpAndSettle();
      expect(find.text('Trace in progress'), findsOneWidget);
      expect(find.text('Stop Trace'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsNothing);
      await tester.tap(find.text('Start Wardriving'));
      expect(drive.autoPingEnabled, isTrue);
    });

    testWidgets('saved flood preference stays quiet when disconnected',
        (tester) async {
      final drive = _Drive()
        ..preferences = const UserPreferences(includeScopedFloods: true)
        ..isConnected = false
        ..floodUnavailableReason = 'Connect to a radio first.';
      for (final compact in [false, true]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(
                    body: SizedBox(
                        width: 393,
                        child: WardrivingPanel(
                            compact: compact, onToggleSize: () {}))))));
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.send), findsNothing);
        expect(find.textContaining('paused'), findsNothing);
        expect(find.text('Connect to a radio first.'), findsNothing);
        expect(find.text('Admin'), findsOneWidget);
        expect(find.text(compact ? 'Trace' : 'Trace Mode'), findsOneWidget);
        await tester.tap(find.text('Start Wardriving'));
        expect(drive.autoPingEnabled, isFalse);
      }
    });

    testWidgets('resume is explicit and uses the currently permitted scope',
        (tester) async {
      final drive = _Drive()
        ..preferences = const UserPreferences(includeScopedFloods: true)
        ..autoPingEnabled = true
        ..floodRetryAvailable = true
        ..regionalFloodScope = 'ottawa'
        ..zoneName = 'Ottawa'
        ..floodUnavailableReason = 'No flood slots available.';
      Future<void> show({bool compact = false}) async {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(
                    body: SizedBox(
                        width: 390,
                        child: WardrivingPanel(
                            compact: compact, onToggleSize: () {}))))));
        await tester.pumpAndSettle();
      }

      await show();
      expect(find.text('No flood slots in Ottawa'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsNothing);
      expect(find.text('Resume floods'), findsNothing);
      drive.floodUnavailableReason = null;
      await show(compact: true);
      expect(drive.admissions, 0);
      expect(find.byIcon(Icons.directions_car), findsOneWidget);
      await tester.tap(find.text('Resume floods'));
      await tester.pumpAndSettle();
      expect(drive.admissions, 1);
      expect(find.text('Scoped floods · #ottawa'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsOneWidget);
    });

    testWidgets('scope changes remove Send Ping and block stale sends',
        (tester) async {
      final drive = _Drive()
        ..preferences = const UserPreferences(externalAntennaSet: true);
      await drive.setScopedFloods(true, scope: 'east');
      Future<void> show(Widget widget) async {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: SizedBox(width: 288, child: widget)))));
        await tester.pumpAndSettle();
      }

      final expanded = WardrivingPanel(onToggleSize: () {});
      await show(const CompactPingControls());
      expect(find.text('Scoped floods · #east'), findsOneWidget);
      expect(find.text('Start Wardriving'), findsOneWidget);
      await show(expanded);
      expect(find.text('Scoped floods · #east'), findsOneWidget);
      await tester.tap(find.text('Send Ping'));
      expect(drive.manualSends, 0);
      await tester.tap(find.text('Start Wardriving'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send Ping'));
      expect(drive.manualSends, 1);

      drive.pauseForTransfer();
      await tester.pumpAndSettle();
      expect(find.textContaining('#east'), findsNothing);
      expect(find.text('Set Scope'), findsOneWidget);
      expect(
          tester.getSize(find.byType(WardrivingPanel)).height,
          lessThanOrEqualTo(
              PingControls.portraitHeight(drive, compact: false)));
      expect(find.text('Send Ping'), findsNothing);
      await show(const CompactPingControls());
      expect(find.text('Wardriving'), findsOneWidget);
      expect(find.text('Direct checks · Floods paused'), findsOneWidget);
      expect(find.textContaining('#east'), findsNothing);
      expect(find.byIcon(Icons.send), findsNothing);
      expect(drive.manualSends, 1);
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(drive.autoPingEnabled, isFalse);
    });

    testWidgets('direct start, manual cooldown and Stop work across layouts',
        (tester) async {
      final drive = _Drive()
        ..preferences = const UserPreferences(
            externalAntennaSet: true, powerLevelSet: true);
      Future<void> show(Widget widget, {double width = 200}) async {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: SizedBox(width: width, child: widget)))));
        await tester.pumpAndSettle();
      }

      await show(const LandscapePingControls());
      expect(find.text('Start Wardriving'), findsOneWidget);
      await show(const PingControls(), width: 320);
      expect(find.text('Start Wardriving'), findsOneWidget);
      await show(const CompactPingControls());
      expect(zoneHasTxCapacity(drive), isTrue);
      expect(showTxCounter(drive), isFalse);
      await tester.tap(find.text('Start Wardriving'));
      await tester.pump();
      expect(find.text('Stop'), findsOneWidget);
      expect(find.text('Wardriving'), findsOneWidget);
      expect(find.text('Direct checks'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsNothing);
      await drive.setScopedFloods(true, scope: 'east');
      expect(showTxCounter(drive), isTrue);
      await show(const PingControls());
      expect(find.text('Stop Wardriving'), findsOneWidget);
      await tester.tap(find.text('Send Ping'));
      expect(drive.manualSends, 1);
      drive.floodCooldownSeconds = 10;
      await show(const LandscapePingControls());
      expect(find.text('Ready in 10s'), findsOneWidget);
      await tester.tap(find.text('Ready in 10s'));
      expect(drive.manualSends, 1);
      await show(const CompactPingControls());
      final cooling = find.descendant(
          of: find.byTooltip('Ready in 10s'),
          matching: find.byType(OutlinedButton));
      expect(tester.widget<OutlinedButton>(cooling).onPressed, isNull);
      expect(find.bySemanticsLabel('Send Ping'), findsOneWidget);
      final ring = tester.widget<CircularProgressIndicator>(
          find.byType(CircularProgressIndicator));
      expect(ring.value, closeTo(1 / 3, .001));
      expect(find.text('Scoped floods · #east'), findsOneWidget);
      await tester.tap(cooling);
      expect(drive.manualSends, 1);
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(drive.autoPingEnabled, isFalse);
    });
  }
}
