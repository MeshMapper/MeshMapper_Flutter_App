import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_models.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_session.dart';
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

class _Session extends ChangeNotifier implements RepeaterAdminSession {
  _Session(this.target);
  @override
  final RepeaterTarget target;
  @override
  bool isAdmin = false;
  @override
  bool get isLoggedIn => isAdmin;
  @override
  RepeaterAdminState get state => isAdmin ? RepeaterAdminState.admin : RepeaterAdminState.idle;
  @override
  Future<bool> login(String password) async {
    isAdmin = true;
    notifyListeners();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #closed:
      case #busy:
        return false;
      case #route:
        return const RepeaterRoute.direct();
      case #neighbours:
        return <RepeaterNeighbour>[];
      case #neighboursTotal:
        return 0;
      case #neighboursFetchedAt:
      case #lastError:
        return null;
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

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
  final ValueNotifier<int> timerListenable = ValueNotifier(0);
  @override
  final cooldownTimer = CooldownTimer();
  @override
  int get traceHopBytes => 2;
  @override
  int get repeaterCount => 0;
  @override
  int get companionFirmwareVersionCode => 13;
  @override
  List<Repeater> repeaters = [];
  @override
  Position? get currentPosition => null;
  @override
  String? recentRepeaterKey;
  @override
  String? get repeaterAdminBlockReason => isConnected ? null : 'Disconnected';
  @override
  RepeaterAdminSession? repeaterAdminSession;
  @override
  bool get isRepeaterAdminActive => repeaterAdminSession != null;
  @override
  bool isRepeaterClaimed(String hex) => false;
  @override
  Future<String?> readRepeaterPassword(String hex) async => null;
  @override
  Future<void> closeRepeaterAdminSession() async {
    repeaterAdminSession = null;
    notifyListeners();
  }

  @override
  Future<RepeaterAdminSession?> openRepeaterAdminSession(RepeaterTarget target) async {
    repeaterAdminSession = _Session(target);
    notifyListeners();
    return repeaterAdminSession;
  }

  @override
  Future<bool> applyTraceTarget(String id, {required bool switching, String? fullKey}) async {
    expect(isTargetedModeRunning, switching);
    targetRepeaterId = id;
    recentRepeaterKey = fullKey;
    autoPingEnabled = isTargetedModeRunning = true;
    notifyListeners();
    return true;
  }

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
      (allowed: !mode.needsFloodSlot, reason: null);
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
    expect(mode, isTargetedModeRunning ? AutoMode.targeted : AutoMode.passive);
    isTargetedModeRunning = false;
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
  bool isAutoReconnecting = false;

  void setConnection(bool connected, {bool reconnecting = false}) {
    isConnected = connected;
    isAutoReconnecting = reconnecting;
    notifyListeners();
  }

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
          invocation.memberName == #portalAccount ||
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
    testWidgets('centred actions, explicit start, change, cancel and full-key Admin',
        (tester) async {
      Repeater sample(String prefix, String name) => Repeater(id: 'AB',
          name: name, hexId: prefix.padRight(64, '1'), lat: 0, lon: 0,
          lastHeard: 1, enabled: 1);
      final drive = _Drive()
        ..preferences = const UserPreferences(externalAntennaSet: true, autoPowerSet: true)
        ..repeaters = [sample('ABCD', 'First'), sample('ABEF', 'Other')];
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive, child: const MaterialApp(home: Scaffold(body: WardrivingPanel()))));
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(find.byType(TextField), findsNothing);
      expect(tester.getCenter(find.text('Trace')).dx, lessThan(95));
      expect(tester.getCenter(find.text('Admin')).dx, greaterThan(225));
      await tap('Trace');
      await tap('First');
      expect(drive.targetRepeaterId, isNull);
      await tap('Start Trace');
      expect(drive.targetRepeaterId, 'ABCD');
      await tap('ABCD');
      expect(find.text('Tracing now'), findsOneWidget);
      await tap('Other');
      expect(drive.targetRepeaterId, 'ABCD');
      await tap('Switch to ABEF');
      expect(drive.targetRepeaterId, 'ABEF');
      await tap('ABEF');
      await tester.enterText(find.byType(TextField), 'ba');
      await tester.pump();
      expect(find.textContaining('Switch to'), findsNothing);
      await tester.enterText(find.byType(TextField), 'ba12');
      await tester.pump();
      await tap('Switch to BA12');
      expect(drive.targetRepeaterId, 'BA12');
      await tap('Stop Trace');
      await tap('Admin');
      await tester.enterText(find.byType(TextField), 'AB');
      await tester.pump();
      expect(drive.repeaterAdminSession, isNull);
      await tap('Other');
      expect(drive.repeaterAdminSession!.target.hexId, drive.repeaters.last.hexId);
      expect(find.text('Repeater login'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(drive.repeaterAdminSession, isNull);
      await tap('Other');
      await tap('Log in');
      expect(find.text('Logged in as admin'), findsOneWidget);
      expect(find.text('Neighbours'), findsOneWidget);
      await tap('Done');
      expect(drive.repeaterAdminSession, isNull);
      expect(drive.targetRepeaterId, 'BA12');
    });

    testWidgets('a deferred direct check shows the reason in both bars',
        (tester) async {
      final drive = _Drive()
        ..autoPingEnabled = true
        ..activity = SessionActivity.deferred;
      for (final compact in [false, true]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: WardrivingPanel(landscape: compact)))));
        expect(find.text('Auto Skip'), findsOneWidget);
        expect(find.text('Stop Wardriving'), findsOneWidget);
      }
    });

    testWidgets('first antenna selection never starts a drive', (tester) async {
      final drive = _Drive();
      for (final compact in [false, true]) {
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive,
            child: MaterialApp(
                home: Scaffold(body: WardrivingPanel(landscape: compact)))));
        await tester.pumpAndSettle();
        expect(find.text('Start Wardriving'), findsNothing);
        await tester.tap(find.text('Set Antenna Position'));
        await tester.pumpAndSettle();
        expect(find.text('Where’s the antenna?'), findsOneWidget);
        await tester.tap(compact ? find.text('Enclosed') : find.byType(CloseButton));
        await tester.pumpAndSettle();
        expect(drive.preferences.externalAntennaSet, compact);
        expect(drive.autoPingEnabled, isFalse);
      }
      expect(find.text('Start Wardriving'), findsOneWidget);
    });

    testWidgets('Trace replaces Start with Stop Trace', (tester) async {
      final drive = _Drive()
        ..isTargetedModeRunning = true
        ..autoPingEnabled = true;
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: Scaffold(body: WardrivingPanel()))));
      await tester.pumpAndSettle();
      expect(find.text('Start Wardriving'), findsNothing);
      expect(find.text('Stop Trace'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsNothing);
      await tester.tap(find.text('Stop Trace'));
      expect(drive.autoPingEnabled, isFalse);
    });

    for (final landscape in [false, true]) {
      testWidgets('Connect Radio replaces idle controls when disconnected '
          '(landscape: $landscape)', (tester) async {
        final drive = _Drive()
          ..preferences = const UserPreferences(
              externalAntennaSet: true, includeScopedFloods: true)
          ..isConnected = false
          ..floodUnavailableReason = 'Connect to a radio first.';
        var connectRequests = 0;
        await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: landscape ? 740 : 320,
                child: NotificationListener<ConnectRadioNotification>(
                  onNotification: (_) {
                    connectRequests++;
                    return true;
                  },
                  child: WardrivingPanel(landscape: landscape),
                ),
              ),
            ),
          ),
        ));
        final connect = find.text('Connect Radio');
        expect(connect, findsOneWidget);
        final label = tester.element(connect);
        final button = label.findAncestorWidgetOfExactType<Material>();
        expect(button?.color, Theme.of(label).colorScheme.primary);
        expect(find.byIcon(Icons.send), findsNothing);
        expect(find.textContaining('paused'), findsNothing);
        expect(find.text('Connect to a radio first.'), findsNothing);
        expect(find.text('Admin'), findsNothing);
        expect(find.text('Trace'), findsNothing);
        expect(find.text('Start Wardriving'), findsNothing);
        await tester.tap(connect);
        await tester.pumpAndSettle();
        expect(connectRequests, 1);
        expect(drive.autoPingEnabled, isFalse);
        expect(drive.manualSends, 0);

        drive.setConnection(true);
        await tester.pumpAndSettle();
        expect(connect, findsNothing);
        expect(find.text('Admin'), findsOneWidget);
        expect(find.text('Trace'), findsOneWidget);
        expect(find.text('Start Wardriving'), findsOneWidget);
        final start = tester.element(find.text('Start Wardriving'));
        expect(start.findAncestorWidgetOfExactType<Material>()?.color,
            Theme.of(start).colorScheme.primary);

        drive.setConnection(false, reconnecting: true);
        await tester.pumpAndSettle();
        expect(connect, findsNothing);
        drive.setConnection(false);
        await tester.pumpAndSettle();
        expect(connect, findsOneWidget);
      });
    }

    testWidgets('a radio drop during a drive keeps Stop available',
        (tester) async {
      final drive = _Drive()
        ..autoPingEnabled = true
        ..isConnected = false;
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
          value: drive,
          child: const MaterialApp(home: Scaffold(body: WardrivingPanel()))));
      expect(find.text('Connect Radio'), findsNothing);
      await tester.tap(find.text('Stop Wardriving'));
      await tester.pumpAndSettle();
      expect(find.text('Connect Radio'), findsOneWidget);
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
                            landscape: compact))))));
        await tester.pumpAndSettle();
      }

      await show();
      expect(find.text('No flood slots in Ottawa'), findsOneWidget);
      expect(find.byIcon(Icons.send), findsNothing);
      expect(find.text('Resume floods'), findsNothing);
      drive.floodUnavailableReason = null;
      await show(compact: true);
      expect(drive.admissions, 0);
      expect(find.byIcon(Icons.pause_circle_outline), findsWidgets);
      await tester.tap(find.text('Resume floods'));
      await tester.pumpAndSettle();
      expect(drive.admissions, 1);
      expect(find.text('#ottawa'), findsOneWidget);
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

      const portrait = WardrivingPanel();
      await show(const CompactPingControls());
      expect(find.text('Scoped floods · #east'), findsOneWidget);
      expect(find.text('Start Wardriving'), findsOneWidget);
      await show(portrait);
      expect(find.text('Scoped floods · #east'), findsOneWidget);
      expect(find.text('Send Ping'), findsNothing);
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
              PingControls.portraitHeight(drive)));
      expect(find.text('Send Ping'), findsNothing);
      await show(const CompactPingControls());
      expect(find.text('Paused'), findsOneWidget);
      expect(find.text('Direct checks continue.'), findsOneWidget);
      expect(find.textContaining('#east'), findsNothing);
      expect(find.byIcon(Icons.send), findsNothing);
      expect(drive.manualSends, 1);
      await tester.tap(find.text('Stop Wardriving'));
      await tester.pumpAndSettle();
      expect(drive.autoPingEnabled, isFalse);
    });

    testWidgets('Stop stays centred with a gap before Send Ping and its countdown', (tester) async {
      final drive = _Drive()
        ..preferences = const UserPreferences(externalAntennaSet: true)
        ..autoPingEnabled = true;
      await drive.setScopedFloods(true, scope: 'yow');
      for (final width in [288.0, 320.0, 393.0, 480.0]) {
        for (final cooldown in [0, 10]) {
          drive.floodCooldownSeconds = cooldown;
          drive.timerListenable.value++;
          await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
            value: drive, child: MaterialApp(home: Scaffold(
              body: SizedBox(width: width, child: const WardrivingPanel())))));
          await tester.pumpAndSettle();
          expect(find.text('#yow'), findsOneWidget);
          expect(find.byIcon(Icons.radar), findsOneWidget);
          expect(find.byIcon(Icons.arrow_upward), findsOneWidget);
          expect(find.byIcon(Icons.cell_tower), findsNothing);
          final stop = tester.getRect(find.widgetWithText(OutlinedButton, 'Stop Wardriving'));
          final send = tester.getRect(find.widgetWithIcon(OutlinedButton, Icons.send));
          expect(stop.center.dx, closeTo(width / 2, .01));
          expect(send.left - stop.right, greaterThanOrEqualTo(7.99));
          expect(send.width, greaterThanOrEqualTo(44));
        }
      }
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
      expect(find.text('Stop Wardriving'), findsOneWidget);
      expect(find.text('Discovery'), findsOneWidget);
      expect(find.text('Every 30s'), findsOneWidget);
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
      expect(find.bySemanticsLabel('Send Ping, Ready in 10s'), findsOneWidget);
      final ring = tester.widget<CircularProgressIndicator>(
          find.byType(CircularProgressIndicator));
      expect(ring.value, closeTo(1 / 3, .001));
      expect(find.text('#east'), findsOneWidget);
      await tester.tap(cooling);
      expect(drive.manualSends, 1);
      await tester.tap(find.text('Stop Wardriving'));
      await tester.pumpAndSettle();
      expect(drive.autoPingEnabled, isFalse);
    });
  }
}
