import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/connection_state.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/connection_screen.dart';
import 'package:mesh_mapper/screens/home_screen.dart';
import 'package:mesh_mapper/screens/onboarding/onboarding_prompt_gate.dart';
import 'package:mesh_mapper/services/bluetooth/ble_connect_retry_policy.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/connection_messages.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('connection shows the correct radio and regional controls',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(370, 840);
    addTearDown(tester.view.reset);
    final state = _ConnectedAppState();
    addTearDown(state.dispose);
    await tester.pumpWidget(_host(state));
    await tester.pumpAndSettle();
    if (!ServerConfig.isAlpha) {
      expect(find.text('Power Level'), findsOneWidget);
      expect(find.text('Antenna position'), findsNothing);
      expect(find.text('Radio default'), findsOneWidget);
      return;
    }

    final antenna = find.text('Antenna position');
    final power = find.text('Reported power');
    expect(
        tester.getTopLeft(antenna).dy, lessThan(tester.getTopLeft(power).dy));
    expect(find.text('RX Channels'), findsOneWidget);
    expect(find.text('Wardriving scope'), findsOneWidget);
    expect(find.text('#ottawa'), findsOneWidget);
    expect(find.byIcon(Icons.lock_outline), findsOneWidget);
    expect(find.text('Radio default'), findsNothing);

    await tester.tap(antenna);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Enclosed'));
    await tester.pumpAndSettle();
    expect(state.preferences.externalAntennaSet, isTrue);
    expect(state.preferences.externalAntenna, isFalse);
    await tester.tap(antenna);
    await tester.pumpAndSettle();
    await tester.tap(find.text('In the open'));
    await tester.pumpAndSettle();
    expect(state.preferences.externalAntenna, isTrue);
    expect(state.preferences.powerLevelSet, isTrue);

    await tester.tap(power);
    await tester.pumpAndSettle();
    expect(
        find.textContaining('radio’s output stays the same'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  if (ServerConfig.isAlpha) {
    testWidgets('map leads with the radio and keeps antenna placement editable',
        (tester) async {
      final app = _DirectState();
      addTearDown(app.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(appBar: AppBar(title: ListenableBuilder(
          listenable: app,
          builder: (_, __) => MapRadioHeader(app),
        ))),
      ));
      expect(find.text('MeshMapper'), findsNothing);
      expect(tester.getTopLeft(find.text('MrAlders0n_Car')).dy,
          lessThan(tester.getTopLeft(find.text('In the open')).dy));
      await tester.tap(find.text('In the open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Enclosed'));
      await tester.pumpAndSettle();
      expect(find.text('Enclosed'), findsOneWidget);
      expect(app.autoPingEnabled, isFalse);
      app.updatePreferences(const UserPreferences(externalAntennaSet: false));
      await tester.pumpAndSettle();
      expect(find.text('Set Antenna Position'), findsOneWidget);
    });

    testWidgets('disconnected map restores the app name without antenna actions',
        (tester) async {
      final app = _PairingErrorState();
      addTearDown(app.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(appBar: AppBar(title: MapRadioHeader(app))),
      ));
      expect(find.text('MeshMapper'), findsOneWidget);
      expect(find.text('Disconnected'), findsOneWidget);
      expect(find.byIcon(Icons.settings_input_antenna), findsNothing);
    });

    testWidgets('restoring a saved antenna never opens the picker',
        (tester) async {
      final app = _DirectState()
        ..preferences = const UserPreferences()
        ..antennaSetupConnection = null;
      addTearDown(app.dispose);
      await tester.pumpWidget(_host(app));
      await tester.pumpAndSettle();
      expect(find.byType(CloseButton), findsNothing);
      app.antennaSetupConnection = 1;
      app.updatePreferences(app.preferences.copyWith(
          externalAntennaSet: true, externalAntenna: true));
      await tester.pumpAndSettle();
      expect(find.text('Where’s the antenna?'), findsNothing);
      expect(find.text('In the open'), findsOneWidget);
    });

    testWidgets('unset antenna prompts once, dismissal leaves a required row',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(393, 852);
      addTearDown(tester.view.reset);
      final app = _DirectState()..preferences = const UserPreferences();
      addTearDown(app.dispose);
      Widget host(bool allow) => ChangeNotifierProvider<AppStateProvider>.value(
          value: app, child: MaterialApp(
              home: ConnectionScreen(allowAntennaPrompt: allow)));
      await tester.pumpWidget(host(false));
      await tester.pumpAndSettle();
      expect(find.text('Where’s the antenna?'), findsNothing);
      await tester.pumpWidget(host(true));
      await tester.pumpAndSettle();
      expect(find.text('Where’s the antenna?'), findsOneWidget);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      app.updatePreferences(app.preferences);
      await tester.pumpAndSettle();
      expect(find.text('Where’s the antenna?'), findsNothing);
      expect(app.preferences.externalAntennaSet, isFalse);
      expect(find.text('Set Antenna Position'), findsOneWidget);
      await tester.ensureVisible(find.text('Required before wardriving'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Required before wardriving'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('In the open'));
      await tester.pumpAndSettle();
      expect(app.preferences.externalAntenna, isTrue);
      expect(app.preferences.externalAntennaSet, isTrue);
      expect(find.text('Set Antenna Position'), findsNothing);
      expect(find.text('Antenna position'), findsOneWidget);
      expect(app.autoPingEnabled, isFalse);
    });

    testWidgets('direct mapping shows capacity once and keeps radio actions',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(393, 715);
      addTearDown(tester.view.reset);
      final app = _DirectState();
      addTearDown(app.dispose);
      await tester.pumpWidget(_host(app));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.lan), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('Where’s the antenna?'), findsNothing);
      expect(find.text('10/10 Open'), findsOneWidget);
      expect(find.text('ONQC'), findsOneWidget);
      expect(find.text('YOW'), findsOneWidget);
      expect(find.textContaining('no TX slot'), findsNothing);
      expect(find.textContaining('Listening only'), findsNothing);
      expect(find.text('Public key'), findsNothing);
      await tester.ensureVisible(find.text('Radio details'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Radio details'));
      await tester.pumpAndSettle();
      expect(find.text('LoRa settings'), findsOneWidget);
      expect(find.text('62.5 kHz · SF7 · CR5', findRichText: true), findsOneWidget);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.ensureVisible(find.text('Public key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Public key'));
      await tester.pump();
      expect(copied, app.devicePublicKey);
      await tester.ensureVisible(find.text('Registered via'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Registered via'));
      await tester.pumpAndSettle();
      expect(find.text('Registration Methods'), findsOneWidget);
      expect(find.textContaining('Registered via API'), findsOneWidget);
      await tester.tap(find.text('Got it'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect'));
      await tester.pump();
      expect(app.flushed, isTrue);
    });

    testWidgets('real holds and regional flood restrictions stay visible',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(393, 852);
      addTearDown(tester.view.reset);
      final app = _DirectState()
        ..mappingRestriction = 'Radio settings could not be verified.'
        ..floodDisabled = true;
      addTearDown(app.dispose);
      await tester.pumpWidget(_host(app));
      await tester.pumpAndSettle();
      expect(find.text(app.mappingRestriction!), findsOneWidget);
      await tester.ensureVisible(find.text('Flood Off'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Flood Off'));
      await tester.pumpAndSettle();
      expect(find.text('Flood Traffic Disabled'), findsOneWidget);
      expect(find.textContaining('Discovery and Trace'), findsOneWidget);
      await tester.tap(find.text('Got it'));
      await tester.pumpAndSettle();
    });

    testWidgets('location recovery stays visible and offline hides live data',
        (tester) async {
      final app = _DirectState()..gpsStatus = GpsStatus.permissionDenied;
      addTearDown(app.dispose);
      await tester.pumpWidget(_host(app));
      await tester.pumpAndSettle();
      expect(find.text('Location Off'), findsOneWidget);
      expect(find.text('10/10 Open'), findsOneWidget);
      expect(find.byIcon(Icons.cloud_off), findsWidgets);
      app.gpsStatus = GpsStatus.locked;
      app.offlineMode = true;
      app.updatePreferences(app.preferences);
      await tester.pumpAndSettle();
      expect(find.text('Location Off'), findsNothing);
      expect(find.text('10/10 Open'), findsNothing);
      expect(find.text('ONQC'), findsNothing);
      expect(find.text('#ottawa'), findsNothing);
      expect(find.text('Go Online'), findsOneWidget);
      expect(find.byIcon(Icons.cloud_done), findsWidgets);
      await tester.tap(find.text('RX Channels'));
      await tester.pumpAndSettle();
      expect(find.text('#testing'), findsOneWidget);
      expect(find.text('Active region'), findsNothing);
      expect(find.textContaining('MeshMapper Development'), findsOneWidget);
    });

    testWidgets('connected layout wraps at large text and keeps actions pinned',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final app = _DirectState();
      addTearDown(app.dispose);
      for (final size in [const Size(320, 540), const Size(720, 320)]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(_host(app));
        await tester.pumpAndSettle();
        if (find.text('#analyzertest').evaluate().isEmpty) {
          final channels = find.text('RX Channels');
          await tester.ensureVisible(channels);
          await tester.pumpAndSettle();
          await tester.tap(channels);
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(find.text('#analyzertest'));
        await tester.pumpAndSettle();
        expect(find.text('Disconnect').hitTestable(), findsOneWidget);
        expect(find.text('Go Offline').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });
  }

  for (final state in [_NetworkErrorState(), _ZoneUnavailableState()]) {
    testWidgets('server reachability at ${state.runtimeType}', (tester) async {
      addTearDown(state.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
        value: state,
        child: const MaterialApp(home: ConnectionScreen()),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Connection interrupted'), findsOneWidget);
      expect(find.textContaining('Check your connection'), findsOneWidget);
      expect(find.textContaining('No Internet'), findsNothing);
      expect(find.text('Uploads paused'), findsNothing);
      expect(find.text('Go Offline'), findsOneWidget);
      if (state is _ZoneUnavailableState) {
        expect(find.text('Retry Now'), findsOneWidget);
        expect(find.text('Retrying in 15s...'), findsOneWidget);
        await tester.tap(find.text('Go Offline'));
        await tester.pumpAndSettle();
        expect(find.text(ServerConfig.isAlpha ? 'Go Offline?' : 'Enable Offline Mode?'), findsOneWidget);
      }
    });
  }

  testWidgets('maintenance retains one offline toggle and its details link',
      (tester) async {
    final state = _MaintenanceState();
    addTearDown(state.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: state,
      child: const MaterialApp(home: ConnectionScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Go Offline'), findsOneWidget);
    expect(find.text('More Info'), findsOneWidget);
    expect(find.textContaining('Planned outage'), findsOneWidget);
    await tester.tap(find.text('Go Offline'));
    await tester.pumpAndSettle();
    expect(find.text(ServerConfig.isAlpha ? 'Go Offline?' : 'Enable Offline Mode?'), findsOneWidget);
  });

  testWidgets('waiting for GPS offers a retry before checking the zone',
      (tester) async {
    final appState = _WaitingForGpsState();
    addTearDown(appState.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: appState,
      child: const MaterialApp(home: ConnectionScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Waiting for GPS'), findsOneWidget);
    expect(find.text('Checking MeshMapper Zone...'), findsNothing);
    await tester.tap(find.text('Retry GPS'));
    await tester.pumpAndSettle();
    expect(appState.restarts, 1);
  });

  testWidgets('radio refusal shows registration help and keeps retry available',
      (tester) async {
    final state = _RegistrationErrorState();
    addTearDown(state.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: state,
      child: const MaterialApp(home: ConnectionScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Couldn’t register radio'), findsOneWidget);
    expect(find.textContaining('radio’s clock'), findsOneWidget);
    expect(find.text('Couldn’t verify access'), findsNothing);
    expect(find.text('Try Again'), findsOneWidget);
    expect(find.text('Go Offline'), findsOneWidget);
  });

  testWidgets('pairing help and retry fit on a short landscape screen',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(667, 320);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final appState = _PairingErrorState();
    addTearDown(appState.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: appState,
      child: const MaterialApp(home: ConnectionScreen()),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('Forget This Device'), findsOneWidget);
    final retry = find.text('Try Again');
    await tester.ensureVisible(retry);
    await tester.pumpAndSettle();
    expect(retry.hitTestable(), findsOneWidget);
  });

  for (final automatic in [false, true]) {
    testWidgets('connection warning waits for onboarding automatic=$automatic',
        (tester) async {
      final appState = _ConnectedAppState();
      addTearDown(appState.dispose);
      await tester.pumpWidget(_host(appState, automatic: automatic));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open onboarding'));
      await tester.pumpAndSettle();

      appState.queuePathWarning();
      await tester.pumpAndSettle();
      expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
      expect(appState.pendingPathHashWarning, isNotNull);
      // Repeated provider notifications must not schedule warnings while held.
      appState.queuePathWarning();
      await tester.pumpAndSettle();
      expect(find.text('Multi-Byte Paths Enabled'), findsNothing);

      if (automatic) {
        await tester.tap(find.text('Start Guide'));
        await tester.pumpAndSettle();
        expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
        expect(appState.pendingPathHashWarning, isNotNull);
      }
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Multi-Byte Paths Enabled'), findsOneWidget);
      expect(appState.pendingPathHashWarning, isNull);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
      expect(find.byType(ConnectionScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('connection disposes safely while onboarding holds a warning',
      (tester) async {
    final appState = _ConnectedAppState();
    final connectionVisible = ValueNotifier(true);
    addTearDown(appState.dispose);
    addTearDown(connectionVisible.dispose);
    await tester
        .pumpWidget(_host(appState, connectionVisible: connectionVisible));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open onboarding'));
    await tester.pumpAndSettle();
    appState.queuePathWarning();
    await tester.pumpAndSettle();
    expect(appState.pendingPathHashWarning, isNotNull);
    connectionVisible.value = false;
    await tester.pump();
    expect(find.byType(ConnectionScreen, skipOffstage: false), findsNothing);
    // Verify listener ownership without adding a test-only production API.
    // ignore: invalid_use_of_protected_member
    expect(OnboardingGuideCoordinator.shared.hasListeners, isFalse);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(OnboardingGuideCoordinator.shared.isReserved, isFalse);
    expect(appState.pendingPathHashWarning, isNotNull);
    expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('scheduled connection warning rechecks onboarding reservation',
      (tester) async {
    final appState = _ConnectedAppState()..queuePathWarning();
    addTearDown(appState.dispose);
    final presenter = OnboardingGuidePresenter();
    var guideScheduled = false;
    await tester.pumpWidget(ChangeNotifierProvider<AppStateProvider>.value(
      value: appState,
      child: MaterialApp(
        home: Builder(builder: (context) {
          if (!guideScheduled) {
            guideScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              presenter.showManual(context);
            });
          }
          return const ConnectionScreen();
        }),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Page 1 of 12'), findsOneWidget);
    expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
    expect(appState.pendingPathHashWarning, isNotNull);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Multi-Byte Paths Enabled'), findsOneWidget);
    expect(appState.pendingPathHashWarning, isNull);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Multi-Byte Paths Enabled'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

Widget _host(_ConnectedAppState appState,
    {bool automatic = false, ValueNotifier<bool>? connectionVisible}) {
  final presenter = OnboardingGuidePresenter();
  return ChangeNotifierProvider<AppStateProvider>.value(
    value: appState,
    child: MaterialApp(
      home: Builder(
        builder: (context) => Column(
          children: [
            Expanded(
              child: connectionVisible == null
                  ? const ConnectionScreen()
                  : ValueListenableBuilder<bool>(
                      valueListenable: connectionVisible,
                      builder: (_, visible, __) =>
                          visible ? const ConnectionScreen() : const SizedBox(),
                    ),
            ),
            TextButton(
              onPressed: () => automatic
                  ? presenter.showAutomatic(context,
                      complete: () async => true, returnToMap: () {})
                  : presenter.showManual(context),
              child: const Text('Open onboarding'),
            ),
          ],
        ),
      ),
    ),
  );
}

// Supply a connected snapshot without starting BLE, GPS or API services.
// The actual screen owns all warning scheduling and dialog presentation.
class _ConnectedAppState extends ChangeNotifier implements AppStateProvider {
  @override
  UserPreferences preferences = const UserPreferences(
      powerLevelSet: true, externalAntennaSet: true, externalAntenna: true);
  @override
  void updatePreferences(UserPreferences value) {
    preferences = value;
    notifyListeners();
  }

  @override
  int? antennaSetupConnection = 1;
  @override
  TransportType get selectedTransport => TransportType.ble;
  @override
  bool get listeningOnly => false;
  @override
  String get floodMember => 'YOW';
  @override
  bool get canChooseFloodScope => false;
  @override
  String get regionalFloodScope => 'ottawa';
  @override
  ConnectionStep get connectionStep => ConnectionStep.connected;
  @override
  bool get isConnected => true;
  @override
  bool get isZoneTransferInProgress => false;
  @override
  bool get isInZoneGracePeriod => false;
  @override
  bool get isAirborne => false;
  @override
  GpsStatus get gpsStatus => GpsStatus.locked;
  @override
  bool get offlineMode => false;
  @override
  bool get txAllowed => true;
  @override
  bool get maintenanceMode => false;
  @override
  bool get isCheckingZone => false;
  @override
  bool get floodDisabled => false;
  @override
  bool get autoPingEnabled => false;
  @override
  List<String> get regionalChannels => [];

  ({int hopBytes, String reason})? _warning;
  @override
  ({int hopBytes, String reason})? get pendingPathHashWarning => _warning;

  void queuePathWarning() {
    _warning = (hopBytes: 2, reason: 'set by your regional admin');
    notifyListeners();
  }

  @override
  void clearPathHashWarning() {
    _warning = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isGetter) return null;
    return super.noSuchMethod(invocation);
  }
}

class _DirectState extends _ConnectedAppState {
  @override
  GpsStatus gpsStatus = GpsStatus.locked;
  @override
  bool offlineMode = false;
  @override
  TransportType get selectedTransport => TransportType.tcp;
  @override
  bool get txAllowed => false;
  @override
  String? mappingRestriction;
  @override
  bool floodDisabled = false;
  @override
  bool get inZone => true;
  @override
  String get displayZoneName => 'Ottawa–Quebec Corridor';
  @override
  String get zoneGroupCode => 'ONQC';
  @override
  String get shortZoneCode => 'ONQC';
  @override
  String get headerRadioName => 'MrAlders0n_Car';
  @override
  String get zoneCode => 'YOW';
  @override
  int get zoneSlotsAvailable => 10;
  @override
  int get zoneSlotsMax => 10;
  @override
  List<String> get regionalChannels => ['#ottawa', '#testing', '#analyzertest'];
  @override
  String get displayDeviceName => 'Long companion name for narrow screens';
  @override
  String get devicePublicKey => '0123456789abcdef' * 4;
  @override
  String get authType => 'API';
  @override
  String get radioConfigDisplay => '910.525 MHz · 62.5 kHz · SF7 · CR5';

  bool flushed = false;
  @override
  Future<void> disconnect({
    bool closeApp = true,
    Map<String, dynamic>? releaseExtras,
    bool flushQueue = false,
  }) async {
    flushed = flushQueue;
  }
}

class _PairingErrorState extends _ConnectedAppState {
  @override
  ConnectionStep get connectionStep => ConnectionStep.disconnected;
  @override
  bool get isConnected => false;
  @override
  bool get isScanning => false;
  @override
  bool get isAutoReconnecting => false;
  @override
  bool get isNetworkError => false;
  @override
  bool get isAuthError => false;
  @override
  TransportType get selectedTransport => TransportType.ble;
  @override
  String get connectionError => IosPairingFailure.removed.message;
}

class _RegistrationErrorState extends _PairingErrorState {
  @override
  bool get isAuthError => true;
  @override
  bool get isRadioRegistrationError => true;
  @override
  String get connectionError => radioRegistrationMessages['radio_clock']!;
}

class _WaitingForGpsState extends _ConnectedAppState {
  int restarts = 0;
  @override
  bool get isBluetoothOff => false;
  @override
  ConnectionStep get connectionStep => ConnectionStep.disconnected;
  @override
  bool get isConnected => false;
  @override
  bool get isScanning => false;
  @override
  bool get isAutoReconnecting => false;
  @override
  TransportType get selectedTransport => TransportType.ble;
  @override
  GpsStatus get gpsStatus => GpsStatus.searching;
  @override
  Future<void> restartGpsAfterPermission({bool keepTracking = false}) async {
    restarts++;
  }
}

class _NetworkErrorState extends _PairingErrorState {
  @override
  bool get isNetworkError => true;
}

class _ZoneUnavailableState extends _WaitingForGpsState {
  @override
  GpsStatus get gpsStatus => GpsStatus.locked;
  @override
  String get zoneCheckError => 'Timeout';
  @override
  String get zoneCheckErrorReason => 'network';
  @override
  int get zoneCheckRetryCountdown => 15;
}

class _MaintenanceState extends _WaitingForGpsState {
  @override
  bool get maintenanceMode => true;
  @override
  String get maintenanceMessage => 'Planned outage';
  @override
  String get maintenanceUrl => 'https://example.invalid/maintenance';
}
