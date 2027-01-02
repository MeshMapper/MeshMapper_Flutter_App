import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../models/flood_scope.dart';
import 'flood_permission.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver, AppLifecycleState, Brightness, Rect;
import 'package:geolocator/geolocator.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:app_links/app_links.dart';
import 'package:uuid/uuid.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart' show SharePlus, ShareParams, XFile;
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import '../utils/reporting_watts.dart';
import '../debug/store_capture.dart';
import '../models/carpeater_report.dart';
import '../models/connection_state.dart';
import '../models/device_model.dart';
import '../models/noise_floor_session.dart';
import '../models/drive_activity.dart';
import '../models/onboarding_guide_progress.dart';
import '../models/ping_data.dart';
import '../models/log_entry.dart';
import '../models/remembered_device.dart';
import '../models/scope_log_entry.dart';
import '../models/scope_marker.dart';
import '../models/repeater.dart';
import '../models/map_view_state.dart';
import '../models/user_preferences.dart';
import '../services/app_auth/auth_store.dart';
import '../services/app_auth/enrollment_client.dart';
import '../services/app_auth/grant_coordinator.dart';
import '../services/app_auth/mapping_authorization.dart';
import '../services/app_auth/drive_deadline.dart';
import '../services/app_auth/models.dart';
import '../services/app_auth/native_keys.dart' show NativeKeys;
import '../services/app_auth/recording_manifest.dart';
import '../services/app_auth/recording_upload.dart';
import '../services/app_auth/signed_transport.dart';
import '../services/airborne_release.dart';
import '../services/api_queue_service.dart';
import '../utils/debouncer.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/mvt_cells.dart';
import '../utils/connection_messages.dart';
import '../utils/store_links.dart';
import '../services/api_service.dart';
import '../services/coverage_tile_refresh.dart';
import 'repeater_list_state.dart';
import '../services/audio_service.dart';
import '../services/background_location_policy.dart';
import '../services/precise_location_gate.dart';
import '../services/noise_floor_session_store.dart';
import '../services/sound_notification_service.dart';
import '../services/background_service.dart';
import '../services/border_loader.dart';
import '../services/debug_file_logger.dart';
import '../services/disconnect_alert_decision.dart';
import '../services/offline_session_service.dart';
import '../services/offline_session_export.dart';
import '../services/bluetooth/ble_connect_retry_policy.dart';
import '../services/bluetooth/bluetooth_service.dart';
import '../services/transport/android_serial_service.dart';
import '../services/transport/companion_transport.dart';
import '../services/transport/tcp_service.dart';
import '../services/device_model_service.dart';
import '../services/gps_service.dart';
import '../services/gps_simulator_service.dart';
import '../services/idle_session.dart';
import '../services/drive_automation.dart';
import '../services/wardriving_schedule.dart';
import '../services/link_decision.dart';
import '../services/profile_visibility.dart';
import '../services/location_consent.dart';
import '../services/meshcore/advert_collector.dart';
import '../services/meshcore/channel_service.dart';
import '../services/meshcore/connection.dart';
import '../services/meshcore/scope_lease.dart' show ScopeCancelToken;
import '../services/meshcore/crypto_service.dart';
import '../services/meshcore/packet_validator.dart'
    show PacketValidator, ChannelInfo;
import '../services/meshcore/regional_carpeater_filter.dart';
import '../services/meshcore/rx_logger.dart';
import '../services/meshcore/tx_tracker.dart';
import '../services/meshcore/unified_rx_handler.dart';
import '../services/ping_service.dart';
import '../services/path_hash_mode_policy.dart';
import '../services/countdown_timer_service.dart';
import '../services/app_intents/app_intent_bridge_service.dart';
import '../services/app_intents/app_intent_commands.dart';
import '../services/app_intents/last_companion_connection.dart';
import '../services/app_intents/siri_gps_start.dart';
import '../services/app_intents/siri_snapshot_builder.dart';
import '../services/app_intents/siri_snapshot_models.dart';
import '../services/external_commands/external_command_models.dart';
import '../services/external_commands/external_session_commands.dart';
import '../services/external_surfaces/geo/external_surface_geo_builder.dart';
import '../services/live_activity/live_activity_heard.dart';
import '../services/live_activity/live_activity_models.dart';
import '../services/status/android_notification.dart';
import '../services/status/session_phase_resolver.dart';
import '../services/status/session_status.dart';
import '../services/status/session_status_resolver.dart';
import '../services/live_activity/live_activity_service.dart';
import '../services/watch/watch_bridge_service.dart';
import '../services/watch/watch_models.dart';
import '../services/custom_api_service.dart';
import '../services/portal_account_cache_writer.dart';
import '../services/portal_account_service.dart';
import '../services/portal_token_store.dart';
import '../services/reconnect_flap_guard.dart';
import '../services/recent_coverage_service.dart';
import '../services/reporting_power.dart';
import 'device_connection_setup.dart';
import '../services/repeater_admin/manage_target.dart';
import '../services/scope_discovery/scope_discovery_rules.dart';
import '../services/scope_discovery/scope_lifecycle.dart';
import '../services/scope_discovery/scope_provider_support.dart';
import '../services/scope_discovery/scope_runner.dart';
import '../services/alpha_updates.dart';
import '../services/server_config.dart';
import '../services/server_probe.dart';
import '../services/server_settings_store.dart';
import '../services/server_switch_rules.dart';
import '../services/session_recovery_join.dart';
import '../services/repeater_admin/repeater_admin_api.dart';
import '../services/repeater_admin/repeater_claim_unclaim.dart';
import '../services/repeater_admin/repeater_claims_cache.dart';
import '../services/repeater_admin/repeater_admin_models.dart';
import '../services/repeater_admin/repeater_admin_module.dart';
import '../services/repeater_admin/repeater_admin_session.dart';
import '../utils/constants.dart';
import '../utils/distance_formatter.dart';
import '../utils/geo_validation.dart';
import '../utils/public_key.dart';
import '../utils/repeater_collision.dart';
import '../utils/repeater_nicknames.dart';
import '../utils/short_hop_ids.dart';
import '../utils/ping_colors.dart';
import '../utils/ping_symbol.dart';
import '../utils/radio_filter.dart' as radio_filter;
import '../utils/zone_group.dart';
import '../services/wakelock_service.dart';
import '../utils/debug_logger_io.dart';

/// Auto-ping mode (matches MeshMapper_WebClient behavior)
enum AutoMode {
  /// Active Mode: Sends pings on movement, listens for RX responses
  active,

  /// Discovery retains the stored mode name and the watch command used by older builds.
  passive,

  /// Hybrid Mode: Alternates Discovery + Active pings each interval
  hybrid,

  /// Trace Mode: Zero-hop trace to specific repeater
  targeted;

  /// What the app's own buttons call this mode, minus the trailing "Mode".
  ///
  /// The wire name is not speakable: the UI has never called `targeted`
  /// anything but Trace, so a spoken sentence must not leak the enum name.
  String get displayName => switch (this) {
        AutoMode.active => 'Active',
        AutoMode.passive => 'Discovery',
        AutoMode.hybrid => 'Hybrid',
        AutoMode.targeted => 'Trace',
      };

  bool get needsFloodSlot => this == AutoMode.active || this == AutoMode.hybrid;

  /// The mode word on the wire: the `auto_mode` value the server reads on
  /// every session call and every queued item. Trace is `trace`, never the
  /// enum name. The server's enum is `active`, `hybrid`, `discovery`, `trace`,
  /// `none`; `none` is the provider's word for "no mode running", not a mode.
  String get wireName => switch (this) {
        AutoMode.active => 'active',
        AutoMode.passive => 'discovery',
        AutoMode.hybrid => 'hybrid',
        AutoMode.targeted => 'trace',
      };
}

/// Restore a running mode after a zone transfer using the session's grant.
/// A full zone falls back to Discovery. Trace remains selectable afterwards.
AutoMode resolveZoneRestoreMode(
  AutoMode desired, {
  required bool txAllowed,
  required bool discoveryAllowed,
  required bool enforceHybrid,
  required bool preferredHybrid,
}) {
  // Alpha Trace is a direct operation, independent of flood capacity.
  if (ServerConfig.isAlpha && desired == AutoMode.targeted) return desired;
  if (!txAllowed) return discoveryAllowed ? AutoMode.passive : desired;
  if (enforceHybrid && desired == AutoMode.active) return AutoMode.hybrid;
  if (!enforceHybrid && !preferredHybrid && desired == AutoMode.hybrid) {
    return AutoMode.active;
  }
  return desired;
}

enum ListeningAction { capacity, installation, reconnect }

/// Ping type for the top-heard overlay dots
enum OverlayPingType { tx, disc, trace, rx }

/// Result of uploading an offline session
enum OfflineUploadResult {
  privacyPending,
  /// Upload completed successfully
  success,

  /// Local changes could not be persisted.
  storageError,

  /// A switch owns the connection, or the saved drive is still changing.
  serverChanging,
  recording,
  sessionChanged,

  /// Session file not found
  notFound,

  /// Session data is invalid or empty
  invalidSession,
  localOnly,

  /// API authentication failed (device not registered / genuine rejection)
  authFailed,

  /// App verification or upload access refused the attempt. The driver has
  /// already been given the reason. The radio has nothing to do with it.
  verificationRefused,

  /// The server requires a newer uploader. The drive is still saved.
  updateRequired,

  /// Network/timeout error reaching the API (not an auth rejection) — retryable
  networkError,

  /// Some pings failed to upload
  partialFailure,

  /// Another upload is already in progress
  uploadInProgress,

  /// GPS position required but not available
  gpsRequired,

  /// Zone is disabled server-side
  zoneDisabled,
}

/// How long a teardown waits for an in-flight session recovery before it
/// carries on without it.
@visibleForTesting
const Duration sessionRecoveryWaitTimeout = Duration(seconds: 15);

/// Await an in-flight session recovery, bounded by [limit].
///
/// True when the recovery settled, false when the wait expired. A recovery is
/// two network legs (a `/auth` POST, then the channel and validator work it
/// applies), so a stalled one used to hold `disconnect()` and
/// `_startAutoReconnect()` for as long as it liked, with the UI already
/// showing Disconnecting and the radio still up. Every step the recovery takes
/// after this point re-checks ownership before it touches anything, so giving
/// up on the wait is safe: the recovery finishes on its own and finds it has
/// been superseded.
@visibleForTesting
Future<bool> awaitSessionRecoveryBounded(
  Future<void> recovery, {
  Duration limit = sessionRecoveryWaitTimeout,
}) async {
  try {
    await recovery.timeout(limit);
    return true;
  } on TimeoutException {
    return false;
  }
}

/// How long a Disconnect or Close App tap waits for the queued pings to
/// upload before it releases the session anyway.
@visibleForTesting
const Duration disconnectQueueUploadTimeout = Duration(seconds: 5);

/// Run [upload], bounded by [limit]. True when it finished, false when it
/// timed out or threw. A slow or dead network must not hold the teardown
/// open with the UI already showing Disconnecting, and a failed upload must
/// not abandon it: the queue is cleared and the session released either way.
@visibleForTesting
Future<bool> uploadQueueBounded(
  Future<void> Function() upload, {
  Duration limit = disconnectQueueUploadTimeout,
}) async {
  try {
    await upload().timeout(limit);
    return true;
  } on TimeoutException {
    return false;
  } catch (e) {
    debugError('[APP] Queue upload before release failed: $e');
    return false;
  }
}

/// A completed request can still leave a queue (no route, server backoff,
/// retry delay or more than five batches). Only the queue knows what remains.
/// A timeout does not cancel its Future, so stop it from starting another round.
Future<({List<Map<String, dynamic>> pending, int tagged})> drainForDisconnect(
  ApiQueueService queue,
  ApiService api, {
  Duration limit = disconnectQueueUploadTimeout,
}) async {
  final generation = queue.generation;
  final session = api.sessionId;
  bool ownsQueue() =>
      generation == queue.generation &&
      session != null &&
      session == api.sessionId;
  const empty = (pending: <Map<String, dynamic>>[], tagged: 0);
  if (!ownsQueue()) return empty;
  queue.pauseScheduledUploads();
  var finished = false;
  await uploadQueueBounded(() async {
    if (!await queue.waitForUploadToFinish(limit: limit)) return;
    var left = -1;
    for (var round = 0; round < 5 && !finished && ownsQueue(); round++) {
      await queue.forceUploadWithHoldWait();
      final now = queue.queueSize;
      if (now == 0 || now == left) break;
      left = now;
    }
  }, limit: limit);
  finished = true;
  if (!ownsQueue()) return empty;
  final snapshot = await queue.disconnectSnapshot();
  return ownsQueue() ? snapshot : empty;
}

/// Seconds before the next zone check after [failures] checks in a row got no
/// answer: 5, 10, 20, 40, then every 60. A flat 5 s retried a dead network
/// twelve times a minute for as long as it lasted (500 tries in one Android
/// log), and in a server outage every phone would do the same to /status.
@visibleForTesting
int zoneCheckNetworkRetrySeconds(int failures) {
  if (failures >= 5) return 60;
  if (failures <= 1) return 5;
  return 5 << (failures - 1);
}

/// Whether the error log holds an error the user has not had on screen.
/// [logged] counts every error ever logged and [seen] is that count when the
/// Errors tab was last showing. Counts, not times: a phone clock stepped
/// backwards would stamp new errors before the seen mark and hide them.
@visibleForTesting
bool errorLogHasUnseen(
        {required bool hasEntries, required int logged, required int seen}) =>
    hasEntries && logged > seen;

/// The Go Online refusal when the server says this spot is in no zone,
/// naming the nearest zone when the answer carried one. Offline Mode stays
/// on, and so does wardriving: the check runs before anything is stopped.
@visibleForTesting
String goOnlineOutsideZoneMessage(Map<String, dynamic>? nearestZone,
    {bool isImperial = false}) {
  const outside = 'You are outside every MeshMapper zone.';
  const staysOn = 'Offline Mode stays on.';
  final name = nearestZone?['name'] as String?;
  final km = (nearestZone?['distance_km'] as num?)?.toDouble();
  if (name == null || km == null) return '$outside $staysOn';
  final dist = formatKilometers(km, isImperial: isImperial);
  return '$outside Nearest zone is $name, $dist away. $staysOn';
}

/// Whether a connected radio's companion firmware is too old for scope
/// discovery (below [AppStateProvider.kScopeDiscoveryCompanionVersionCode]).
/// The Scope Discovery switch still saves either way; this only decides
/// whether the Settings tile grows its extra warning line. Not connected
/// means nothing to warn about yet, whatever the last-seen firmware code was.
@visibleForTesting
bool scopeDiscoveryFirmwareTooOld(
        {required bool connected, required int? firmwareCode}) =>
    connected &&
    (firmwareCode ?? 0) < AppStateProvider.kScopeDiscoveryCompanionVersionCode;

/// Whether a "cannot ask non-contacts" flip should add a new error-log entry
/// for the connection that just hit it: only the first time, per connection.
/// `MeshCoreConnection` already fires
/// `onScopeCannotAskNonContactsChanged` at most once per connection life (its
/// own flag never resets to false mid-connection), so this mirrors that
/// guard at the call site rather than relying on it alone.
@visibleForTesting
bool shouldLogScopeContactsFull({required bool alreadyLoggedThisConnection}) =>
    !alreadyLoggedThisConnection;

/// How long a countdown may sit past its deadline before the stuck-timer
/// watchdog names it. Its 500 ms tick clears a finished window a moment after
/// the deadline, so a check that lands in that gap is not a lockout.
const Duration stuckCountdownGrace = Duration(seconds: 2);

/// Whether a countdown is still running at least [stuckCountdownGrace] past
/// its deadline, the stuck-lockout fingerprint. Running with no deadline at
/// all counts as stuck, as it always did.
@visibleForTesting
bool countdownLooksStuck(
    {required bool isRunning,
    required DateTime? endTime,
    required DateTime now}) {
  if (!isRunning) return false;
  if (endTime == null) return true;
  return now.difference(endTime) >= stuckCountdownGrace;
}

/// Whether an auto-reconnect attempt that ended after its reconnect was over
/// should disconnect the connection that is up. [abandonedAtGeneration] is
/// the connect generation an abandon stamped when it caught this attempt in
/// flight, or null when none did (a user Disconnect ended the reconnect).
/// A stamped attempt may only close a connection nobody has started since
/// the abandon: a newer connect bumps the generation and owns what is up.
@visibleForTesting
bool shouldDisconnectOrphanedReconnect({
  required int? abandonedAtGeneration,
  required int currentGeneration,
  required bool connected,
}) {
  if (!connected) return false;
  if (abandonedAtGeneration == null) return true;
  return abandonedAtGeneration == currentGeneration;
}

/// Whether the auto-reconnect budget, running out, gives the attempt's
/// connect a bounded grace to finish instead of abandoning at once. A GATT
/// connect that is about to succeed was otherwise thrown away.
@visibleForTesting
bool reconnectBudgetGivesConnectGrace(
        {required bool connectInFlight, required bool graceUsed}) =>
    connectInFlight && !graceUsed;

/// Whether a connect workflow's auth callback belongs to an attempt that is
/// over. [createdAtGeneration] is the connect generation when the callback
/// was made; [sameConnection] is whether the provider still holds the
/// connection it was made for. An abandoned reconnect bumps the generation
/// and drops its connection, and a stale attempt must not POST /auth then.
@visibleForTesting
bool authCallbackSuperseded({
  required int createdAtGeneration,
  required int currentGeneration,
  required bool sameConnection,
}) =>
    createdAtGeneration != currentGeneration || !sameConnection;

/// Whether a disconnect cleanup, at its end, still owns the provider's
/// current connection objects. [cleanupGeneration] is the connect generation
/// when the cleanup started; a connect begun during the cleanup's awaits
/// bumps it and owns whatever is current by then, for as long as it is
/// [newerConnectLive] (still connecting, or connected). A connect that
/// failed or was cancelled since owns nothing: the session and the objects
/// are the cleanup's again, or the session would be held until it expires.
@visibleForTesting
bool cleanupOwnsCurrentConnection({
  required int cleanupGeneration,
  required int currentGeneration,
  required bool newerConnectLive,
}) =>
    cleanupGeneration == currentGeneration || !newerConnectLive;

/// An auto-reconnect attempt's connect call while it runs. An abandon that
/// catches it stamps the connect generation it moved to, which is how the
/// attempt learns, when it ends, that it no longer owns anything.
class _ReconnectConnectAttempt {
  int? abandonedAtGeneration;
  bool needsPairing = false;
}

/// Whether an /auth answer means this phone just took a TX slot the cached
/// /status count does not know about yet. Not when the server sent its own
/// count, and not for a reused session (it carries `resume_counter`): that
/// slot was already ours, and counting it again on every reconnect walked the
/// estimate down.
@visibleForTesting
bool authTookNewSlot(Map<String, dynamic> authResult) =>
    authResult['tx_allowed'] == true &&
    !authResult.containsKey('slots_available') &&
    !authResult.containsKey('resume_counter');

/// The server replaces the zone map on each status refresh. Only discount
/// a new slot against the snapshot that predates its admission. Keep the
/// reported count intact across reconnects and replacement sessions.
class ZoneSlotEstimate {
  Map<String, dynamic>? _beforeAdmission;

  int? available(Map<String, dynamic>? zone) {
    final count = zone?['slots_available'] as int?;
    return identical(zone, _beforeAdmission) && count != null && count > 0
        ? count - 1
        : count;
  }

  void admit(Map<String, dynamic> zone, Map<String, dynamic> authResult) {
    if (authTookNewSlot(authResult)) {
      _beforeAdmission = zone;
    } else if (authResult.containsKey('slots_available') ||
        authResult['tx_allowed'] != true) {
      release();
    }
  }

  // A newer status already includes our drive and possibly other phones.
  // Refresh it after disconnect instead of guessing how many slots freed.
  bool needsRefreshOnRelease(Map<String, dynamic>? zone) =>
      _beforeAdmission != null &&
      zone != null &&
      !identical(zone, _beforeAdmission);

  void release() => _beforeAdmission = null;
}

/// The least time between two claims refreshes made by auto-reconnects
/// inside one session. The server allows 60 `mine` calls an hour.
@visibleForTesting
const Duration claimsReconcileReconnectSpacing = Duration(minutes: 10);

/// Whether a connect should refresh the companion's repeater claims (the
/// `mine` action). A manual connect always does. An auto-reconnect does only
/// when the session changed or [claimsReconcileReconnectSpacing] has passed
/// since the last connect-time refresh: a reconnect loop otherwise spent the
/// server's hourly cap in minutes.
@visibleForTesting
bool shouldReconcileClaimsOnConnect({
  required bool autoReconnect,
  required String? sessionId,
  required String? lastSessionId,
  required DateTime? lastAt,
  required DateTime now,
}) {
  if (!autoReconnect || lastAt == null) return true;
  if (sessionId != lastSessionId) return true;
  return now.difference(lastAt) >= claimsReconcileReconnectSpacing;
}

/// Main application state provider
class AppStateProvider extends ChangeNotifier with WidgetsBindingObserver {
  // Maximum sizes for in-memory lists to prevent unbounded growth during long sessions
  static const int _maxLogEntries = 500;
  static const int _maxMapPins = 500;
  static const int _maxErrorEntries = 200;

  final BluetoothService _bluetoothService;
  final GpsService _gpsService = GpsService(); // Initialize immediately
  late final ApiService _apiService;
  late final ApiQueueService _apiQueueService;
  late final OfflineSessionService _offlineSessionService;
  late final DeviceModelService _deviceModelService;
  late final CustomApiService _customApiService;
  final _soundNotifications = SoundNotificationService();
  late final AudioService _audioService =
      AudioService(notifications: _soundNotifications);
  late final CooldownTimer
      _cooldownTimer; // Shared cooldown for TX Ping and Active Mode
  late final ManualPingCooldownTimer
      _manualPingCooldownTimer; // Manual ping cooldown (15 seconds)
  late final AutoPingTimer _autoPingTimer;
  late final RxWindowTimer _rxWindowTimer;
  late final DiscoveryWindowTimer
      _discoveryWindowTimer; // Discovery listening window
  late final Listenable _timerListenable;

  /// Whether [_timerListenable] has been assigned *and* had the Live Activity
  /// listener attached.
  ///
  /// `late final` throws on read before assignment, and the assignment happens
  /// partway through [initialize]. A provider torn down before that point —
  /// a widget test, or an early init failure — would otherwise throw on the
  /// first line of [dispose] and skip every cancel below it.
  bool _timerListenerAttached = false;

  final LiveActivityService _liveActivityService = LiveActivityService();
  final WatchBridgeService _watchBridge = WatchBridgeService();
  final AppIntentBridgeService _appIntentBridge = AppIntentBridgeService();
  late final _siriGpsStart = SiriGpsStart(
    admit: admitExternalSessionCommand,
    execute: executeExternalSessionCommand,
    gps: _siriGpsState,
    connectionGeneration: () => _connectGeneration,
  );
  bool _hasEverPairedWatch = false;

  /// Last position handed to the watch, kept so a dropped GPS fix leaves the
  /// puck where it was rather than removing it. See [_resolveWatchPosition].
  WatchPosition? _lastWatchPosition;

  /// Held position behind every distance and ordering decision in the payload.
  /// See [_resolveRankingPosition] for why this one still lags on purpose.
  ({double lat, double lon})? _rankingPosition;
  WatchHapticCue? _watchCue;

  /// The pending cue, for as long as the watch would still present it.
  ///
  /// **Age, not delivery.** This used to be dropped the moment a snapshot
  /// carrying it came back from native — but that reply means
  /// `updateApplicationContext` accepted the blob, not that the watch ingested
  /// it, and the wearer's wrist is usually down at exactly that moment. Since
  /// the cue ID sits in the urgency key, the very next flush was urgent and
  /// overwrote the retained context with a cue-less payload, often within a
  /// second. The watch woke to idle UI and no account of the failure it had
  /// just been told about — the failure path having quietly deleted its own
  /// only evidence.
  ///
  /// Re-attaching costs nothing and cannot double-buzz: the watch keys its
  /// haptics on `presentedCueIDs`, and past [WatchWire.cueReadableFor] it
  /// drops the cue itself rather than asserting a dead failure as current.
  WatchHapticCue? get _presentableWatchCue {
    final cue = _watchCue;
    if (cue == null) return null;
    return cue.isPresentableAt(DateTime.now()) ? cue : null;
  }

  /// Human-readable failure from the most recent server-side session check.
  /// The bool returned by that check controls the action; this preserves the
  /// discarded explanation for a wrist action's later failure cue.
  ExternalCommandReason? _lastSessionCheckFailureReason;
  bool _liveActivitySessionActive = false;
  bool _liveActivityManualSession = false;
  String? _liveActivitySessionId;

  /// When the current session began, so read-only surfaces can say "this
  /// session" and mean it rather than "whatever is in the recent history".
  DateTime? _liveActivitySessionStartedAt;
  DateTime? _liveActivityCycleStartedAt;
  DateTime? _pendingLiveActivityCycleStart;
  ScopeMarker? _dashboardLookup;
  String? _sentFloodScope;
  String? _sentFloodMember;
  SessionOperation? _liveActivityOperation;
  MeshCoreConnection? _meshCoreConnection;
  PingService? _pingService;
  UnifiedRxHandler? _unifiedRxHandler;
  TxTracker? _txTracker;
  RxLogger? _rxLogger;
  StreamSubscription? _logRxDataSubscription;
  StreamSubscription? _noiseFloorSubscription;
  StreamSubscription? _batterySubscription;

  // Transport selection
  TransportType _selectedTransport = TransportType.ble;
  CompanionTransport? _activeTransport;
  StreamSubscription? _transportConnectionSubscription;

  // Device identity
  String _deviceId = '';

  // Connection state
  ConnectionStatus _connectionStatus = ConnectionStatus.disconnected;
  ConnectionStep _connectionStep = ConnectionStep.disconnected;
  String? _connectionError;
  String? _authErrorReason;
  bool _isNetworkError = false; // Track if connection failed due to network
  final _alphaUpdates = AlphaUpdates();
  AppUpdateRequirement? _appUpdateRequirement; // Set when /auth said outofdate

  /// How the app was installed (`PackageInfo.installerStore`), read only when
  /// the server refuses this build. Replaceable in tests, where the real
  /// plugin call hangs.
  @visibleForTesting
  Future<String?> Function() installerStoreReader =
      () async => (await PackageInfo.fromPlatform()).installerStore;

  // Bluetooth adapter state (on/off)
  BluetoothAdapterState _bluetoothAdapterState = BluetoothAdapterState.unknown;
  StreamSubscription? _adapterStateSubscription;
  StreamSubscription? _connectionSubscription;
  StreamSubscription? _gpsStatusSubscription;
  StreamSubscription? _gpsPositionSubscription;

  // GPS state
  GpsStatus _gpsStatus = GpsStatus.permissionDenied;
  Position? _currentPosition;
  ({double lat, double lon})? _lastKnownPosition;
  bool _lastPositionLoaded = false;
  DateTime?
      _lastPositionSaveTime; // Throttle position saves to every 30 seconds
  bool _firstGpsLockLogged =
      false; // Track if we've logged first GPS lock message

  // Device info
  DeviceModel? _deviceModel;
  String? _manufacturerString;
  String? _firmwareVersionString;
  String? _devicePublicKey;
  String? _offlineContactUri;

  /// Connected device name (e.g., "MeshCore-MrAlders0n_Elecrow" for BLE, "TCP 10.0.0.1:5000" for TCP)
  String? get connectedDeviceName =>
      (_activeTransport ?? _bluetoothService).connectedDevice?.name;

  /// Display name from SelfInfo (reflects user's chosen name in MeshCore)
  /// BLE advertisement name may be cached/stale after device rename
  String? _displayDeviceName;

  /// The device name to display (prefers SelfInfo name over BLE advertisement name)
  /// SelfInfo name reflects user's chosen name in MeshCore; BLE name may be cached/stale
  String? get displayDeviceName =>
      _displayDeviceName ?? connectedDeviceName?.replaceFirst('MeshCore-', '');

  /// Radio name set by debug-only store capture mode. Display only: it never
  /// feeds connection logic, which reads [connectedDeviceName].
  String? _storeCaptureRadioName;

  /// Radio name for the Home screen header, or null when no radio is
  /// connected. Capture mode shows a fixed name so screenshots carry no
  /// personal device name.
  String? get headerRadioName =>
      _storeCaptureRadioName ??
      (connectedDeviceName != null ? (displayDeviceName ?? 'Unknown') : null);

  // Ping state
  PingStats _pingStats = const PingStats();
  bool _autoPingEnabled = false;
  AutoMode _autoMode = ServerConfig.isAlpha ? AutoMode.passive : AutoMode.active;
  final _idleClock = DriveIdleClock();
  final _radioTiming = <String, WardrivingTiming>{};
  bool _isPingSending = false; // True immediately when ping button clicked
  /// True from the moment a stop begins until the teardown behind it has
  /// finished. It covers the awaits that [isPendingDisable]'s own flag does
  /// not: the inline stop branch (which never parks a disable at all) and the
  /// drain's provider half, which runs after PingService has already cleared
  /// its flag. Without it "is the session stopping" was true for only the first
  /// part of a stop, and a second Stop arriving in either window was admitted
  /// and re-ran the teardown, re-arming the 5 second cooldown from zero.
  bool _autoPingStopping = false;

  bool _autoPingStarting =
      false; // True while an auto mode is starting (before the first notify)
  int _queueSize = 0;
  int? _currentNoiseFloor;
  int? _currentBatteryPercent;

  // Discovered devices
  List<DiscoveredDevice> _discoveredDevices = [];
  bool _isScanning = false;
  StreamSubscription<DiscoveredDevice>? _activeScanSubscription;

  /// True while connectToDevice is waiting on the BLE transport connect, the
  /// one stretch of a connect the user can cancel (up to 3 x 15 s when the
  /// radio is off or out of range).
  bool _bleTransportConnecting = false;

  /// True while [cancelConnect] is tearing the pending BLE connect down.
  bool _isCancellingConnect = false;

  // TX/RX markers for map
  final List<TxPing> _txPings = [];
  final List<RxPing> _rxPings = [];

  // Track which repeaters have pins in current batch (cleared on flush)
  // Prevents duplicate pins within a batch, but allows new pins after flush
  final Set<String> _currentBatchRepeaters = {};

  // TX/RX log entries
  final List<TxLogEntry> _txLogEntries = [];
  final List<RxLogEntry> _rxLogEntries = [];
  final List<DiscLogEntry> _discLogEntries = [];
  final List<TraceLogEntry> _traceLogEntries = [];
  final List<ScopeMarker> _scopeMarkers = [];
  List<ScopeMarker> get scopeMarkers => List.unmodifiable(_scopeMarkers);
  int _scopeMarkerRevision = 0;
  int get scopeMarkerRevision => _scopeMarkerRevision;

  void _addScopeMarker(ScopeMarker marker) {
    if (_isDisposed) return;
    if (_scopeMarkers.length >= _maxLogEntries) _scopeMarkers.removeAt(0);
    _scopeMarkers.add(marker);
    if (_liveActivitySessionActive) _dashboardLookup = marker;
    // Keep the request with the drive that sent it, even if live pins are
    // cleared while waiting. An interrupted request is never a timeout.
    final drive = _currentNoiseFloorSession;
    final summary = drive?.activity;
    if (summary != null) summary['scope'] = (summary['scope'] ?? 0) + 1;
    void finish() {
      marker.removeListener(finish);
      if (_isDisposed) return;
      drive?.recordScope(marker);
      if (!_scopeMarkers.contains(marker)) return;
      if (!marker.visible) _scopeMarkers.remove(marker);
      _scopeMarkerRevision++;
      _notifyMapNow();
    }
    marker.addListener(finish);
    _scopeMarkerRevision++;
    _notifyMapNow();
  }

  final ScopeLogStore _scopeLog = ScopeLogStore(maxEntries: _maxLogEntries);
  final List<PingEventMarker> _deferredPingMarkers = [];
  final List<PingEventMarker> _startingDeferredHistory = [];

  /// Where the last deferred marker was dropped, the anchor for the minimum
  /// ping distance. A deferral drops its own marker once the phone has moved
  /// that far, so a drive through mapped ground leaves the whole trail of
  /// rings while a parked car leaves one.
  double? _lastDeferredMarkerLat;
  double? _lastDeferredMarkerLon;

  List<PingEventMarker> get deferredPingMarkers =>
      List.unmodifiable(_deferredPingMarkers);
  int _siriObservationRevision = 0;

  // Top repeaters overlay, updated live on each ping event. The map's Top
  // Heard box, the watch's heard rows and the Live Activity's rows all read
  // this one list, so the three surfaces cannot disagree. It holds up to
  // UserPreferences.topHeardRowsMax rows; the map shows the user's row
  // setting of them and the other surfaces the first [_surfaceTopHeardRows].
  List<({String repeaterId, double snr, OverlayPingType type})>
      _topRepeatersOverlay = [];
  DateTime? _topRepeatersOverlayUpdatedAt;

  /// Ping rows the Live Activity, CarPlay and the watch show, whatever the
  /// in-app Top Heard Rows setting is.
  static const int _surfaceTopHeardRows = 3;

  /// Every repeater the latest ping heard (upper-case display IDs), regardless
  /// of how many rows are stored or shown. The Live Activity's "HEARD NOW n"
  /// header counts them, plus the RX repeater only when it is not one of them.
  Set<String> _topRepeatersOverlayHeardIds = const {};

  /// The fullest identity known for each overlay row, keyed by the display hash
  /// the row is shown under.
  ///
  /// Discovery responses carry the responder's full 64-character public key and
  /// traces carry their 4-byte target, so for those rows the phone knows
  /// exactly who answered. TX echoes and passive RX carry only the path byte,
  /// and are absent here because nothing better exists for them.
  ///
  /// Replaced wholesale by [_updateTopRepeaters], never merged, and for the
  /// same reason those slots are: a hash that meant one repeater in a discovery
  /// response says nothing about who a later TX echo under the same hash was.
  Map<String, String> _overlayIdentityById = const {};
  ({String repeaterId, double snr})? _rxOverlaySlot;
  Timer? _rxOverlayWindowTimer;

  // When the RX slot last changed, for the Live Activity's current-or-last
  // distinction. The rows themselves come from the overlay above.
  DateTime? _liveActivityRxUpdatedAt;

  // Targeted mode state
  String? _targetRepeaterId;

  // User error log entries
  final List<UserErrorEntry> _errorLogEntries = [];

  // Errors logged so far, how many of them the user has had on screen, and
  // whether the Errors tab is showing now. The Log tab's dot means an unseen
  // error, not any error: it used to clear only with Clear all logs.
  int _errorsLogged = 0;
  int _errorsSeen = 0;
  bool _errorLogOnScreen = false;

  // User preferences
  UserPreferences _preferences = const UserPreferences();

  // The only durable profile data here is upload intent. Ownership proof,
  // standings and visibility never survive account or radio changes.
  ProfileRequests? _requests;
  OwnerProfile? _ownerProfile;
  int _profileEpoch = 0;
  bool _profileBusy = false;
  bool _profileUnavailable = false;
  bool _loadingRequests = false;
  Future<bool?> Function()? explainProfileMigration;

  bool get profileBusy => _profileBusy;
  bool get profileUnavailable => _profileUnavailable;
  String? get profileRadio =>
      isConnected ? visibilityKey(_devicePublicKey) : null;
  int? _linkedAccount(String? radio) =>
      radio != null && _portalLinkedPubkeys.contains(radio)
      ? portalAccount?.id
      : null;
  ProfileTarget? get profileTarget {
    final radio = profileRadio;
    final account = radio == null ? portalAccount?.id : _linkedAccount(radio);
    if (account == null && radio == null) return null;
    return (account: account, radio: radio);
  }

  OwnerProfile? get ownerProfile {
    final profile = _ownerProfile;
    return profile != null && profile.target == profileTarget ? profile : null;
  }

  VisibilityIntent get profilePending {
    final target = profileTarget;
    return target == null
        ? VisibilityIntent.read
        : _requests?.pending(target) ?? VisibilityIntent.read;
  }

  String? get previousRadioName {
    if (profileRadio == null ||
        _meshCoreConnection?.selfInfo?.name != 'Anonymous') {
      return null;
    }
    return _deviceRealNames[profileRadio] ??
        _deviceRealNames[profileRadio!.toLowerCase()] ??
        '';
  }

  bool get profileMigrationHeld =>
      profileRadio != null &&
      (_requests?.needsMigration(profileRadio) ?? false);
  bool get profileHeld =>
      profileRadio != null && profileUploadHeld(profileRadio);

  void _forgetProfile() {
    _profileEpoch++;
    _ownerProfile = null;
    _profileUnavailable = false;
  }

  Future<void> _loadProfileRequests() async {
    _forgetProfile();
    _requests = null;
    _loadingRequests = true;
    final field = ServerConfig.scoped('profile_requests_v1');
    try {
      final box = await _openBoxSafely(_preferencesBoxName);
      if (box == null) return;
      final saved = box.get('preferences');
      if (saved != null && saved is! Map) return;
      _requests = ProfileRequests(
        migrate: saved is Map && saved['anonymousMode'] == true,
        saved: box.get(field),
        persist: (value) async {
          await box.put(field, value);
          await box.flush();
        },
      );
      _loadingRequests = false;
    } catch (_) {
      debugWarn(
        '[ACCOUNT] Profile requests unavailable. Keeping recordings local.',
      );
    }
  }

  bool profileUploadHeld(String? key) {
    final requests = _requests;
    if (requests == null) return _loadingRequests;
    return requests.held(
      key,
      linkedAccount: _linkedAccount(visibilityKey(key)),
    );
  }

  Future<bool> _explainUpgrade() async {
    final requests = _requests;
    if (requests == null || requests.explained) return true;
    if (await explainProfileMigration?.call() != true ||
        _isDisposed ||
        !identical(requests, _requests)) {
      return false;
    }
    try {
      await requests.rememberNotice();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> declineProfileMigration(String radio) async {
    if (_profileBusy || radio != profileRadio || !profileMigrationHeld) return;
    _profileBusy = true;
    notifyListeners();
    try {
      await _requests!.declineMigration(radio);
    } catch (_) {
      _profileUnavailable = true;
    } finally {
      _profileBusy = false;
      if (!_isDisposed) notifyListeners();
    }
  }

  Future<void> refreshProfile({VisibilityIntent? choice}) async {
    final target = profileTarget;
    if (target == null || _profileBusy) return;
    final pending = profilePending;
    // Never replay a publication automatically. The owner may have made
    // the profile Private again on another device.
    await _syncProfile(
      target,
      choice ??
          (pending == VisibilityIntent.publish
              ? VisibilityIntent.read
              : pending),
      explicit: choice != null,
    );
  }

  Future<void> _syncProfile(
    ProfileTarget target,
    VisibilityIntent intent, {
    bool explicit = false,
  }) async {
    final requests = _requests;
    if (requests == null || _profileBusy) return;
    final connection = _meshCoreConnection;
    final epoch = _profileEpoch;
    final revision = ServerConfig.revision.value;
    final account = portalAccount?.id;
    final radio = target.radio;
    bool current() =>
        !_isDisposed &&
        _profileEpoch == epoch &&
        revision == ServerConfig.revision.value &&
        portalAccount?.id == account &&
        identical(requests, _requests) &&
        (target.account != null ||
            (identical(connection, _meshCoreConnection) &&
                visibilityKey(connection?.devicePublicKey) == radio));
    _profileBusy = true;
    _profileUnavailable = false;
    try {
      if (explicit) {
        await requests.request(target, intent, _portalLinkedPubkeys);
      }
      if (!current()) return;
      notifyListeners();
      final result = await _portalAccountService.visibility(
        target: target,
        intent: intent,
        current: current,
        sign: (nonce) async {
          if (!current() || connection == null) return null;
          return _bytesToHex(await connection.sign(hexToBytes(nonce)));
        },
      );
      if (!current()) return;
      if (result == null) {
        _profileUnavailable = true;
        return;
      }
      final published =
          intent == VisibilityIntent.read &&
          !result.hidden &&
          requests.pending(target) == VisibilityIntent.publish;
      await requests.confirmed(
        target,
        published ? VisibilityIntent.publish : intent,
        private: result.hidden,
      );
      if (current()) _ownerProfile = result;
    } catch (_) {
      if (current()) _profileUnavailable = true;
    } finally {
      _profileBusy = false;
      if (!_isDisposed) notifyListeners();
    }
  }

  /// Use the recorded key, never a substitute from the current connection.
  Future<bool> _allowProfileUpload(String? key) async {
    if (!profileUploadHeld(key)) return true;
    final radio = visibilityKey(key);
    final requests = _requests;
    if (radio == null ||
        requests == null ||
        _profileBusy ||
        !requests.explained) {
      return false;
    }
    final target = (account: _linkedAccount(radio), radio: radio);
    final intent = requests.pending(target);
    if (intent == VisibilityIntent.migrate || intent == VisibilityIntent.hide) {
      await _syncProfile(target, intent);
    }
    return identical(requests, _requests) && !profileUploadHeld(radio);
  }

  /// Read only, for users whose older firmware name was left unchanged.
  Map<String, String> _deviceRealNames = {};

  /// Per-device antenna preferences: maps companion name → external antenna bool
  Map<String, bool> _deviceAntennaPreferences = {};

  /// Whether the current antenna setting was auto-restored from a saved preference
  bool _antennaRestoredFromDevice = false;
  bool get antennaRestoredFromDevice => _antennaRestoredFromDevice;

  /// Per-device power overrides: maps companion name → {powerLevel, txPower}
  Map<String, Map<String, dynamic>> _devicePowerOverrides = {};

  /// Whether the current power setting was auto-restored from a saved override
  bool _powerRestoredFromDevice = false;
  bool get powerRestoredFromDevice => _powerRestoredFromDevice;

  // Remembered device for quick reconnection (mobile only)
  RememberedDevice? _rememberedDevice;
  final Completer<void> _rememberedDeviceReady = Completer<void>();

  // User's original preferences before zone admin overrides (single baseline).
  // Saved on initial connect; restored before applying each new zone's policies.
  int? _userOriginalAutoPingInterval;
  bool? _userOriginalHybridMode;
  bool? _userOriginalDiscDrop;
  bool? _userOriginalFloodTraffic;

  /// Smart Pinging lookup. Configured from the effective settings by
  /// [_syncRecentCoverage]; fed positions by the GPS listener and the
  /// auto-ping hook; asked by PingService through checkRecentCoverage.
  late final RecentCoverageService _recentCoverage = RecentCoverageService(
    fetchTile: _apiService.fetchRecentCoverageTile,
  );

  // Debug logs state (non-persistent, always starts false)
  bool _debugLogsEnabled = false;
  List<File> _debugLogFiles = [];
  String? _viewingLogContent;

  // Last connected device info (persistent, for bug reports)
  String? _lastConnectedDeviceName;
  String? _lastConnectedPublicKey;

  // Zone state for geo-auth
  bool? _inZone; // null = not checked yet, true/false = checked
  Map<String, dynamic>? _currentZone; // Zone info when inZone == true
  Map<String, dynamic>? _nearestZone; // Nearest zone info when inZone == false
  Position? _lastZoneCheckPosition;
  bool _isCheckingZone = false;

  // Zone check retry state
  String?
      _zoneCheckError; // Error message from last failed check (null = no error)
  String?
      _zoneCheckErrorReason; // 'network', 'gps_inaccurate', 'gps_stale', 'server_error'
  int _zoneCheckRetryCountdown =
      0; // Seconds until next retry (0 = not counting)
  Timer? _zoneCheckRetryTimer; // Fires to trigger the retry
  int _zoneCheckNetworkFailures = 0; // In a row; any real answer resets it
  Timer? _zoneCheckCountdownTimer; // Ticks every 1s for UI countdown

  // Maintenance mode state
  bool _maintenanceMode = false;
  String? _maintenanceMessage;
  String? _maintenanceUrl;
  Timer? _maintenanceCheckTimer;

  bool _vectorOverlayActive = false;
  late final _tileRefresh = CoverageTileRefresh(
    api: _apiService,
    current: () => _vectorOverlayActive && !_isDisposed
        ? coverageOverlayContext
        : null,
    onPatch: _patchOwnCells,
  );

  // Session coverage patch: the user's own freshly-pinged cells, drawn by the
  // MapWidget as a small GeoJSON layer ON TOP of the base overlay (whose
  // copies of these ids are filtered out, so translucent fills never stack).
  // The base source is never swapped/cache-busted during a session — nothing
  // may visibly change except the cells that actually changed. Keyed by
  // feature id, insertion-ordered, capped.
  final Map<int, CoverageCell> _coveragePatchCells = {};
  int _coveragePatchVersion = 0;
  CoverageRefreshContext? _coveragePatchContext;

  // Auth type from API response (API, Mesh, Manual)
  String? _authType;

  // Mode switching state (for hot-switching offline/online while connected)
  bool _isSwitchingMode = false;
  String? _modeSwitchError; // Error message if mode switch fails

  /// While the Offline Mode hot switch is stopping a running mode, the switch
  /// itself owns the offline session save: it has to happen after the stop has
  /// flushed everything, and exactly once. The stop paths skip theirs while
  /// this is set, because the drain behind an in-flight ping runs on its own
  /// (PingService calls it back) and used to write the file a second time.
  bool _modeSwitchOwnsOfflineSave = false;

  // Connection guard — prevents concurrent connect attempts and provides instant UI feedback
  bool _isConnecting = false;

  int _sessionRecoveryGeneration = 0;
  Future<SessionRecoveryResult>? _liveSessionRecoveryInFlight;

  /// True while a group handoff holds [_liveSessionRecoveryInFlight]. A
  /// session_expired arriving then is answered superseded instead of being
  /// handed the handoff's own future (see [resolveSessionRecoveryJoin]).
  bool _groupHandoffOwnsRecoverySlot = false;

  // Auto-reconnect state
  bool _userRequestedDisconnect = false;

  /// Set while [exitApp] runs, so a second Close App cannot pop the app in
  /// the middle of the first one's disconnect.
  bool _exitInProgress = false;

  /// Bumped by every transport connect entry point. A connection attempt that
  /// finds its captured generation stale has been superseded by a newer
  /// attempt and must not touch shared provider state (#500 review).
  int _connectGeneration = 0;

  // The transport reports connected before saved antenna preferences load.
  int? _antennaSetupGeneration;
  int? get antennaSetupConnection =>
      isConnected && _antennaSetupGeneration == _connectGeneration
          ? _antennaSetupGeneration
          : null;
  bool _isAutoReconnecting = false;

  /// True while a connect re-run (#500) is waiting to start. Both this and
  /// [_isAutoReconnecting] run while [_connectionStep] reads `disconnected`,
  /// yet the radio session is not over.
  bool _connectRerunPending = false;

  /// True while a radio session is live, which is what lets GPS keep
  /// collecting after the app leaves the screen.
  bool get _sessionActive => radioSessionActive(
        step: _connectionStep,
        autoReconnecting: _isAutoReconnecting,
        connectRerunPending: _connectRerunPending,
      );

  /// True when this provider stopped GPS (or never started it) because the app
  /// is in the background with no radio session. It marks the GPS stream the
  /// policy owes a restart on return, so a stream stopped for any other reason
  /// is never started here.
  bool _gpsStoppedByPolicy = false;

  /// True when init had to hold GPS back, so the first start after it is a
  /// full one (the one-off position read and the usual resets) rather than the
  /// quiet restart used when returning from the background.
  bool _gpsInitialStartPending = false;

  /// How many full disconnect cleanups are running. The cleanup flips
  /// [_connectionStep] to `disconnected` at its top, long before the queue
  /// flush and session release finish, so [_sessionActive] alone would let GPS
  /// stop mid-upload. A failed connect also reads it, to leave the session
  /// service's stop to that cleanup's end.
  int _disconnectCleanupDepth = 0;

  /// Whether Android's session service may use location: the permission and
  /// the in-app disclosure, both. Read at the Connect tap, on return to the
  /// app and after a permission change, and kept here because
  /// [_syncConnectionService] runs on every notify and cannot ask.
  bool _sessionLocationGranted = false;

  /// True while a session service start waits for its answer, so the notifies
  /// in between do not send a second one.
  bool _connectionServiceStarting = false;

  /// True once this session has logged that the service was held back for
  /// want of location. Cleared when the session ends, so each session logs it
  /// once rather than on every notify.
  bool _serviceRefusalLogged = false;

  /// True when a session service start came back not started, or was
  /// accepted and then failed to reach the foreground. No further start is
  /// tried until the app comes back on screen or the session ends, so a start
  /// that keeps failing is not resent (and logged) on every notify.
  bool _connectionServiceStartFailed = false;

  /// True once a start since the app last came on screen was accepted. With
  /// the session still live, the service can then only read not running
  /// because the manager's status read shortly after the start found it never
  /// reached the foreground.
  bool _connectionServiceStartAccepted = false;

  // ============================================
  // MyMeshMapper account + companion linking
  // ============================================
  late final PortalAccountService _portalAccountService;

  /// Cached portal identity (mirrors Hive `portal_account_info`).
  PortalAccount? _portalAccount;

  /// UPPER 64-hex pubkeys this account owns (mirrors `portal_linked_pubkeys`).
  List<String> _portalLinkedPubkeys = [];

  /// The companions behind [_portalLinkedPubkeys] with the label, name and
  /// points `me` reports (mirrors Hive `portal_companions`). Server order:
  /// newest link first.
  List<LinkedPubkey> _portalCompanions = [];

  /// Account totals and awards from the last `me` (mirrors Hive
  /// `portal_overview`). Null until a server that sends the block answers.
  PortalOverview? _portalOverview;

  /// UPPER pubkey -> declined. Persisted; survives sign-out (device pref).
  Map<String, bool> _portalLinkDeclinedDevices = {};

  /// UPPER pubkey -> firmware cannot sign. Persisted; survives sign-out.
  Map<String, bool> _portalSignUnsupportedDevices = {};

  /// Prompted once per pubkey per APP SESSION (not per connection) — a BLE flap
  /// plus auto-reconnect must never re-ask mid-drive.
  final Set<String> _portalPromptedThisSession = {};

  // Backing field for [portalLinkPromptPending]. Not final: the link flow
  // sets it when a radio needs the one-tap prompt.
  bool _portalLinkPromptPending = false;

  /// Sanitized failure code from the last sign-in attempt, waiting to be shown.
  ///
  /// The browser round trip outlives the Settings tap that started it, so the
  /// service's completion callback is the ONLY place a failure can surface —
  /// `MainScaffold` drains this and clears it. Deliberately holds the CODE, not
  /// the copy: the UI layer owns the user-facing wording, same as
  /// `PortalLinkStatus`.
  String? _portalSignInError;

  /// The pubkey the pending prompt belongs to. Captured when the prompt is
  /// raised so a mid-prompt reconnect cannot link the wrong radio.
  String? _portalLinkPromptPubkey;

  /// UPPER pubkey -> consecutive link failures. Drives the retry backoff and
  /// the attempt cap. In-memory only — a restart is allowed a clean slate.
  final Map<String, int> _portalLinkAttempts = {};

  /// UPPER pubkey -> earliest time the next link attempt may run.
  final Map<String, DateTime> _portalLinkRetryAfter = {};

  /// Give up offering after this many failed attempts for one pubkey.
  static const int _portalLinkMaxAttempts = 5;

  /// UPPER pubkey -> how many times CMD_SIGN_START answered ERR. In-memory:
  /// two strikes are required before the verdict is persisted (see
  /// [_performDeviceLink]). Cleared the moment the radio signs successfully.
  final Map<String, int> _portalUnsupportedStrikes = {};

  /// UPPER pubkey -> how many times the server rejected our signature. Kept
  /// separate from [_portalLinkAttempts] on purpose: that counter also holds
  /// nonce and network failures, which say nothing about what the radio signs.
  final Map<String, int> _portalBadSignatureStrikes = {};

  final ServerSettingsStore _serverSettingsStore = ServerSettingsStore();
  ServerSettings _serverSettings;
  AuthStore? _installationStore;
  GrantCoordinator? _grants;
  GrantCoordinator? get grants => _grants?.current == true ? _grants : null;
  Future<StartChoice?> Function(GrantFailure, VerificationAction, StoreLink?)?
      verificationPrompt;
  bool _verifying = false;
  bool get verifying => _verifying;
  bool _stoppingUploads = false;
  AuthStatus? _lastUploadStatus;
  bool get _hasUploadAccess =>
      kIsWeb ||
      grants != null &&
          identical(grants, _authorizedBy) &&
          grants!.authorityEpoch == _authorizedEpoch;

  /// Test only: replaces the signed transport under [MappingAuthorization]
  /// so the layers above it can be exercised without native keys. Release
  /// builds ignore it (see [_initialize]).
  @visibleForTesting
  final SignedMappingPost? signedMappingPost;

  /// Every protected mobile request leaves through this transport. A browser
  /// build has no installation and keeps its own key.
  SignedTransport? get signedTransport => _apiService.installation?.transport;
  int _verificationAttempt = 0;
  int? _authorizedEpoch;
  GrantCoordinator? _authorizedBy;
  int _installationLoadEpoch = 0;

  /// Installation state may be unavailable while public browsing and local
  /// recording remain usable. Callers must never enroll through a null handle.
  AuthStore? get installationStore {
    final store = _installationStore;
    return store != null &&
            store.isOpen &&
            store.server == ServerConfig.environment
        ? store
        : null;
  }

  final _serverOperations = ServerOperationGuard();
  Completer<void>? _developerModeWrite;

  static const _portalAccountField = 'portal_account_info';
  static const _portalLinkedPubkeysField = 'portal_linked_pubkeys';
  static const _portalCompanionsField = 'portal_companions';
  static const _portalOverviewField = 'portal_overview';
  static const _portalDeclinedField = 'portal_link_declined_devices';

  final _portalCacheWriter = PortalAccountCacheWriter();

  static const String _portalSignUnsupportedKey =
      'portal_sign_unsupported_devices';

  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;
  Timer? _reconnectTimeoutTimer;

  /// When the BLE link actually dropped, for the disconnect alert's staleness
  /// check. The abandon that plays the alert is timer-driven, so the moment it
  /// runs is not the moment the user lost their radio.
  DateTime? _reconnectStartedAt;

  Timer? _restoreAutoPingTimer;
  Timer? _offlineAutoSaveTimer;
  Timer? _zoneRefreshTimer;
  bool _autoPingWasEnabled = false;
  AutoMode _autoModeBeforeReconnect = AutoMode.active;
  int _reconnectRestoreGeneration = 0;

  /// Total time auto-reconnect gets before it gives up. One constant, so the
  /// timeout timer and the stuck-window diagnostic cannot describe different
  /// budgets.
  static const Duration _autoReconnectBudget = Duration(seconds: 30);
  static const int _maxReconnectAttempts = 3;
  static const Duration _reconnectDelay = Duration(seconds: 3);

  /// Gives up on a radio that keeps dropping right after it reconnects.
  final ReconnectFlapGuard _reconnectFlapGuard = ReconnectFlapGuard();

  /// The auto-reconnect attempt whose connect call is running, if any.
  _ReconnectConnectAttempt? _reconnectConnectInFlight;

  /// When, and in which session, a connect last refreshed the repeater
  /// claims (see [shouldReconcileClaimsOnConnect]).
  DateTime? _lastConnectClaimsReconcileAt;
  String? _lastConnectClaimsReconcileSession;

  /// Set once the budget ran out and the in-flight connect got its grace: an
  /// attempt that then fails abandons instead of retrying.
  bool _reconnectBudgetSpent = false;

  /// How long a connect still in flight when the budget runs out gets.
  static const Duration _reconnectInFlightGrace = Duration(seconds: 15);

  // Idle disconnect timer — disconnects after 15 min without manual ping or auto-ping
  Timer? _idleDisconnectTimer;
  static const Duration _idleDisconnectTimeout = Duration(minutes: 15);

  // Zone grace period — pauses wardriving when outside_zone, resumes on zone re-entry
  bool _isInZoneGracePeriod = false;
  Timer? _zoneGraceTimer; // 5-minute overall timeout
  Timer? _zoneGracePollingTimer; // 5-second zone polling
  Timer? _zoneGraceCountdownTimer; // 1-second UI countdown tick
  int _zoneGraceSecondsRemaining = 0;
  DateTime? _zoneGraceEndsAt;
  bool _autoPingWasEnabledBeforeGrace = false;
  AutoMode _autoModeBeforeGrace = AutoMode.active;
  static const Duration _zoneGraceTimeout = Duration(minutes: 5);

  // Zone transfer state — tracks session zone for zone-to-zone detection
  String? _sessionZoneCode;
  // The group that zone belonged to when the session was minted, or null.
  String? _sessionGroupCode;
  bool _isZoneTransferInProgress = false;
  String? _zoneTransferFrom;
  String? _zoneTransferTo;

  // Geofence zone check log throttle (while disconnected)
  DateTime? _lastZoneCheckLogTime;
  int _zoneCheckSuppressedCount = 0;

  // Map navigation trigger (for navigating to log entry coordinates)
  ({double lat, double lon})? _mapNavigationTarget;
  int _mapNavigationTrigger = 0; // Increment to trigger navigation
  bool _requestMapTabSwitch = false; // Request switch to map tab
  bool _requestErrorLogSwitch = false; // Request switch to error log tab

  // Repeater markers state
  RepeaterListState _repeaterListState = const RepeaterListState();
  List<Repeater> get _repeaters => _repeaterListState.repeaters;
  Set<String> _repeaterConflictHexIds = const {};
  int _siriRepeaterCatalogRevision = 0;
  bool get _repeatersLoaded => _repeaterListState.loadedAt != null;
  String? get _repeatersLoadedForIata => _repeaterListState.zone;
  final Set<(String, String?)> _repeaterLoadsInFlight = {};

  /// When the repeater list last loaded (scope discovery refreshes a list
  /// older than an hour at connect).
  DateTime? get _repeatersLoadedAt => _repeaterListState.loadedAt;

  /// True while a scope-discovery repeater list refresh (connect-time,
  /// mode-start or periodic) is in flight, so only one runs at a time.
  bool _scopeRepeaterRefreshInFlight = false;

  // ============================================
  // Scope discovery (background scope runner)
  // ============================================
  static const String _scopeHourBudgetKey = 'scope_hour_budget';
  static String get _scopeQueryCacheKey =>
      ServerConfig.scoped('scope_query_cache');
  ScopeQueryCache _scopeQueryCache = ScopeQueryCache.fromJson(null);
  late ScopeHourlyBudget _scopeHourlyBudget =
      ScopeHourlyBudget(save: _saveScopeHourBudget);
  late final ScopeSerialWriter _scopeCacheWriter =
      ScopeSerialWriter('scope query cache', _saveScopeQueryCache);

  /// The scope wiring: the runner gate, the badge, borrowed routes per
  /// connection, the stop events and the refresh discard.
  late final ScopeLifecycle _scopeLifecycle = ScopeLifecycle(
    cancelHostRunner: (reason) => _pingService?.cancelScopeRunner(reason),
    onBadgeChanged: () {
      if (!_isDisposed) notifyListeners();
    },
  );

  /// Short heard ids to the one repeater they can mean, rebuilt whenever
  /// [_repeaters] is replaced. Top Heard reads it on every heard packet.
  List<Repeater>? _shortHopIdsSource;
  ShortHopIds? _shortHopIds;

  ShortHopIds get _heardIdResolver {
    if (_shortHopIds == null || !identical(_shortHopIdsSource, _repeaters)) {
      _shortHopIds = ShortHopIds.fromRepeaters(_repeaters);
      _shortHopIdsSource = _repeaters;
    }
    return _shortHopIds!;
  }

  /// The widest hop width in play: the device's and the region's.
  int get _topHeardHopBytes => math.max(_hopBytes, _apiService.apiHopBytes);

  /// The id a heard repeater shows and groups under in Top Heard: a short
  /// hop id ("A8") that only one known repeater starts with becomes that
  /// repeater's id ("A81EA4"); anything else is kept. Display only, see
  /// [ShortHopIds].
  String _topHeardId(String repeaterId) =>
      _heardIdResolver.displayId(repeaterId, hopBytes: _topHeardHopBytes);

  /// The server's scope stamps, rebuilt whenever [_repeaters] is replaced.
  List<Repeater>? _scopeServerInfoSource;
  Map<String, int?> _scopeServerInfo = const {};

  /// True while a scope request is out (the Scopes badge).
  bool get isScopeRequestActive => _scopeLifecycle.requestActive;

  // ============================================
  // Regional CARpeaters (the region's shared list from /auth)
  // ============================================

  /// Box key for the cached list; replaced in full on every auth, read at
  /// startup so Offline Mode has the last copy.
  static String get _regionalCarpeatersKey =>
      ServerConfig.scoped('regional_carpeaters');
  List<String> _regionalCarpeaters = const [];
  RegionalCarpeaterFilter _regionalCarpeaterFilter = RegionalCarpeaterFilter();

  /// The cap refusal message, parked for MainScaffold to toast once.
  String? _carpeaterCapNotice;

  /// Every CARpeater key the region shares (the user's own included).
  List<String> get regionalCarpeaters => List.unmodifiable(_regionalCarpeaters);
  int get regionalCarpeaterCount => _regionalCarpeaters.length;
  String? get carpeaterCapNotice => _carpeaterCapNotice;

  /// The user's own CARpeater as the server and the trackers see it: only
  /// while the switch is on. With the switch off, their own key in the
  /// regional list gets the plain drop like anyone else's.
  String? get _ownCarpeaterKey => !ServerConfig.isAlpha &&
          _preferences.ignoreCarpeater
      ? _preferences.carpeaterPublicKey
      : null;

  Iterable<String> get _ownCarpeaterKeys =>
      ServerConfig.isAlpha ? _preferences.savedCarpeaters.keys : const [];

  List<CarpeaterReport> get myCarpeaterReports =>
      ServerConfig.isAlpha && isConnected && !offlineMode &&
              _admittedMember != null && _admittedMember == zoneCode
          ? _apiService.myCarpeaterReports
          : const [];

  bool get canChangeCarpeaterReports =>
      !autoPingEnabled && !_autoPingStarting && !_isPingSending &&
      !isPingInProgress && !isPendingDisable && !_isSwitchingMode &&
      !_isZoneTransferInProgress && !_changingFloods &&
      !_userRequestedDisconnect && !_isAutoReconnecting &&
      _liveSessionRecoveryInFlight == null && _repeaterAdminSession == null;

  Future<CarpeaterReport?> changeCarpeaterReport(CarpeaterReport report) async {
    if (!canChangeCarpeaterReports || !myCarpeaterReports.contains(report)) {
      return null;
    }
    try {
      final refresh = _recoverExpiredLiveSession(report: report);
      notifyListeners();
      if (await refresh != SessionRecoveryResult.recovered || _isDisposed) {
        return null;
      }
      return report.confirmation(myCarpeaterReports);
    } catch (_) {
      return null;
    } finally {
      if (!_isDisposed) notifyListeners();
    }
  }

  bool saveCarpeater(String raw, String name) {
    if (!ServerConfig.isAlpha || autoPingEnabled) return false;
    final updated = _preferences.withCarpeater(raw, name);
    if (updated == null) return false;
    updatePreferences(updated);
    return true;
  }

  void forgetCarpeater(String key) {
    if (!ServerConfig.isAlpha || autoPingEnabled) return;
    updatePreferences(_preferences.copyWith(
      savedCarpeaters: {..._preferences.savedCarpeaters}..remove(key),
      clearCarpeaterPublicKey: key == _preferences.carpeaterPublicKey,
    ));
  }

  /// Display name of the zone repeater whose full public key is [key].
  String? repeaterNameForKey(String key) {
    final wanted = key.toUpperCase();
    for (final r in _repeaters) {
      if (r.hexId.toUpperCase() == wanted) {
        return r.name.isEmpty ? null : r.name;
      }
    }
    return null;
  }

  // ============================================
  // Repeater nicknames (personal labels, kept on the phone)
  // ============================================

  /// Box key for the saved nicknames, an untyped map in the preferences box.
  static const String _repeaterNicknamesKey = 'repeater_nicknames';

  /// The user's nicknames, keyed by the repeater's full public key.
  ///
  /// Global to the phone and never scoped to a zone or IATA: a nickname must
  /// survive leaving a region and coming back. Nothing clears or filters this
  /// on a zone change, a catalogue reload, a disconnect, a log clear or a
  /// session end. Only [setRepeaterNickname] and [setRepeaterNicknameByKey]
  /// change it, and resolution against whatever catalogue is loaded brings a
  /// nickname back when its repeater is in view again.
  Map<String, RepeaterNickname> _repeaterNicknames = const {};

  /// Every saved nickname as (full public key, entry), sorted by nickname
  /// without regard to case, then by key so two repeaters given the same
  /// nickname keep their order. Unmodifiable.
  List<MapEntry<String, RepeaterNickname>> get repeaterNicknames =>
      List.unmodifiable(_repeaterNicknames.entries.toList()
        ..sort((a, b) {
          final byName = a.value.nickname
              .toLowerCase()
              .compareTo(b.value.nickname.toLowerCase());
          return byName != 0 ? byName : a.key.compareTo(b.key);
        }));

  /// How many nicknames are saved.
  int get repeaterNicknameCount => _repeaterNicknames.length;

  /// The nickname saved for [repeater], or null when it has none.
  String? nicknameForRepeater(Repeater repeater) =>
      RepeaterNicknames.nicknameFor(repeater, _repeaterNicknames);

  /// The text for a Top Heard row: its nickname when the row resolves to one
  /// repeater that has one, else that repeater's server name when the Top
  /// Heard names setting is on, else [repeaterId] unchanged.
  String topHeardLabel(String repeaterId) {
    final id = repeaterId.toUpperCase();
    return RepeaterNicknames.labelFor(
          displayId: id,
          identity: _overlayIdentityById[id],
          repeaters: _repeaters,
          hopBytes: _hopBytes,
          nicknames: _repeaterNicknames,
          useServerName: _preferences.topHeardShowNames,
        ) ??
        repeaterId;
  }

  /// Give [repeater] the nickname [nickname], or remove its nickname when
  /// [nickname] is null or blank. Does nothing for a repeater without a full
  /// public key, which the UI never offers.
  Future<void> setRepeaterNickname(Repeater repeater, String? nickname) async {
    final key = normalizePublicKey(repeater.hexId);
    if (key == null) {
      debugWarn('[SETTINGS] Repeater nickname ignored: no full public key');
      return;
    }
    final n = RepeaterNicknames.normalizeNickname(nickname);
    await _onRepeaterNicknamesChanged(
      key,
      set: n == null
          ? null
          : RepeaterNickname(
              nickname: n,
              name: repeater.name,
              hex: repeater.displayHexId(),
            ),
    );
  }

  /// Like [setRepeaterNickname] for a repeater known only by [publicKey], as
  /// in the Settings list, whose entries may not be in the current catalogue.
  ///
  /// [name] and [hex] describe the repeater in the list: the arguments when
  /// given (Undo re-adds a removed entry this way), else the existing entry's.
  Future<void> setRepeaterNicknameByKey(
    String publicKey,
    String? nickname, {
    String? name,
    String? hex,
  }) async {
    final key = normalizePublicKey(publicKey);
    if (key == null) {
      debugWarn('[SETTINGS] Repeater nickname ignored: not a full public key');
      return;
    }
    final n = RepeaterNicknames.normalizeNickname(nickname);
    final existing = _repeaterNicknames[key];
    await _onRepeaterNicknamesChanged(
      key,
      set: n == null
          ? null
          : RepeaterNickname(
              nickname: n,
              name: name ?? existing?.name ?? '',
              hex: hex ?? existing?.hex ?? key.substring(0, 4),
            ),
    );
  }

  /// Apply one change to the nicknames: [set] is the new entry for [key], or
  /// null to remove it. Replaces the map rather than editing it, since the
  /// getters hand out views of it.
  Future<void> _onRepeaterNicknamesChanged(
    String key, {
    required RepeaterNickname? set,
  }) async {
    final next = Map<String, RepeaterNickname>.of(_repeaterNicknames);
    if (set == null) {
      next.remove(key);
    } else {
      next[key] = set;
    }
    _repeaterNicknames = Map.unmodifiable(next);
    // Part of the Siri preflight key, so the snapshot rebuilds.
    _siriRepeaterCatalogRevision++;
    // The Top Heard overlay only rebuilds on the map revision.
    _notifyMapNow();
    _scheduleLiveActivitySync();
    await _saveRepeaterNicknames();
    debugLog('[SETTINGS] Repeater nickname '
        '${set != null ? 'set' : 'cleared'} for ${_pkPrefix(key)}');
  }

  // ============================================
  // Radio preset (multiple radio configurations per region)
  // ============================================

  /// The radio's configuration tag (`freqMHz,bwKHz,SF,CR`) from the last
  /// connect, so the coverage overlay and the coverage taps keep reading the
  /// preset the user was on while the radio is disconnected. Deleted when a
  /// radio connects that reports no configuration, so the reads go
  /// unfiltered honestly. Never used as a stamp: stamps are live only.
  static const String _lastRadioConfigKey = 'last_radio_config';
  String? _lastRadioConfig;

  /// The radio tag sent on the last auth, to notice a reconnect that comes
  /// back on a different preset (a radio with its own screen, changed during
  /// a BLE gap). The reconnect re-auths through the normal connect workflow
  /// anyway, so this is bookkeeping and a log line, not a control path.
  String? _sessionRadioConfig;

  // ============================================
  // Repeater administrators
  // ============================================

  // One live session at most; the claims cache is keyed by companion pubkey
  // so the detail sheet can say "You administer this repeater" offline. All
  // notifies here are UI-only (Rule 9).
  static String get _repeaterClaimsKey =>
      ServerConfig.scoped('repeater_claims');
  RepeaterAdminSession? _repeaterAdminSession;
  RepeaterClaimsCache _repeaterClaimsCache = RepeaterClaimsCache({});
  late final RepeaterAdminApi _repeaterAdminApi;
  late final RepeaterPasswordStore _repeaterPasswordStore;

  RepeaterAdminSession? get repeaterAdminSession => _repeaterAdminSession;
  bool get isRepeaterAdminActive => _repeaterAdminSession != null;

  /// Null when a repeater admin session may open now (see manageBlockReason).
  String? get repeaterAdminBlockReason => manageBlockReason(
        isConnected: isConnected,
        isAnyModeRunning: _autoPingEnabled,
        isPingInProgress: isPingInProgress,
        isPingSending: _isPingSending,
        isRepeaterAdminActive: isRepeaterAdminActive,
        isAutoReconnecting: _isAutoReconnecting,
        scopeRadioBusy: isScopeRadioBusy,
        companionFirmwareSupported:
            companionSupportsRepeaterAdmin(companionFirmwareVersionCode),
      );

  /// True while a scope lease holds the radio or a reply to a command it
  /// wrote is still owed (Manage waits for it). Replies owed to ordinary
  /// traffic do not count.
  bool get isScopeRadioBusy => scopeRadioBusy(
      isScopeLeaseActive: _meshCoreConnection?.isScopeLeaseActive ?? false,
      hasScopeReplyDebt: _meshCoreConnection?.hasScopeReplyDebt ?? false);

  /// Rebuilds Manage when [connection]'s scope-busy flag flips. The
  /// connection fires only on a real change, never per frame, and this is a
  /// plain notify: the map does not render it (Rule 9).
  void _wireScopeRadioBusy(MeshCoreConnection connection) {
    connection.onScopeRadioBusyChanged = () {
      if (_isDisposed || !identical(_meshCoreConnection, connection)) return;
      notifyListeners();
    };
  }

  /// Drops a warning in the error log the first time [connection]'s "cannot
  /// ask non-contacts" flag flips to true: users rarely go back to Settings
  /// mid-drive to see a note there. Fired once, only on the transition, and
  /// [shouldLogScopeContactsFull] latches it to once per connection even so.
  /// The plain notify afterward is a rebuild hook for the raw flag; the map
  /// does not render it (Rule 9).
  void _wireScopeCannotAskNonContacts(MeshCoreConnection connection) {
    var loggedThisConnection = false;
    connection.onScopeCannotAskNonContactsChanged = () {
      if (_isDisposed || !identical(_meshCoreConnection, connection)) return;
      if (shouldLogScopeContactsFull(
          alreadyLoggedThisConnection: loggedThisConnection)) {
        loggedThisConnection = true;
        logError(
          "Your radio's contact list is full, so scope discovery can only "
          'ask repeaters saved as contacts. Companion firmware v1.17 or '
          'newer fixes this, or remove some contacts.',
          severity: ErrorSeverity.warning,
          autoSwitch: false,
        );
      }
      notifyListeners();
    };
  }

  /// The connected companion's cached claims, or the deduplicated cache while
  /// no companion is connected.
  List<RepeaterClaim> get repeaterClaims =>
      _repeaterClaimsCache.claimsFor(_devicePublicKey);

  List<RepeaterClaim> get portalRepeaterClaims => portalAccount == null
      ? const []
      : _repeaterClaimsCache.claimsFor(_devicePublicKey,
          linked: _portalLinkedPubkeys);

  bool isRepeaterClaimed(String hex) {
    final wanted = hex.toUpperCase();
    return repeaterClaims.any((c) => c.repeaterHex == wanted);
  }

  /// Name of the zone repeater whose full key starts with [hopHex] when that
  /// prefix is unique, else null. Used to render route hops and neighbours.
  String? repeaterNameForPrefix(String prefixHex) {
    final wanted = prefixHex.toUpperCase();
    if (wanted.isEmpty) return null;
    Repeater? match;
    for (final r in _repeaters) {
      if (!r.hexId.toUpperCase().startsWith(wanted)) continue;
      if (match != null) return null;
      match = r;
    }
    final name = match?.name;
    return (name == null || name.isEmpty) ? null : name;
  }

  String? repeaterNameForHop(String hopHex) => repeaterNameForPrefix(hopHex);

  /// Drained by MainScaffold after it has shown the toast.
  void clearCarpeaterCapNotice() {
    _carpeaterCapNotice = null;
  }

  // Publish a new snapshot only when the loader returns data or we clear it.
  late final _regionBorders = RegionBorderState(_notifyMapNow);
  final BorderLoader _borderLoader =
      BorderLoader(cache: kIsWeb ? null : HiveBorderCacheStore());

  // Regional channels from API (for UI display)
  List<String> _regionalChannels = [];

  // Regional scope from API (for UI display and flood filtering)
  String? _scope;

  final _widthSession = PathWidthSession();
  MeshCoreConnection? _widthConnection;
  bool _pathApplyFailed = false;
  bool get pathApplyFailed => _pathApplyFailed;
  int get _desiredPathBytes => enforceHopBytes
      ? _apiService.apiHopBytes
      : _preferences.pathBytes;

  // Path hash mode tracking (for multi-byte path support)
  int?
      _originalPathHashMode; // Device's mode BEFORE we changed it (from DeviceInfo)
  bool _userChangedPathMode =
      false; // True if user manually changed hopBytes while connected
  int _hopBytes =
      1; // Runtime-only: current hop byte size (read from device, not persisted)
  int _traceHopBytes =
      1; // Runtime-only: trace byte size (1, 2, or 4 — bitshift encoding)

  // Noise floor session tracking (for graph feature)
  NoiseFloorSession? _currentNoiseFloorSession;
  List<NoiseFloorSession> _storedNoiseFloorSessions = [];
  Box<NoiseFloorSession>? _noiseFloorSessionBox;

  /// Writes the running session to Hive every few minutes and when the app
  /// leaves the screen, so a kill does not lose it from History.
  final NoiseFloorCheckpoint _noiseFloorCheckpoint = NoiseFloorCheckpoint();
  Timer? _noiseFloorCheckpointTimer;
  static const Duration _noiseFloorCheckpointInterval = Duration(minutes: 3);

  // History session map view
  List<PingEventMarker>? _historySessionMarkers;
  List<ScopeMarker> _historyScopeMarkers = const [];
  bool _viewingHistorySession = false;

  // Flag to track if preferences have been loaded from storage
  bool _preferencesLoaded = false;
  bool _preferencesWritable = false;
  bool _lockedDeveloperMode = false;

  OnboardingGuideProgress _onboardingGuideProgress =
      const OnboardingGuideProgress();

  // Disposed flag to prevent operations after disposal
  bool _isDisposed = false;

  void _initializeCountdownTimers() {
    // Initialize countdown timers. They self-notify via ChangeNotifier so only
    // widgets listening to the timers directly rebuild on each 500ms tick.
    _cooldownTimer = CooldownTimer();
    _manualPingCooldownTimer = ManualPingCooldownTimer();
    _autoPingTimer = AutoPingTimer();
    _rxWindowTimer = RxWindowTimer();
    _discoveryWindowTimer = DiscoveryWindowTimer();
    _timerListenable = Listenable.merge([
      _cooldownTimer,
      _manualPingCooldownTimer,
      _autoPingTimer,
      _rxWindowTimer,
      _discoveryWindowTimer,
    ]);
  }

  void _disposeCountdownTimers() {
    _cooldownTimer.dispose();
    _manualPingCooldownTimer.dispose();
    _autoPingTimer.dispose();
    _rxWindowTimer.dispose();
    _discoveryWindowTimer.dispose();
  }

  bool _headless = false;
  Duration _verificationTimeout = const Duration(seconds: 20);

  /// Exercise the real admission and upload paths without starting hardware,
  /// persistent app services, or any platform listeners.
  @visibleForTesting
  AppStateProvider.forAuthorizationTests({
    required BluetoothService bluetooth,
    required MeshCoreConnection connection,
    required OfflineSessionService sessions,
    required GrantCoordinator auth,
    required ApiService api,
    required Position position,
    required bool connected,
    required bool recording,
    required Duration timeout,
    ProfileRequests? profileRequests,
  })  : _bluetoothService = bluetooth,
        _serverSettings = ServerSettings.live,
        signedMappingPost = null {
    _headless = true;
    _initializeCountdownTimers();
    _verificationTimeout = timeout;
    _meshCoreConnection = connection;
    _currentPosition = position;
    _apiService = api;
    _apiQueueService = ApiQueueService(apiService: api);
    _offlineSessionService = sessions;
    _attachRecording();
    _customApiService = CustomApiService(prefsGetter: () => _preferences);
    _requests = profileRequests;
    api.privacyHold = () => profileUploadHeld(api.driveRadio ?? _devicePublicKey);
    _portalAccountService = auth.portal;
    _portalAccount = auth.portal.account;
    _grants = auth..addListener(_onGrantChanged);
    if (connected) {
      _connectionStep = ConnectionStep.connected;
      _devicePublicKey = connection.devicePublicKey;
      _preferences = _preferences.copyWith(offlineMode: recording);
      _apiQueueService.offlineMode = recording;
    }
  }

  @visibleForTesting
  bool get canCompleteConnection => offlineMode || _hasUploadAccess;

  @visibleForTesting
  bool acceptConnectionStep(ConnectionStep step) {
    if (step == ConnectionStep.connected && !canCompleteConnection) {
      return false;
    }
    _connectionStep = step;
    if (step == ConnectionStep.connected) unawaited(_refreshAlphaUpdate());
    return true;
  }

  AppStateProvider({
    required BluetoothService bluetoothService,
    this.signedMappingPost,
    ServerSettings initialServerSettings = ServerSettings.live,
  })  : _serverSettings = initialServerSettings,
        _bluetoothService = bluetoothService {
    WidgetsBinding.instance.addObserver(this);
    _initialize();
  }

  /// The background-location policy does not apply on web (the browser owns
  /// the lifecycle) or while the GPS simulator feeds positions.
  bool get _gpsPolicyApplies => !kIsWeb && !_gpsService.isSimulatorEnabled;

  GpsRunDecision get _gpsRunDecision => gpsRunDecision(
        lifecycle: WidgetsBinding.instance.lifecycleState,
        // GPS outlives the step change: the location stream keeps the
        // backgrounded iOS process alive through the final upload.
        radioActive: _sessionActive || _disconnectCleanupDepth > 0,
        isIos: defaultTargetPlatform == TargetPlatform.iOS,
      );

  /// Stops GPS while the app is in the background with no radio session, and
  /// starts it again quietly when the app is back on screen.
  ///
  /// Runs on every lifecycle change and every notify, so it must stay cheap
  /// and synchronous apart from the unawaited restart. [why] names the trigger
  /// in the log.
  void _syncGpsWithPolicy(String why) {
    if (!_gpsPolicyApplies) return;
    switch (_gpsRunDecision) {
      case GpsRunDecision.stop:
        if (_gpsService.isWatching) {
          _gpsStoppedByPolicy = true;
          _gpsService.stopWatching();
          debugLog('[GPS] Stopped: app in the background with no radio ($why)');
        }
      case GpsRunDecision.run:
        if (_gpsStoppedByPolicy) {
          final keepTracking = !_gpsInitialStartPending;
          // Cleared before the restart so a notify during it cannot start a
          // second one.
          _gpsStoppedByPolicy = false;
          _gpsInitialStartPending = false;
          debugLog(
              keepTracking ? '[GPS] Restarting: $why' : '[GPS] Starting: $why');
          unawaited(restartGpsAfterPermission(keepTracking: keepTracking));
        }
      case GpsRunDecision.keep:
        break;
    }
  }

  /// Whether the session service holds its wake lock: while a mode runs, and
  /// while a reconnect or a zone grace period has paused one that will
  /// resume. Their own timers (the reconnect's 30 s give-up, the grace
  /// period's 5 s polling) must not drift with the screen off. The hand-offs
  /// count too: a mode's start (its session check runs before the mode is
  /// on), and the short wait before a mode is restored after a reconnect or
  /// a zone change, so the lock does not drop for that moment.
  bool get _keepServiceAwake =>
      _autoPingEnabled ||
      _autoPingStarting ||
      _restoreAutoPingTimer != null ||
      (_isAutoReconnecting && _autoPingWasEnabled) ||
      (_isInZoneGracePeriod && _autoPingWasEnabledBeforeGrace);

  /// What Android's session service notification says right now. The service
  /// runs for the whole radio session, so it reads the mode's stats while one
  /// runs and the connection's state between modes.
  ({String title, String body}) _serviceNotificationNow() {
    if (_autoPingEnabled || listeningOnly) {
      return androidNotificationContent(
        listeningOnly: listeningOnly,
        mode: _autoMode,
        stats: _pingStats,
        queueSize: _queueSize,
      );
    }
    if (_isInZoneGracePeriod) return androidZoneGraceNotificationContent();
    if (_isAutoReconnecting) {
      return (
        title: 'MeshMapper - Reconnecting',
        body: 'Trying to reach ${_rememberedDevice?.name ?? 'your radio'}',
      );
    }
    // From the Connect tap on, and through a connect re-run's wait.
    if (_connectionStep != ConnectionStep.connected) {
      return androidConnectingNotificationContent();
    }
    return androidConnectedNotificationContent(
      radioName: _rememberedDevice?.name ?? 'your radio',
    );
  }

  /// Reads whether location may be used for the session service (see
  /// [_sessionLocationGranted]). Android only. A check that fails counts as
  /// not granted: the service cannot reach the foreground without location.
  Future<void> _refreshSessionLocationGranted() async {
    if (!BackgroundServiceManager.followsConnection) return;
    try {
      _sessionLocationGranted = await _gpsService.checkPermissions() &&
          await LocationConsent.hasAgreed();
    } catch (e) {
      debugWarn('[BACKGROUND] Could not check location permission: $e');
      _sessionLocationGranted = false;
    }
  }

  /// Starts Android's session service while a radio session is live and the
  /// app is on screen, and keeps its notification in step with the session.
  ///
  /// Runs on every notify, so it stays synchronous and cheap: it asks the
  /// platform nothing, and the start and the update are sent without waiting
  /// (the update drops content that has not changed). It never stops the
  /// service. The paths that end a session do that, once their upload and
  /// session release are done. Until then (disconnecting, or the cleanup
  /// after the step reads disconnected) nothing is pushed, so the
  /// notification and the mode's wake lock stay as they were through the
  /// upload.
  void _syncConnectionService() {
    if (!BackgroundServiceManager.followsConnection) return;
    if (!_sessionActive) {
      _serviceRefusalLogged = false;
      _clearConnectionServiceStartFailure();
      return;
    }
    bool wouldStart({required bool locationGranted}) =>
        shouldStartConnectionService(
          followsConnection: BackgroundServiceManager.followsConnection,
          running: BackgroundServiceManager.isRunning,
          starting: _connectionServiceStarting,
          sessionActive: _sessionActive,
          step: _connectionStep,
          lifecycle: WidgetsBinding.instance.lifecycleState,
          locationGranted: locationGranted,
        );
    if (wouldStart(locationGranted: _sessionLocationGranted)) {
      if (_connectionServiceStartFailed) return;
      if (_connectionServiceStartAccepted) {
        // Accepted, and now not running with the session still live: the
        // check after the start found it never reached the foreground.
        _markConnectionServiceStartFailed();
        return;
      }
      _connectionServiceStarting = true;
      final n = _serviceNotificationNow();
      unawaited(BackgroundServiceManager.startService(
        title: n.title,
        body: n.body,
        keepAwake: _keepServiceAwake,
        mayStart: () =>
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed &&
            _sessionActive,
      ).whenComplete(() {
        _connectionServiceStarting = false;
        if (BackgroundServiceManager.isRunning) {
          _connectionServiceStartAccepted = true;
        } else if (_sessionActive) {
          // Refused, or the channel call failed; the manager logged why. A
          // session that ended meanwhile sent a stop, which is no failure.
          _markConnectionServiceStartFailed();
        }
      }));
      return;
    }
    if (!_sessionLocationGranted &&
        !_serviceRefusalLogged &&
        wouldStart(locationGranted: true)) {
      _serviceRefusalLogged = true;
      debugWarn('[BACKGROUND] Not starting the service: location not granted');
    }
    if (BackgroundServiceManager.isRunning &&
        _connectionStep != ConnectionStep.disconnecting) {
      final n = _serviceNotificationNow();
      unawaited(BackgroundServiceManager.updateNotification(
        title: n.title,
        body: n.body,
        keepAwake: _keepServiceAwake,
      ));
    }
  }

  /// Holds back further session service starts (see
  /// [_connectionServiceStartFailed]). Logged once, when it is set.
  void _markConnectionServiceStartFailed() {
    _connectionServiceStartFailed = true;
    _connectionServiceStartAccepted = false;
    debugWarn('[BACKGROUND] Not retrying the service start until the app is '
        'back on screen');
  }

  /// Lets the session service be started again: on return to the app, and
  /// when a session ends.
  void _clearConnectionServiceStartFailure() {
    _connectionServiceStartFailed = false;
    _connectionServiceStartAccepted = false;
  }

  /// On return to the app (Android): re-read the location grant, bring the
  /// service in line with the session (a service that died in the background
  /// is noticed, one left running with no session is stopped), then start it
  /// again if the session still wants it.
  Future<void> _syncConnectionServiceAfterResume() async {
    await _refreshSessionLocationGranted();
    await BackgroundServiceManager.healAfterResume(
        sessionActive: _sessionActive);
    if (_isDisposed) return;
    _syncConnectionService();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _syncGpsWithPolicy('app ${state.name}');
    if (state == AppLifecycleState.resumed) {
      debugLog('[APP] App resumed from background');
      unawaited(_refreshAlphaUpdate());
      if (isConnected && !offlineMode) _apiService.onWake();
      if (BackgroundServiceManager.followsConnection) {
        // Back on screen: a start that failed earlier gets one more try.
        _clearConnectionServiceStartFailure();
        unawaited(_syncConnectionServiceAfterResume());
      }
      _checkTcpHealthAfterResume();
      unawaited(_recheckLocationAccuracyAfterResume());
      // Diagnostic: timers can be suspended while backgrounded; on resume, log
      // any countdown timer stuck past its deadline (intermittent ping lockout).
      _logStuckTimers('resume');
      // iOS can deliver the portal callback while the isolate is suspended.
      unawaited(_portalAccountService.checkLinkOnResume());
    } else if (state == AppLifecycleState.paused) {
      debugLog('[APP] App paused (backgrounded)');
      // The process may be killed in the background before the debounce fires.
      _mapViewStateSaver.flush();
      // Save offline pings immediately on pause to prevent data loss if OS kills app
      if (_preferences.offlineMode && _apiQueueService.offlinePingCount > 0) {
        _autoSaveOfflinePings();
      }
      // Likewise the History session, which otherwise reaches storage only
      // when its mode ends.
      unawaited(_checkpointNoiseFloorSession('app paused'));
    }
  }

  /// Probe TCP connection after iOS resume — socket may have died while suspended.
  Future<void> _checkTcpHealthAfterResume() async {
    if (_selectedTransport != TransportType.tcp) return;
    if (_connectionStep != ConnectionStep.connected) return;
    if (_isAutoReconnecting || _userRequestedDisconnect) return;

    // Let pending socket error/done events propagate first
    await Future.delayed(const Duration(milliseconds: 1500));

    // If socket events already triggered auto-reconnect, nothing to do
    if (_connectionStep != ConnectionStep.connected) return;
    if (_isAutoReconnecting) return;

    debugLog('[CONN] Probing TCP connection after resume');
    try {
      await _meshCoreConnection!.getNoiseFloor();
      debugLog('[CONN] TCP connection healthy after resume');
    } catch (e) {
      debugLog('[CONN] TCP probe failed after resume: $e');
      if (_connectionStep == ConnectionStep.connected &&
          !_isAutoReconnecting &&
          _rememberedDevice != null &&
          !_userRequestedDisconnect) {
        await _startAutoReconnect();
      }
    }
  }

  // Throttle for the stuck-timer diagnostic (driven off the ~1-2Hz GPS notify).
  DateTime? _lastStuckTimerCheck;

  /// Diagnostic ONLY (no state change, no notify): logs any countdown timer that
  /// still reports `isRunning` after its deadline has passed (`remainingMs == 0`).
  /// That is the fingerprint of the intermittent "Send Ping locks out
  /// Hybrid/Discovery" lockout — a [CountdownTimerService] whose 500ms `_update()`
  /// stopped firing (e.g. iOS suspended its timers while backgrounded/driving)
  /// never self-cancels, so `isRunning` (`_timer != null`) sticks true and keeps
  /// the ping controls disabled until a force-close. A stuck `rxWindowTimer`
  /// additionally disables Send Ping itself, so the user can't ping to reset it.
  /// This logging is here to capture the real trigger on-device; the actual fix
  /// is deferred until a debug log confirms it. See countdown_timer_service.dart.
  void _logStuckTimers(String reason) {
    final now = DateTime.now();
    void check(String name, CountdownTimerService t) {
      if (countdownLooksStuck(
          isRunning: t.isRunning, endTime: t.endTime, now: now)) {
        debugWarn(
            '[TIMER] $name isRunning past its deadline (stuck, remaining=0) — '
            'locks ping controls until restart [$reason]');
      }
    }

    check('rxWindowTimer', _rxWindowTimer);
    check('cooldownTimer', _cooldownTimer);
    check('manualPingCooldownTimer', _manualPingCooldownTimer);
    check('discoveryWindowTimer', _discoveryWindowTimer);
    check('autoPingTimer', _autoPingTimer);

    // pendingDisable should clear when the RX/discovery window it is waiting on
    // completes. Still true while no such window is counting down => stuck.
    if ((_pingService?.pendingDisable ?? false) &&
        !_rxWindowTimer.isRunning &&
        !_discoveryWindowTimer.isRunning) {
      debugWarn('[TIMER] pendingDisable stuck true with no RX/discovery window '
          'running — locks ping controls until restart [$reason]');
    }

    // The reconnect window runs to a 30 second budget. Still open long after
    // that means the process was frozen and the timeout never ticked, which is
    // what once delayed a disconnect alert by 21 minutes. Name the overrun so
    // the next occurrence is readable straight off a user log.
    final reconnectStart = _reconnectStartedAt;
    if (_isAutoReconnecting && reconnectStart != null) {
      final open = DateTime.now().difference(reconnectStart);
      if (open > _autoReconnectBudget * 2) {
        debugWarn('[CONN] Auto-reconnect window still open after '
            '${open.inSeconds}s (budget ${_autoReconnectBudget.inSeconds}s), '
            'the process was suspended [$reason]');
      }
    }
  }

  /// Runs [_logStuckTimers] at most once every 5s. Called from the GPS position
  /// notify (~1-2Hz during wardriving) so the stuck condition is caught in the
  /// foreground without adding a dedicated timer. Connected-only to avoid noise.
  void _maybeLogStuckTimers() {
    if (!isConnected) return;
    final now = DateTime.now();
    final last = _lastStuckTimerCheck;
    if (last != null && now.difference(last).inSeconds < 5) return;
    _lastStuckTimerCheck = now;
    _logStuckTimers('watchdog');
  }

  // ============================================
  // Getters
  // ============================================

  String get deviceId => _deviceId;
  bool get preferencesLoaded => _preferencesLoaded;

  /// How the user last left the map (zoom, folded panels). See [MapViewState].
  MapViewState get mapViewState => _mapViewState;
  bool get onboardingGuideStateLoaded => _onboardingGuideProgress.isLoaded;
  bool get shouldShowOnboardingGuide => _onboardingGuideProgress.isDue;
  WatchBridgeService get watchBridge => _watchBridge;
  bool get shouldShowWatchDiagnostics {
    final status = _watchBridge.diagnostics.value;
    return resolveShouldShowWatchDiagnostics(
      isSupportedPlatform: _watchBridge.isSupportedPlatform,
      supported: status.supported,
      paired: status.paired,
      activated: status.activated,
      hasEverPaired: _hasEverPairedWatch,
    );
  }

  TransportType get selectedTransport => _selectedTransport;
  ConnectionStatus get connectionStatus => _connectionStatus;
  ConnectionStep get connectionStep => _connectionStep;
  String? get connectionError => _connectionError;
  bool get isAuthError => _authErrorReason != null;
  bool get isRadioRegistrationError =>
      _authErrorReason == 'registration_failed';
  bool get isNetworkError => _isNetworkError;

  /// Non-null while the current connection error is the server refusing
  /// this build as out of date. Tied to the error text so every path that
  /// clears or replaces the error also drops the panel.
  AppUpdateRequirement? get appUpdateRequirement {
    final requirement = _appUpdateRequirement;
    if (requirement == null || _connectionError != requirement.errorMessage) {
      return null;
    }
    return requirement;
  }

  BluetoothAdapterState get bluetoothAdapterState => _bluetoothAdapterState;
  bool get isBluetoothOn => _bluetoothAdapterState == BluetoothAdapterState.on;
  bool get isBluetoothOff =>
      _bluetoothAdapterState == BluetoothAdapterState.off;
  GpsStatus get gpsStatus => _gpsStatus;
  Position? get currentPosition => _currentPosition;
  ({double lat, double lon})? get lastKnownPosition => _lastKnownPosition;

  /// True once startup has checked storage for a saved last position, whether
  /// or not one was found. The map holds off creating itself until then.
  bool get lastPositionLoaded => _lastPositionLoaded;
  DeviceModel? get deviceModel => _deviceModel;
  String? get manufacturerString => _manufacturerString;
  String? get firmwareVersionString => _firmwareVersionString;

  /// FIRMWARE_VER_CODE from the connected companion's DEVICE_INFO response.
  int? get companionFirmwareVersionCode =>
      _meshCoreConnection?.deviceInfo?.protocolVersion;

  /// Human-readable radio config from the connected device's SelfInfo
  /// (e.g. "910.525 MHz · 62.5 kHz · SF7 · CR5"); null on older firmware/no device.
  String? get radioConfigDisplay =>
      _meshCoreConnection?.selfInfo?.radioConfigDisplay;

  /// The connected radio's configuration tag (`freqMHz,bwKHz,SF,CR`), null
  /// while disconnected or when the firmware reported none. The stamp source
  /// for queued items and repeater admin requests.
  String? get liveRadioConfig => _meshCoreConnection?.selfInfo?.radioConfigApi;

  /// The preset filter for region reads: the live radio's, else the last one
  /// seen, else none. See `lib/utils/radio_filter.dart`.
  Map<String, String>? get radioFilterQuery =>
      radio_filter.radioFilterFromTag(liveRadioConfig ?? _lastRadioConfig);

  /// One string for "did the preset filter change" (`freq,bw,sf` or null).
  /// The map widget and the smart pinging cache compare on it.
  String? get radioFilterKey => radio_filter.radioFilterKey(radioFilterQuery);
  String? get devicePublicKey => _devicePublicKey;
  PingStats get pingStats => _pingStats;
  bool get autoPingEnabled => _autoPingEnabled;
  AutoMode get autoMode => _autoMode;
  bool get isPingSending => _isPingSending;
  bool get isAutoPingStarting => _autoPingStarting;
  bool get isPingInProgress =>
      _pingService?.pingInProgress ??
      false; // True during entire ping + RX window (for auto pings)
  bool get isDiscoveryListening =>
      _pingService?.isDiscoveryListening ??
      false; // True during discovery listening window
  /// Whether a stop is under way: a disable parked behind an in-flight ping,
  /// or the teardown that follows one. Every surface that asks "is the session
  /// stopping" reads this, so the buttons, the glance and the Siri/watch
  /// admission rule cannot give different answers about the same instant.
  bool get isPendingDisable =>
      (_pingService?.pendingDisable ?? false) || _autoPingStopping;

  /// True when running any mode that does TX (Active or Hybrid)
  bool get isTxModeRunning => _autoPingEnabled && _autoMode.needsFloodSlot;

  /// True when running Trace Mode (zero-hop trace)
  bool get isTargetedModeRunning =>
      _autoPingEnabled && _autoMode == AutoMode.targeted;

  /// The auto mode as the server reads it on the batch post, the heartbeat
  /// and the release, and the stamp on every queued item. `none` while no
  /// mode is running. A pure read of two fields, because it is consulted on
  /// every batch and heartbeat. Gated on the enabled flag and not on
  /// [isPendingDisable]: a mode draining its last window is still that mode
  /// until the drain finishes, and the server credits the gap to whatever the
  /// previous call reported anyway.
  String get wireAutoMode => _autoPingEnabled ? _autoMode.wireName : 'none';
  String? get targetRepeaterId => _targetRepeaterId;
  int get queueSize => _queueSize;

  /// Records that were sent, never confirmed and kept back when their drive
  /// ended. They are in no queue and no offline session.
  int get heldUploadCount => _apiQueueService.heldRecordCount;
  int? get currentNoiseFloor => _currentNoiseFloor;
  int? get currentBatteryPercent => _currentBatteryPercent;
  List<DiscoveredDevice> get discoveredDevices => _discoveredDevices;
  bool get isScanning => _isScanning;

  /// Whether the connect in progress can be cancelled right now: a BLE
  /// transport connect on mobile, not an auto-reconnect.
  bool get canCancelConnect =>
      !kIsWeb &&
      _bleTransportConnecting &&
      !_isAutoReconnecting &&
      _connectionStep == ConnectionStep.transportConnecting;

  /// True while a user cancel of the pending connect is still unwinding.
  bool get isCancellingConnect => _isCancellingConnect;
  List<TxPing> get txPings => List.unmodifiable(_txPings);
  List<RxPing> get rxPings => List.unmodifiable(_rxPings);

  /// The in-app Top Heard rows: the latest ping's repeaters by best SNR from
  /// TX/DISC/Trace pings, up to the user's Top Heard Rows setting.
  List<({String repeaterId, double snr, OverlayPingType type})>
      get topRepeatersBySnr =>
          _topRepeatersOverlay.take(_preferences.topHeardRows).toList();

  /// Best RX observation in the current 5-second window
  ({String repeaterId, double snr})? get rxOverlaySlot => _rxOverlaySlot;

  /// Update the top repeaters overlay with results from the latest TX/DISC/Trace ping.
  /// Replaces every stored row entirely (no carryover from previous pings),
  /// keeping up to [UserPreferences.topHeardRowsMax] so a higher Top Heard Rows
  /// setting takes effect on the next rebuild without waiting for a ping. Only
  /// a ping that heard something calls this, so a silent ping leaves the last
  /// heard set in place on the map, the watch and the Live Activity alike.
  /// - Parameter identities: display hash to the fullest identity this ping
  ///   carried for it, for the ping types that carry more than a path byte.
  void _updateTopRepeaters(
      List<({String repeaterId, double snr})> current, OverlayPingType type,
      {Map<String, String>? identities}) {
    // A short hop id that only one known repeater starts with joins that
    // repeater's row (issue #637), so the identities move with it. Two
    // different identities landing on one row cancel out, as contested
    // discovery hashes do.
    final rekeyed = <String, String>{};
    final contested = <String>{};
    (identities ?? const <String, String>{}).forEach((displayId, identity) {
      final key = _topHeardId(displayId);
      final existing = rekeyed[key];
      if (existing != null && existing != identity) contested.add(key);
      rekeyed[key] = identity;
    });
    contested.forEach(rekeyed.remove);
    _overlayIdentityById = rekeyed.isEmpty ? const {} : rekeyed;
    final bestSnr = _heardIdResolver.bestSnrByRepeater(current,
        hopBytes: _topHeardHopBytes);
    final fresh = bestSnr.entries
        .map((e) => (repeaterId: e.key, snr: e.value, type: type))
        .toList()
      ..sort((a, b) => b.snr.compareTo(a.snr));
    _topRepeatersOverlay = fresh.take(UserPreferences.topHeardRowsMax).toList();
    _topRepeatersOverlayHeardIds = bestSnr.keys.toSet();
    _topRepeatersOverlayUpdatedAt = DateTime.now();
  }

  /// A successful trace's target, as an overlay row. 4-byte trace IDs are
  /// shortened to 3 bytes (6 hex chars) to fit the overlay, while the full ID
  /// still travels as the row's identity: shortening it is a presentation
  /// decision, and resolving the name from the shortened form threw away a
  /// byte of certainty for no reason.
  void _updateTraceTopRepeater(String targetRepeaterId, double localSnr) {
    final id = targetRepeaterId.toUpperCase();
    final displayId = id.length > 6 ? id.substring(0, 6) : id;
    _updateTopRepeaters(
      [(repeaterId: displayId, snr: localSnr)],
      OverlayPingType.trace,
      identities: {displayId: id},
    );
  }

  /// Display hash to full public key, for the discovery nodes that published
  /// one. Nodes whose hash is claimed by two different keys are left out rather
  /// than resolved to whichever arrived last.
  Map<String, String> _discoveryIdentities(List<DiscoveredNodeEntry> nodes) {
    final identities = <String, String>{};
    final contested = <String>{};
    for (final node in nodes) {
      final pubkey = node.pubkeyHex;
      if (pubkey == null || pubkey.isEmpty) continue;
      final displayId = node.repeaterId.toUpperCase();
      final existing = identities[displayId];
      if (existing != null && existing != pubkey.toUpperCase()) {
        contested.add(displayId);
        continue;
      }
      identities[displayId] = pubkey.toUpperCase();
    }
    for (final displayId in contested) {
      identities.remove(displayId);
    }
    return identities;
  }

  /// Update the RX overlay slot — window matches auto-ping interval (best SNR wins).
  void _updateRxOverlaySlot(String repeaterId, double snr) {
    final entry = (repeaterId: _topHeardId(repeaterId), snr: snr);
    if (_rxOverlayWindowTimer?.isActive ?? false) {
      if (_rxOverlaySlot == null || snr > _rxOverlaySlot!.snr) {
        _rxOverlaySlot = entry;
        _liveActivityRxUpdatedAt = DateTime.now();
      }
    } else {
      _rxOverlaySlot = entry;
      _liveActivityRxUpdatedAt = DateTime.now();
      _rxOverlayWindowTimer =
          Timer(Duration(seconds: _preferences.autoPingInterval), () {
        // Window closed — slot stays until next RX or cleared
      });
    }
  }

  /// Clear all overlay state (top heard rows + RX slot).
  void _clearOverlayState() {
    _topRepeatersOverlay = [];
    _topRepeatersOverlayHeardIds = const {};
    _topRepeatersOverlayUpdatedAt = null;
    _overlayIdentityById = const {};
    _rxOverlaySlot = null;
    _rxOverlayWindowTimer?.cancel();
    _rxOverlayWindowTimer = null;
    _liveActivityRxUpdatedAt = null;
  }

  List<TxLogEntry> get txLogEntries => List.unmodifiable(_txLogEntries);
  List<RxLogEntry> get rxLogEntries => List.unmodifiable(_rxLogEntries);
  List<DiscLogEntry> get discLogEntries => List.unmodifiable(_discLogEntries);
  DiscLogEntry? get pendingDiscovery => _pingService?.pendingDiscovery;
  List<TraceLogEntry> get traceLogEntries =>
      List.unmodifiable(_traceLogEntries);
  List<ScopeLogEntry> get scopeLogEntries => _scopeLog.entries;
  List<UserErrorEntry> get errorLogEntries =>
      List.unmodifiable(_errorLogEntries);

  /// True while the error log holds an error the user has not seen yet.
  bool get hasUnseenErrors => errorLogHasUnseen(
      hasEntries: _errorLogEntries.isNotEmpty,
      logged: _errorsLogged,
      seen: _errorsSeen);

  /// Told by the Log screen whenever the Errors tab comes on or goes off
  /// screen. Everything logged so far counts as seen once it is showing.
  void setErrorLogOnScreen(bool onScreen) {
    if (_errorLogOnScreen == onScreen) return;
    _errorLogOnScreen = onScreen;
    if (!onScreen || !hasUnseenErrors) return;
    _errorsSeen = _errorsLogged;
    notifyListeners();
  }

  List<UnifiedPingLogEntry> get unifiedPingLogEntries => mergeUnifiedPingLog(
        tx: _txLogEntries,
        rx: _rxLogEntries,
        disc: _discLogEntries,
        trace: _traceLogEntries,
        scopes: _scopeLog.entries,
      );

  ({double lat, double lon})? get mapNavigationTarget => _mapNavigationTarget;
  int get mapNavigationTrigger => _mapNavigationTrigger;
  bool get requestMapTabSwitch => _requestMapTabSwitch;
  bool get requestErrorLogSwitch => _requestErrorLogSwitch;
  UserPreferences get preferences => _preferences;
  RememberedDevice? get rememberedDevice => _rememberedDevice;

  // Debug logs getters
  bool get debugLogsEnabled => _debugLogsEnabled;
  List<File> get debugLogFiles => List.unmodifiable(_debugLogFiles);
  String? get viewingLogContent => _viewingLogContent;

  // Last connected device info getters (persistent, for bug reports)
  String? get lastConnectedDeviceName => _lastConnectedDeviceName;
  String? get lastConnectedPublicKey => _lastConnectedPublicKey;

  // Zone state getters
  bool? get inZone => _inZone;
  Map<String, dynamic>? get currentZone => _currentZone;
  Map<String, dynamic>? get nearestZone => _nearestZone;
  bool get isCheckingZone => _isCheckingZone;
  String? get zoneName => _currentZone?['name'] as String?;
  String? get zoneCode => _currentZone?['code'] as String?;

  /// The multi-region group the current zone belongs to, or null.
  ZoneGroup? get zoneGroup => parseZoneGroup(_currentZone);
  String? get zoneGroupCode => zoneGroup?.code;

  /// Full code to show for the zone: the group's when there is one.
  String? get displayZoneCode => zoneGroupCode ?? zoneCode;

  /// [displayZoneCode] cut for the short labels (chips, status bar,
  /// Live Activity, watch, Siri).
  String? get shortZoneCode {
    final code = displayZoneCode;
    return code == null ? null : shortZoneLabel(code);
  }

  /// Name to show for the zone: the group's when the server sent one.
  String? get displayZoneName => zoneGroup?.name ?? zoneName;

  /// Subdomain coverage is read from (see `ServerConfig.regionHost`): the group's
  /// own site merges every member. Repeaters and borders are still fetched
  /// from the member's site (which already answers for the whole group) but
  /// are keyed on this code, see [_repeaterContextKey].
  String? get coverageHostCode => zoneGroupCode ?? zoneCode;

  /// The context the repeater list and the borders are keyed on: the group
  /// when the zone belongs to one, else the zone. A move between two members
  /// of the same group keeps the key, so neither list is cleared or refetched
  /// for it. Leaving the group changes the key and clears both, as a plain
  /// zone change always did.
  String? get _repeaterContextKey => coverageHostCode;

  /// Logs the group once per change, so a drive across a group's members
  /// does not repeat it on every zone check.
  void _noteZoneGroupChange(String? previous) {
    final group = zoneGroup;
    if (group?.code == previous) return;
    debugLog(group == null
        ? '[APP] Zone group: none'
        : '[APP] Zone group: ${group.code} (${group.members.length} members)');
  }

  /// MapWidget handshake: whether the coverage overlay is currently on the
  /// map. Gates the post-wardrive fresh-tile flow — no overlay, no fetches.
  void reportVectorOverlayActive(bool active) {
    _vectorOverlayActive = active;
    if (!active) _tileRefresh.cancel();
  }

  /// Bumped whenever the session coverage patch changes; the MapWidget
  /// watches it and re-applies the patch GeoJSON + base-layer filter.
  int get coveragePatchVersion => _coveragePatchVersion;

  /// The user's own freshly-pinged cells (feature id -> cell), authoritative
  /// server state decoded from the fresh z14 tiles.
  Map<int, CoverageCell> get coveragePatchCells =>
      _coveragePatchContext == coverageOverlayContext
          ? _coveragePatchCells
          : const {};

  /// Drop the session patch: the cells belong to one region or group plus
  /// grid preset (called on a coverage host change and when the Grid Mode
  /// preference changes).
  void clearCoveragePatch() {
    _tileRefresh.discardStale();
    _coveragePatchCells.clear();
    _coveragePatchVersion++;
  }

  /// The fresh z14 cells carry the server's merged status. Update only the
  /// session patch, leaving the base vector source in place.
  void _patchOwnCells(List<CoverageCell> patched) {
    final context = coverageOverlayContext;
    if (_coveragePatchContext != context) {
      clearCoveragePatch();
      _coveragePatchContext = context;
    }
    final session = _currentNoiseFloorSession;
    if (ServerConfig.dynamicCoverage && context != null && session?.activity != null &&
        session!.activity!['preset'] == context.radioKey &&
        session.activity!['grid'] == context.gridSize &&
        session.activity!['recentDays'] == context.recentDays) {
      session.coverage!.apply(context.host, patched);
    }
    final stHist = <int, int>{};
    for (final cell in patched) {
      _coveragePatchCells.remove(cell.id); // re-insert: newest-last ordering
      _coveragePatchCells[cell.id] = cell;
      stHist[cell.st] = (stHist[cell.st] ?? 0) + 1;
    }
    while (_coveragePatchCells.length > 5000) {
      _coveragePatchCells.remove(_coveragePatchCells.keys.first);
    }
    _coveragePatchVersion++;
    final stSummary = (stHist.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key)))
        .map((e) => '${e.key}:${e.value}')
        .join(',');
    debugLog(
        '[COVERAGE] Patched ${patched.length} cell(s) at your position onto the overlay st={$stSummary}');
    notifyListeners();
  }

  final _slotEstimate = ZoneSlotEstimate();
  int? get zoneSlotsAvailable => _slotEstimate.available(_currentZone);
  int? get zoneSlotsMax => _currentZone?['slots_max'] as int?;

  /// The zone's flood veto for the current radio preset, as /status (or a
  /// later /auth) reported it. Null when the server sent no `flood_disabled`
  /// key (an older server); `slotsChipState` then falls back to guessing
  /// from `slots_max == 0`.
  bool? get zoneFloodDisabled {
    final zone = _currentZone;
    if (zone == null || !zone.containsKey('flood_disabled')) return null;
    return zone['flood_disabled'] == true;
  }

  String? get nearestZoneName => _nearestZone?['name'] as String?;
  String? get nearestZoneCode => _nearestZone?['code'] as String?;
  double? get nearestZoneDistanceKm =>
      (_nearestZone?['distance_km'] as num?)?.toDouble();

  // Zone check retry getters
  String? get zoneCheckError => _zoneCheckError;
  String? get zoneCheckErrorReason => _zoneCheckErrorReason;
  int get zoneCheckRetryCountdown => _zoneCheckRetryCountdown;

  // Maintenance mode getters
  bool get maintenanceMode => _maintenanceMode;
  String? get maintenanceMessage => _maintenanceMessage;
  String? get maintenanceUrl => _maintenanceUrl;

  // Auth type getter (API, Mesh, Manual)
  String? get authType => _authType;

  // Mode switching getters
  bool get isSwitchingMode => _isSwitchingMode;
  String? get modeSwitchError => _modeSwitchError;

  // Connection guard getter
  bool get isConnecting => _isConnecting;

  // Auto-reconnect getters
  bool get isAutoReconnecting => _isAutoReconnecting;

  /// True when a MyMeshMapper portal token is held.
  bool get isPortalLoggedIn => _portalAccountService.isSignedIn;
  String? supportProof(int account) => _portalAccountService.supportProof(account);

  /// A restored token needs a successful profile check before naming its owner.
  PortalAccount? get portalAccount => _portalAccountService.uploadAccount;

  /// Every companion linked to the account, for the Account page's list.
  List<LinkedPubkey> get portalCompanions =>
      List.unmodifiable(_portalCompanions);

  /// Account totals and awards, or null when unknown. Null hides the
  /// Overview card: an older server does not send the block, and zeros would
  /// be a lie for an account that has points.
  PortalOverview? get portalOverview => _portalOverview;

  /// True when at least one radio is suppressed from the link prompt — either
  /// the user declined it or it was judged unable to sign. Both are cleared by
  /// `resetLinkPromptDeclines()`, so this is what gates the reset control:
  /// a sign-unsupported verdict with no visible way back is a dead end.
  bool get hasPortalLinkResets =>
      _portalLinkDeclinedDevices.isNotEmpty ||
      _portalSignUnsupportedDevices.isNotEmpty;

  /// True when the currently connected radio is already bound to the account.
  bool get isCurrentDeviceLinked {
    final pubkey = _devicePublicKey?.toUpperCase();
    return pubkey != null && _portalLinkedPubkeys.contains(pubkey);
  }

  /// The one-tap link prompt is waiting to be shown.
  bool get portalLinkPromptPending => _portalLinkPromptPending;

  /// A sign-in attempt failed and the user has not been told yet.
  ///
  /// Only failures the app can ATTRIBUTE to an attempt it started reach this.
  /// An unsolicited callback — no pending PKCE pair, or a state mismatch — is
  /// dropped silently inside `PortalAccountService` on purpose: a deep link is
  /// unauthenticated, so any app on the device could otherwise raise this.
  String? get portalSignInError => _portalSignInError;
  bool get portalSignInInterrupted => _portalAccountService.signInInterrupted;

  /// Device name for the link prompt copy (anonymity-aware).
  String? get portalLinkPromptDeviceName => displayDeviceName;

  int get reconnectAttempt => _reconnectAttempt;

  // Zone grace period getters
  bool get isInZoneGracePeriod => _isInZoneGracePeriod;
  int get zoneGraceSecondsRemaining => _zoneGraceSecondsRemaining;
  String get zoneGraceCountdownFormatted =>
      '${(_zoneGraceSecondsRemaining ~/ 60).toString().padLeft(2, '0')}:'
      '${(_zoneGraceSecondsRemaining % 60).toString().padLeft(2, '0')}';

  // Zone transfer getters
  /// The group the session's zone belonged to when the session was minted,
  /// or null. Compared against [zoneGroupCode] on every zone check.
  String? get sessionGroupCode => _sessionGroupCode;
  bool get isZoneTransferInProgress => _isZoneTransferInProgress;
  String? get zoneTransferFrom => _zoneTransferFrom;
  String? get zoneTransferTo => _zoneTransferTo;

  // Focus mode (map ping detail sheet active)
  bool _isFocusModeActive = false;
  bool get isFocusModeActive => _isFocusModeActive;
  set isFocusModeActive(bool value) {
    if (_isFocusModeActive != value) {
      _isFocusModeActive = value;
      notifyListeners();
    }
  }

  // A cell-summary / repeater-detail popup is minimized to a bottom pill — hide
  // the control panel and zero the map's bottom padding for it, like focus mode.
  bool _infoPopupMinimized = false;
  bool get infoPopupMinimized => _infoPopupMinimized;
  set infoPopupMinimized(bool value) {
    if (_infoPopupMinimized != value) {
      _infoPopupMinimized = value;
      notifyListeners();
    }
  }

  // Repeater markers getters
  List<Repeater> get repeaters => List.unmodifiable(_repeaters);

  /// Full identities with a web collision warning, computed once per load.
  Set<String> get repeaterConflictHexIds => _repeaterConflictHexIds;

  /// How many zone repeaters are loaded, without copying the list.
  /// `repeaters` wraps in `List.unmodifiable`, which allocates a copy, and the
  /// ping controls read this on every notify (Critical Rule 9 territory).
  int get repeaterCount => _repeaters.length;

  CoverageGraph? get overlayGraph {
    if (!ServerConfig.dynamicCoverage) return null;
    final graph = _apiService.overlayGraph;
    return graph?.host == coverageHostCode ? graph : null;
  }

  /// Invalidate in-flight patch reads before switching tile generations.
  void setOverlayGraph(CoverageGraph? graph) {
    if (!ServerConfig.dynamicCoverage || graph == _apiService.overlayGraph) return;
    _tileRefresh.cancel();
    clearCoveragePatch();
    _apiService.overlayGraph = graph;
  }

  Future<CoverageGraph?> fetchOverlayGraph(String host) async {
    final payload = await _apiService.readDynamicCoverage(
        host, {'request': 'dynamic_status'});
    return coverageGraph(host, payload);
  }

  Future<CoverageJson?> fetchOverlayDetails(CoverageJson fields) async {
    final graph = overlayGraph;
    final view = coverageOverlayContext;
    if (view == null || graph == null) return null;
    final data = await _apiService.readDynamicCoverage(view.host, {
      ...fields,
      if (view.recentDays != null) 'f_days': view.recentDays,
    });
    if (view != coverageOverlayContext || graph != overlayGraph ||
        graph != coverageGraph(view.host, data, status: graph)) {
      return null;
    }
    return data;
  }

  /// Lazy tap-to-inspect: fetch raw coverage points for a clicked map cell from
  /// the coverage host's app endpoint (the region's, or the group's when the
  /// zone belongs to one). Returns `[]` without a zone or on a legacy read failure.
  /// An active Dynamic Coverage read throws on failure so the chart can
  /// distinguish unavailable data from an empty result.
  /// The caller aggregates these into a GRID SUMMARY (read-only: no state
  /// mutation, so no `notifyListeners`).
  Future<List<Map<String, dynamic>>> fetchCellCoverage({
    required double lat,
    required double lon,
    required double radiusMeters,
  }) {
    final zone = coverageHostCode;
    if (zone == null || zone.isEmpty) {
      return Future.value(const <Map<String, dynamic>>[]);
    }
    return _apiService.fetchMapData(
      zone: zone,
      recentDays: coverageOverlayDays,
      lat: lat,
      lon: lon,
      radiusMeters: radiusMeters,
    );
  }

  /// Lazy tap-to-inspect: fetch the coverage points referencing a repeater
  /// (hex-prefix superset) from the coverage host's app endpoint (the
  /// region's, or the group's when the zone belongs to one). The caller
  /// aggregates these into the repeater's BIDIR/TX/RX/DISC/DEAD totals + max
  /// range.
  ///
  /// Returns `null` when the points could not be fetched (no zone yet, or the
  /// request failed) and `[]` when the zone genuinely has nothing for this
  /// prefix. Keeping those apart is MeshMapper_Server#109: a stale zone list
  /// leaves the previous zone's markers tappable after the zone flips, and that
  /// must not read as "this repeater heard nothing".
  Future<List<Map<String, dynamic>>?> fetchRepeaterCoveragePoints({
    required String prefix,
  }) {
    final zone = coverageHostCode;
    if (zone == null || zone.isEmpty) {
      debugWarn('[COVERAGE] repeater points requested with no zone, '
          'reporting unavailable rather than empty');
      return Future.value(null);
    }
    return _apiService.fetchRepeaterCoverage(
        zone: zone, prefix: prefix, recentDays: coverageOverlayDays);
  }

  /// Regional boundary polygons loaded from the /border API.
  /// Each entry is a `{code: String, polygon: List<List<num>>}` map where
  /// `polygon` holds `[lat, lon]` pairs in the server's original order.
  BorderPolygons get regionBorders => _regionBorders.polygons;
  int get regionBorderRevision => _regionBorders.revision;

  // Regional channels getter (for UI)
  List<String> get regionalChannels => List.unmodifiable(_regionalChannels);

  // Regional scope getter (for UI)
  String? get scope => _scope;

  // Noise floor session getters
  NoiseFloorSession? get currentNoiseFloorSession => _currentNoiseFloorSession;
  List<NoiseFloorSession> get storedNoiseFloorSessions =>
      List.unmodifiable(_storedNoiseFloorSessions);

  // History session map view getters
  List<PingEventMarker>? get historySessionMarkers => _historySessionMarkers;
  bool get viewingHistorySession => _viewingHistorySession;
  List<ScopeMarker> get historyScopeMarkers =>
      _preferences.showScopeDiscoveryMarkers ? _historyScopeMarkers : const [];

  // Audio service getters
  bool get isSoundEnabled => _audioService.isEnabled;
  bool get isTxSoundEnabled => _audioService.isTxEnabled;
  bool get isRxSoundEnabled => _audioService.isRxEnabled;
  bool get isDisconnectAlertEnabled => _preferences.disconnectAlertEnabled;
  AudioService get audioService => _audioService;

  bool get isConnected => _connectionStep == ConnectionStep.connected;
  bool get hasGpsLock => _gpsStatus == GpsStatus.locked;
  bool get canPing => isConnected && hasGpsLock;

  // API session permissions (from geo-auth)
  bool get listeningOnly =>
      isConnected && !offlineMode && _apiService.listeningOnly;

  RadioPermit _radioPermit(RadioAction action) {
    final service = _pingService;
    final connection = _meshCoreConnection;
    final generation = _sessionRecoveryGeneration;
    final offline = offlineMode;
    final scope = _scope;
    final width = effectiveHopBytes;
    final privacy = _privacyRevision;
    final permit = offline
        ? RadioPermit(() => action == RadioAction.direct)
        : _apiService.permit(_devicePublicKey, action: action);
    return permit.requiring(() =>
        !_isDisposed &&
        isConnected &&
        !_isAutoReconnecting &&
        !_isZoneTransferInProgress &&
        !_isInZoneGracePeriod &&
        !_userRequestedDisconnect &&
        !_isSwitchingMode &&
        !_isConnecting &&
        !isPendingDisable &&
        (action == RadioAction.direct ||
            txAllowed &&
                floodTrafficEnabled &&
                _scope == scope &&
                width == effectiveHopBytes &&
                privacy == _privacyRevision) &&
        identical(_pingService, service) &&
        identical(_meshCoreConnection, connection) &&
        generation == _sessionRecoveryGeneration &&
        offline == offlineMode &&
        (offline ||
            _apiService.installation == null ||
            _hasUploadAccess &&
                connection?.devicePublicKey?.toLowerCase() ==
                    _apiService.driveRadio));
  }

  /// A fresh grant cannot resume a drive owned by an earlier authorization.
  ListeningAction get listeningAction {
    if (!listeningOnly || (_hasUploadAccess && _apiService.driveCurrent)) {
      return ListeningAction.capacity;
    }
    return grants?.status != null
        ? ListeningAction.installation
        : ListeningAction.reconnect;
  }

  Future<void> checkTransmitCapacity() async {
    if (!listeningOnly ||
        !_hasUploadAccess ||
        !_apiService.driveCurrent ||
        _apiService.wardriveBackoff != null) {
      return;
    }
    await _recoverExpiredLiveSession();
  }

  bool get txAllowed => _apiService.txAllowed;
  // Direct mapping normally has no flood slot. Only show a real hold.
  String? get mappingRestriction =>
      _meshCoreConnection?.mappingHold ??
      (_apiService.mappingHeld
          ? 'Mapping pings are unavailable. You can still receive traffic.'
          : null);

  String get mappingHoldMessage =>
      mappingRestriction ??
      'This session has no TX slot. Manual pings, Active and Hybrid are unavailable. Discovery and Trace still work.';
  bool get rxAllowed => _apiService.rxAllowed;
  bool get hasApiSession => _apiService.hasSession;
  bool get isApiRxOnlyMode => hasApiSession && listeningOnly && rxAllowed;
  bool get enforceHybrid => _apiService.enforceHybrid;
  bool get enforceDiscDrop => _apiService.enforceDiscDrop;

  /// Smart Pinging forced on by the regional admin (auth `smart_ping`).
  bool get enforceSmartPing => _apiService.enforceSmartPing;

  DriveAutomation get _automation => DriveAutomation(_preferences, _apiService);
  bool get smartPingEnabled => _automation.autoSkip;
  int get smartPingDays => _automation.skipDays;
  bool get smartPingFloodOnly => _automation.floodOnly;
  bool get autoStopAfterIdle => _automation.stopAfterIdle;

  /// Companion firmware code (byte 1 of RESP_CODE_DEVICE_INFO) scope
  /// discovery needs to ask a repeater at all. Below it the setting still
  /// saves, but nothing is asked and nothing extra goes on the air.
  static const int kScopeDiscoveryCompanionVersionCode =
      kScopeDiscoveryFirmwareFloor;

  /// Whether scope discovery is forced on by the regional admin (auth
  /// `scope_discovery`).
  bool get enforceScopeDiscovery => _apiService.enforceScopeDiscovery;

  bool get scopeDiscoveryEnabled => _automation.scopeDiscovery;
  int get scopeRefreshDays => _automation.scopeDays;

  /// Whether scope discovery may actually run right now: the server offered
  /// it on the last live auth, the effective switch is on, Offline Mode never
  /// asks, and the connected companion's firmware can carry the request.
  bool get scopeDiscoveryActive => scopeDiscoveryGateOpen(_scopeGateInputs);

  ScopeGateInputs get _scopeGateInputs => (
        offered: _apiService.scopeDiscoveryOffered,
        enforced: _apiService.enforceScopeDiscovery,
        userEnabled: scopeDiscoveryEnabled,
        offlineMode: offlineMode,
        firmwareCode: companionFirmwareVersionCode,
      );

  /// Whether the connected radio's firmware is below the scope discovery
  /// floor. Drives the extra warning line on the Settings switch; see
  /// [scopeDiscoveryFirmwareTooOld].
  bool get scopeDiscoveryNeedsNewerFirmware => scopeDiscoveryFirmwareTooOld(
      connected: isConnected, firmwareCode: companionFirmwareVersionCode);

  /// True while the connected companion has stopped asking a repeater that
  /// is not a saved contact for its scopes (its contact table is full).
  /// Raw, not gated on being connected. The transition to true also drops a
  /// warning in the error log; see [_wireScopeCannotAskNonContacts].
  bool get scopeCannotAskNonContacts =>
      _meshCoreConnection?.scopeCannotAskNonContacts ?? false;

  /// Alpha's display window is independent of the radio's Auto Skip policy.
  static const int recentOnlyDays = 7;

  int? get coverageOverlayDays {
    if (!_preferences.smartPingRecentCoverageOnly) return null;
    if (ServerConfig.isAlpha) return recentOnlyDays;
    return smartPingEnabled ? smartPingDays : null;
  }

  /// The map listens to the filter directly. Leave the active drive alone.
  void setRecentCoverageOnly(bool value) {
    if (_preferences.smartPingRecentCoverageOnly == value) return;
    _preferences = _preferences.copyWith(smartPingRecentCoverageOnly: value);
    notifyListeners();
    _savePreferences();
  }

  /// A patch must come from the same region or group, grid, preset and time
  /// filter.
  CoverageRefreshContext? get coverageOverlayContext {
    final host = coverageHostCode;
    if (host == null || host.isEmpty) return null;
    return (
      host: host,
      gridSize: _preferences.coverageGridSize,
      radioKey: radioFilterKey,
      recentDays: coverageOverlayDays,
    );
  }

  bool get discDropEnabled => _automation.reportNoReply;

  /// Whether the current region forbids flood traffic (region override).
  final _floodPermission = FloodPermission();
  bool _changingFloods = false;
  String? _floodProblem;
  String? _admittedMember;

  String? get floodMember => zoneCode;
  String? get regionalFloodScope {
    final name = _currentZone?['wardriving_scope'];
    return name is String ? normalizeFloodScope(name) : null;
  }

  bool get _scopeKnown => regionalFloodScope != null ||
      (_currentZone?.containsKey('wardriving_scope') == true &&
          _currentZone?['wardriving_scope'] == null);
  bool get floodRetryAvailable => isConnected && !offlineMode &&
      !_changingFloods && !_isZoneTransferInProgress && !_groupHandoffOwnsRecoverySlot &&
      !_apiService.mappingHeld && !floodDisabled && _scopeKnown &&
      _admittedMember == floodMember && floodMember != null;
  int get minimumFloodInterval {
    final reported = _currentZone?['min_flood_interval'];
    return reported is int && const {30, 60, 120}.contains(reported)
        ? math.max(reported, _apiService.minFloodInterval)
        : _apiService.minFloodInterval;
  }
  int get floodCooldownSeconds => (_manualPingCooldownTimer.remainingMs / 1000).ceil();
  bool get wardrivingManualReady => scopedFloodsActive &&
      (_pingService?.wardrivingManualReady ?? false);
  bool get canChooseFloodScope => isConnected && !offlineMode &&
      !floodDisabled && _scopeKnown &&
      regionalFloodScope == null && _admittedMember == floodMember &&
      floodMember != null;
  bool get scopedFloodsActive =>
      ServerConfig.isAlpha && !offlineMode && isConnected &&
      !_pathApplyFailed &&
      (_widthConnection == null || _widthSession.current == _desiredPathBytes) &&
      _preferences.includeScopedFloods && !floodDisabled &&
      _floodPermission.request(_preferences, _currentZone)?.name == _apiService.floodScope &&
      _admittedMember == floodMember &&
      _floodPermission.active(floodMember, _apiService.floodScope);
  String? get currentFloodScope => scopedFloodsActive ? _apiService.floodScope : null;
  String? get floodUnavailableReason {
    if (offlineMode) return 'Scoped floods need an online connection.';
    if (!isConnected) return 'Connect to a radio first.';
    if (_pathApplyFailed) return 'The radio did not confirm Path Bytes. Reconnect to try again.';
    if (_changingFloods) return 'Updating flood permission…';
    if (isTargetedModeRunning) return 'Stop Trace to change scoped floods.';
    if (_isZoneTransferInProgress || _groupHandoffOwnsRecoverySlot ||
        _admittedMember != floodMember) {
      return 'Checking the current region.';
    }
    if (floodDisabled) return 'Floods are off for this radio preset.';
    if (!_scopeKnown) return 'No usable scope policy for this region.';
    if (_apiService.mappingHeld) return 'This radio cannot send mapping pings.';
    if (_floodProblem != null) return _floodProblem;
    if (_apiService.floodReason == 'zone_full') return 'No flood slots available.';
    return null;
  }

  bool? get _requestFlood => ServerConfig.isAlpha
      ? _floodPermission.request(_preferences, _currentZone) != null
      : null;
  String? get _personalScope => ServerConfig.isAlpha
      ? _floodPermission.request(_preferences, _currentZone)?.choice
      : null;

  Future<bool> savePersonalFloodScope(String name) async {
    final member = floodMember;
    if (!ServerConfig.isAlpha || !canChooseFloodScope || member == null ||
        _changingFloods || scopedFloodsActive || isTargetedModeRunning) {
      return false;
    }
    try {
      final scopes = _preferences.personalFloodScopes.withScope(member, name);
      updatePreferences(_preferences.copyWith(personalFloodScopes: scopes));
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<bool> setScopedFloods(bool enabled, {String? scope}) async {
    final member = floodMember;
    if (!ServerConfig.isAlpha || _changingFloods || isTargetedModeRunning ||
        _liveSessionRecoveryInFlight != null || _isZoneTransferInProgress ||
        _isAutoReconnecting || _isConnecting || _isSwitchingMode ||
        _userRequestedDisconnect || isPendingDisable) {
      return false;
    }
    if (enabled && (!floodRetryAvailable ||
        member == null || _admittedMember != member)) {
      return false;
    }
    var scopes = _preferences.personalFloodScopes;
    if (enabled && regionalFloodScope == null) {
      if (scope != null) {
        try {
          scopes = scopes.withScope(member!, scope);
        } on FormatException {
          return false;
        }
      }
      if (scopes[member!] == null) return false;
    }
    _changingFloods = true;
    _floodProblem = null;
    _floodPermission.resume();
    _scope = null;
    updatePreferences(_preferences.copyWith(
        includeScopedFloods: enabled, personalFloodScopes: scopes));
    _pingService?.refreshWardrivingPermission();
    try {
      if (isConnected && !offlineMode && hasApiSession) {
        // Reuse the serialized session recovery lane and its pending TX drain.
        final status = await _recoverExpiredLiveSession();
        if (_isDisposed || member != floodMember) return false;
        if (status != SessionRecoveryResult.recovered) {
          _floodPermission.pause();
          _floodProblem = 'Could not refresh flood permission. Try again.';
        }
      }
      return !enabled || scopedFloodsActive;
    } finally {
      _changingFloods = false;
      if (!_isDisposed) notifyListeners();
    }
  }

  Future<void> _applyGrantedFloodScope(
      MeshCoreConnection connection, bool Function() owns) async {
    _scope = null;
    _floodPermission.invalidate();
    _pingService?.refreshWardrivingPermission();
    if (offlineMode || !_preferences.includeScopedFloods ||
        _floodPermission.paused || !owns()) {
      return;
    }
    final generation = _apiService.driveGeneration;
    final member = _admittedMember;
    final grant = _apiService.floodScope;
    final request = _floodPermission.request(_preferences, _currentZone);
    if (member == null || member != floodMember || grant == null ||
        request == null || request.name != grant) {
      _floodPermission.pause();
      return;
    }
    bool current() => owns() && !_isDisposed && !_userRequestedDisconnect &&
        identical(connection, _meshCoreConnection) && !offlineMode &&
        _preferences.includeScopedFloods && _apiService.driveGeneration == generation &&
        _apiService.floodScope == grant && member == floodMember;
    final applied = await _floodPermission.apply(member, grant,
        () => connection.applyWardrivingScope(CryptoService.deriveScopeKey(grant)),
        current);
    if (!current()) return;
    if (applied) {
      _scope = '#$grant';
      _floodProblem = null;
    } else {
      _floodProblem = 'The radio did not confirm the scope. Try again.';
    }
    _pingService?.refreshWardrivingPermission();
  }

  bool get floodDisabled => ServerConfig.isAlpha
      ? (_currentZone?['flood_disabled'] != false)
      : _apiService.floodDisabled;

  /// Effective flood-traffic visibility: region veto wins over user pref.
  bool get floodTrafficEnabled =>
      ServerConfig.isAlpha ? scopedFloodsActive :
      !_apiService.floodDisabled && _preferences.floodTrafficEnabled;

  // In Alpha the legacy interval control is used only by Trace.
  int get minModeInterval => ServerConfig.isAlpha
      ? AutoPingInterval.fast
      : _apiService.minModeInterval;
  bool get enforceHopBytes => _apiService.enforceHopBytes &&
      (!ServerConfig.isAlpha || _apiService.hasSession);
  int get hopBytes => _hopBytes;
  int get effectiveHopBytes =>
      !ServerConfig.isAlpha && enforceHopBytes ? _apiService.apiHopBytes : _hopBytes;
  int get traceHopBytes => _traceHopBytes;
  bool get supportsMultiBytePaths => _originalPathHashMode != null;

  // Offline mode
  bool get offlineMode => _preferences.offlineMode;
  List<OfflineSession> get offlineSessions => _offlineSessionService.sessions;
  bool get hasUnsavedSessions =>
      _offlineSessionService.hasPendingSave ||
      _apiQueueService.hasPendingTransfer;
  Future<void> _restoreQueueTransfers() async {
    try {
      await _apiQueueService.recoverTransfers(_offlineSessionService);
    } catch (_) {
      logError(_saveWarning);
    }
  }

  /// A recording store that cannot be read stays closed to every write and
  /// keeps its files. The rest of startup still has to run.
  @visibleForTesting
  Future<void> openSavedDrives() async {
    try {
      await _offlineSessionService.init();
    } on OfflineSaveException {
      logError('Saved drives could not be opened. They stay on this device. '
          'Restart MeshMapper to try again.');
    }
    await _restoreQueueTransfers();
  }

  static const _saveWarning = 'Session changes are only in memory. Keep '
      'MeshMapper open and retry saving in Settings > Data.';

  Future<bool> retrySessionSave() async {
    if (isSwitchingServer) return false;
    try {
      await _offlineSessionService.retryPendingSave();
      await _apiQueueService.recoverTransfers(_offlineSessionService);
      return !hasUnsavedSessions;
    } catch (_) {
      logError(_saveWarning);
      return false;
    } finally {
      notifyListeners();
    }
  }

  bool get isUploadingOfflineSession => _serverOperations.uploading;
  bool get isSwitchingServer => _serverOperations.switching;
  bool isRecordingSession(String filename) =>
      _offlineSessionService.isRecording(filename);

  // Developer mode
  bool get developerModeEnabled => ServerConfig.serverLocked
      ? _lockedDeveloperMode
      : _preferences.developerModeEnabled;
  int get offlinePingCount => _apiQueueService.offlinePingCount;
  OfflineSessionService get offlineSessionService => _offlineSessionService;

  /// Distance in meters from the last ping of any type (TX, discovery,
  /// trace). Display only; the TX skip logic reads its own anchor (#501).
  double? get distanceFromLastPing {
    if (_currentPosition == null) return null;
    final dist = _gpsService.distanceFromLastActivity(_currentPosition!);
    return dist == double.infinity ? null : dist;
  }

  // Countdown timers
  CooldownTimer get cooldownTimer =>
      _cooldownTimer; // Shared cooldown for TX Ping and Active Mode
  ManualPingCooldownTimer get manualPingCooldownTimer =>
      _manualPingCooldownTimer; // Manual ping cooldown (15 seconds)
  AutoPingTimer get autoPingTimer => _autoPingTimer;
  RxWindowTimer get rxWindowTimer => _rxWindowTimer;
  DiscoveryWindowTimer get discoveryWindowTimer =>
      _discoveryWindowTimer; // Discovery listening window
  Listenable get timerListenable => _timerListenable;

  void _handleLiveActivityTimerChange() {
    if (_liveActivityManualSession &&
        !_isPingSending &&
        !_rxWindowTimer.isRunning &&
        !_manualPingCooldownTimer.isRunning) {
      _finishLiveActivitySession();
      return;
    }
    _scheduleLiveActivitySync();
  }

  /// Open the session every glance surface describes.
  ///
  /// Named for the Live Activity because that was its first consumer, but it is
  /// not one: the watch, Siri and, once the buttons read the shared model, the
  /// phone itself all describe this same session. So there is no platform gate.
  /// Whether an ActivityKit activity actually exists is decided further down,
  /// by [_scheduleLiveActivitySync], which is the only leg that needs iOS.
  void _startLiveActivitySession({bool manual = false, DateTime? startedAt}) {
    if (_liveActivitySessionActive) {
      // Starting an automatic mode while a manual-ping activity is still in
      // cooldown upgrades the existing activity instead of creating a second.
      // The boundary deliberately stays where the manual ping put it: this is
      // one session under one ID, and the manual ping and its RX window are
      // that session's own results, not a previous session's.
      if (!manual && _liveActivityManualSession) {
        _liveActivityManualSession = false;
        _scheduleLiveActivitySync(immediate: true);
      }
      return;
    }
    _liveActivitySessionActive = true;
    _liveActivityManualSession = manual;
    _liveActivitySessionId = const Uuid().v4();
    // Callers that transmit before reaching here pass the instant they began,
    // so the session's own first observation falls inside its boundary.
    _liveActivitySessionStartedAt = startedAt ?? DateTime.now();
    _liveActivityCycleStartedAt = _activeLiveActivityCycleStartedAt;
    _liveActivityOperation = null;
    _scheduleLiveActivitySync(immediate: true);
  }

  DateTime? get _activeLiveActivityCycleStartedAt {
    if (_rxWindowTimer.isRunning && _txLogEntries.isNotEmpty) {
      return _txLogEntries.last.timestamp;
    }
    if (!_discoveryWindowTimer.isRunning) return null;
    if (_autoMode == AutoMode.targeted && _traceLogEntries.isNotEmpty) {
      return _traceLogEntries.first.timestamp;
    }
    if (_discLogEntries.isNotEmpty) {
      return _discLogEntries.first.timestamp;
    }
    return null;
  }

  void _finishLiveActivitySession() {
    if (!_liveActivitySessionActive) return;
    _liveActivitySessionActive = false;
    _dashboardLookup = null;
    _sentFloodScope = _sentFloodMember = null;
    _liveActivityManualSession = false;
    _liveActivityOperation = null;
    _liveActivityCycleStartedAt = null;
    _pendingLiveActivityCycleStart = null;
    _scheduleLiveActivitySync(immediate: true);
    _liveActivitySessionId = null;
    _liveActivitySessionStartedAt = null;
  }

  void _markLiveActivityOperation(SessionOperation operation) {
    // No platform gate. The latch is a fact about the session, and the surfaces
    // that cannot render it already refuse the sync below on their own. Gating
    // it here left the fact unrecorded on Android, so the branches reading it
    // were dead there.
    if (!_liveActivitySessionActive) return;
    _liveActivityOperation = operation;
    _dashboardLookup = null;
    // A scoped flood shares the Discovery timer. Remember the actual send,
    // never infer a transmission from the user's switch or next timer.
    _sentFloodScope =
        ServerConfig.isAlpha && operation == SessionOperation.sending
            ? currentFloodScope
            : null;
    _sentFloodMember = _sentFloodScope == null ? null : floodMember;
    // Stash the send time but don't advance the cycle boundary yet. The
    // previous heard list stays "current" during the echo/discovery window so
    // the Live Activity never flashes "Nothing heard" before results arrive.
    // The boundary is applied at window close by _commitLiveActivityCycleStart.
    _pendingLiveActivityCycleStart = DateTime.now();
    _scheduleLiveActivitySync(immediate: true);
  }

  /// Apply the pending cycle boundary and publish the heard list.
  ///
  /// Called at the close of each echo/discovery/trace window. If echoes arrived,
  /// the overlay's timestamp is after the send time and the results are shown.
  /// If nothing was heard, the overlay is stale and the card reads empty.
  void _commitLiveActivityCycleStart() {
    final pending = _pendingLiveActivityCycleStart;
    if (pending == null) return;
    _liveActivityCycleStartedAt = pending;
    _pendingLiveActivityCycleStart = null;
    _scheduleLiveActivitySync(immediate: true);
  }

  CarPlayStatus? _dashboardStatus(LiveActivityPhase phase) {
    if (!ServerConfig.isAlpha || !isConnected ||
        !const {
          LiveActivityPhase.sending, LiveActivityPhase.listening,
          LiveActivityPhase.cooldown, LiveActivityPhase.waiting,
          LiveActivityPhase.discovering, LiveActivityPhase.listeningDiscovery,
          LiveActivityPhase.waitingDiscovery,
        }.contains(phase)) {
      return null;
    }

    final marker = _dashboardLookup;
    if (marker != null && marker.visible) {
      return CarPlayStatus.lookup(marker, _topHeardId(marker.repeaterId),
          WatchColor.fromColor(PingColors.scopesFor(Brightness.dark)));
    }
    final sent = _pendingLiveActivityCycleStart;
    final heard = _topRepeatersOverlayUpdatedAt;
    final awaiting = sent != null && (heard == null || heard.isBefore(sent));
    if (_sentFloodScope != null && _sentFloodMember == floodMember &&
        _sentFloodScope == currentFloodScope) {
      return CarPlayStatus(floodScope: _sentFloodScope, awaiting: awaiting,
          tint: _resolveLiveActivityModeColor(LiveActivityPhase.sending));
    }
    return awaiting ? const CarPlayStatus(awaiting: true) : null;
  }

  void _scheduleLiveActivitySync({bool immediate = false}) {
    if (_isDisposed) return;
    // Siri is local App Group state and must not depend on Watch availability.
    _appIntentBridge.schedule(
      _buildSiriSnapshotMap,
      preflightKeyBuilder: _buildSiriSnapshotPreflightKey,
      immediate: immediate,
    );
    // The watch mirrors state even with no session running — otherwise you
    // could never start one from the wrist.
    _scheduleWatchSync(immediate: immediate);
    if (!_liveActivityService.isSupportedPlatform) return;
    _liveActivityService.schedule(
      _buildLiveActivitySnapshot,
      urgencyKeyBuilder: _buildLiveActivityUrgencyKey,
      immediate: immediate,
    );
  }

  /// The urgent half of the next Live Activity payload, without building one.
  ///
  /// [_buildLiveActivitySnapshot] resolves the latest ping colour by walking
  /// the whole TX, RX, discovery and trace history, and the 500 ms countdown
  /// listenable asks for a flush twice a second for the length of a session.
  /// This reads scalars only, so the service can decide the flush may wait
  /// before paying for any of that. Null means no activity should exist, which
  /// keeps ending immediate.
  String? _buildLiveActivityUrgencyKey() {
    final sessionId = _liveActivitySessionId;
    if (_isDisposed || !_liveActivitySessionActive || sessionId == null) {
      return null;
    }
    final phase = _resolveLiveActivityPhase();
    return LiveActivitySnapshot.buildPreflightUrgencyKey(
      sessionId: sessionId,
      mode: _liveActivityModeTitle,
      carPlay: _dashboardStatus(phase.phase),
      phase: phase.phase,
      phaseTitle: phase.title,
      phaseDetail: phase.detail,
      phaseEndsAt: phase.endsAt,
      phaseDurationMs: _phaseDurationMsFor(phase.endsAt),
      isConnected: isConnected,
      zoneCode: shortZoneCode ?? _sessionZoneCode ?? _preferences.iataCode,
      showRepeaterNames: _preferences.liveActivityShowNames,
    );
  }

  void _scheduleWatchSync(
      {bool immediate = false, bool forceDelivery = false}) {
    if (_isDisposed || !_watchBridge.canSync) return;
    _watchBridge.schedule(
      _buildWatchSnapshot,
      urgencyKeyBuilder: _buildWatchUrgencyKey,
      immediate: immediate,
      forceDelivery: forceDelivery,
    );
  }

  /// The bridge needs to decide whether a flush can wait before it builds the
  /// geographic payload. Keep this in the wire model's shared formatter so the
  /// cheap preflight and the eventual snapshot cannot drift on what is urgent.
  String _buildWatchUrgencyKey() {
    final phase = _resolveWatchPhase();
    final controls = _buildWatchControls();
    return WatchSnapshot.buildUrgencyKey(
      sessionId: _liveActivitySessionId ?? 'idle',
      mode: _resolvedWatchSessionModeTitle,
      phase: phase.phase,
      phaseTitle: phase.title,
      phaseDetail: phase.detail,
      phaseEndsAt: phase.endsAt,
      isConnected: isConnected,
      controls: controls,
      cue: _presentableWatchCue,
      mapGeoIncluded: _watchBridge.shouldIncludeMapGeo,
    );
  }

  /// Builds the watch payload.
  ///
  /// Unlike the Live Activity, this is never null while the app is alive: the
  /// wrist shows idle and disconnected states too, and the start button has to
  /// be reachable before a session exists.
  WatchSnapshot? _buildWatchSnapshot() {
    if (_isDisposed) return null;

    final phase = _resolveWatchPhase();
    final repeaterState = _buildLiveActivityRepeaters();
    final now = DateTime.now();
    final phaseDurationMs = _phaseDurationMsFor(phase.endsAt);
    final pingColor = _resolveWatchPingColor();
    final includeMapGeo = _watchBridge.shouldIncludeMapGeo;

    final core = LiveActivitySnapshot(
      sessionId: _liveActivitySessionId ?? 'idle',
      // On the watch this field is also the Start button's promise, so it must
      // describe the resolver the command will use rather than the ambient
      // default that only becomes meaningful after a phone button is pressed.
      mode: _resolvedWatchSessionModeTitle,
      phase: phase.phase,
      phaseTitle: phase.title,
      phaseDetail: phase.detail,
      phaseEndsAt: phase.endsAt,
      phaseDurationMs: phaseDurationMs,
      pingColor: pingColor,
      isConnected: isConnected,
      zoneCode: shortZoneCode ?? _sessionZoneCode ?? _preferences.iataCode,
      txCount: _pingStats.txCount,
      rxCount: _pingStats.rxCount,
      discoveryCount: _pingStats.displayedDiscoveryCount,
      traceCount: _pingStats.traceCount,
      queueSize: _queueSize,
      repeaters: repeaterState.repeaters,
      totalHeardCount: repeaterState.totalCount,
      repeatersAreCurrent: repeaterState.isCurrent,
      updatedAt: now,
    );

    return WatchSnapshot(
      core: core,
      geo: _buildWatchGeo(includeMapGeo: includeMapGeo),
      controls: _buildWatchControls(),
      mapGeoIncluded: includeMapGeo,
      availableStartModes: _availableWatchStartModes,
      pingColor: pingColor,
      cue: _presentableWatchCue,
      phaseDurationMs: phaseDurationMs,
      updatedAt: now,
    );
  }

  /// Total length of the countdown that owns [endsAt].
  ///
  /// The phase resolver returns a deadline without saying which timer produced
  /// it, so the owner is identified by matching end times. Returns null for
  /// deadlines no countdown owns (the zone grace period), in which case the
  /// watch shows the remaining time without a progress bar.
  int? _phaseDurationMsFor(DateTime? endsAt) {
    if (endsAt == null) return null;
    for (final timer in <CountdownTimerService>[
      _autoPingTimer,
      _rxWindowTimer,
      _discoveryWindowTimer,
      _manualPingCooldownTimer,
      _cooldownTimer,
    ]) {
      if (timer.isRunning && timer.endTime == endsAt) {
        return timer.durationMs;
      }
    }
    return null;
  }

  WatchGeo _buildWatchGeo({required bool includeMapGeo}) {
    final position = _resolveWatchPosition();
    final ranking = _resolveRankingPosition();

    // The wrist mirrors the map's "Top Heard" overlay: the top three of the
    // same stored list, plus the current RX slot. Same source, so the two
    // surfaces can never disagree. The list is cut to three here by design: the
    // Live Activity, CarPlay and watch show 3 ping rows plus RX, whatever the
    // in-app Top Heard Rows setting is. buildHeard's RX cap is the backstop.
    final top = _topRepeatersOverlay.take(_surfaceTopHeardRows).toList();
    final rxSlot = _rxOverlaySlot;

    // Overlay IDs are hex path hashes. Resolved from the fullest identity each
    // row actually arrived with — a discovery response's 64-character public
    // key, a trace's 4-byte target — and only falling back to prefix matching
    // for the rows that never had anything better, which is TX echoes and
    // passive RX.
    //
    // The prefix fallback indexes per distinct length rather than at one length
    // taken from the first row. The RX slot's hash can be a different width
    // than the top rows', so a single-length index silently dropped the odd
    // row's name and distance while every other row resolved normally.
    final repeaterByHex = ExternalSurfaceGeoBuilder.resolveOverlayRepeaters(
      repeaters: _repeaters,
      displayIds: [
        ...top.map((row) => row.repeaterId),
        if (rxSlot != null) rxSlot.repeaterId,
      ],
      identities: _overlayIdentityById,
    );
    final heard = ExternalSurfaceGeoBuilder.buildHeard(
      top: top,
      rxSlot: rxSlot,
      repeaterByHex: repeaterByHex,
      topAt: _topRepeatersOverlayUpdatedAt,
      rxAt: _liveActivityRxUpdatedAt,
      lat: ranking?.lat,
      lon: ranking?.lon,
      nicknames: _repeaterNicknames,
    );

    // The readout still needs the fix and Top Heard, but none of the arrays
    // below. Return before merging and sorting four ping histories or sorting
    // the repeater catalogue: suppression is meant to save phone work as well
    // as radio bytes.
    if (!includeMapGeo) {
      return WatchGeo(
        you: position,
        pings: const [],
        repeaters: const [],
        heard: heard,
        linkedRepeaterIds: const [],
      );
    }

    // Repeaters heard during the current cycle get the highlight ring.
    final heardIds = top.map((r) => r.repeaterId.toUpperCase()).toSet();
    if (rxSlot != null) heardIds.add(rxSlot.repeaterId.toUpperCase());

    return WatchGeo(
      you: position,
      pings: ExternalSurfaceGeoBuilder.buildPings(
        txPings: _txPings,
        rxPings: _rxPings,
        discLogEntries: _discLogEntries,
        traceLogEntries: _traceLogEntries,
      ),
      repeaters: ExternalSurfaceGeoBuilder.buildRepeaters(
        repeaters: _repeaters,
        heardThisCycle: heardIds,
        lat: ranking?.lat,
        lon: ranking?.lon,
      ),
      heard: heard,
      linkedRepeaterIds: [
        ...ExternalSurfaceGeoBuilder.resolveUniqueHexPrefixes(
          repeaters: _repeaters,
          prefixes: heardIds,
        ).keys,
      ],
    );
  }

  /// The current fix, reported as it is.
  ///
  /// **The movement gate used to live here and deliberately does not any
  /// more.** It returned the *previous* position until the fix had moved
  /// [WatchWire.minMoveMeters], which left the payload fingerprint unchanged so
  /// the bridge's dedupe suppressed the send — that is how a parked phone stops
  /// streaming GPS jitter at the watch, and it is still how it works. But
  /// suppressing a *send* by degrading the *content* also degrades every send
  /// that happens for some other reason. A new ping changes the payload
  /// regardless, so the packet goes out carrying a puck up to 15 m stale while
  /// the ping beside it carries its own transmit-time GPS. The wearer sees the
  /// pings leading them in the direction of travel.
  ///
  /// The gate now sits in [WatchBridgeService], which asks "is this change
  /// worth a send?" without touching what gets sent — and in
  /// [_resolveRankingPosition], which keeps every *derived* field as still as
  /// it was before. Only the puck moved.
  WatchPosition? _resolveWatchPosition() {
    final position = _currentPosition;
    if (position == null) return _lastWatchPosition;

    final resolved = WatchPosition(
      lat: position.latitude,
      lon: position.longitude,
      headingDeg: position.heading.isFinite && position.heading >= 0
          ? position.heading
          : null,
      accuracyM: position.accuracy.isFinite ? position.accuracy : null,
      fixedAt: position.timestamp,
    );
    _lastWatchPosition = resolved;
    return resolved;
  }

  /// Position used to rank repeaters and to measure Top Heard distances, held
  /// still until the fix moves [WatchWire.minMoveMeters].
  ///
  /// **This is the old gate, kept exactly where it still belongs.** It was
  /// removed from the puck because a stale puck is visibly wrong beside a ping
  /// carrying its own GPS. Everything derived from position has the opposite
  /// requirement: `WatchHeardNode.distanceM` is a full-precision double over a
  /// distance measured in kilometres, and the nearest-first repeater order can
  /// swap on a metre. Feeding those the live fix would make a parked phone's
  /// GPS jitter change the payload every time, which is precisely the send the
  /// bridge's gate exists to suppress — and it would slip past that gate,
  /// because the gate can only recognise a change confined to the fix itself.
  ///
  /// Fifteen metres of staleness is invisible in a distance readout and cannot
  /// meaningfully reorder repeaters. The puck is the only place it showed.
  ({double lat, double lon})? _resolveRankingPosition() {
    final position = _currentPosition;
    if (position == null) return _rankingPosition;

    final previous = _rankingPosition;
    if (previous != null &&
        !WatchWire.movedEnough(
          lastLat: previous.lat,
          lastLon: previous.lon,
          lat: position.latitude,
          lon: position.longitude,
        )) {
      return previous;
    }

    final resolved = (lat: position.latitude, lon: position.longitude);
    _rankingPosition = resolved;
    return resolved;
  }

  ({bool allowed, ExternalCommandReason? reason}) get _manualPingAvailability {
    if (listeningOnly) {
      return (
        allowed: false,
        reason: const ExternalCommandReason.other('Listening only')
      );
    }
    // This must remain the sole copy of the app button's gate. One caller says
    // what the wrist may offer while the other decides whether the radio may
    // transmit; letting those answers drift makes a stale watch payload unsafe.
    //
    // Manual pings need the same session TX permission and Flood setting as Active and Hybrid.
    final floodAllowed = floodTrafficEnabled;
    final canPingManual = manualPingValidation == PingValidation.valid;
    final isAutoStarting = isAutoPingStarting;
    final isTxModeActive = isTxModeRunning;
    final isTargetedRunning = isTargetedModeRunning;
    final cooldownActive = cooldownTimer.isRunning;
    final manualCooldownActive = manualPingCooldownTimer.isRunning;
    final txBlockedByOffline = offlineMode && isConnected;
    final txNotAllowed = isConnected && !txAllowed;
    final rxWindowActive = rxWindowTimer.isRunning;
    final pingSending = isPingSending;
    final discoveryWindowActive = discoveryWindowTimer.isRunning;
    final pendingDisable = isPendingDisable;
    final allowed = floodAllowed &&
        (!ServerConfig.isAlpha || wardrivingManualReady) &&
        canPingManual &&
        !isAutoStarting &&
        !isTxModeActive &&
        !isTargetedRunning &&
        !cooldownActive &&
        !manualCooldownActive &&
        !txBlockedByOffline &&
        !txNotAllowed &&
        !rxWindowActive &&
        !pingSending &&
        !discoveryWindowActive &&
        !pendingDisable;

    // Only describe a refusal that is actually happening. A reason computed
    // alongside an allowed ping would surface on the wrist as a status line
    // under two working buttons.
    final ExternalCommandReason? reason;
    if (allowed) {
      reason = null;
    } else if (!isConnected) {
      reason = ExternalCommandReason.notConnected;
    } else if (!hasGpsLock) {
      reason = ExternalCommandReason.waitingForGpsLock;
    } else if (txBlockedByOffline) {
      reason = ExternalCommandReason.offlineMode;
    } else if (txNotAllowed) {
      reason = ExternalCommandReason.passiveOnly;
    } else if (!floodAllowed) {
      reason = ExternalCommandReason.floodTrafficOff;
    } else if (manualPingValidation == PingValidation.manualCooldownActive ||
        cooldownActive ||
        manualCooldownActive ||
        rxWindowActive ||
        discoveryWindowActive) {
      reason = ExternalCommandReason.coolingDown;
    } else if (!canPingManual) {
      reason = _externalReasonForPingValidation(manualPingValidation);
    } else {
      reason = ExternalCommandReason.anotherOperationInProgress;
    }

    return (allowed: allowed, reason: reason);
  }

  AutoMode get _resolvedWatchSessionMode {
    if (ServerConfig.isAlpha) return AutoMode.passive;
    // Phone buttons each carry an explicit mode, but the wrist has one generic
    // Start button and `_autoMode` begins as Active before any phone choice has
    // established intent. In a passive-only region inheriting that default
    // silently selects the one forbidden mode. Once running, preserve the
    // actual mode so the same resolver always stops what it started.
    if (_autoPingEnabled) return _autoMode;
    if (isConnected && !txAllowed) return AutoMode.passive;
    return _autoMode;
  }

  List<WatchStartMode> get _availableWatchStartModes =>
      ServerConfig.isAlpha ? const [WatchStartMode.passive] : resolveAvailableWatchStartModes(
        isConnected: isConnected,
        txAllowed: txAllowed,
        offlineMode: offlineMode,
        floodTrafficEnabled: floodTrafficEnabled,
      );

  String get _resolvedWatchSessionModeTitle =>
      _resolvedWatchSessionMode.displayName;

  WatchControls _buildWatchControls() {
    final cooldownMs = _manualPingCooldownTimer.remainingMs;
    final manualPing = _manualPingAvailability;
    final passiveStart = sessionStartAvailability(AutoMode.passive);
    // The wire has one Start/Stop bit while the preferred start mode lives on
    // the watch. Discovery is always advertised and is the safe fallback, so this
    // bit answers whether at least that start is currently possible; the
    // command handler applies the same rule again to the mode actually asked
    // for. An active session uses the bit for Stop instead.
    final canStartOrStop =
        _autoPingEnabled ? isConnected : passiveStart.allowed;

    return WatchControls(
      canStartStop: canStartOrStop,
      canManualPing: manualPing.allowed,
      isSessionActive: _autoPingEnabled,
      // Slot ownership must not follow the live manual-ping gate: cooldowns
      // and receive windows would otherwise replace Ping with Stop beneath a
      // thumb. TX sessions cannot manually ping for their entire lifetime, so
      // they keep Stop available even in a region where TX is permitted.
      //
      // Flood traffic belongs here rather than with the timing guards, for the
      // same reason `txAllowed` does: it is a stable configuration fact, not a
      // transient one. Leaving it out would hand the map toolbar's one corner
      // to a Ping that can never fire — and that corner is where Stop lives.
      manualPingApplicable: !listeningOnly &&
          (!ServerConfig.isAlpha || _autoPingEnabled) &&
          isConnected &&
          txAllowed &&
          floodTrafficEnabled &&
          !isTxModeRunning &&
          !isTargetedModeRunning,
      manualCooldownEndsAt:
          cooldownMs > 0 ? _manualPingCooldownTimer.endTime : null,
      // The button already renders its cooldown deadline. The handler still
      // returns this refusal to a stale tap, but duplicating it as a status
      // line would spend wrist space without adding an explanation.
      blockedReason: !_autoPingEnabled && !passiveStart.allowed
          ? passiveStart.reason?.compactText
          : (manualPing.reason?.code == ExternalCommandReasonCode.coolingDown
              ? null
              : manualPing.reason?.compactText),
    );
  }

  /// The running mode's identity color from the active ping palette, for the
  /// Live Activity's progress bar. Hybrid follows the half of the cycle that
  /// is on the air, so the bar says which ping type is running right now.
  WatchColor? _resolveLiveActivityModeColor(LiveActivityPhase phase) {
    final symbol = switch (phase) {
      LiveActivityPhase.discovering ||
      LiveActivityPhase.listeningDiscovery ||
      LiveActivityPhase.waitingDiscovery => PingSymbol.discovery,
      LiveActivityPhase.tracing ||
      LiveActivityPhase.listeningTrace ||
      LiveActivityPhase.waitingTrace => PingSymbol.trace,
      LiveActivityPhase.sending ||
      LiveActivityPhase.listening ||
      LiveActivityPhase.cooldown when ServerConfig.isAlpha => PingSymbol.flood,
      _ => switch (_liveActivityModeTitle.toLowerCase()) {
          'discovery' => PingSymbol.discovery,
          'trace' => PingSymbol.trace,
          _ => PingSymbol.flood,
        },
    };
    return WatchColor.fromColor(symbol.accentFor(Brightness.dark));
  }

  /// Colour of the most recent completed coverage event, matching the marker
  /// beside it rather than leaving Discovery mode stuck on an old TX result.
  WatchColor? _resolveWatchPingColor() =>
      ExternalSurfaceGeoBuilder.latestPingColor(
        txPings: _txPings,
        rxPings: _rxPings,
        discLogEntries: _discLogEntries,
        traceLogEntries: _traceLogEntries,
      );

  Map<String, Object?>? _buildSiriSnapshotMap() {
    if (_isDisposed) return null;

    final recentHeard = SiriSnapshotBuilder.buildRecentHeard(
      txEntries: _txLogEntries,
      rxEntries: _rxLogEntries,
      discoveryEntries: _discLogEntries,
      traceEntries: _traceLogEntries,
      repeaters: _repeaters,
      hopBytes: _hopBytes,
      nicknames: _repeaterNicknames,
    );
    final phase = _resolveWatchPhase();
    final passive = sessionStartAvailability(AutoMode.passive);
    final active = sessionStartAvailability(AutoMode.active);
    final hybrid = sessionStartAvailability(AutoMode.hybrid);
    final manualPing = _manualPingAvailability;
    final sessionBusy = _autoPingEnabled || _autoPingStarting;
    final availableStartModes = <String>[
      if (!sessionBusy && passive.allowed) AutoMode.passive.name,
      if (!sessionBusy && active.allowed) AutoMode.active.name,
      if (!sessionBusy && hybrid.allowed) AutoMode.hybrid.name,
    ];
    final sessionStartedAt = _liveActivitySessionStartedAt;
    final uniqueHeard = SiriSnapshotBuilder.countUniqueRepeatersHeard(
      recentHeard.distinctHeard,
      sessionStartedAt,
    );

    return SiriSnapshot(
      updatedAt: DateTime.now(),
      connection: SiriConnectionSnapshot(
        isConnected: isConnected,
        deviceName: displayDeviceName,
        batteryPercent: _currentBatteryPercent,
        gpsStatus: _gpsStatus.name,
      ),
      session: SiriSessionSnapshot(
        id: _liveActivitySessionId,
        startedAt: sessionStartedAt,
        active: _autoPingEnabled,
        starting: _autoPingStarting,
        mode: sessionBusy ? _autoMode.name : 'idle',
        phase: phase.phase.name,
        phaseTitle: phase.title,
        phaseDetail: phase.detail,
        phaseEndsAt: phase.endsAt,
        zoneCode: shortZoneCode ?? _sessionZoneCode ?? _preferences.iataCode,
        txCount: _pingStats.txCount,
        rxCount: _pingStats.rxCount,
        discoveryCount: _pingStats.displayedDiscoveryCount,
        traceCount: _pingStats.traceCount,
        queueSize: _queueSize,
        uniqueRepeatersHeard: uniqueHeard,
      ),
      controls: SiriControlsSnapshot(
        availableStartModes: availableStartModes,
        canStart: !sessionBusy && passive.allowed,
        startBlockedReason: _autoPingEnabled
            ? 'Already running'
            : _autoPingStarting
                ? 'Already starting'
                : passive.reason?.compactText,
        canStop: _autoPingEnabled,
        canManualPing: manualPing.allowed,
        manualPingBlockedReason: manualPing.reason?.compactText,
        manualCooldownEndsAt: _manualPingCooldownTimer.isRunning
            ? _manualPingCooldownTimer.endTime
            : null,
      ),
      recentHeard: recentHeard.observations,
      repeaters: SiriSnapshotBuilder.buildRepeaterCatalog(_repeaters),
    ).toMap();
  }

  /// Cheap semantic projection used to avoid rebuilding the bounded App Group
  /// snapshot on every provider notification. Log/catalog revisions cover the
  /// expensive collections; the remaining values mirror every scalar emitted
  /// by [_buildSiriSnapshotMap]. A five-minute bucket lets time-based repeater
  /// staleness advance without restoring the old continuous rebuild loop.
  String _buildSiriSnapshotPreflightKey() {
    final phase = _resolveWatchPhase();
    final passive = sessionStartAvailability(AutoMode.passive);
    final active = sessionStartAvailability(AutoMode.active);
    final hybrid = sessionStartAvailability(AutoMode.hybrid);
    final manualPing = _manualPingAvailability;
    final fiveMinuteBucket = DateTime.now().millisecondsSinceEpoch ~/
        const Duration(minutes: 5).inMilliseconds;
    return jsonEncode([
      _siriObservationRevision,
      _siriRepeaterCatalogRevision,
      _hopBytes,
      fiveMinuteBucket,
      isConnected,
      displayDeviceName,
      _currentBatteryPercent,
      _gpsStatus.name,
      _liveActivitySessionId,
      _autoPingEnabled,
      _autoPingStarting,
      _autoMode.name,
      phase.phase.name,
      phase.title,
      phase.detail,
      phase.endsAt?.millisecondsSinceEpoch,
      shortZoneCode ?? _sessionZoneCode ?? _preferences.iataCode,
      _pingStats.txCount,
      _pingStats.rxCount,
      _pingStats.displayedDiscoveryCount,
      _pingStats.traceCount,
      _queueSize,
      passive.allowed,
      passive.reason?.compactText,
      active.allowed,
      active.reason?.compactText,
      hybrid.allowed,
      hybrid.reason?.compactText,
      manualPing.allowed,
      manualPing.reason?.compactText,
      _manualPingCooldownTimer.isRunning
          ? _manualPingCooldownTimer.endTime?.millisecondsSinceEpoch
          : null,
    ]);
  }

  /// Whether [mode] may begin now, with the reason the wearer should see.
  ///
  /// This is the sole provider-side start gate. One caller publishes wrist
  /// enablement and the other admits the command that mutates session state;
  /// separate copies let a stale or racing wrist action enter a state the phone
  /// button itself would never offer.
  SessionStartAvailability sessionStartAvailability(AutoMode mode) {
    if (ServerConfig.isAlpha && mode.needsFloodSlot) {
      return (allowed: false, reason: const ExternalCommandReason.other('Use Start Wardriving'));
    }
    if (listeningOnly) {
      return (
        allowed: false,
        reason: const ExternalCommandReason.other('Listening only')
      );
    }
    final isTransmitMode = mode.needsFloodSlot;
    final validation =
        isTransmitMode ? autoModeValidation : PingValidation.valid;
    final powerConfigured = _preferences.autoPowerSet ||
        _preferences.powerLevelSet ||
        _deviceModel != null;

    return resolveSessionStartAvailability(
      isTransmitMode: isTransmitMode,
      isConnected: isConnected,
      antennaConfigured: _preferences.externalAntennaSet,
      powerConfigured: powerConfigured,
      isPendingDisable: isPendingDisable,
      isTargetedRunning: isTargetedModeRunning,
      isAutoStarting: isAutoPingStarting,
      cooldownActive: _cooldownTimer.isRunning,
      isPingSending: isPingSending,
      rxWindowActive: _rxWindowTimer.isRunning,
      txBlockedByOffline: offlineMode && isConnected,
      txNotAllowed: isConnected && !txAllowed,
      floodTrafficEnabled: floodTrafficEnabled,
      transmitValidationReason: validation == PingValidation.valid
          ? null
          : _externalReasonForPingValidation(validation),
    );
  }

  /// Applies the app's current session/radio rules to any external transport.
  ExternalCommandAdmission admitExternalSessionCommand(
    ExternalSessionCommand command,
  ) {
    if (_isDisposed) {
      return const ExternalCommandAdmission(
        disposition: ExternalCommandDisposition.refused,
        reason: ExternalCommandReason.appClosing,
      );
    }

    final transition = resolveExternalSessionTransition(
      command: command,
      isSessionActive: _autoPingEnabled,
      isSessionStarting: _autoPingStarting,
      isSessionStopping: isPendingDisable,
      currentMode: _autoMode.name,
      currentSessionId: _liveActivitySessionId ?? 'idle',
      currentModeLabel: _autoMode.displayName,
    );
    if (!transition.shouldExecute) return transition;

    switch (command.kind) {
      case ExternalSessionCommandKind.startSession:
        final mode = transition.mode;
        if (mode == null) {
          return const ExternalCommandAdmission(
            disposition: ExternalCommandDisposition.refused,
            reason: ExternalCommandReason.other(
              'Unsupported start mode',
            ),
          );
        }
        final availability =
            sessionStartAvailability(_autoModeFromExternal(mode));
        if (!availability.allowed) {
          return ExternalCommandAdmission(
            disposition: ExternalCommandDisposition.refused,
            reason: availability.reason ?? ExternalCommandReason.couldNotStart,
            mode: mode,
          );
        }
        return transition;

      case ExternalSessionCommandKind.stopSession:
        return transition;

      case ExternalSessionCommandKind.manualPing:
        final availability = _manualPingAvailability;
        if (!availability.allowed) {
          return ExternalCommandAdmission(
            disposition: ExternalCommandDisposition.refused,
            reason: availability.reason ??
                const ExternalCommandReason.other('Ping unavailable'),
          );
        }
        return transition;
    }
  }

  /// Waits for the admitted operation's real outcome. Watch intentionally
  /// does not await this; Siri does, so it never says "started" at admission.
  Future<ExternalCommandCompletion> executeExternalSessionCommand(
    ExternalSessionCommand command,
    ExternalCommandAdmission admission,
  ) async {
    if (!admission.shouldExecute) {
      return ExternalCommandCompletion(
        success: admission.disposition == ExternalCommandDisposition.noOp,
        disposition: admission.disposition,
        message: admission.reason,
        sessionId: _liveActivitySessionId,
        mode: admission.mode,
      );
    }

    _lastSessionCheckFailureReason = null;
    // Re-read the clock at the checkpoint rather than capturing a decision
    // made at admission, which is what makes this cover the awaited work in
    // between.
    bool cannotStillCommit() => externalCommandCannotCommit(command.expiresAt);
    try {
      switch (command.kind) {
        case ExternalSessionCommandKind.startSession:
          final mode = admission.mode!;
          final started = await toggleAutoPing(
            _autoModeFromExternal(mode),
            shouldAbortBeforeTransmit: cannotStillCommit,
          );
          if (!started || !_autoPingEnabled) {
            return ExternalCommandCompletion(
              success: false,
              disposition: ExternalCommandDisposition.refused,
              message: _externalStartFailureReason(),
              mode: mode,
            );
          }
          return ExternalCommandCompletion(
            success: true,
            disposition: ExternalCommandDisposition.admitted,
            message: ExternalCommandReason.other(
              'MeshMapper started in ${mode.displayName} mode.',
            ),
            sessionId: _liveActivitySessionId,
            mode: mode,
          );

        case ExternalSessionCommandKind.stopSession:
          final stopped = await toggleAutoPing(_autoMode);
          if (!stopped) {
            return const ExternalCommandCompletion(
              success: false,
              disposition: ExternalCommandDisposition.refused,
              message: ExternalCommandReason.couldNotStop,
            );
          }
          final stopping = _autoPingEnabled || isPendingDisable;
          return ExternalCommandCompletion(
            success: true,
            disposition: ExternalCommandDisposition.admitted,
            message: ExternalCommandReason.other(
              stopping ? 'MeshMapper is stopping.' : 'MeshMapper stopped.',
            ),
            sessionId: stopping ? _liveActivitySessionId : null,
          );

        case ExternalSessionCommandKind.manualPing:
          final sent = await sendPing(
            shouldAbortBeforeTransmit: cannotStillCommit,
          );
          if (!sent) {
            return ExternalCommandCompletion(
              success: false,
              disposition: ExternalCommandDisposition.refused,
              message: _lastSessionCheckFailureReason ??
                  ExternalCommandReason.pingFailed,
            );
          }
          return const ExternalCommandCompletion(
            success: true,
            disposition: ExternalCommandDisposition.admitted,
            message: ExternalCommandReason.other(
              'MeshMapper sent a manual ping.',
            ),
          );
      }
    } catch (error) {
      debugError('[EXTERNAL] ${command.kind.name} failed: $error');
      return ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: command.kind == ExternalSessionCommandKind.startSession
            ? _externalStartFailureReason()
            : command.kind == ExternalSessionCommandKind.stopSession
                ? ExternalCommandReason.couldNotStop
                : _lastSessionCheckFailureReason ??
                    ExternalCommandReason.pingFailed,
        mode: admission.mode,
      );
    }
  }

  SiriGpsState _siriGpsState({required bool waiting}) {
    final fix = _gpsService.lastPosition;
    // A live stream can be quiet while stationary. Ordinary starts already
    // fetch a fresh fix before sending. A deferred start first needs a
    // usable update from the stream that woke it.
    return siriGpsState(
      stoppedByPolicy: _gpsStoppedByPolicy,
      watching: _gpsService.isWatching || _gpsService.isSimulatorEnabled,
      status: _gpsService.status,
      hasUsableFix: fix != null &&
          (!waiting ||
              (_gpsService.isPositionFresh(fix) &&
                  _gpsService.isAccuracyAcceptableForPing(fix))),
    );
  }

  Future<ExternalCommandCompletion> _handleSiriCommand(
    AppIntentCommand command,
  ) async {
    if (command.kind == AppIntentCommandKind.connectLastCompanion) {
      return _connectToLastCompanion(command);
    }
    final sessionCommand = command.toExternalSessionCommand();
    if (sessionCommand == null) {
      return const ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other('Unsupported command'),
      );
    }
    if (sessionCommand.kind == ExternalSessionCommandKind.stopSession &&
        _siriGpsStart.cancel()) {
      return const ExternalCommandCompletion(
        success: true,
        disposition: ExternalCommandDisposition.admitted,
        message: ExternalCommandReason.other(
          'MeshMapper cancelled the pending start.',
        ),
      );
    }
    final completion =
        sessionCommand.kind == ExternalSessionCommandKind.startSession
            ? await _siriGpsStart.start(sessionCommand)
            : await executeExternalSessionCommand(
                sessionCommand, admitExternalSessionCommand(sessionCommand));
    return externalCommandCompletionForVoice(
      command: sessionCommand,
      completion: completion,
    );
  }

  Future<ExternalCommandCompletion> _connectToLastCompanion(
    AppIntentCommand command,
  ) async {
    try {
      await _rememberedDeviceReady.future.timeout(const Duration(seconds: 10));
    } on TimeoutException {
      return const ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other(
          'MeshMapper is still starting. Open the app and try again.',
        ),
      );
    }
    // The deadline the coordinator stamped can expire during that wait: a cold
    // launch can spend the whole readiness budget and leave the caller already
    // gone. Check it before doing any further work; admission runs after this
    // and checks it again, so an expiry landing in between is still caught.
    if (externalCommandDeadlineRefusal(command.expiresAt) != null) {
      return const ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other(
          externalCommandExpiredVoiceMessage,
        ),
      );
    }
    if (_isDisposed) {
      return const ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.appClosing,
      );
    }

    final remembered = _rememberedDevice;
    final connectedDevice =
        (_activeTransport ?? _bluetoothService).connectedDevice;
    final isConnectedToRemembered = remembered != null &&
        connectedDevice?.id == remembered.id &&
        _selectedTransport == remembered.transportType;
    final admission = resolveLastCompanionConnection(
      command: command,
      hasRememberedCompanion: remembered != null,
      isConnected: isConnected,
      isConnectedToRememberedCompanion: isConnectedToRemembered,
      isConnecting: _isConnecting || _isAutoReconnecting,
      canReconnectWithoutUserInput:
          remembered?.transportType != TransportType.usbSerial,
      isAirborne: _gpsService.isAirborne,
    );

    if (!admission.shouldExecute) {
      final message = switch (admission.reason?.code) {
        ExternalCommandReasonCode.noRememberedCompanion =>
          'MeshMapper has no remembered companion. Connect one in the app first.',
        ExternalCommandReasonCode.alreadyConnected =>
          'MeshMapper is already connected to ${remembered!.displayName}.',
        ExternalCommandReasonCode.anotherCompanionConnected =>
          'MeshMapper is already connected to ${displayDeviceName ?? connectedDevice?.name ?? 'another companion'}.',
        ExternalCommandReasonCode.alreadyConnecting =>
          'MeshMapper is already connecting. Try again shortly.',
        ExternalCommandReasonCode.userInteractionRequired =>
          'The last companion uses USB and must be selected in MeshMapper.',
        ExternalCommandReasonCode.commandExpired =>
          externalCommandExpiredVoiceMessage,
        _ => admission.reason?.compactText ?? 'MeshMapper could not connect.',
      };
      return ExternalCommandCompletion(
        success: admission.disposition == ExternalCommandDisposition.noOp,
        disposition: admission.disposition,
        message: ExternalCommandReason.other(message),
      );
    }

    // Connecting cannot be cancelled once the transport is dialling, so the
    // deadline is enforced by not starting a reconnect that has no room left to
    // finish. Refusing here is free; refusing halfway through is not possible.
    if (externalCommandCannotCommit(command.expiresAt)) {
      return const ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other(
          externalCommandExpiredVoiceMessage,
        ),
      );
    }

    // The dial runs on its own and is never abandoned. The intent only waits
    // up to the answer window for it: a reachable radio finishes well inside
    // that, and an unreachable one would outlast iOS's 30 second limit on the
    // intent, which then discards our answer and shows a generic failure.
    final shortId =
        command.id.length > 8 ? command.id.substring(0, 8) : command.id;
    final window = lastCompanionAnswerWindow(command.expiresAt);
    final dialStarted = DateTime.now();
    debugLog('[SIRI] Connect $shortId: dialling ${remembered!.displayName}, '
        'answering within ${window.inMilliseconds}ms');
    var answered = false;
    final dial = _reconnectForSiri(remembered).then((completion) {
      final elapsed = DateTime.now().difference(dialStarted).inMilliseconds;
      debugLog('[SIRI] Connect $shortId: dial finished in ${elapsed}ms, '
          'success=${completion.success}'
          '${answered ? ' (after the intent was answered)' : ''}');
      return completion;
    });
    final completion = await dial.timeout(window, onTimeout: () {
      debugLog('[SIRI] Connect $shortId: still dialling after '
          '${window.inMilliseconds}ms, answering that it is underway');
      return ExternalCommandCompletion(
        success: true,
        disposition: ExternalCommandDisposition.admitted,
        message: ExternalCommandReason.other(
          'MeshMapper is connecting to ${remembered.displayName}. '
          'Check the app in a moment.',
        ),
      );
    });
    answered = true;
    return completion;
  }

  /// One reconnect to [remembered] for the connect intent, as a completion.
  /// Never throws, because the intent may already have been answered and
  /// nothing else awaits it.
  Future<ExternalCommandCompletion> _reconnectForSiri(
    RememberedDevice remembered,
  ) async {
    try {
      await reconnectToRememberedDevice();
      final reconnectedDevice =
          (_activeTransport ?? _bluetoothService).connectedDevice;
      if (isConnected && reconnectedDevice?.id == remembered.id) {
        return ExternalCommandCompletion(
          success: true,
          disposition: ExternalCommandDisposition.admitted,
          message: ExternalCommandReason.other(
            'MeshMapper connected to ${remembered.displayName}.',
          ),
        );
      }
      if (_connectRefusedForPreciseLocation) {
        return const ExternalCommandCompletion(
          success: false,
          disposition: ExternalCommandDisposition.refused,
          message: ExternalCommandReason.other(preciseLocationVoiceMessage),
        );
      }
      return ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other(
          _connectionError ??
              'MeshMapper could not connect to ${remembered.displayName}.',
        ),
      );
    } catch (error) {
      debugError('[SIRI] Connect to last companion failed: $error');
      return ExternalCommandCompletion(
        success: false,
        disposition: ExternalCommandDisposition.refused,
        message: ExternalCommandReason.other(
          _connectionError ??
              'MeshMapper could not connect to ${remembered.displayName}.',
        ),
      );
    }
  }

  static AutoMode _autoModeFromExternal(ExternalSessionMode mode) =>
      switch (mode) {
        ExternalSessionMode.active => AutoMode.active,
        ExternalSessionMode.passive => AutoMode.passive,
        ExternalSessionMode.hybrid => AutoMode.hybrid,
      };

  ExternalCommandReason _externalStartFailureReason() {
    final sessionReason = _lastSessionCheckFailureReason;
    if (sessionReason != null) return sessionReason;
    // Every mode, Discovery included: the stop cooldown now applies to all of
    // them, so a refused Discovery start has to say it is cooling down rather
    // than fall through to the vague "could not start".
    if (_cooldownTimer.isRunning) {
      return ExternalCommandReason.coolingDown;
    }
    return ExternalCommandReason.couldNotStart;
  }

  ExternalCommandReason _externalReasonForPingValidation(
    PingValidation validation,
  ) =>
      switch (validation) {
        PingValidation.notConnected =>
          ExternalCommandReason.notConnectedToDevice,
        PingValidation.externalAntennaRequired =>
          ExternalCommandReason.selectAntennaOptionBeforePinging,
        PingValidation.powerLevelRequired =>
          ExternalCommandReason.selectPowerLevelUnknownDevice,
        PingValidation.noGpsLock => ExternalCommandReason.waitingForGpsLock,
        PingValidation.gpsDataStale => ExternalCommandReason.gpsDataStale,
        PingValidation.gpsInaccurate => ExternalCommandReason.gpsAccuracyLow,
        PingValidation.cooldownActive => ExternalCommandReason.waitFiveSeconds,
        PingValidation.manualCooldownActive =>
          ExternalCommandReason.waitFifteenSeconds,
        PingValidation.txNotAllowed => ExternalCommandReason.zoneAtCapacity,
        PingValidation.airborne => ExternalCommandReason.airborne,
        PingValidation.valid ||
        PingValidation.outsideGeofence ||
        PingValidation.tooCloseToLastPing ||
        PingValidation.recentlyCovered =>
          ExternalCommandReason.other(validation.message),
      };

  /// Decides whether an intent from the wrist may begin.
  ///
  /// Returns null when accepted, or a reason to show on the watch. Every guard
  /// is re-evaluated here: the watch's view of what's permitted may be stale,
  /// and a stale payload must never be able to cause a transmit.
  ///
  /// Once admitted, the action deliberately outlives this synchronous reply:
  /// WatchConnectivity cannot wait for BLE or server work. Successful outcomes
  /// already surface through session, phase, and ping-colour snapshots; a late
  /// failure gets its own cue so dropping completion from the ack loses nothing.
  String? _handleWatchCommand(WatchCommand command) {
    switch (command.kind) {
      case WatchCommandKind.requestSnapshot:
        // This command carries two intents. A genuine plea for state — after a
        // relaunch or a resume onto a retained context of unknown age — must
        // not be answered with dedupe's silence. A change of map demand is not
        // that, and the lease behind it renews every five minutes for as long
        // as the map stays hidden, so forcing those would spend the radio
        // exactly where the lease exists to save it.
        _scheduleWatchSync(
          immediate: true,
          forceDelivery: command.forceRefresh,
        );
        return null;

      case WatchCommandKind.startSession:
        final requested = resolveWatchRequestedStartMode(
          requestedMode: command.mode,
          isConnected: isConnected,
          txAllowed: txAllowed,
        );
        if (requested.refusal != null) return requested.refusal;
        final mode = switch (requested.mode) {
          WatchStartMode.passive => AutoMode.passive.name,
          WatchStartMode.hybrid => AutoMode.hybrid.name,
          null => resolveLegacyWatchStartMode(
              currentMode: _resolvedWatchSessionMode.name,
              isConnected: isConnected,
              txAllowed: txAllowed,
            ),
        };
        return _admitAndRunWatchCommand(command, mode: mode);

      case WatchCommandKind.stopSession:
        _siriGpsStart.cancel();
        return _admitAndRunWatchCommand(command);

      case WatchCommandKind.manualPing:
        return _admitAndRunWatchCommand(command);
    }
  }

  String? _admitAndRunWatchCommand(WatchCommand command, {String? mode}) {
    final kind = switch (command.kind) {
      WatchCommandKind.startSession => ExternalSessionCommandKind.startSession,
      WatchCommandKind.stopSession => ExternalSessionCommandKind.stopSession,
      WatchCommandKind.manualPing => ExternalSessionCommandKind.manualPing,
      WatchCommandKind.requestSnapshot => throw ArgumentError.value(
          command.kind,
          'kind',
          'Snapshot is a Watch transport command',
        ),
    };
    final external = ExternalSessionCommand(
      id: command.id ?? const Uuid().v4(),
      source: ExternalCommandSource.watch,
      kind: kind,
      issuedAt: command.issuedAt ?? DateTime.now(),
      mode: mode,
      sessionId: command.sessionId,
    );
    final admission = admitExternalSessionCommand(external);
    if (admission.disposition == ExternalCommandDisposition.refused) {
      return admission.reason?.compactText;
    }
    if (admission.shouldExecute) {
      unawaited(executeExternalSessionCommand(external, admission).then(
        (completion) {
          if (!completion.success) {
            _emitWatchFailure(
              completion.message?.compactText ?? 'Command failed',
            );
          }
        },
      ));
    }
    return null;
  }

  void _emitWatchFailure(String message) {
    if (_isDisposed) return;
    _watchCue = WatchHapticCue(
      id: const Uuid().v4(),
      kind: 'failure',
      issuedAt: DateTime.now(),
      message: message,
    );
    _scheduleWatchSync(immediate: true);
  }

  void _handleWatchDiagnosticsChanged() {
    if (_watchBridge.diagnostics.value.paired) {
      unawaited(_rememberWatchPairing());
    }
  }

  Future<void> _rememberWatchPairing() async {
    if (_hasEverPairedWatch) return;

    // Pairing history is intentionally one-way. An unpaired watch is the most
    // important time to keep this diagnostic reachable, so no later native
    // false is allowed to erase the evidence that the feature once existed.
    _hasEverPairedWatch = true;
    _notifyWatchDiagnosticVisibilityChanged();

    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      await box.put('watch_has_ever_been_paired', true);
    } catch (error) {
      debugError('[WATCH] Failed to persist pairing history: $error');
    }
  }

  void _notifyWatchDiagnosticVisibilityChanged() {
    if (_isDisposed) return;
    // The provider's normal notifier also schedules a watch snapshot. This
    // flag only controls Settings visibility, so bypass that transport side
    // effect and keep pairing persistence strictly observational.
    super.notifyListeners();
  }

  ResolvedPhase _resolveWatchPhase() {
    final shared = _resolveLiveActivityPhase();
    final watchPhase = resolveWatchSurfacePhase(
      sharedPhase: shared.phase,
      isSessionActive: _autoPingEnabled,
      isSessionStarting: _autoPingStarting,
      isGlanceSessionActive: _liveActivitySessionActive,
    );
    if (watchPhase == shared.phase) return shared;

    // The projection only ever substitutes idle (pinned in
    // status_agreement_test), so honour the value it returned rather than
    // discarding it: render idle the one way the phase resolver does, keeping
    // the "Ready" copy in a single place instead of a second hardcoded literal.
    return (
      phase: watchPhase,
      title: 'Ready',
      detail: 'No session running',
      endsAt: null,
    );
  }

  LiveActivitySnapshot? _buildLiveActivitySnapshot() {
    final sessionId = _liveActivitySessionId;
    if (!_liveActivitySessionActive || sessionId == null) {
      return null;
    }

    final phase = _resolveLiveActivityPhase();
    final repeaterState = _buildLiveActivityRepeaters();
    final phaseDurationMs = _phaseDurationMsFor(phase.endsAt);
    final pingColor = _resolveWatchPingColor();

    return LiveActivitySnapshot(
      sessionId: sessionId,
      mode: _liveActivityModeTitle,
      carPlay: _dashboardStatus(phase.phase),
      phase: phase.phase,
      phaseTitle: phase.title,
      phaseDetail: phase.detail,
      phaseEndsAt: phase.endsAt,
      phaseDurationMs: phaseDurationMs,
      pingColor: pingColor,
      modeColor: _resolveLiveActivityModeColor(phase.phase),
      isConnected: isConnected,
      zoneCode: shortZoneCode ?? _sessionZoneCode ?? _preferences.iataCode,
      noiseFloorDbm: _bucketedNoiseFloorDbm(),
      companionBatteryPct: _bucketedCompanionBatteryPct(),
      showRepeaterNames: _preferences.liveActivityShowNames,
      txCount: _pingStats.txCount,
      rxCount: _pingStats.rxCount,
      discoveryCount: _pingStats.displayedDiscoveryCount,
      traceCount: _pingStats.traceCount,
      queueSize: _queueSize,
      repeaters: repeaterState.repeaters,
      totalHeardCount: repeaterState.totalCount,
      repeatersAreCurrent: repeaterState.isCurrent,
      updatedAt: DateTime.now(),
    );
  }

  /// 2 dBm steps so ambient jitter on the 5 second poll never changes the
  /// Live Activity payload fingerprint; the exact value stays a phone fact.
  int? _bucketedNoiseFloorDbm() {
    final noiseFloor = _currentNoiseFloor;
    if (noiseFloor == null) return null;
    return (noiseFloor / 2).round() * 2;
  }

  /// 5 percent steps so routine drain never changes the Live Activity payload
  /// fingerprint; the exact value stays a phone-screen fact.
  int? _bucketedCompanionBatteryPct() {
    final percent = _currentBatteryPercent;
    if (percent == null) return null;
    return ((percent / 5).round() * 5).clamp(0, 100);
  }

  /// The one derivation every glance surface reads.
  ///
  /// The branch order lives in [resolveSessionPhase] now, where it can be
  /// tested. This end supplies the facts and nothing else: each timer is
  /// flattened to a running flag plus an absolute deadline, so the resolver
  /// never touches a live object or a clock.
  ResolvedPhase _resolveLiveActivityPhase() => resolveSessionPhase(
        listeningOnly: listeningOnly,
        isInZoneGracePeriod: _isInZoneGracePeriod,
        zoneGraceEndsAt: _zoneGraceEndsAt,
        isZoneTransferInProgress: _isZoneTransferInProgress,
        zoneTransferFrom: _zoneTransferFrom,
        zoneTransferTo: _zoneTransferTo,
        isAutoReconnecting: _isAutoReconnecting,
        connectionStep: _connectionStep,
        isConnected: isConnected,
        isPendingDisable: isPendingDisable,
        gpsStatus: _gpsStatus,
        autoMode: _autoMode,
        txAllowed: txAllowed,
        isOfflineMode: offlineMode,
        isManualSession: _liveActivityManualSession,
        isPingSending: _isPingSending,
        isPingInProgress: isPingInProgress,
        // Passed unresolved: naming the repeater walks the whole zone
        // catalogue and only the targeted branches ever ask.
        targetRepeaterName: () => _targetRepeaterDisplayName,
        isRxWindowRunning: _rxWindowTimer.isRunning,
        rxWindowEndsAt: _rxWindowTimer.endTime,
        isDiscoveryWindowRunning: _discoveryWindowTimer.isRunning,
        discoveryWindowEndsAt: _discoveryWindowTimer.endTime,
        isManualCooldownRunning: _manualPingCooldownTimer.isRunning,
        manualCooldownEndsAt: _manualPingCooldownTimer.endTime,
        isAutoPingRunning: _autoPingTimer.isRunning,
        autoPingSkipReason: _autoPingTimer.skipReason,
        autoPingEndsAt: _autoPingTimer.endTime,
        isSharedCooldownRunning: _cooldownTimer.isRunning,
        sharedCooldownEndsAt: _cooldownTimer.endTime,
        minDistanceMetres: PingService.currentMinDistance,
        operation: _liveActivityOperation,
        isSessionStarting: _autoPingStarting,
        isSessionActive: _autoPingEnabled,
        modeTitle: _liveActivityModeTitle,
      );

  /// The one session model the in-app buttons read, resolved fresh each call so
  /// its countdowns are live. It is the same [resolveSessionStatus] the glance
  /// phase projects from, given the same facts, so the buttons and the glance
  /// surfaces cannot disagree about what the session is doing. Deadlines carry
  /// the timer's own `remainingSec`, so a button prints exactly the number its
  /// countdown reports. Called once per layout inside the ping controls'
  /// `ListenableBuilder`, which is the only place it ticks.
  SessionStatus get sessionStatus => resolveSessionStatus(
        listeningOnly: listeningOnly,
        isInZoneGracePeriod: _isInZoneGracePeriod,
        zoneGraceEndsAt: _zoneGraceEndsAt,
        isZoneTransferInProgress: _isZoneTransferInProgress,
        isAutoReconnecting: _isAutoReconnecting,
        connectionStep: _connectionStep,
        isConnected: isConnected,
        isPendingDisable: isPendingDisable,
        isGpsLocked: _gpsStatus == GpsStatus.locked,
        autoMode: _autoMode,
        txAllowed: txAllowed,
        isManualSession: _liveActivityManualSession,
        isPingSending: _isPingSending,
        isPingInProgress: isPingInProgress,
        isRxWindowRunning: _rxWindowTimer.isRunning,
        rxWindow: _deadlineOf(_rxWindowTimer),
        isDiscoveryWindowRunning: _discoveryWindowTimer.isRunning,
        discoveryWindow: _deadlineOf(_discoveryWindowTimer),
        isManualCooldownRunning: _manualPingCooldownTimer.isRunning,
        manualCooldown: _deadlineOf(_manualPingCooldownTimer),
        isAutoPingRunning: _autoPingTimer.isRunning,
        autoPingSkipReason: _autoPingTimer.skipReason,
        autoPing: _deadlineOf(_autoPingTimer),
        isSharedCooldownRunning: _cooldownTimer.isRunning,
        sharedCooldown: _deadlineOf(_cooldownTimer),
        operation: _liveActivityOperation,
        isSessionStarting: _autoPingStarting,
        isSessionActive: _autoPingEnabled,
      );

  /// Flatten a running countdown to an absolute deadline plus its live remaining
  /// seconds. Null when the timer is stopped, so the resolver never has to look
  /// at a live object.
  StatusDeadline? _deadlineOf(CountdownTimerService t) =>
      t.isRunning && t.endTime != null
          ? (endsAt: t.endTime!, durationMs: null, remainingSec: t.remainingSec)
          : null;

  /// The Live Activity's rows are the first three of the map's Top Heard list,
  /// the same three the watch mirrors, so the surfaces cannot disagree. The
  /// ordering, the RX slot and the current-or-last rule live in
  /// [buildLiveActivityHeard].
  ({
    List<LiveActivityRepeater> repeaters,
    int totalCount,
    bool isCurrent,
  }) _buildLiveActivityRepeaters() => buildLiveActivityHeard(
        top: _topRepeatersOverlay.take(_surfaceTopHeardRows).toList(),
        topHeardIds: _topRepeatersOverlayHeardIds,
        rxSlot: _rxOverlaySlot,
        topAt: _topRepeatersOverlayUpdatedAt,
        rxAt: _liveActivityRxUpdatedAt,
        cycleStartedAt: _liveActivityCycleStartedAt,
        nameFor: _resolveRepeaterDisplayName,
      );

  String get _liveActivityModeTitle {
    if (_liveActivityManualSession) return 'Manual';
    return _autoMode.displayName;
  }

  String? get _targetRepeaterDisplayName {
    final id = _targetRepeaterId;
    if (id == null || id.isEmpty) return null;
    return _resolveRepeaterDisplayName(id) ?? id.toUpperCase();
  }

  String? _resolveRepeaterDisplayName(String rawId) {
    final displayId = rawId.toUpperCase();
    // Why the display hash is tried as well as the identity: see
    // resolveOverlayRow.
    final match = ExternalSurfaceGeoBuilder.resolveOverlayRow(
      displayId: displayId,
      identity: _overlayIdentityById[displayId],
      repeaters: _repeaters,
      hopBytes: _hopBytes,
    );
    if (match == null) return null;
    // The user's nickname wins over the server's name.
    final nickname = RepeaterNicknames.nicknameFor(match, _repeaterNicknames);
    if (nickname != null) return nickname;
    final name = match.name;
    return name == 'Unknown' ? null : name;
  }

  // ============================================
  // Initialization
  // ============================================

  Future<void> _initialize() async {
    debugLog('[INIT] AppStateProvider initialization starting...');
    final installationReady = _reloadInstallationStore();

    // Generate or load device ID
    _deviceId = const Uuid().v4();

    // Initialize services
    _apiService = ApiService(
      mappingCapable: () =>
          !kIsWeb &&
          _meshCoreConnection != null &&
          _meshCoreConnection!.mappingHold == null,
      installation: kIsWeb
          ? null
          : MappingAuthorization(() => grants,
              send: kReleaseMode ? null : signedMappingPost,
              transport: SignedTransport(
                  installation: InstallationAuthority(() => grants),
                  regional: ReadGrants(
                      platform: defaultTargetPlatform == TargetPlatform.iOS
                          ? AuthPlatform.ios
                          : AuthPlatform.android))),
    );
    _apiQueueService = ApiQueueService(apiService: _apiService);
    _apiQueueService.stopTerminalWriters = () async {
      try {
        await _rxLogger?.stopWardriving(trigger: 'stationary');
      } finally {
        await _stopAndSettlePings();
      }
    };

    // Initialize custom API forwarding service
    _customApiService = CustomApiService(prefsGetter: () => _preferences);
    _customApiService.onError = (message) {
      logError('Custom API: $message',
          severity: ErrorSeverity.warning, autoSwitch: false);
    };
    _customApiService.contactGetter = () {
      final pk = _devicePublicKey;
      return (pk != null && pk.length >= 8)
          ? pk.substring(0, 8).toUpperCase()
          : null;
    };
    _customApiService.iataGetter = () => zoneCode ?? _preferences.iataCode;
    _apiQueueService.customApiService = _customApiService;
    // Every queued item is stamped with the mode that produced it.
    _apiQueueService.autoModeGetter = () => wireAutoMode;
    _apiQueueService.radioConfigGetter = () => liveRadioConfig;
    _apiQueueService.scopesAllowedGetter =
        () => _apiService.scopeDiscoveryOffered;

    // MyMeshMapper portal account. Mobile only — the sign-in flow needs an
    // OS-registered URL scheme, which the web build cannot have.
    _portalAccountService = PortalAccountService(
      appLinks: kIsWeb ? null : AppLinks(),
    );
    _portalAccountService.deviceLabelProvider = _portalDeviceLabel;
    _portalAccountService.onAccountChanged = () {
      if (_portalAccount?.id != _portalAccountService.account?.id ||
          (_devicePublicKey != null &&
              _portalLinkedPubkeys.contains(_devicePublicKey!.toUpperCase()) !=
              _portalAccountService.linkedPubkeys.any(
                  (entry) => entry.pubkey.toUpperCase() == _devicePublicKey!.toUpperCase()))) {
        _forgetProfile();
      }
      _portalAccount = _portalAccountService.account;
      _portalCompanions = _portalAccountService.linkedPubkeys.toList();
      _portalLinkedPubkeys =
          _portalCompanions.map((entry) => entry.pubkey.toUpperCase()).toList();
      _portalOverview = _portalAccountService.overview;
      unawaited(_savePortalAccountState());
      // Account state is NOT map state: plain notify only (Critical Rule 9).
      notifyListeners();
    };
    _portalAccountService.onSignedOut = (reason) {
      debugLog('[ACCOUNT] Signed out ($reason) — clearing the cached identity');
      _forgetProfile();
      _portalAccount = null;
      _portalLinkedPubkeys = [];
      _portalCompanions = [];
      _portalOverview = null;
      // Declines and sign-unsupported are DEVICE preferences, not account
      // data: they deliberately survive a sign-out.
      unawaited(_savePortalAccountState());
      notifyListeners();
    };
    _portalAccountService.onSignInComplete = (success, errorCode) {
      debugLog('[ACCOUNT] Sign-in complete: success=$success, '
          'error=${errorCode ?? 'none'}');
      // A success clears any stale code, so a late toast can never contradict
      // a screen that already says "signed in".
      _portalSignInError = success ? null : (errorCode ?? 'unknown');
      notifyListeners();
    };

    _repeaterAdminApi = RepeaterAdminApi(
      client: http.Client(),
      sessionId: () => _apiService.sessionId,
      appVersion: () => _appVersion,
      radioConfig: () => liveRadioConfig,
      installation: _apiService.installation,
    );
    // The two stores share two interfaces, so an unannotated conditional
    // infers Object: name the type the branches are read as.
    _repeaterPasswordStore = kIsWeb
        ? InMemoryTokenStore()
        : SecureTokenStore() as RepeaterPasswordStore;

    // Set up session error callback for auto-disconnect
    _apiService.onSessionError = (reason, message, {subReason}) async {
      debugError('[APP] Session error from API: $reason'
          '${subReason != null ? ' ($subReason)' : ''} - $message');
      await handleSessionError(reason, message, subReason: subReason);
    };

    // The mode running at the moment of each batch post, heartbeat and
    // release, so the server can total mode time.
    _apiService.currentAutoMode = () => wireAutoMode;
    _apiService.radioFilterGetter = () => radioFilterQuery;

    // A new session id makes every wire tag already queued under the old one
    // undeliverable (auto-reconnect preserves the queue across re-auth). Drop
    // those pings honestly instead of uploading claims the server will skip
    // while reporting success.
    _apiService.onSessionIdChanged = (previousSessionId, newSessionId) async {
      await _onSessionReplaced();
    };

    _apiService.onSessionExpiredRecovery = _recoverExpiredLiveSession;
    _apiService.onMappingWithdrawn = () {
      if (ServerConfig.isAlpha && !_isDisposed) {
        _floodPermission.pause();
        _scope = null;
        _pingService?.refreshWardrivingPermission();
      }
      if (_isDisposed || !isConnected || offlineMode) return;
      if (_autoPingEnabled && _autoMode.needsFloodSlot && !isPendingDisable) {
        unawaited(toggleAutoPing(_autoMode));
      }
      logError(mappingHoldMessage,
          severity: ErrorSeverity.warning, autoSwitch: false);
    };
    _apiService.onTransmitChanged = () {
      if (ServerConfig.isAlpha && !_isDisposed) {
        _pingService?.refreshWardrivingPermission();
      }
      if (!_isDisposed) notifyListeners();
    };
    _apiService.onDriveStorageError = () {
      if (!_isDisposed) {
        logError('Unable to save drive data. Check storage before retrying.');
      }
    };

    // A keepalive that finds the session expired while nothing is running
    // lets it lapse instead of minting one that would never see a ping. The
    // next Start or manual ping re-mints it through its own session check.
    _apiService.isSessionIdle = () => sessionIsIdle(
          autoPingEnabled: _autoPingEnabled,
          autoPingStarting: _autoPingStarting,
          pendingDisable: isPendingDisable,
          pingSending: _isPingSending,
          pingInProgress: isPingInProgress,
          repeaterAdminOpen: _repeaterAdminSession != null,
          queuedItems: _apiQueueService.queueSize,
        );

    // A live /auth answer (a session recovery included) can withdraw scope
    // discovery while a lease is mid-exchange; the runner must stop before
    // its next write, not at the next sweep. Restoring it while Discovery or
    // Hybrid keeps running re-arms the periodic repeater refresh, the same
    // sequence a fresh mode start uses.
    if (ServerConfig.isAlpha) _apiService.onDiscoveries = _saveDiscoveries;
    _apiService.onScopeDiscoveryChanged = () => _scopeLifecycle.onGateChanged(
        _scopeGateInputs,
        passiveOrHybridRunning: _isPassiveOrHybridModeRunning,
        startRepeaterRefresh: _startScopeRepeaterRefreshForRunningMode);

    _apiService.onPathPolicyChanged = () {
      if (!ServerConfig.isAlpha || _isDisposed || !isConnected ||
          _userRequestedDisconnect || _isAutoReconnecting ||
          _isZoneTransferInProgress || _isSwitchingMode || _isConnecting ||
          _widthConnection == null || offlineMode) {
        return;
      }
      final generation = _apiService.driveGeneration;
      bool current() => isConnected && !offlineMode &&
          generation == _apiService.driveGeneration;
      _pingService?.refreshWardrivingPermission();
      unawaited(_configurePathHashMode(owns: current).then((_) {
        if (!_isDisposed && current()) _pingService?.refreshWardrivingPermission();
      }));
    };
    _apiService.onRegionalCarpeaters = (keys, error) {
      unawaited(_onRegionalCarpeaters(keys, error));
    };

    // Set up maintenance mode callback (for connected state)
    _apiService.onMaintenanceMode = (message, url) {
      debugLog('[MAINTENANCE] Callback triggered: $message');
      _handleMaintenanceModeConnected(message, url);
    };

    _offlineSessionService = kIsWeb
        ? OfflineSessionService()
        : OfflineSessionService.mobile(() => grants);
    _attachRecording();
    // The catalog is public. A report is signed by this installation and
    // keeps its operation ID across retries.
    _deviceModelService = kIsWeb
        ? DeviceModelService()
        : DeviceModelService(
            fetchCatalog: _apiService.fetchDeviceCatalog,
            reportSigned: (manufacturer, appVersion, firmwareVersion, op) =>
                _apiService.reportUnknownDevice(
                    manufacturer: manufacturer,
                    appVersion: appVersion,
                    firmwareVersion: firmwareVersion,
                    operationId: op));

    _initializeCountdownTimers();
    // Attached on every platform. Its first job is closing a finished manual
    // session, which is session bookkeeping rather than an iOS concern; without
    // it Android would open a manual session on the first tap and never close
    // it. Its second job, the sync, costs three early returns off iOS.
    _timerListenable.addListener(_handleLiveActivityTimerChange);
    _timerListenerAttached = true;
    if (_watchBridge.isSupportedPlatform) {
      _watchBridge.diagnostics.addListener(_handleWatchDiagnosticsChanged);
      _watchBridge.attachCommandHandler(
        _handleWatchCommand,
        onRefusal: _emitWatchFailure,
        // Availability can become true long after provider startup when a
        // watch is paired or its app is installed. Push the current state then
        // rather than waiting for an unrelated phone-side notification.
        onAvailabilityChanged: (available) {
          if (available) _scheduleWatchSync(immediate: true);
        },
      );
    }
    if (_appIntentBridge.isSupportedPlatform) {
      _appIntentBridge.attachCommandHandler(_handleSiriCommand);
    }

    // Initialize debug logging (enabled by default, respects user preference)
    await _initDebugLogs();

    // Initialize channel service with Public channel only (regional channels added after auth)
    await ChannelService.initializePublicChannel();
    debugLog('[APP] Channel service initialized (Public channel only)');

    // Initialize API queue with error/cleanup callbacks
    debugLog('[INIT] Initializing API queue service...');
    _apiQueueService.onPersistenceError = (errorMessage) {
      logError(errorMessage);
    };
    _apiQueueService.onStorageCleanup = (infoMessage) {
      logError(infoMessage); // Log cleanup events to error log so user is aware
    };
    await _loadProfileRequests();
    _apiService.privacyHold = () => profileUploadHeld(_apiService.driveRadio ?? _devicePublicKey);
    await _apiQueueService.init();
    debugLog('[INIT] API queue service initialized');
    _apiQueueService.onQueueUpdated = (size) {
      _queueSize = size;
      notifyListeners();

      // Update background service notification with queue size
      if (_autoPingEnabled) {
        final n = androidNotificationContent(
          listeningOnly: listeningOnly,
          mode: _autoMode,
          stats: _pingStats,
          queueSize: size,
        );
        BackgroundServiceManager.updateNotification(
          title: n.title,
          body: n.body,
          keepAwake: _keepServiceAwake,
        );
      }
    };

    _apiQueueService.onUploadSuccess = (uploadedCount, uploadedItems) {
      _pingStats = _pingStats.copyWith(
        successfulUploads: _pingStats.successfulUploads + uploadedCount,
      );
      debugLog(
          '[APP] Upload success: +$uploadedCount items (total: ${_pingStats.successfulUploads})');
      notifyListeners();

      _tileRefresh.upload(uploadedItems);
    };

    // Initialize offline session service
    await openSavedDrives();
    _offlineSessionService.onSessionsUpdated = (sessions) {
      notifyListeners();
    };

    // Load device models. Never allowed to abort the rest of startup: a throw
    // here (a corrupt cached catalog, a storage read that fails) used to skip
    // preferences, the regional CARpeaters, the repeater claims, the
    // remembered device and every listener set up below it, leaving the app
    // running on defaults with no sign of why.
    try {
      await _deviceModelService.loadModels();
    } catch (e) {
      debugError('[INIT] Device catalog load failed: $e');
    }

    // Load stored noise floor sessions
    await _loadNoiseFloorSessions();

    // Load remembered device (mobile only)
    await _loadRememberedDevice();

    // Load user preferences
    debugLog('[INIT] Loading preferences...');
    await _loadPreferences();
    unawaited(_refreshAlphaUpdate());
    // The saved last position comes straight after preferences: the map waits
    // for it before it is created, so it can open on the user's area (or a
    // world view) instead of a placeholder city.
    await _loadLastPosition();
    await _loadRegionalCarpeaters();
    await _loadRepeaterNicknames();
    await _loadRepeaterClaims();
    await _loadScopeDiscoveryState();
    await _loadLastRadioConfig();
    await _loadWatchPairingPreference();
    await _loadDeviceAntennaPreferences();
    await _loadDevicePowerOverrides();
    await _loadDeviceRealNames();
    await _loadPortalAccountState();
    // Account init is never allowed to abort the rest of startup — everything
    // after this point (GPS restore, BLE listeners, auto-connect) matters more
    // than the portal lane.
    try {
      await installationReady;
      await _portalAccountService.init();
    } catch (e) {
      debugWarn('[ACCOUNT] Init failed: ${e.runtimeType}');
    }

    // Load last connected device info (for bug reports)
    await _loadLastConnectedDevice();

    // Listen to Bluetooth adapter state changes (on/off)
    debugLog('[INIT] Setting up Bluetooth adapter state listener...');
    _adapterStateSubscription =
        _bluetoothService.adapterStateStream.listen((state) {
      final previousState = _bluetoothAdapterState;
      _bluetoothAdapterState = state;

      if (state != previousState) {
        debugLog('[BLE] Adapter state changed: $state');

        // If Bluetooth was turned off while connected, the BLE disconnect handler
        // will take care of session cleanup via connectionStream
        notifyListeners();
      }
    });

    // Listen to Bluetooth connection changes
    debugLog('[INIT] Setting up BLE connection listener...');
    await _connectionSubscription?.cancel();
    _connectionSubscription =
        _bluetoothService.connectionStream.listen((status) async {
      _connectionStatus = status;
      if (status == ConnectionStatus.disconnected) {
        // Check if this is an unexpected disconnect during active wardriving
        final wasConnected = _connectionStep == ConnectionStep.connected;
        final hasRemembered = _rememberedDevice != null;
        final isUnexpected = !_userRequestedDisconnect && !_isAutoReconnecting;

        if (_isInZoneGracePeriod) {
          // BLE disconnected during zone grace period — abandon grace, full cleanup
          debugLog(
              '[CONN] BLE disconnect during zone grace period — full cleanup');
          _cancelZoneGraceTimers();
          _isInZoneGracePeriod = false;
          _zoneGraceSecondsRemaining = 0;
          if (_autoPingWasEnabledBeforeGrace) {
            _playDisconnectAlert(DateTime.now());
          }
          _autoPingWasEnabledBeforeGrace = false;
          await _fullDisconnectCleanup();
        } else if (wasConnected && hasRemembered && isUnexpected && !kIsWeb) {
          debugLog(
              '[CONN] Unexpected BLE disconnect detected - starting auto-reconnect');
          await _startAutoReconnect();
        } else if (!_isAutoReconnecting) {
          // Normal disconnect (user-requested or no remembered device)
          await _fullDisconnectCleanup();
        } else {
          // Disconnected during a reconnect attempt - _attemptReconnect handles retry
          debugLog(
              '[CONN] BLE disconnect during reconnect attempt - will retry');
        }
      }
      notifyListeners();
    });

    // Listen to GPS changes
    debugLog('[INIT] Setting up GPS status listener...');
    await _gpsStatusSubscription?.cancel();
    _gpsStatusSubscription = _gpsService.statusStream.listen((status) {
      final previousStatus = _gpsStatus;
      _gpsStatus = status;
      _siriGpsStart.onGpsChanged();

      // Only log when status actually changes
      if (previousStatus != status) {
        debugLog('[GPS] Status changed: $previousStatus → $status');

        // Log when we transition to locked state (permission granted + GPS available)
        if (status == GpsStatus.locked) {
          debugLog(
              '[GPS] GPS lock acquired - zone check should trigger on first position');
        }
        // Log when permission is denied or GPS disabled
        if (status == GpsStatus.permissionDenied) {
          debugLog(
              '[GPS] Location permission denied - zone checks will be blocked');
        } else if (status == GpsStatus.disabled) {
          debugLog(
              '[GPS] Location services disabled - zone checks will be blocked');
        }
      }
      notifyListeners();
    });
    _gpsStatus = _gpsService.status; // Sync initial status
    debugLog('[INIT] Initial GPS status: $_gpsStatus');

    // Airborne latch flips. Offline Mode is the one path that could carry
    // in-flight rows to the server (the online queue is dropped by the session
    // end), so the offline recording pauses for as long as the latch is set;
    // the Connection screen's "Airborne" state refreshes on the same flip.
    _gpsService.onAirborneChanged = (airborne) {
      if (_isDisposed) return;
      _apiQueueService.setOfflineRecordingPaused(airborne);
      notifyListeners();
    };

    debugLog('[INIT] Setting up GPS position listener...');
    await _gpsPositionSubscription?.cancel();
    _gpsPositionSubscription =
        _gpsService.positionStream.listen((position) async {
      _currentPosition = position;
      if (_currentNoiseFloorSession?.activity != null) _recordDriveFix(position);
      // Do NOT bump mapRevision here. Position drives the camera/puck/coords
      // directly (MapWidget._onPositionNotify listener + a Selector on the
      // GPS-info overlay) — all real-time — WITHOUT rebuilding the map, which
      // would relayout the iOS platform view (~28ms) every GPS tick. A plain
      // notifyListeners() reaches those position watchers; the map's Selector
      // (keyed on mapRevision) stays cached.
      notifyListeners();

      // Smart Pinging: keep the tiles around the phone loaded. Throttled
      // inside the service (100 m), so this is cheap per tick.
      unawaited(
          _recentCoverage.onPosition(position.latitude, position.longitude));

      // Diagnostic: catch a stuck countdown timer (the intermittent ping-control
      // lockout) in the foreground. Throttled to 5s; logs only when stuck.
      _maybeLogStuckTimers();

      // Save last position for next app launch (already throttled to 30s)
      _saveLastPosition(position.latitude, position.longitude);

      // Airborne block: end the session and skip the rest of this tick so it
      // cannot fall into a zone check or an RX distance flush on the way out.
      if (await _checkAirborne()) return;

      // Smart Pinging: a deferred ping is released the moment the phone
      // reaches a square with no recent coverage, instead of waiting out the
      // rest of the interval. Cheap: it returns immediately when the bank is
      // empty, which is the ordinary case. Placed after the airborne return
      // so a flight can never release one.
      //
      // The release itself stops this countdown, through onAutoPingCancelled,
      // because the schedule it mirrored is gone. Clearing the skip reason is
      // still ours to do: stop() leaves it set, and every start overwrites it,
      // so a stale "Deferred" would otherwise survive into the next arming.
      if (_pingService?.maybeSendBankedPing(position) ?? false) {
        _autoPingTimer.skipReason = null;
        notifyListeners();
      }

      // Check zone on first GPS lock (when _inZone is null)
      // Skip zone checks when offline mode is enabled
      // A coarse fix is never sent: the server would only answer 403
      // gps_inaccurate, once per fix. Wait for the stream (or the 10 s
      // retry's fresh read) to bring a better one. A retry already armed for
      // another reason (network, server) owns the next attempt, so a fix does
      // not stack a second request on top of it.
      // Nor while the policy holds GPS off (a background launch, or a late
      // fix after a background stop): the zone check would send this fix to
      // the server with the app off screen and no radio. The start on resume
      // brings a fresh first lock.
      if (_gpsStoppedByPolicy) {
        // Held; see above.
      } else if (_inZone == null && !_preferences.offlineMode) {
        if (!GpsService.isAccurateForZoneCheck(position)) {
          _noteZoneCheckWaitingForGps(position);
        } else if (_isCheckingZone ||
            (_zoneCheckCountdownTimer != null &&
                _zoneCheckErrorReason != 'gps_inaccurate')) {
          // In flight or a retry is already scheduled; let that one answer.
        } else {
          debugLog('[GEOFENCE] First GPS lock, triggering zone check');
          await checkZoneStatus();
        }
        _firstGpsLockLogged = true;
      } else if (_inZone == null &&
          _preferences.offlineMode &&
          !_firstGpsLockLogged) {
        debugLog('[GEOFENCE] First GPS lock skipped: offline mode enabled');
        _firstGpsLockLogged = true;
      }

      // Check zone every 100m movement (while disconnected)
      // This allows users to know if they've entered/exited a zone while moving
      // Skip zone checks when offline mode is enabled
      // Not while airborne: at cruise every fix is 100 m from the last, and
      // this branch would ask the server about zones once a second for hours.
      // Not on a coarse fix either: a jumpy weak fix often lands 100 m away,
      // and its 403 used to replace a good result moments old.
      // Nor while a no-answer retry is counting down: driving in an outage
      // hit /status every 100 m and reset the backoff each time.
      if (!isConnected &&
          !_gpsStoppedByPolicy &&
          !_preferences.offlineMode &&
          !_gpsService.isAirborne &&
          GpsService.isAccurateForZoneCheck(position) &&
          !(_zoneCheckCountdownTimer != null &&
              _zoneCheckErrorReason == 'network') &&
          _shouldRecheckZone(position)) {
        // Throttle log to once per 30s to avoid spam while driving
        final now = DateTime.now();
        if (_lastZoneCheckLogTime == null ||
            now.difference(_lastZoneCheckLogTime!) >=
                const Duration(seconds: 30)) {
          if (_zoneCheckSuppressedCount > 0) {
            debugLog(
                '[GEOFENCE] Moved 100m+ while disconnected, rechecking zone (suppressed $_zoneCheckSuppressedCount similar in last 30s)');
          } else {
            debugLog(
                '[GEOFENCE] Moved 100m+ while disconnected, rechecking zone');
          }
          _lastZoneCheckLogTime = now;
          _zoneCheckSuppressedCount = 0;
        } else {
          _zoneCheckSuppressedCount++;
        }
        await checkZoneStatus();
      }

      // Check RX batch distance triggers when GPS position updates
      // This ensures batches flush when user moves 25m, even if no new packets arrive
      // GPS fires every 10m, but batches only flush at 25m threshold
      if (_rxLogger != null && _rxLogger!.isWardriving) {
        await _rxLogger!.checkDistanceTriggers(
          (lat: position.latitude, lon: position.longitude),
        );
      }
    });
    debugLog('[INIT] GPS position listener attached to stream');

    // Start GPS (may skip if permissions not yet granted - disclosure flow handles that)
    // A cold start that is not on screen yet, with no radio (a location-
    // triggered launch, say), must not start GPS. _syncGpsWithPolicy makes the
    // first, full start when the app comes on screen.
    if (!_gpsPolicyApplies || _gpsRunDecision == GpsRunDecision.run) {
      debugLog('[INIT] Starting GPS service...');
      await _gpsService.startWatching();
      debugLog('[INIT] GPS service started, status: ${_gpsService.status}');
    } else {
      _gpsStoppedByPolicy = true;
      _gpsInitialStartPending = true;
      debugLog('[GPS] Not started yet: waiting for the app to be on screen');
    }

    // Initialize audio service for sound notifications
    await _audioService.initialize();
    await _requestSoundNotificationPermission();

    debugLog('[INIT] AppStateProvider initialization complete');
    debugLog('[INIT] Final init state: gpsStatus=$_gpsStatus, '
        'inZone=$_inZone, isCheckingZone=$_isCheckingZone, hasPosition=${_currentPosition != null}, '
        'offlineMode=${_preferences.offlineMode}');
    if (kDebugMode && StoreCaptureConfig.active != null) {
      unawaited(_seedStoreCapture());
    }
    notifyListeners();
  }

  /// Restart GPS service after permission disclosure is accepted
  /// Called from MainScaffold after user grants location permission.
  ///
  /// [keepTracking] is for the return from the background, where the watcher
  /// was running a moment ago (see [GpsService.startWatching]).
  Future<void> restartGpsAfterPermission({bool keepTracking = false}) async {
    // Permission can already be granted before initialization attaches the
    // position listener. Initialization checks it again and starts the first
    // watcher immediately after subscribing. Starting here would lose the
    // first fix and cancel a native location request still in progress.
    if (_gpsPositionSubscription == null || _isDisposed) return;
    debugLog('[GPS] restartGpsAfterPermission() called');
    debugLog('[GPS] Pre-restart state: gpsStatus=$_gpsStatus, inZone=$_inZone, '
        'isCheckingZone=$_isCheckingZone, hasPosition=${_currentPosition != null}');

    // Not on screen and no radio (a background launch, say): hold the start.
    // _syncGpsWithPolicy makes the first, full start once the app is resumed.
    if (deferGpsStartAfterPermission(
      keepTracking: keepTracking,
      alreadyWatching: _gpsService.isWatching,
      policyApplies: _gpsPolicyApplies,
      decision: _gpsRunDecision,
    )) {
      _gpsStoppedByPolicy = true;
      _gpsInitialStartPending = true;
      debugLog('[GPS] Not started yet: waiting for the app to be on screen');
      return;
    }

    _gpsStoppedByPolicy = false;
    _gpsInitialStartPending = false;
    await _gpsService.startWatching(keepTracking: keepTracking);
    _gpsStatus = _gpsService.status; // Sync after restart

    debugLog('[GPS] GPS restarted, new status: $_gpsStatus');
    debugLog(
        '[GPS] Post-restart state: inZone=$_inZone, isCheckingZone=$_isCheckingZone, '
        'hasPosition=${_currentPosition != null}');

    // If we now have a position and zone hasn't been checked, trigger check
    if (_currentPosition != null &&
        _inZone == null &&
        !_preferences.offlineMode) {
      debugLog(
          '[GPS] Permission granted with existing position - triggering zone check');
      await checkZoneStatus();
    }
    // A permission just granted lets the session service start on this
    // notify, for a radio session already live.
    if (BackgroundServiceManager.followsConnection) {
      await _refreshSessionLocationGranted();
    }
    notifyListeners();
  }

  // ============================================
  // Bluetooth Scanning
  // ============================================

  /// Start scanning for MeshCore devices
  Future<void> startScan() async {
    debugLog('[SCAN] startScan() called');
    if (_isScanning) return;

    // Check permissions
    try {
      final hasPermission = await _bluetoothService.requestPermissions();
      debugLog('[SCAN] BLE permissions: $hasPermission');
      if (!hasPermission) {
        debugLog('[SCAN] Bluetooth permissions not granted');
        _connectionError = 'Bluetooth permissions not granted';
        notifyListeners();
        return;
      }
    } on BlePermissionDeniedException catch (e) {
      // Permissions are permanently denied - user must enable in Settings
      debugLog('[SCAN] BLE permission permanently denied: ${e.message}');
      _connectionError = e.message;
      notifyListeners();
      return;
    }

    // Check if Bluetooth is available
    final isAvailable = await _bluetoothService.isAvailable();
    debugLog('[SCAN] BLE available: $isAvailable');
    if (!isAvailable) {
      debugLog('[SCAN] Bluetooth not available on this device');
      _connectionError = 'Bluetooth not available';
      notifyListeners();
      return;
    }

    // Check if Bluetooth is enabled (with retry for iOS permission race condition)
    // After granting Bluetooth permission on iOS, there's a brief delay before
    // the adapter state updates. Retry a few times to handle this.
    bool isEnabled = await _bluetoothService.isEnabled();
    debugLog('[SCAN] BLE enabled: $isEnabled');
    if (!isEnabled) {
      debugLog('[SCAN] Bluetooth not enabled, retrying...');
      for (int i = 0; i < 3 && !isEnabled; i++) {
        await Future.delayed(const Duration(milliseconds: 500));
        isEnabled = await _bluetoothService.isEnabled();
        debugLog('[SCAN] Retry ${i + 1}: isEnabled=$isEnabled');
      }
    }
    if (!isEnabled) {
      debugLog('[SCAN] Bluetooth still disabled after retries');
      _connectionError =
          'Bluetooth is disabled. Please enable Bluetooth and try again.';
      notifyListeners();
      return;
    }

    _isScanning = true;
    _discoveredDevices = [];
    _connectionError = null;
    // A failed connect leaves the step at error, and the bottom Scan button
    // only enables at disconnected, so clearing the error alone left it grey
    // until the app was restarted.
    if (_connectionStep == ConnectionStep.error) {
      debugLog('[SCAN] Clearing failed connect state (error -> disconnected)');
      _connectionStep = ConnectionStep.disconnected;
    }
    _authErrorReason = null;
    _isNetworkError = false;
    notifyListeners();

    // Listen for discovered devices using subscription so stopScan() can cancel
    DiscoveredDevice? selectedDevice;
    final completer = Completer<void>();
    _activeScanSubscription = _bluetoothService
        .scanForDevices(
      timeout: const Duration(seconds: 15),
    )
        .listen(
      (device) {
        if (!_discoveredDevices.any((d) => d.id == device.id)) {
          // Prefer remembered device name (from SelfInfo) over BLE cache
          var enrichedDevice = device;
          if (_rememberedDevice != null &&
              device.id == _rememberedDevice!.id &&
              device.name != _rememberedDevice!.name) {
            enrichedDevice = DiscoveredDevice(
              id: device.id,
              name: _rememberedDevice!.name,
              rssi: device.rssi,
            );
            debugLog(
                '[SCAN] Using remembered name "${_rememberedDevice!.name}" instead of BLE name "${device.name}"');
          }
          _discoveredDevices.add(enrichedDevice);
          selectedDevice = enrichedDevice;
          // Once per new device, so "my companion is not listed" reports
          // show what the scan actually saw.
          debugLog('[SCAN] Found "${enrichedDevice.name}" '
              'id=${enrichedDevice.id} rssi=${enrichedDevice.rssi}');
          notifyListeners();
        }
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete();
      },
      onError: (e) {
        debugError('[SCAN] Scan error: $e');
        if (!completer.isCompleted) completer.complete();
      },
    );
    await completer.future;
    _activeScanSubscription = null;

    if (_isScanning) _logScanSummary('ended');
    _isScanning = false;
    notifyListeners();

    // On web platform, the Chrome BLE picker already handles device selection,
    // so auto-connect immediately after the picker returns (no second click needed)
    final webDevice = selectedDevice;
    if (kIsWeb && webDevice != null) {
      debugLog('[APP] Web platform: auto-connecting to selected device');
      await connectToDevice(webDevice);
    }
  }

  /// Stop scanning for devices
  Future<void> stopScan() async {
    await _activeScanSubscription?.cancel();
    _activeScanSubscription = null;
    await _bluetoothService.stopScan();
    if (_isScanning) _logScanSummary('stopped');
    _isScanning = false;
    notifyListeners();
  }

  void _logScanSummary(String how) {
    final n = _discoveredDevices.length;
    debugLog('[SCAN] Scan $how: $n device${n == 1 ? '' : 's'} found');
  }

  // ============================================
  // Connection
  // ============================================

  /// Derive the reported power from the radio that is connecting, before /auth
  /// is told about it.
  ///
  /// _postConnectionSetup does this too, but it runs after
  /// MeshCoreConnection.connect() returns, and /auth is Step 6 *inside* that
  /// call. So on the first connect with a different radio the session opened
  /// carrying the previous radio's wattage, alongside the new radio's model
  /// string. It looked fixed on the next connect only because the preference
  /// had been corrected by then (#426).
  ///
  /// Precedence matches _postConnectionSetup: the model's rating, then the
  /// user's saved override for this radio. With neither, the power is not
  /// configured, and saying so is what makes the app ask instead of quietly
  /// reporting whatever the last radio used.
  void _applyConnectingDevicePower(String? deviceName) {
    final model = _meshCoreConnection?.deviceModel;
    final overrideKey = deviceName;
    final saved =
        overrideKey == null ? null : _devicePowerOverrides[overrideKey];
    final resolved = resolveReportingPower(model: model, savedOverride: saved);
    _preferences = preferencesForConnectingDevice(
      preferences: _preferences,
      model: model,
      deviceName: overrideKey,
      savedOverrides: _devicePowerOverrides,
    );

    if (resolved.configured) {
      debugLog('[MODEL] Reporting saved override for "$overrideKey": '
          '${_preferences.powerDbm} dBm');
    } else if (resolved.autoSet) {
      debugLog(
          '[MODEL] Reporting ${_preferences.powerDbm} dBm for the matched device at auth');
    } else {
      // Unrecognized radio with nothing saved. Carrying the previous device's
      // flags here would both report its wattage and suppress the prompt that
      // asks the user to set one.
      debugWarn('[MODEL] Unrecognized radio and no saved power, asking the '
          'user rather than reusing the last one');
    }
    notifyListeners();
  }

  /// Creates the two-stage auth callback for MeshCoreConnection Step 6.
  /// Shared by all transport types (BLE, TCP, USB Serial).
  @visibleForTesting
  Future<Map<String, dynamic>?> Function() createAuthCallback() {
    // Made right after the attempt installs its connection, so these name
    // the attempt this callback serves.
    final generation = _connectGeneration;
    final serverRevision = ServerConfig.revision.value;
    final connection = _meshCoreConnection;
    final attempt = _verificationAttempt;
    bool sameAttempt() =>
        !_isDisposed &&
        attempt == _verificationAttempt &&
        _serverOperations.connectionCurrent(serverRevision) &&
        !authCallbackSuperseded(
          createdAtGeneration: generation,
          currentGeneration: _connectGeneration,
          sameConnection: identical(_meshCoreConnection, connection),
        );
    bool superseded() => !sameAttempt() || !_hasUploadAccess;
    Map<String, dynamic> supersededResult(String where) {
      debugLog('[AUTH] Connect attempt superseded $where, not calling the '
          'API');
      return {
        'success': false,
        'reason': 'superseded',
        'message': 'Connection attempt superseded',
      };
    }

    return () async {
      if (superseded()) return supersededResult('before auth');
      final publicKey = _meshCoreConnection!.devicePublicKey;
      if (publicKey == null) {
        debugError('[APP] Cannot request auth: no public key');
        return {
          'success': false,
          'reason': 'no_public_key',
          'message': 'Device public key not available'
        };
      }

      if (!await _allowProfileUpload(publicKey)) {
        if (superseded()) return supersededResult('during profile verification');
        connection?.onRequestAuth = null;
        _setOfflineModeSimple(true);
        logError('Recording locally. Check Profile Visibility in Account & Access before uploading.',
            severity: ErrorSeverity.warning, autoSwitch: false);
        return {'success': false, 'reason': 'record_offline'};
      }
      if (superseded()) return supersededResult('after profile verification');
      final deviceName = connection?.selfInfo?.name ??
          connectedDeviceName?.replaceFirst('MeshCore-', '');
      if (deviceName == null || deviceName.isEmpty) {
        debugError('[APP] Cannot request auth: could not retrieve device name');
        return {
          'success': false,
          'reason': 'no_device_name',
          'message': 'Could not retrieve device name'
        };
      }

      // The radio is identified by now, so report ITS power, not whatever the
      // last one left in preferences (#426).
      _applyConnectingDevicePower(deviceName);

      // The server refuses a fix coarser than 50 m, so send the best one
      // there is: the current fix, a good one from the last 60 s, or a short
      // bounded wait for one. With none, the current fix goes as before.
      final authFix = await _pickAuthFix();
      if (superseded()) return supersededResult('while preparing auth');

      // Stage 1: Try existing public_key authentication
      debugLog(
          '[APP] Stage 1: Attempting auth with public_key: ${publicKey.substring(0, 16)}...');

      final radioConfig = liveRadioConfig;
      if (_isAutoReconnecting &&
          _sessionRadioConfig != null &&
          radioConfig != _sessionRadioConfig) {
        debugLog(
            '[APP] Radio configuration changed across reconnect: $_sessionRadioConfig -> ${radioConfig ?? 'none'}');
        logError(
            'Your radio\'s settings changed. MeshMapper is now using the new settings.',
            severity: ErrorSeverity.warning,
            autoSwitch: false);
      }
      _sessionRadioConfig = radioConfig;

      final result = await _admit(
        () => _apiService.requestAuth(
          reason: 'connect',
          requestFlood: _requestFlood,
          floodScope: _personalScope,
          // An answer that lands after an abandon must not install a session
          // the disconnected app would then think it holds.
          shouldStoreSession: () => !superseded(),
          publicKey: publicKey,
          who: deviceName,
          appVersion: _appVersion,
          power: _preferences.powerLevel,
          iataCode: zoneCode ?? _preferences.iataCode,
          model: _meshCoreConnection!.deviceModel?.manufacturer ??
              _meshCoreConnection!.deviceInfo?.manufacturer ??
              'Unknown',
          radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
          lat: authFix?.latitude,
          lon: authFix?.longitude,
          accuracyMeters: authFix?.accuracy,
        ),
        current: sameAttempt,
        action: VerificationAction.connect,
        interactive: !_isAutoReconnecting,
      );
      if (result?['reason'] == 'network_error' ||
          result?['reason'] == 'upload_paused' ||
          result?['reason'] == 'record_offline') {
        return result;
      }
      if (superseded()) return supersededResult('during auth');

      if (result != null && result['maintenance'] == true) {
        _maintenanceMode = true;
        _maintenanceMessage = result['maintenance_message'] as String?;
        _maintenanceUrl = result['maintenance_url'] as String?;
        debugLog(
            '[MAINTENANCE] Auth returned maintenance: $_maintenanceMessage');
        _startMaintenancePolling();
        notifyListeners();
        return {
          'success': false,
          'reason': 'maintenance',
          'message': _maintenanceMessage ?? 'Service is under maintenance',
        };
      }

      if (result != null && result['success'] == true) {
        debugLog('[APP] Stage 1 succeeded: authenticated via public_key');
        if (result['type'] != null) {
          _authType = result['type'] as String;
          debugLog('[APP] Auth type: $_authType');
          notifyListeners();
        }
        _syncZoneCapacityFromAuth(result);
        return result;
      }

      if (result == null) {
        debugError('[APP] API unreachable - network error');
        return {
          'success': false,
          'reason': 'network_error',
          'message': serverUnreachable,
        };
      }

      final stage1Reason = result['reason'] as String?;
      debugLog('[APP] Stage 1 declined: $stage1Reason');
      // Only a missing radio needs a signed contact. Preserve other denials.
      if (stage1Reason != 'unknown_device') return result;

      debugLog('[APP] Stage 2: Attempting registration via contact_uri...');

      String? contactUri;
      try {
        debugLog('[APP] Requesting signed contact URI from device...');
        contactUri = await _meshCoreConnection!.exportContact();
        debugLog('[APP] Received registration contact');
      } catch (e) {
        debugError('[APP] Failed to get contact URI from device: $e');
        return {
          'success': false,
          'reason': 'registration_failed',
          'message': radioExportFailed
        };
      }

      if (superseded()) return supersededResult('before registration');
      final registerResult = await _admit(
        () => _apiService.requestAuth(
          reason: 'register',
          requestFlood: _requestFlood,
          floodScope: _personalScope,
          publicKey: publicKey,
          shouldStoreSession: () => !superseded(),
          contactUri: contactUri,
          who: deviceName,
          appVersion: _appVersion,
          power: _preferences.powerLevel,
          iataCode: zoneCode ?? _preferences.iataCode,
          model: _meshCoreConnection!.deviceModel?.manufacturer ??
              _meshCoreConnection!.deviceInfo?.manufacturer ??
              'Unknown',
          radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
          lat: authFix?.latitude,
          lon: authFix?.longitude,
          accuracyMeters: authFix?.accuracy,
        ),
        current: sameAttempt,
        action: VerificationAction.connect,
        interactive: !_isAutoReconnecting,
      );
      if (registerResult?['reason'] == 'network_error' ||
          registerResult?['reason'] == 'upload_paused' ||
          registerResult?['reason'] == 'record_offline') {
        return registerResult;
      }
      if (superseded()) return supersededResult('during registration');

      if (registerResult == null) {
        debugError('[APP] Stage 2 failed: network error (API unreachable)');
        return {
          'success': false,
          'reason': 'network_error',
          'message': serverUnreachable,
        };
      }

      if (registerResult['success'] != true) {
        final serverReason =
            registerResult['reason'] as String? ?? 'registration_failed';
        final serverMessage = registerResult['message'] as String?;
        debugError(
            '[APP] Stage 2 failed: $serverReason - ${serverMessage ?? 'no message'}');

        // Diagnose stale ADVERT timestamp: the firmware refuses to set the
        // clock backwards (ERR code 6), so if the device's RTC is stuck in
        // the future the signed ADVERT will always be rejected by the server.
        // Query the device clock and surface an actionable error.
        if (serverMessage != null &&
            serverMessage.contains('Timestamp') &&
            _meshCoreConnection != null) {
          try {
            final deviceTime = await _meshCoreConnection!.getDeviceTime();
            final appTime = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            final drift = deviceTime - appTime;
            debugError(
                '[APP] Device clock: $deviceTime, app clock: $appTime, drift: ${drift}s');
            if (drift > 3600) {
              final deviceDate = DateTime.fromMillisecondsSinceEpoch(
                  deviceTime * 1000,
                  isUtc: true);
              return {
                'success': false,
                'reason': 'clock_error',
                'message':
                    'Device clock is set to ${deviceDate.toIso8601String().substring(0, 10)}. '
                        'Power-cycle your device to reset it.',
              };
            }
          } catch (e) {
            debugWarn('[APP] Could not query device time: $e');
          }
        }

        return {
          'success': false,
          'reason': serverReason,
          'message': serverMessage ?? 'Registration rejected by server',
        };
      }

      debugLog('[APP] Stage 2 succeeded: registered and authenticated');
      if (registerResult['type'] != null) {
        _authType = registerResult['type'] as String;
        debugLog('[APP] Auth type: $_authType');
        notifyListeners();
      }
      _syncZoneCapacityFromAuth(registerResult);
      return registerResult;
    };
  }

  /// Handle connection errors — shared by all transport connection methods.
  Future<void> _handleConnectionError(Object e) async {
    debugError('[APP] Connection failed: $e');

    try {
      if (_meshCoreConnection != null) {
        await _meshCoreConnection!.disconnect();
      }
    } catch (disconnectError) {
      debugError('[APP] Cleanup disconnect failed: $disconnectError');
    }

    final errorStr = e.toString();
    if (errorStr.contains('AUTH_FAILED:')) {
      _authErrorReason = 'unknown';
      final parts = errorStr.split('AUTH_FAILED:');
      if (parts.length > 1) {
        final errorParts = parts[1].split(':');
        final reason = errorParts.isNotEmpty ? errorParts[0] : 'unknown';
        final serverMessage =
            errorParts.length > 1 ? errorParts.sublist(1).join(':') : null;
        _authErrorReason = reason;
        _isNetworkError = reason == 'network_error';
        _connectionError = _getErrorMessage(reason, serverMessage);
        if (reason == 'outofdate') {
          _appUpdateRequirement = await _buildAppUpdateRequirement(
              _connectionError!, serverMessage);
        }
      } else {
        _connectionError = 'Authentication failed';
      }
    } else {
      _authErrorReason = null;
      _isNetworkError = false;
      if (e is IosPairingFailure) {
        _connectionError = e.message;
      } else if (errorStr.contains('timeout') ||
          errorStr.contains('Timeout') ||
          errorStr.contains('timed out')) {
        _connectionError = 'Connection timed out';
      } else {
        _connectionError = errorStr.replaceFirst('Exception: ', '');
      }
    }
    _isConnecting = false;
    _connectionStep = ConnectionStep.error;
    notifyListeners();
    // The failed connect ends the session, unless a reconnect or a connect
    // re-run carries it on. A disconnect cleanup still running (the failed
    // link's own, usually) stops the service at its end instead, after its
    // session release: a stop landing in the middle of that release can let
    // the backgrounded process freeze before it is sent.
    if (BackgroundServiceManager.followsConnection &&
        !_isAutoReconnecting &&
        !_connectRerunPending &&
        _disconnectCleanupDepth == 0) {
      unawaited(BackgroundServiceManager.stopService());
    }
  }

  StoreLink? get alphaUpdate => _alphaUpdates.optional;

  Future<void> _refreshAlphaUpdate() async {
    if (!ServerConfig.isAlpha || _isDisposed || offlineMode) return;
    if (await _alphaUpdates.refresh(_appVersion) && !_isDisposed) {
      notifyListeners();
    }
  }

  /// Alpha distribution is independent of the installer and store receipts.
  Future<AppUpdateRequirement> _buildAppUpdateRequirement(
      String errorMessage, String? serverMessage) async {
    final required = parseRequiredAppVersion(serverMessage);
    if (ServerConfig.isAlpha) {
      final hadOffer = alphaUpdate != null;
      final link = _alphaUpdates.afterRefusal(_appVersion, required);
      if (hadOffer && !_isDisposed) notifyListeners();
      return AppUpdateRequirement(
        errorMessage: errorMessage,
        versionLine: appUpdateVersionLine(_appVersion, required),
        link: await link,
      );
    }
    // Prefer the current distributor over a missing or stale iOS receipt.
    String? installerStore;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      installerStore = switch (await const NativeKeys().appleDistribution()) {
        'testflight' => 'com.apple.testflight',
        'app_store' => 'com.apple',
        _ => null,
      };
    }
    try {
      installerStore ??=
          await installerStoreReader().timeout(const Duration(seconds: 2));
    } catch (e) {
      debugWarn('[APP] Could not read installer store: $e');
    }
    final link = StoreLinks.resolve(defaultTargetPlatform, installerStore,
        isBetaBuild: AppConstants.isDevelopmentBuild);
    debugLog('[APP] App out of date: have $_appVersion, server needs '
        '${required ?? 'unknown'}, installer ${installerStore ?? 'unknown'}, '
        'update via ${link.uri}');
    return AppUpdateRequirement(
      errorMessage: errorMessage,
      versionLine: appUpdateVersionLine(_appVersion, required),
      link: link,
    );
  }

  /// Set up disconnect listener for non-BLE transports (TCP, USB Serial).
  void _setupTransportDisconnectListener(CompanionTransport transport) {
    _transportConnectionSubscription?.cancel();
    _transportConnectionSubscription =
        transport.connectionStream.listen((status) async {
      if (status == ConnectionStatus.disconnected) {
        final wasConnected = _connectionStep == ConnectionStep.connected;
        final hasRemembered = _rememberedDevice != null;
        final isUnexpected = !_userRequestedDisconnect && !_isAutoReconnecting;
        final canAutoReconnect = hasRemembered &&
            !kIsWeb &&
            _rememberedDevice!.transportType != TransportType.usbSerial;
        if (wasConnected && isUnexpected && canAutoReconnect) {
          debugLog(
              '[CONN] Unexpected transport disconnect - starting auto-reconnect');
          await _startAutoReconnect();
        } else if (!_isAutoReconnecting) {
          await _fullDisconnectCleanup();
        }
        notifyListeners();
      }
    });
  }

  /// Cancel a BLE connect that is still waiting on the radio.
  ///
  /// Only the transport stage can be cancelled: past it the handshake is
  /// talking to the radio and has its own cleanup. The in-flight
  /// connectToDevice is invalidated through [_connectGeneration], so its
  /// failure is ignored and no error card is shown.
  Future<void> cancelConnect() async {
    if (!canCancelConnect || _isCancellingConnect) {
      debugLog('[CONN] Cancel ignored: connect is not at a cancellable stage '
          '(step=$_connectionStep, transport=$_bleTransportConnecting, '
          'cancelling=$_isCancellingConnect)');
      return;
    }
    debugLog('[CONN] User cancelled the connect');
    _isCancellingConnect = true;
    _connectGeneration++;
    _bleTransportConnecting = false;
    notifyListeners();
    try {
      await _bluetoothService.cancelConnect();
    } catch (e) {
      debugWarn('[CONN] Cancelling the BLE connect failed: $e');
    } finally {
      _isCancellingConnect = false;
      _isConnecting = false;
      _connectionStep = ConnectionStep.disconnected;
      _connectionError = null;
      _authErrorReason = null;
      _isNetworkError = false;
      notifyListeners();
      // The cancelled attempt is abandoned without a cleanup of its own, so
      // the session ends here.
      if (BackgroundServiceManager.followsConnection) {
        unawaited(BackgroundServiceManager.stopService());
      }
    }
  }

  /// Connect to a discovered device
  Future<void> connectToDevice(DiscoveredDevice device) async {
    final serverRevision = ServerConfig.revision.value;
    final generation = _connectGeneration;
    final attempt = _verificationAttempt;
    if (!_serverOperations.connectionCurrent(serverRevision)) return;
    if (_isConnecting || _verifying) {
      debugLog('[APP] Connection already in progress, ignoring duplicate tap');
      return;
    }
    if (_refuseConnectIfAirborne()) return;
    if (await _refuseConnectIfImprecise('BLE', serverRevision)) return;
    if (_isDisposed ||
        _isConnecting ||
        generation != _connectGeneration ||
        attempt != _verificationAttempt ||
        !_serverOperations.beginConnection(serverRevision)) {
      return;
    }
    try {
      if (!await authorizeConnection(serverRevision) ||
          _isDisposed ||
          _isConnecting ||
          generation != _connectGeneration ||
          !_serverOperations.connectionCurrent(serverRevision) ||
          (!offlineMode && !_hasUploadAccess)) {
        return;
      }
      await _connectBle(device, serverRevision);
    } finally {
      _serverOperations.finishConnection();
    }
  }

  Future<void> _connectBle(DiscoveredDevice device, int serverRevision) async {
    _isConnecting = true;
    final myGeneration = ++_connectGeneration;
    // Read now, so the notify below can start the session service with no
    // await between the tap's state change and the start.
    if (BackgroundServiceManager.followsConnection) {
      await _refreshSessionLocationGranted();
    }
    _connectionStep = ConnectionStep.transportConnecting;
    _connectionError = null;
    _authErrorReason = null;
    _isNetworkError = false;
    notifyListeners();

    // #500: a handshake that dies right after the transport connects gets one
    // automatic re-run of the whole workflow, the same thing the manual re-tap
    // that users report always works would do.
    var workflowRerunUsed = false;
    while (true) {
      DateTime? transportConnectedAt;
      try {
        // Clean up any previous connection first
        if (_meshCoreConnection != null) {
          debugLog('[APP] Disposing previous MeshCoreConnection');
          _meshCoreConnection!.dispose();
          _meshCoreConnection = null;
        }

        // ALWAYS START FRESH - clear any stale pings before connecting
        await _apiQueueService.clearBeforeConnect();

        debugLog('[APP] Connecting BLE transport to ${device.id}');
        // During auto-reconnect the internal retry loop is capped to one
        // attempt: the reconnect ladder retries on its own, and a 3x15s
        // internal loop would eat the whole 30s reconnect budget in one call.
        _bleTransportConnecting = true;
        notifyListeners(); // shows the Cancel button
        try {
          await _bluetoothService.connect(device.id,
              maxAttempts: _isAutoReconnecting ? 1 : null);
        } finally {
          if (myGeneration == _connectGeneration) {
            _bleTransportConnecting = false;
            notifyListeners(); // hides it
          }
        }
        if (myGeneration != _connectGeneration) {
          // Cancelled (or superseded) just as the link opened. The canceller
          // closes the link; this attempt must not build on it.
          debugLog('[CONN] Transport connected after the attempt was '
              'cancelled, abandoning it');
          return;
        }
        transportConnectedAt = DateTime.now();
        _activeTransport = _bluetoothService;
        debugLog('[APP] Creating new MeshCoreConnection');
        _meshCoreConnection = MeshCoreConnection(transport: _bluetoothService);
        _wireScopeRadioBusy(_meshCoreConnection!);
        _wireScopeCannotAskNonContacts(_meshCoreConnection!);

        if (!_preferences.offlineMode) {
          _meshCoreConnection!.onRequestAuth = createAuthCallback();
        } else {
          _meshCoreConnection!.onRequestAuth = null;
          debugLog('[APP] Offline mode: skipping API auth');
        }

        // Listen for step changes
        _meshCoreConnection!.stepStream.listen((step) {
          // A superseded attempt (an abandoned reconnect) must not move the
          // step a newer connection or the abandon's cleanup now owns.
          if (myGeneration != _connectGeneration) return;
          if (!acceptConnectionStep(step)) return;
          if (step == ConnectionStep.connected) {
            // Update device info
            _manufacturerString = _meshCoreConnection!.deviceInfo?.manufacturer;
            _firmwareVersionString =
                _meshCoreConnection!.deviceInfo?.firmwareVersionString;
            _deviceModel = _meshCoreConnection!.deviceModel;
            _devicePublicKey = _meshCoreConnection!.devicePublicKey;
            debugLog(
                '[APP] Device public key stored: ${_devicePublicKey?.substring(0, 16) ?? 'null'}...');

            // Persist device info for bug reports when disconnected
            var lastDeviceName = (_meshCoreConnection!.selfInfo?.name ?? connectedDeviceName);
            if (lastDeviceName != null) {
              lastDeviceName = lastDeviceName.replaceFirst('MeshCore-', '');
            }
            if (lastDeviceName != null &&
                lastDeviceName.isNotEmpty &&
                _devicePublicKey != null) {
              _saveLastConnectedDevice(lastDeviceName, _devicePublicKey!);
            }

            // In offline mode, fetch signed contact URI for later registration during upload
            if (_preferences.offlineMode && _meshCoreConnection != null) {
              _meshCoreConnection!.exportContact().then((uri) {
                _offlineContactUri = uri;
                debugLog('[OFFLINE] Stored contact URI for offline session');
              }).catchError((e) {
                debugWarn('[OFFLINE] Failed to get contact URI: $e');
              });
            }
          }
          notifyListeners();
        });

        // Listen for noise floor updates — only rebuild UI when value changes
        _noiseFloorSubscription =
            _meshCoreConnection!.noiseFloorStream.listen((noiseFloor) {
          _recordNoiseFloorSample(noiseFloor);
          if (noiseFloor != _currentNoiseFloor) {
            _currentNoiseFloor = noiseFloor;
            notifyListeners();
          }
        });

        // Listen for battery updates — only rebuild UI when value changes
        _batterySubscription =
            _meshCoreConnection!.batteryStream.listen((batteryPercent) {
          if (batteryPercent != _currentBatteryPercent) {
            _currentBatteryPercent = batteryPercent;
            notifyListeners();
          }
        });

        // Execute connection workflow (transport already connected above)
        final connectionResult = await _deviceModelService.runConnection(
          _meshCoreConnection!.connect,
        );
        if (myGeneration != _connectGeneration) {
          // Abandoned while the workflow ran. The abandon closed the link and
          // its cleanup owns the state; a newer connect may own the transport.
          debugLog('[CONN] Connection workflow finished after the attempt '
              'was superseded, abandoning it');
          return;
        }

        _checkConnectionAccess();
        await _postConnectionSetup(connectionResult, device);
        if (myGeneration != _connectGeneration) return;
        _checkConnectionAccess();
        _isConnecting = false;
        return;
      } catch (e) {
        if (myGeneration != _connectGeneration) {
          // A newer connection attempt owns the transport and the shared
          // provider state; this stale attempt must not touch either.
          debugLog('[CONN] Superseded connection attempt failed, ignoring: $e');
          return;
        }
        // connectToDevice handles the error here. Tell the owning reconnect
        // before cleanup can yield to a newer attempt.
        if (e is IosPairingFailure && e.needsUser) {
          _reconnectConnectInFlight?.needsPairing = true;
        }
        final sinceTransportConnect = transportConnectedAt == null
            ? null
            : DateTime.now().difference(transportConnectedAt);
        if (!shouldRerunConnectionWorkflow(
          transportConnected: transportConnectedAt != null,
          sinceTransportConnect: sinceTransportConnect,
          errorString: e.toString(),
          isAutoReconnecting: _isAutoReconnecting,
          userRequestedDisconnect: _userRequestedDisconnect,
          alreadyRerun: workflowRerunUsed,
        )) {
          await _handleConnectionError(e);
          return;
        }
        workflowRerunUsed = true;
        debugLog(
            '[CONN] Handshake died ${sinceTransportConnect!.inSeconds}s after transport connect, re-running connection workflow once: $e');
        // Set before the failure's cleanup can flip the step to disconnected,
        // so the session reads as live (GPS, the session service) until the
        // re-run takes over or is abandoned. Every exit below clears it.
        _connectRerunPending = true;
        // The failed run's transport disconnect emits a 'disconnected' event
        // whose listener starts _fullDisconnectCleanup. That event was queued
        // before this timer, and microtasks drain before timers fire, so after
        // the delay the tracked future (if any) is the cleanup for THIS
        // failure. Waiting it out means the cleanup cannot tear down the
        // re-run's fresh connection.
        try {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final cleanupInFlight = _fullCleanupInFlight;
          if (cleanupInFlight != null) {
            await cleanupInFlight;
          }
        } catch (cleanupError) {
          // The cleanup's error would otherwise leave this method with the
          // flag still set, and the session would read as live for good: no
          // later disconnect could stop GPS or the session service.
          _connectRerunPending = false;
          debugWarn('[CONN] Disconnect cleanup failed, abandoning the '
              'workflow re-run: $cleanupError');
          // A newer attempt owns the shared state; the check below hands
          // over to it without touching that state.
          if (myGeneration == _connectGeneration &&
              _serverOperations.connectionCurrent(serverRevision)) {
            await _handleConnectionError(e);
            return;
          }
        }
        if (myGeneration != _connectGeneration ||
            !_serverOperations.connectionCurrent(serverRevision)) {
          debugLog('[CONN] Skipping superseded workflow re-run');
          _connectRerunPending = false;
          // The newer attempt may already have failed, and its stop was held
          // back while this re-run was pending. One still connecting owns
          // the service.
          if (BackgroundServiceManager.followsConnection &&
              !_sessionActive &&
              !_isConnecting) {
            unawaited(BackgroundServiceManager.stopService());
          }
          return;
        }
        if (_isConnecting) {
          // No disconnect-event cleanup ran for this failure: the transport is
          // still up (e.g. _postConnectionSetup threw on a live link), so
          // there is nothing safe to re-run on top of. Hand the error to the
          // normal failure path instead of swallowing it.
          _connectRerunPending = false;
          await _handleConnectionError(e);
          return;
        }
        _isConnecting = true;
        _connectionStep = ConnectionStep.transportConnecting;
        _connectRerunPending = false;
        _connectionError = null;
        // The disconnect cleanup cleared the BLE scan cache; restore the
        // device name for the re-run.
        _bluetoothService.cacheDeviceInfo(device);
        notifyListeners();
      }
    }
  }

  /// Set the selected transport type for the connection screen.
  void setSelectedTransport(TransportType type) {
    _selectedTransport = type;
    notifyListeners();
  }

  /// Connect to a MeshCore device via TCP.
  Future<void> connectViaTcp(String host, int port) async {
    final serverRevision = ServerConfig.revision.value;
    final generation = _connectGeneration;
    final attempt = _verificationAttempt;
    if (!_serverOperations.connectionCurrent(serverRevision)) return;
    if (_isConnecting || _verifying) {
      debugLog('[APP] Connection already in progress, ignoring duplicate tap');
      return;
    }
    if (_refuseConnectIfAirborne()) return;
    if (await _refuseConnectIfImprecise('TCP', serverRevision)) return;
    if (_isDisposed ||
        _isConnecting ||
        generation != _connectGeneration ||
        attempt != _verificationAttempt ||
        !_serverOperations.beginConnection(serverRevision)) {
      return;
    }
    try {
      if (!await authorizeConnection(serverRevision) ||
          _isDisposed ||
          _isConnecting ||
          generation != _connectGeneration ||
          !_serverOperations.connectionCurrent(serverRevision) ||
          (!offlineMode && !_hasUploadAccess)) {
        return;
      }
      await _connectTcp(host, port);
    } finally {
      _serverOperations.finishConnection();
    }
  }

  Future<void> _connectTcp(String host, int port) async {
    _isConnecting = true;
    // Also invalidates any pending BLE workflow re-run. An abandoned TCP
    // reconnect bumps it again, and this attempt then stands down as the BLE
    // one in connectToDevice does.
    final myGeneration = ++_connectGeneration;
    // Read now, so the notify below can start the session service with no
    // await between the tap's state change and the start.
    if (BackgroundServiceManager.followsConnection) {
      await _refreshSessionLocationGranted();
    }
    _connectionStep = ConnectionStep.transportConnecting;
    _connectionError = null;
    _authErrorReason = null;
    _isNetworkError = false;
    notifyListeners();
    TcpService? tcpService;
    StreamSubscription? mySubscription;
    // Closes only what this attempt opened, leaving anything a newer
    // connection has installed since.
    void releaseSupersededTransport() {
      if (identical(_transportConnectionSubscription, mySubscription)) {
        _transportConnectionSubscription = null;
      }
      mySubscription?.cancel();
      if (identical(_activeTransport, tcpService)) _activeTransport = null;
      tcpService?.dispose();
    }

    try {
      if (_meshCoreConnection != null) {
        debugLog('[APP] Disposing previous MeshCoreConnection');
        _meshCoreConnection!.dispose();
        _meshCoreConnection = null;
      }

      await _apiQueueService.clearBeforeConnect();

      tcpService = TcpService(host: host, port: port);
      debugLog('[APP] Connecting TCP transport to $host:$port');
      await tcpService.openConnection();
      if (myGeneration != _connectGeneration) {
        debugLog('[CONN] TCP transport connected after the attempt was '
            'superseded, abandoning it');
        releaseSupersededTransport();
        return;
      }
      _activeTransport = tcpService;
      _setupTransportDisconnectListener(tcpService);
      mySubscription = _transportConnectionSubscription;

      debugLog('[APP] Creating new MeshCoreConnection (TCP)');
      _meshCoreConnection = MeshCoreConnection(transport: tcpService);
      _wireScopeRadioBusy(_meshCoreConnection!);
      _wireScopeCannotAskNonContacts(_meshCoreConnection!);

      if (!_preferences.offlineMode) {
        _meshCoreConnection!.onRequestAuth = createAuthCallback();
      } else {
        _meshCoreConnection!.onRequestAuth = null;
        debugLog('[APP] Offline mode: skipping API auth');
      }

      _meshCoreConnection!.stepStream.listen((step) {
        // A superseded attempt must not move the step a newer connection or
        // the abandon's cleanup now owns.
        if (myGeneration != _connectGeneration) return;
        if (!acceptConnectionStep(step)) return;
        if (step == ConnectionStep.connected) {
          _manufacturerString = _meshCoreConnection!.deviceInfo?.manufacturer;
          _firmwareVersionString =
              _meshCoreConnection!.deviceInfo?.firmwareVersionString;
          _deviceModel = _meshCoreConnection!.deviceModel;
          _devicePublicKey = _meshCoreConnection!.devicePublicKey;
          debugLog(
              '[APP] Device public key stored: ${_devicePublicKey?.substring(0, 16) ?? 'null'}...');

          var lastDeviceName = (_meshCoreConnection!.selfInfo?.name ?? connectedDeviceName);
          if (lastDeviceName != null) {
            lastDeviceName = lastDeviceName.replaceFirst('MeshCore-', '');
          }
          if (lastDeviceName != null &&
              lastDeviceName.isNotEmpty &&
              _devicePublicKey != null) {
            _saveLastConnectedDevice(lastDeviceName, _devicePublicKey!);
          }

          if (_preferences.offlineMode && _meshCoreConnection != null) {
            _meshCoreConnection!.exportContact().then((uri) {
              _offlineContactUri = uri;
              debugLog('[OFFLINE] Stored contact URI for offline session');
            }).catchError((e) {
              debugWarn('[OFFLINE] Failed to get contact URI: $e');
            });
          }
        }
        notifyListeners();
      });

      _noiseFloorSubscription =
          _meshCoreConnection!.noiseFloorStream.listen((noiseFloor) {
        _recordNoiseFloorSample(noiseFloor);
        if (noiseFloor != _currentNoiseFloor) {
          _currentNoiseFloor = noiseFloor;
          notifyListeners();
        }
      });

      _batterySubscription =
          _meshCoreConnection!.batteryStream.listen((batteryPercent) {
        if (batteryPercent != _currentBatteryPercent) {
          _currentBatteryPercent = batteryPercent;
          notifyListeners();
        }
      });

      final connectionResult = await _deviceModelService.runConnection(
        _meshCoreConnection!.connect,
      );
      if (myGeneration != _connectGeneration) {
        debugLog('[CONN] TCP connection workflow finished after the attempt '
            'was superseded, abandoning it');
        releaseSupersededTransport();
        return;
      }

      final device = DiscoveredDevice(
        id: '$host:$port',
        name: 'TCP $host:$port',
      );
      _checkConnectionAccess();
      await _postConnectionSetup(connectionResult, device,
          tcpHost: host, tcpPort: port);
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();

      await TcpService.saveConnection(host, port, displayDeviceName ?? '');
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();
      _isConnecting = false;
    } catch (e) {
      if (myGeneration != _connectGeneration) {
        // A newer attempt (or the abandon's cleanup) owns the error state
        // and whatever transport is current now.
        debugLog('[CONN] Superseded TCP connection attempt failed, '
            'ignoring: $e');
        releaseSupersededTransport();
        return;
      }
      await _handleConnectionError(e);
      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;
      _transportConnectionSubscription?.cancel();
    }
  }

  /// Connect to a MeshCore device via Android USB Serial (OTG).
  Future<void> connectViaUsb(Map<String, dynamic> usbDevice) async {
    final serverRevision = ServerConfig.revision.value;
    final generation = _connectGeneration;
    final attempt = _verificationAttempt;
    if (!_serverOperations.connectionCurrent(serverRevision)) return;
    if (_isConnecting || _verifying) {
      debugLog('[APP] Connection already in progress, ignoring duplicate tap');
      return;
    }
    if (_refuseConnectIfAirborne()) return;
    if (await _refuseConnectIfImprecise('USB', serverRevision)) return;
    if (_isDisposed ||
        _isConnecting ||
        generation != _connectGeneration ||
        attempt != _verificationAttempt ||
        !_serverOperations.beginConnection(serverRevision)) {
      return;
    }
    try {
      if (!await authorizeConnection(serverRevision) ||
          _isDisposed ||
          _isConnecting ||
          generation != _connectGeneration ||
          !_serverOperations.connectionCurrent(serverRevision) ||
          (!offlineMode && !_hasUploadAccess)) {
        return;
      }
      await _connectUsb(usbDevice);
    } finally {
      _serverOperations.finishConnection();
    }
  }

  Future<void> _connectUsb(Map<String, dynamic> usbDevice) async {
    _isConnecting = true;
    final myGeneration = ++_connectGeneration; // invalidate any BLE re-run
    // Read now, so the notify below can start the session service with no
    // await between the tap's state change and the start.
    if (BackgroundServiceManager.followsConnection) {
      await _refreshSessionLocationGranted();
    }
    _connectionStep = ConnectionStep.transportConnecting;
    _connectionError = null;
    _authErrorReason = null;
    _isNetworkError = false;
    notifyListeners();
    try {
      if (_meshCoreConnection != null) {
        debugLog('[APP] Disposing previous MeshCoreConnection');
        _meshCoreConnection!.dispose();
        _meshCoreConnection = null;
      }

      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;
      _transportConnectionSubscription?.cancel();

      await _apiQueueService.clearBeforeConnect();

      final usbProductName =
          usbDevice['productName'] as String? ?? 'USB Serial';
      final usbDeviceName = usbDevice['deviceName'] as String? ?? 'USB Serial';
      final serialService = AndroidSerialService(
        deviceName: usbDeviceName,
        productName: usbProductName,
      );
      debugLog('[APP] Connecting USB Serial transport to $usbProductName');
      await serialService.openConnection();
      _activeTransport = serialService;
      _setupTransportDisconnectListener(serialService);

      debugLog('[APP] Creating new MeshCoreConnection (USB Serial)');
      _meshCoreConnection = MeshCoreConnection(transport: serialService);
      _wireScopeRadioBusy(_meshCoreConnection!);
      _wireScopeCannotAskNonContacts(_meshCoreConnection!);

      if (!_preferences.offlineMode) {
        _meshCoreConnection!.onRequestAuth = createAuthCallback();
      } else {
        _meshCoreConnection!.onRequestAuth = null;
        debugLog('[APP] Offline mode: skipping API auth');
      }

      _meshCoreConnection!.stepStream.listen((step) {
        if (myGeneration != _connectGeneration) return;
        if (!acceptConnectionStep(step)) return;
        if (step == ConnectionStep.connected) {
          _manufacturerString = _meshCoreConnection!.deviceInfo?.manufacturer;
          _firmwareVersionString =
              _meshCoreConnection!.deviceInfo?.firmwareVersionString;
          _deviceModel = _meshCoreConnection!.deviceModel;
          _devicePublicKey = _meshCoreConnection!.devicePublicKey;
          debugLog(
              '[APP] Device public key stored: ${_devicePublicKey?.substring(0, 16) ?? 'null'}...');

          var lastDeviceName = (_meshCoreConnection!.selfInfo?.name ?? connectedDeviceName);
          if (lastDeviceName != null) {
            lastDeviceName = lastDeviceName.replaceFirst('MeshCore-', '');
          }
          if (lastDeviceName != null &&
              lastDeviceName.isNotEmpty &&
              _devicePublicKey != null) {
            _saveLastConnectedDevice(lastDeviceName, _devicePublicKey!);
          }

          if (_preferences.offlineMode && _meshCoreConnection != null) {
            _meshCoreConnection!.exportContact().then((uri) {
              _offlineContactUri = uri;
              debugLog('[OFFLINE] Stored contact URI for offline session');
            }).catchError((e) {
              debugWarn('[OFFLINE] Failed to get contact URI: $e');
            });
          }
        }
        notifyListeners();
      });

      _noiseFloorSubscription =
          _meshCoreConnection!.noiseFloorStream.listen((noiseFloor) {
        _recordNoiseFloorSample(noiseFloor);
        if (noiseFloor != _currentNoiseFloor) {
          _currentNoiseFloor = noiseFloor;
          notifyListeners();
        }
      });

      _batterySubscription =
          _meshCoreConnection!.batteryStream.listen((batteryPercent) {
        if (batteryPercent != _currentBatteryPercent) {
          _currentBatteryPercent = batteryPercent;
          notifyListeners();
        }
      });

      final connectionResult = await _deviceModelService.runConnection(
        _meshCoreConnection!.connect,
      );

      final vid = usbDevice['vid'] as int? ?? 0;
      final pid = usbDevice['pid'] as int? ?? 0;
      final serial = usbDevice['serial'] as String? ?? '';
      final deviceId = '$vid:$pid:$serial';
      final device = DiscoveredDevice(
        id: deviceId,
        name: usbProductName,
      );
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();
      await _postConnectionSetup(connectionResult, device,
          serialPortPath: deviceId);
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();
      _isConnecting = false;
    } catch (e) {
      if (myGeneration != _connectGeneration) return;
      await _handleConnectionError(e);
      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;
      _transportConnectionSubscription?.cancel();
    }
  }

  /// Connect using a pre-opened transport (for platform-specific transports
  /// like Web Serial that can't be imported cross-platform).
  Future<void> connectWithTransport(
    CompanionTransport transport, {
    required String deviceId,
    required String deviceName,
    String? serialPortPath,
  }) async {
    final serverRevision = ServerConfig.revision.value;
    final generation = _connectGeneration;
    final attempt = _verificationAttempt;
    if (_isConnecting || _verifying) {
      transport.dispose();
      debugLog('[APP] Connection already in progress, ignoring duplicate tap');
      return;
    }
    if (_refuseConnectIfAirborne()) {
      transport.dispose();
      return;
    }
    if (!_serverOperations.connectionCurrent(serverRevision) ||
        await _refuseConnectIfImprecise('serial', serverRevision) ||
        _isDisposed ||
        _isConnecting ||
        generation != _connectGeneration ||
        attempt != _verificationAttempt ||
        !_serverOperations.beginConnection(serverRevision)) {
      transport.dispose();
      return;
    }
    try {
      if (!await authorizeConnection(serverRevision) ||
          _isDisposed ||
          _isConnecting ||
          generation != _connectGeneration ||
          !_serverOperations.connectionCurrent(serverRevision) ||
          (!offlineMode && !_hasUploadAccess)) {
        transport.dispose();
        return;
      }
      await _connectPreparedTransport(transport,
          deviceId: deviceId,
          deviceName: deviceName,
          serialPortPath: serialPortPath);
    } finally {
      _serverOperations.finishConnection();
    }
  }

  Future<void> _connectPreparedTransport(
    CompanionTransport transport, {
    required String deviceId,
    required String deviceName,
    String? serialPortPath,
  }) async {
    _isConnecting = true;
    final myGeneration = ++_connectGeneration; // invalidate any BLE re-run
    // Read now, so the notify below can start the session service with no
    // await between the tap's state change and the start.
    if (BackgroundServiceManager.followsConnection) {
      await _refreshSessionLocationGranted();
    }
    _connectionStep = ConnectionStep.transportConnecting;
    _connectionError = null;
    _authErrorReason = null;
    _isNetworkError = false;
    notifyListeners();
    try {
      if (_meshCoreConnection != null) {
        debugLog('[APP] Disposing previous MeshCoreConnection');
        _meshCoreConnection!.dispose();
        _meshCoreConnection = null;
      }

      await _apiQueueService.clearBeforeConnect();

      _activeTransport = transport;
      _setupTransportDisconnectListener(transport);

      debugLog('[APP] Creating new MeshCoreConnection (generic transport)');
      _meshCoreConnection = MeshCoreConnection(transport: transport);
      _wireScopeRadioBusy(_meshCoreConnection!);
      _wireScopeCannotAskNonContacts(_meshCoreConnection!);

      if (!_preferences.offlineMode) {
        _meshCoreConnection!.onRequestAuth = createAuthCallback();
      } else {
        _meshCoreConnection!.onRequestAuth = null;
        debugLog('[APP] Offline mode: skipping API auth');
      }

      _meshCoreConnection!.stepStream.listen((step) {
        if (myGeneration != _connectGeneration) return;
        if (!acceptConnectionStep(step)) return;
        if (step == ConnectionStep.connected) {
          _manufacturerString = _meshCoreConnection!.deviceInfo?.manufacturer;
          _firmwareVersionString =
              _meshCoreConnection!.deviceInfo?.firmwareVersionString;
          _deviceModel = _meshCoreConnection!.deviceModel;
          _devicePublicKey = _meshCoreConnection!.devicePublicKey;
          debugLog(
              '[APP] Device public key stored: ${_devicePublicKey?.substring(0, 16) ?? 'null'}...');

          var lastDeviceName = (_meshCoreConnection!.selfInfo?.name ?? connectedDeviceName);
          if (lastDeviceName != null) {
            lastDeviceName = lastDeviceName.replaceFirst('MeshCore-', '');
          }
          if (lastDeviceName != null &&
              lastDeviceName.isNotEmpty &&
              _devicePublicKey != null) {
            _saveLastConnectedDevice(lastDeviceName, _devicePublicKey!);
          }

          if (_preferences.offlineMode && _meshCoreConnection != null) {
            _meshCoreConnection!.exportContact().then((uri) {
              _offlineContactUri = uri;
              debugLog('[OFFLINE] Stored contact URI for offline session');
            }).catchError((e) {
              debugWarn('[OFFLINE] Failed to get contact URI: $e');
            });
          }
        }
        notifyListeners();
      });

      _noiseFloorSubscription =
          _meshCoreConnection!.noiseFloorStream.listen((noiseFloor) {
        _recordNoiseFloorSample(noiseFloor);
        if (noiseFloor != _currentNoiseFloor) {
          _currentNoiseFloor = noiseFloor;
          notifyListeners();
        }
      });

      _batterySubscription =
          _meshCoreConnection!.batteryStream.listen((batteryPercent) {
        if (batteryPercent != _currentBatteryPercent) {
          _currentBatteryPercent = batteryPercent;
          notifyListeners();
        }
      });

      final connectionResult = await _deviceModelService.runConnection(
        _meshCoreConnection!.connect,
      );

      final device = DiscoveredDevice(id: deviceId, name: deviceName);
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();
      await _postConnectionSetup(connectionResult, device,
          serialPortPath: serialPortPath);
      if (myGeneration != _connectGeneration) return;
      _checkConnectionAccess();
      _isConnecting = false;
    } catch (e) {
      if (myGeneration != _connectGeneration) return;
      await _handleConnectionError(e);
      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;
      _transportConnectionSubscription?.cancel();
    }
  }

  /// Post-connection setup shared by all transport types.
  /// Called after MeshCoreConnection.connect() completes successfully.
  Future<void> _postConnectionSetup(
    ({DeviceModel? deviceModel, bool deviceModelMatched}) connectionResult,
    DiscoveredDevice device, {
    String? tcpHost,
    int? tcpPort,
    String? serialPortPath,
  }) async {
    final setupGeneration = _connectGeneration;
    // Per-connection account-link flags. Reset HERE, not in a teardown path:
    // this is the ONE point all four transports funnel through, whereas
    // disconnect(), _fullDisconnectCleanup() and _startAutoReconnect() each
    // miss at least one of the others.
    _portalLinkPromptPending = false;
    _portalLinkPromptPubkey = null;

    final reportingName = (_meshCoreConnection?.selfInfo?.name ?? device.name);
    _preferences = prepareConnectedDevice(
      preferences: _preferences,
      connection: _meshCoreConnection!,
      catalog: _deviceModelService,
      deviceName: reportingName,
      savedOverrides: _devicePowerOverrides,
      appVersion: AppConstants.appVersion,
    );
    notifyListeners();

    await _createUnifiedRxHandler();

    final apiChannels = _apiService.channels;
    await ChannelService.setRegionalChannels(apiChannels);
    _regionalChannels = ChannelService.getRegionalChannelNames();
    debugLog('[APP] Regional channels configured: $_regionalChannels');

    if (_unifiedRxHandler != null) {
      final allowedChannelsData =
          ChannelService.getAllowedChannelsForValidator();
      final allowedChannels = <int, ChannelInfo>{};
      for (final entry in allowedChannelsData.entries) {
        allowedChannels[entry.key] = ChannelInfo(
          channelName: entry.value.channelName,
          key: entry.value.key,
          hash: entry.value.hash,
        );
      }
      final newValidator = PacketValidator(
        serverCodec: () => _apiService.receiveCodec,
        allowedChannels: allowedChannels,
        disableRssiFilter: _preferences.disableRssiFilter,
      );
      _unifiedRxHandler!.updateValidator(newValidator);
      debugLog(
          '[APP] PacketValidator updated with ${allowedChannels.length} channels: '
          '${allowedChannelsData.values.map((c) => c.channelName).join(', ')}');
    }

    if (!ServerConfig.isAlpha) {
      final apiScopes = _apiService.scopes;
      final firstScope = apiScopes.isNotEmpty ? apiScopes.first : null;
      final isWildcard =
          firstScope == null || firstScope == '*' || firstScope == '#*';
      if (!isWildcard) {
        final scopeName = firstScope;
        _scope = scopeName.startsWith('#') ? scopeName : '#$scopeName';
        final scopeKey = CryptoService.deriveScopeKey(scopeName);
        debugLog('[CONN] Setting flood scope: $scopeName');
        await _meshCoreConnection!.setFloodScope(scopeKey);
        debugLog('[CONN] Flood scope set successfully');
      } else {
        _scope = null;
        debugLog('[CONN] No regional scope, using the companion default');
      }
    }

    // Snapshot user's preferences before zone admin overrides (single baseline)
    _userOriginalAutoPingInterval = _preferences.autoPingInterval;
    _userOriginalHybridMode = _preferences.hybridModeEnabled;
    _userOriginalDiscDrop = _preferences.discDropEnabled;
    _userOriginalFloodTraffic = _preferences.floodTrafficEnabled;

    if (_apiService.enforceHybrid && !_preferences.hybridModeEnabled) {
      _preferences = _preferences.copyWith(hybridModeEnabled: true);
      debugLog('[CONN] Hybrid mode force-enabled by regional admin');
    }

    // Compare on the filter (freq/bw/sf), not the raw tag: a coding-rate-only
    // change moves radioConfigApi but leaves the three-slot filter alone, and
    // must not cost a refetch. radioFilterKey always prefers the live radio
    // (SelfInfo is read early in connect(), well before this line), so by
    // the time we get here it already reads the NEW radio on both sides of
    // _rememberRadioConfig. The "before" filter has to come from
    // _lastRadioConfig directly instead: that is what any read still running
    // while disconnected (including the racy pre-connect repeater fetch) was
    // filtered on.
    final priorRepeaterFilterKey = radio_filter
        .radioFilterKey(radio_filter.radioFilterFromTag(_lastRadioConfig));
    await _rememberRadioConfig();
    if (radioFilterKey != priorRepeaterFilterKey) {
      final zone = zoneCode;
      debugLog('[MAP] Radio preset changed for repeaters '
          '(${priorRepeaterFilterKey ?? 'none'} -> ${radioFilterKey ?? 'none'}); '
          'reloading repeater list for zone ${zone ?? 'unknown'}');
      _invalidateRepeatersForContext();
      if (zone != null && zone.isNotEmpty) {
        _fetchRepeatersForZone(
            zone); // fire-and-forget, matches the zone-check path
      }
    } else {
      // Scope discovery reads the server's scope stamps off this list, so a
      // stale one is refreshed at connect (fire-and-forget).
      final zone = zoneCode;
      if (zone != null &&
          zone.isNotEmpty &&
          scopeRepeaterRefreshDue(
              active: scopeDiscoveryActive,
              loadedAt: _repeatersLoadedAt,
              now: DateTime.now())) {
        unawaited(_refreshRepeatersForScopes(zone));
      }
    }
    _syncRecentCoverage();

    // The repeater list is loaded by now, so the picker in Settings works.
    if (_carpeaterReentryPending && !_isAutoReconnecting) {
      _carpeaterReentryPromptDue = true;
      debugLog('[APP] CARpeater re-entry prompt due after connect');
      // The connected step already notified (it is emitted inside connect(),
      // which is awaited before this runs), and nothing after this line does.
      // Without this the dialog would wait on an unrelated subsystem.
      notifyListeners();
    }

    if (_apiService.enforceDiscDrop && !_preferences.discDropEnabled) {
      _preferences = _preferences.copyWith(discDropEnabled: true);
      debugLog('[CONN] Discovery drop force-enabled by regional admin');
    }

    final shouldEnableFlood = !_apiService.floodDisabled;
    if (!ServerConfig.isAlpha && _preferences.floodTrafficEnabled != shouldEnableFlood) {
      _preferences =
          _preferences.copyWith(floodTrafficEnabled: shouldEnableFlood);
      debugLog(shouldEnableFlood
          ? '[CONN] Flood traffic auto-enabled (region permits)'
          : '[CONN] Flood traffic disabled by regional admin');
    }
    if (!ServerConfig.isAlpha && _preferences.autoPingInterval < _apiService.minModeInterval) {
      _preferences =
          _preferences.copyWith(autoPingInterval: _apiService.minModeInterval);
      debugLog(
          '[CONN] Auto-ping interval bumped to ${_apiService.minModeInterval}s by regional admin');
    }

    await _configurePathHashMode();

    final mappingConnection = _meshCoreConnection!;
    if (ServerConfig.isAlpha) {
      await _applyGrantedFloodScope(mappingConnection,
          () => identical(_meshCoreConnection, mappingConnection) && !_isDisposed);
      if (!identical(_meshCoreConnection, mappingConnection) || _isDisposed) return;
    }
    mappingConnection.serverCodec = () => _apiService.mappingCodec;
    mappingConnection.onMappingUnsupported = () {
      if (identical(mappingConnection, _meshCoreConnection)) {
        _apiService.withdrawMapping();
        // The companion refused the command despite its version. Readmit
        // once as RX-only so the server can release our flood slot.
        if (!_userRequestedDisconnect && !_isDisposed && isConnected) {
          unawaited(_recoverExpiredLiveSession());
        }
      }
    };
    final radioKey = mappingConnection.devicePublicKey?.toUpperCase();
    _pingService = PingService(
      wardrivingTiming: ServerConfig.isAlpha && radioKey != null && radioKey.length == 64
          ? _radioTiming.putIfAbsent(radioKey, WardrivingTiming.new)
          : null,
      driveResponders: _driveResponders,
      continuingDrive: _currentNoiseFloorSession?.activity == null ? null : _pingStats,
      radioPermit: _radioPermit,
      gpsService: _gpsService,
      connection: _meshCoreConnection!,
      apiQueue: _apiQueueService,
      wakelockService: WakelockService(),
      cooldownTimer: _cooldownTimer,
      manualPingCooldownTimer: _manualPingCooldownTimer,
      rxWindowTimer: _rxWindowTimer,
      discoveryWindowTimer: _discoveryWindowTimer,
      deviceId: _deviceId,
      txTracker: _txTracker,
      audioService: _audioService,
      disableRssiFilter: _preferences.disableRssiFilter,
      hopBytes: effectiveHopBytes,
      traceHopBytes: _traceHopBytes,
      shouldIgnoreRepeater: (String repeaterId) {
        if (ServerConfig.isAlpha) {
          return _preferences.savedCarpeaters.containsKey(repeaterId);
        }
        final prefs = _preferences;
        if (prefs.ignoreCarpeater && prefs.carpeaterPublicKey != null) {
          return PacketValidator.isCarpeaterIdMatch(
              repeaterId, prefs.carpeaterPublicKey!);
        }
        return false;
      },
      isRegionalCarpeaterKey: (String pubkeyHex) =>
          _regionalCarpeaterFilter.matchesKey(pubkeyHex),
    );

    if (ServerConfig.isAlpha) {
      _pingService!.wardrivingMember = () => zoneCode;
      _pingService!.wardrivingMinimumSeconds = () => scopedFloodsActive
          ? math.max(_preferences.scopedFloodInterval, minimumFloodInterval)
          : null;
    }
    _pingService!.unifiedRxHandler = _unifiedRxHandler;
    _pingService!.scopeRunnerFactory = _buildScopeRunner;

    _pingService!.checkExternalAntennaConfigured = () {
      return _preferences.externalAntennaSet;
    };

    _pingService!.checkPowerLevelConfigured = () {
      return _preferences.autoPowerSet ||
          _preferences.powerLevelSet ||
          _deviceModel != null;
    };

    _pingService!.getExternalAntenna = () => _preferences.externalAntenna;
    _pingService!.getPowerLevel = () => _preferences.powerLevel;
    _pingService!.checkTxAllowed = () => txAllowed;
    _pingService!.getDiscDropEnabled = () => discDropEnabled;

    // Wire-tag composition (privacy-preserving TX body by default).
    _pingService!.getSessionId = () => _apiService.sessionId;
    _pingService!.reserveTag = _apiService.reserveTag;
    _pingService!.finishTag = _apiQueueService.finishTag;
    if (!ServerConfig.isAlpha) {
      _pingService!.getBroadcastCoords = () => _preferences.broadcastCoords;
    }
    _pingService!.getPingCounter = () => _apiService.pingCounter;
    _pingService!.onSessionLimitReached = () async {
      if (!_userRequestedDisconnect &&
          !_isDisposed &&
          !_isAutoReconnecting &&
          isConnected &&
          _apiService.hasSession) {
        unawaited(handleSessionError('session_limit', null));
      }
    };

    _pingService!.onTxPing = (ping) {
      _markLiveActivityOperation(SessionOperation.sending);
      _txPings.add(ping);
      if (_txPings.length > _maxMapPins) _txPings.removeAt(0);

      _txLogEntries.add(TxLogEntry(
        timestamp: ping.timestamp,
        latitude: ping.latitude,
        longitude: ping.longitude,
        power: _preferences.powerLevel,
        events: [],
      ));
      if (_txLogEntries.length > _maxLogEntries) _txLogEntries.removeAt(0);
      _siriObservationRevision++;

      _notifyMapNow();
    };

    _pingService!.onRxPing = (ping) {
      _rxPings.add(ping);
      if (_rxPings.length > _maxMapPins) _rxPings.removeAt(0);

      _rxLogEntries.add(RxLogEntry(
        timestamp: ping.timestamp,
        repeaterId: ping.repeaterId,
        snr: ping.snr,
        rssi: ping.rssi,
        pathLength: 0,
        header: 0,
        latitude: ping.latitude,
        longitude: ping.longitude,
      ));
      if (_rxLogEntries.length > _maxLogEntries) _rxLogEntries.removeAt(0);
      _siriObservationRevision++;

      _updateRxOverlaySlot(ping.repeaterId, ping.snr);
      _notifyMapThrottled();
    };

    _pingService!.onStatsUpdated = (stats) {
      _pingStats = stats.copyWith(
        rxCount: _pingStats.rxCount,
        successfulUploads: _pingStats.successfulUploads,
      );
      notifyListeners();

      if (_autoPingEnabled) {
        final n = androidNotificationContent(
          listeningOnly: listeningOnly,
          mode: _autoMode,
          stats: _pingStats,
          queueSize: _queueSize,
        );
        BackgroundServiceManager.updateNotification(
          title: n.title,
          body: n.body,
          keepAwake: _keepServiceAwake,
        );
      }
    };

    _pingService!.checkRecentCoverage = (lat, lon, kind) =>
        _recentCoverage.isCovered(lat, lon, forTx: kind == BankedPingType.tx);
    _pingService!.isRecentCoverageActive = () => _recentCoverage.isActive;

    // A marker per deferral once the phone has moved the minimum ping
    // distance, and one DEFER per fixed 300 m square per API session. The
    // server verifies the square against its own coverage and credits it; a
    // duplicate or an uncovered square is a silent drop there, so the
    // phone-side square dedupe only keeps the queue small.
    _pingService!.onPingDeferred = (lat, lon, held) {
      final heldWord = held == BankedPingType.tx ? 'tx' : 'disc';

      // The map ring and the noise-floor event are gated on the minimum ping
      // distance, the same rule a real ping answers to, so every deferral on
      // new ground is shown. The coverage check runs before that rule, so a
      // phone parked on mapped ground defers on every interval tick: a marker
      // per tick grew the noise floor session's Hive record and the map's
      // deferred list without bound, and bumped the map (Critical Rule 9) for
      // a marker already there. The countdown still reads Deferred on every
      // tick: that comes from the skip reason, which PingService sets whether
      // or not a marker is dropped.
      final lastLat = _lastDeferredMarkerLat;
      final lastLon = _lastDeferredMarkerLon;
      final movedEnough = lastLat == null ||
          lastLon == null ||
          Geolocator.distanceBetween(lastLat, lastLon, lat, lon) >=
              _gpsService.configuredMinDistance;
      if (movedEnough) {
        _lastDeferredMarkerLat = lat;
        _lastDeferredMarkerLon = lon;
        _deferredPingMarkers.add(PingEventMarker(
          timestamp: DateTime.now(),
          type: PingEventType.deferred,
          noiseFloor: _currentNoiseFloor ?? -120,
          latitude: lat,
          longitude: lon,
        ));
        if (_deferredPingMarkers.length > _maxLogEntries) {
          _deferredPingMarkers.removeAt(0);
        }
        recordPingEvent(PingEventType.deferred, latitude: lat, longitude: lon);
        _notifyMapNow();
        debugLog('[COVERAGE] Deferral marked at '
            '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)} ($heldWord)');
      }

      // The server credit is per square per session, whatever the markers did.
      if (!_recentCoverage.markDeferred(lat, lon)) {
        debugLog(
            '[COVERAGE] Deferral already reported for this square ($heldWord)');
        return;
      }
      debugLog('[COVERAGE] Deferral queued for square at '
          '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)} ($heldWord)');
      unawaited(_apiQueueService.enqueueDefer(
        latitude: lat,
        longitude: lon,
        timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        held: heldWord,
      ));
    };

    _pingService!.onEchoReceived = (txPing, repeater, isNew) {
      // An echo alone can still be a DEAD result. Alpha waits for the
      // server's BIDIR confirmation before holding either lane here.
      if (!ServerConfig.isAlpha) {
        _recentCoverage.markCovered(
            txPing.latitude, txPing.longitude, CoverageColor.green);
      }
      debugLog('[APP] ========== ECHO CALLBACK RECEIVED ==========');
      debugLog(
          '[APP] Real-time echo: ${repeater.repeaterId} (SNR: ${repeater.snr ?? 'null'}, isNew: $isNew)');
      debugLog('[APP] TxLogEntries count: ${_txLogEntries.length}');

      if (_txLogEntries.isNotEmpty) {
        final lastEntry = _txLogEntries.last;
        final timeDiff =
            lastEntry.timestamp.difference(txPing.timestamp).inSeconds.abs();
        if (timeDiff <= 10) {
          final existingEvents = List<RxEvent>.from(lastEntry.events);
          final newEvent = RxEvent(
            repeaterId: repeater.repeaterId,
            snr: repeater.snr,
            rssi: repeater.rssi,
          );

          if (isNew) {
            existingEvents.add(newEvent);
            _audioService.playReceiveSound();
          } else {
            final idx = existingEvents
                .indexWhere((e) => e.repeaterId == repeater.repeaterId);
            if (idx >= 0) {
              existingEvents[idx] = newEvent;
            }
          }

          final updatedEntry = TxLogEntry(
            timestamp: lastEntry.timestamp,
            latitude: lastEntry.latitude,
            longitude: lastEntry.longitude,
            power: lastEntry.power,
            events: existingEvents,
            multiHopEvents: lastEntry.multiHopEvents,
          );
          _txLogEntries[_txLogEntries.length - 1] = updatedEntry;
          _siriObservationRevision++;
          debugLog(
              '[APP] Updated TxLogEntry with ${existingEvents.length} direct, '
              '${lastEntry.multiHopEvents.length} multi-hop events (real-time)');

          final directRepeaters = existingEvents
              .where((event) => event.snr != null)
              .map((event) => (
                    repeaterId: event.repeaterId.toUpperCase(),
                    snr: event.snr!,
                  ))
              .toList(growable: false);
          _updateTopRepeaters(directRepeaters, OverlayPingType.tx);

          debugLog('[APP] Calling notifyListeners() to update UI');
          _notifyMapThrottled();
          debugLog('[APP] notifyListeners() completed');
        } else {
          debugLog(
              '[APP] Timestamp mismatch: lastEntry=${lastEntry.timestamp}, txPing=${txPing.timestamp}, diff=${timeDiff}s');
        }
      } else {
        debugLog('[APP] WARNING: _txLogEntries is empty, cannot update');
      }
    };

    _pingService!.onMultiHopEchoReceived =
        (txPing, repeaterId, snr, rssi, pathHops, isNew) {
      debugLog(
          '[APP] Multi-hop echo: $repeaterId, hops=${pathHops.length}, isNew=$isNew');

      if (_txLogEntries.isNotEmpty) {
        final lastEntry = _txLogEntries.last;
        final timeDiff =
            lastEntry.timestamp.difference(txPing.timestamp).inSeconds.abs();
        if (timeDiff <= 10) {
          final multiHopEvents =
              List<MultiHopEchoEvent>.from(lastEntry.multiHopEvents);
          final newEvent = MultiHopEchoEvent(
            repeaterId: repeaterId,
            snr: snr,
            rssi: rssi,
            pathHops: pathHops,
          );

          if (isNew) {
            multiHopEvents.add(newEvent);
            _audioService.playReceiveSound();
            _pingStats = _pingStats.copyWith(rxCount: _pingStats.rxCount + 1);
          } else {
            final idx =
                multiHopEvents.indexWhere((e) => e.repeaterId == repeaterId);
            if (idx >= 0) {
              multiHopEvents[idx] = newEvent;
            }
          }

          _txLogEntries[_txLogEntries.length - 1] = TxLogEntry(
            timestamp: lastEntry.timestamp,
            latitude: lastEntry.latitude,
            longitude: lastEntry.longitude,
            power: lastEntry.power,
            events: lastEntry.events,
            multiHopEvents: multiHopEvents,
          );
          _siriObservationRevision++;

          _notifyMapThrottled();
        }
      }
    };

    _pingService!.onPingProgressChanged = notifyListeners;

    // A released banked ping cancels the schedule this countdown mirrors, and
    // arms no replacement. Stopping it here is what keeps the countdown from
    // running on against a deadline PingService has already thrown away; the
    // scheduler re-arms it as soon as the released ping lands.
    _pingService!.onAutoPingCancelled = _autoPingTimer.stop;

    _pingService!.onAutoPingScheduled = (intervalMs, skipReason) {
      _liveActivityOperation = null;
      _autoPingTimer.startWithSkipReason(intervalMs, skipReason);

      _updateIdleAutoStop();
      // Smart Pinging: same reason as the airborne check below, feed the fix
      // this ping just took so the tiles stay loaded in the background.
      final fix = _gpsService.lastPosition;
      if (fix != null) {
        unawaited(_recentCoverage.onPosition(fix.latitude, fix.longitude));
      }
      // On iOS the position stream goes quiet in the background; the fresh
      // fix each ping takes is the only sample then, and this hook runs after it.
      _checkAirborne();
    };

    // A mapper can clear the visible log during the listening window.
    // Keep the original request until it completes or is cancelled.
    DiscLogEntry? recordingDiscovery;
    _pingService!.onDiscPing = (entry) {
      recordingDiscovery = entry;
      _markLiveActivityOperation(SessionOperation.discovering);
      _addDiscLogEntry(entry);
    };

    _pingService!.onDiscPingAborted = (entry) {
      if (identical(entry, recordingDiscovery)) recordingDiscovery = null;
      _removeDiscLogEntry(entry);
    };

    _pingService!.onDiscNodeDiscovered = (discPing, nodeEntry, isNew) {
      _recentCoverage.markCovered(
          discPing.latitude, discPing.longitude, CoverageColor.cyan);
      debugLog(
          '[APP] Real-time disc node: ${nodeEntry.repeaterId}, isNew=$isNew');
      if (isNew) {
        _audioService.playReceiveSound();
      }

      final heardRepeaters = discPing.discoveredNodes
          .map((node) => (
                repeaterId: node.repeaterId.toUpperCase(),
                snr: node.localSnr,
              ))
          .toList(growable: false);
      _updateTopRepeaters(
        heardRepeaters,
        OverlayPingType.disc,
        identities: _discoveryIdentities(discPing.discoveredNodes),
      );
      _siriObservationRevision++;

      _notifyMapThrottled();
    };

    _pingService!.onTxWindowComplete = (directSuccess, multiHopEchoes) {
      _liveActivityOperation = null;
      _commitLiveActivityCycleStart();
      double? lat;
      double? lon;
      List<MarkerRepeaterInfo>? allRepeaters;

      if (_txLogEntries.isNotEmpty) {
        final lastTx = _txLogEntries.last;
        lat = lastTx.latitude;
        lon = lastTx.longitude;

        final directRepeaters = lastTx.events
            .map((e) => MarkerRepeaterInfo(
                  repeaterId: e.repeaterId,
                  snr: e.snr ?? 0.0,
                  rssi: e.rssi ?? 0,
                ))
            .toList();

        final multiHopRepeaters = multiHopEchoes
            .map((e) => MarkerRepeaterInfo(
                  repeaterId: e.repeaterId,
                  snr: e.snr ?? 0.0,
                  rssi: e.rssi ?? 0,
                  pathHops: e.pathHops,
                ))
            .toList();

        if (directRepeaters.isNotEmpty || multiHopRepeaters.isNotEmpty) {
          allRepeaters = [...directRepeaters, ...multiHopRepeaters];
        }
      }

      final PingEventType eventType;
      if (directSuccess) {
        eventType = PingEventType.txSuccess;
      } else if (multiHopEchoes.isNotEmpty) {
        eventType = PingEventType.txMultiHopOnly;
      } else {
        eventType = PingEventType.txFail;
      }

      recordPingEvent(
        eventType,
        observedAt: _txLogEntries.isEmpty ? null : _txLogEntries.last.timestamp,
        latitude: lat,
        longitude: lon,
        repeaters: allRepeaters,
      );
    };

    _pingService!.onDiscoveryWindowComplete = (success) {
      // An empty result becomes a marker only now, with no new log entry.
      if (ServerConfig.isAlpha && !success) _notifyMapNow();
      _liveActivityOperation = null;
      _commitLiveActivityCycleStart();
      final request = recordingDiscovery;
      recordingDiscovery = null;
      final nodes = request?.discoveredNodes;
      recordPingEvent(
        discoveryHistoryType(success: success, reportDrop: discDropEnabled),
        observedAt: request?.timestamp,
        latitude: request?.latitude,
        longitude: request?.longitude,
        repeaters: nodes == null || nodes.isEmpty
            ? null
            : nodes.map(MarkerRepeaterInfo.fromDiscovery).toList(),
      );
    };

    TraceLogEntry? recordingTrace;
    _pingService!.onTracePing = (entry) {
      recordingTrace = entry;
      _markLiveActivityOperation(SessionOperation.tracing);
      _addTraceLogEntry(entry);
    };

    _pingService!.onTraceWindowComplete = (result) {
      _liveActivityOperation = null;
      _commitLiveActivityCycleStart();
      double? lat;
      double? lon;
      List<MarkerRepeaterInfo>? repeaters;

      final lastTrace = recordingTrace;
      recordingTrace = null;
      if (lastTrace != null) {
        lat = lastTrace.latitude;
        lon = lastTrace.longitude;
        if (result != null && result.success) {
          repeaters = [
            MarkerRepeaterInfo(
              repeaterId: result.targetRepeaterId,
              snr: result.localSnr,
              rssi: result.localRssi,
              remoteSnr: result.remoteSnr,
            )
          ];
          if (_traceLogEntries.isNotEmpty &&
              identical(_traceLogEntries.first, lastTrace)) {
            _traceLogEntries[0] = TraceLogEntry(
              timestamp: lastTrace.timestamp,
              latitude: lastTrace.latitude,
              longitude: lastTrace.longitude,
              targetRepeaterId: lastTrace.targetRepeaterId,
              noiseFloor: lastTrace.noiseFloor,
              localSnr: result.localSnr,
              remoteSnr: result.remoteSnr,
              localRssi: result.localRssi,
              success: true,
            );
          }
          _siriObservationRevision++;
          // The Top Heard box learns the target here, at the window's close.
          // The entry handed to _addTraceLogEntry at send time is not yet a
          // success, so the overlay update there never fired for a live trace.
          _updateTraceTopRepeater(result.targetRepeaterId, result.localSnr);
          _notifyMapNow();
        }
      }

      recordPingEvent(
        result != null && result.success
            ? PingEventType.traceSuccess
            : PingEventType.traceFail,
        observedAt: lastTrace?.timestamp,
        traceTarget: lastTrace?.targetRepeaterId,
        latitude: lat,
        longitude: lon,
        repeaters: repeaters,
      );
    };

    _pingService!.onDiscCarpeaterDrop = (String repeaterId, String reason) {
      debugLog(
          '[APP] Discovery carpeater drop: repeater=$repeaterId, reason=$reason');
      logError('Discovery Dropped\nPossible carpeater: $repeaterId\n$reason',
          severity: ErrorSeverity.warning, autoSwitch: false);
    };

    _pingService!.onPendingDisableComplete = () async {
      debugLog('[APP] Pending disable completed, cleaning up');
      // PingService cleared its own pendingDisable before calling this, so the
      // latch is what keeps the session reading as stopping across the awaits
      // below. This is the window a wearer taps into: they have been looking at
      // an enabled Stop for the length of the echo window.
      _autoPingStopping = true;
      try {
        // The same tail as the inline stop in toggleAutoPing, and the same
        // code since. The two used to differ in three ways, so what a stop
        // left behind depended on whether a ping happened to be in flight when
        // the user tapped it.
        //
        // The heartbeat is KEPT. It is enabled at connect, not at auto start,
        // and it is what keeps the API session valid while the radio sits
        // connected and idle. This path used to disable it, so a stop taken
        // during an echo window (every Active stop tapped while the button was
        // counting down) let the session lapse five minutes later, and the next
        // Start or Send Ping came back session_expired and disconnected the
        // radio. The 15 minute idle disconnect the finish starts is what ends
        // an idle session, on both paths.
        //
        // The cooldown is not armed here: PingService started it on the line
        // before it called back.
        await _finishAutoPingStop(
          rxTrigger: 'pending_disable',
          armCooldown: false,
        );

        debugLog('[APP] Pending disable cleanup complete, cooldown running');
      } finally {
        _autoPingStopping = false;
        notifyListeners();
      }
    };

    await _saveRememberedDevice(device,
        transportType: _selectedTransport,
        tcpHost: tcpHost,
        tcpPort: tcpPort,
        serialPortPath: serialPortPath);

    final selfInfoName = _meshCoreConnection?.selfInfo?.name;
    if (selfInfoName != null && selfInfoName.isNotEmpty) {
      _displayDeviceName = selfInfoName;
      final realName = selfInfoName;
      if (_rememberedDevice != null && _rememberedDevice!.id == device.id) {
        final updatedName = 'MeshCore-$realName';
        if (_rememberedDevice!.name != updatedName) {
          await _saveRememberedDevice(
              DiscoveredDevice(id: device.id, name: updatedName),
              transportType: _selectedTransport,
              tcpHost: tcpHost,
              tcpPort: tcpPort,
              serialPortPath: serialPortPath);
          debugLog(
              '[APP] Updated remembered device name from SelfInfo: $updatedName');
        }
      }
    }

    final resolvedName =
        displayDeviceName;
    if (resolvedName != null &&
        _deviceAntennaPreferences.containsKey(resolvedName)) {
      final savedAntenna = _deviceAntennaPreferences[resolvedName]!;
      _preferences = _preferences.copyWith(
        externalAntenna: savedAntenna,
        externalAntennaSet: true,
      );
      _antennaRestoredFromDevice = true;
      _savePreferences();
      debugLog(
          '[APP] Restored antenna preference for "$resolvedName": ${savedAntenna ? "external" : "device"}');
      notifyListeners();
    }

    if (resolvedName != null &&
        _devicePowerOverrides.containsKey(resolvedName)) {
      final saved = _devicePowerOverrides[resolvedName]!;
      _preferences = _preferences.copyWith(
        powerLevel: readOutput(saved['power_dbm'], saved['powerLevel'] as num),
        txPower: (saved['txPower'] as num).toInt(),
        autoPowerSet: false,
        powerLevelSet: true,
      );
      _powerRestoredFromDevice = true;
      _savePreferences();
      debugLog(
          '[APP] Restored power override for "$resolvedName": ${_preferences.powerDbm} dBm');
      notifyListeners();
    }

    _checkConnectionAccess();
    if (hasApiSession) {
      if (txAllowed && rxAllowed) {
        debugLog('[CONN] Connected with full access (TX + RX allowed)');
      } else if (rxAllowed) {
        debugLog('[CONN] Connected without a flood slot');
      } else {
        debugLog('[CONN] Connected with limited access');
      }

      _sessionZoneCode = _apiService.sessionOrigin ?? zoneCode;
      _sessionGroupCode = zoneGroupCode;

      if (!_preferences.offlineMode) {
        _startZoneRefreshTimer();
      }

      if (!_preferences.offlineMode && _apiService.hasSession) {
        _apiService.enableHeartbeat(
          gpsProvider: () {
            final pos = _gpsService.lastPosition;
            if (pos == null) return null;
            return (lat: pos.latitude, lon: pos.longitude);
          },
        );
        debugLog('[HEARTBEAT] Enabled on connection');
      }

      _startIdleDisconnectTimer();
    } else {
      debugLog('[CONN] Connected without API session (offline mode)');
    }

    final validation = pingValidation;
    if (validation != PingValidation.valid) {
      debugLog('[CONN] Ping validation after connect: $validation');
    }

    // MyMeshMapper account link offer. Strictly non-fatal: it must never
    // block, slow, or fail a connection, so it is fire-and-forget inside its
    // own guard.
    try {
      unawaited(_maybeOfferDeviceLink());
    } catch (e) {
      debugWarn('[ACCOUNT] Link offer failed to start: $e');
    }

    // Heal a stale cache: a portal-side unlink or a revoked token is discovered
    // within the hour instead of never. Non-forced, so the service's own 1/hour
    // throttle bounds the writes this makes to the site-wide auth DB, and it
    // returns immediately when signed out.
    if (!kIsWeb) {
      try {
        unawaited(_portalAccountService.refreshMe());
      } catch (e) {
        debugWarn('[ACCOUNT] Account refresh failed to start: $e');
      }
    }

    // Repeater administrators: refresh the cached claims for this companion.
    // Strictly non-fatal, and skipped on an old server. Auto-reconnects in
    // one session refresh at most every few minutes.
    final now = DateTime.now();
    final session = _apiService.sessionId;
    if (shouldReconcileClaimsOnConnect(
      autoReconnect: _isAutoReconnecting,
      sessionId: session,
      lastSessionId: _lastConnectClaimsReconcileSession,
      lastAt: _lastConnectClaimsReconcileAt,
      now: now,
    )) {
      _lastConnectClaimsReconcileAt = now;
      _lastConnectClaimsReconcileSession = session;
      try {
        unawaited(_reconcileRepeaterClaims(reason: 'connect'));
      } catch (e) {
        debugWarn('[RADMIN] Claims reconcile failed to start: $e');
      }
    } else {
      debugLog('[RADMIN] Claims reconcile skipped on reconnect: refreshed '
          '${now.difference(_lastConnectClaimsReconcileAt!).inSeconds}s ago');
    }

    if (ServerConfig.isAlpha && setupGeneration == _connectGeneration) {
      _antennaSetupGeneration = setupGeneration;
      notifyListeners();
    }
  }

  final _advertCollector = AdvertCollector();
  // In-memory only. Reconnecting replaces PingService during a drive.
  final _driveResponders = <String>{};

  /// Create and wire up unified RX handler
  Future<void> _createUnifiedRxHandler() async {
    debugLog('[APP] Creating unified RX handler');

    // Create TX tracker (stored for use by PingService)
    _txTracker = TxTracker();
    _txTracker!.disableRssiFilter = _preferences.disableRssiFilter;

    // Set CARpeater prefix for pass-through (replaces shouldIgnoreRepeater)
    _txTracker!.carpeaterPrefix = _ownCarpeaterKey;
    _txTracker!.carpeaterKeys = _ownCarpeaterKeys;
    debugLog(
        '[APP] TxTracker.carpeaterPrefix set to ${_pkPrefix(_txTracker!.carpeaterPrefix)}');
    _txTracker!.isRegionalCarpeater =
        (String hopHex) => _regionalCarpeaterFilter.matchesHop(hopHex);

    // Log TX carpeater drops to error log (without navigating to error tab)
    _txTracker!.onCarpeaterDrop = (String repeaterId, String reason) {
      debugLog('[APP] TX carpeater drop: repeater=$repeaterId, reason=$reason');
      logError('TX Echo Dropped\nPossible carpeater: $repeaterId\n$reason',
          severity: ErrorSeverity.warning, autoSwitch: false);
    };
    debugLog('[APP] TxTracker.onCarpeaterDrop callback SET');

    // Create RX logger (stored for use when enabling Discovery Mode)
    _rxLogger = RxLogger(
      // CARpeater prefix for pass-through (replaces shouldIgnoreRepeater)
      carpeaterPrefix: _ownCarpeaterKey,
      isRegionalCarpeater: (String hopHex) =>
          _regionalCarpeaterFilter.matchesHop(hopHex),
      // Immediate observation callback - fires when packet is first validated
      // Creates pin IMMEDIATELY for NEW repeaters (first time in current batch)
      onObservation: (observation) {
        try {
          debugLog(
              '[APP] Immediate RX observation: repeater=${observation.repeaterId}, '
              'snr=${observation.snr ?? 'null'}, location=${observation.lat.toStringAsFixed(5)},${observation.lon.toStringAsFixed(5)}');

          // Log current batch tracking state for debugging
          debugLog(
              '[APP] Current batch tracking: ${_currentBatchRepeaters.length} repeaters: $_currentBatchRepeaters');

          // Check if repeater already has a pin in CURRENT BATCH (not all-time)
          // This allows new pins after batch flushes (25m movement)
          final repeaterKey = observation.repeaterId.toUpperCase();
          if (!_currentBatchRepeaters.contains(repeaterKey)) {
            // First observation in this batch - create pin IMMEDIATELY
            final rxPing = RxPing(
              latitude: observation.lat,
              longitude: observation.lon,
              repeaterId: observation.repeaterId,
              timestamp: DateTime.now(),
              snr: observation.snr ?? 0.0,
              rssi: observation.rssi ?? 0,
              pathHops: observation.displayHops,
            );
            _rxPings.add(rxPing);
            if (_rxPings.length > _maxMapPins) _rxPings.removeAt(0);
            _currentBatchRepeaters.add(repeaterKey);

            // Increment RX count immediately when pin is created (not on batch flush)
            _pingStats = _pingStats.copyWith(rxCount: _pingStats.rxCount + 1);

            debugLog(
                '[APP] Created IMMEDIATE RX pin for repeater: ${observation.repeaterId} '
                'at ${observation.lat.toStringAsFixed(5)},${observation.lon.toStringAsFixed(5)} '
                '(batch tracking: ${_currentBatchRepeaters.length} repeaters, rxCount: ${_pingStats.rxCount})');
            // Update RX overlay slot immediately
            if (observation.snr != null) {
              _updateRxOverlaySlot(repeaterKey, observation.snr!);
            }
            // Play receive sound for new RX observation
            _audioService.playReceiveSound();
            // Record RX event for noise floor graph with location and repeater info
            recordPingEvent(
              PingEventType.rx,
              latitude: observation.lat,
              longitude: observation.lon,
              repeaters: [
                MarkerRepeaterInfo(
                  repeaterId: observation.repeaterId,
                  snr: observation.snr ?? 0.0,
                  rssi: observation.rssi ?? 0,
                ),
              ],
            );
            _notifyMapThrottled();
          } else {
            debugLog(
                '[APP] Repeater ${observation.repeaterId} already has pin in current batch, SNR will update on flush if better');
          }
        } catch (e, stackTrace) {
          debugError('[APP] Error in immediate observation callback: $e');
          debugError('[APP] Stack trace: $stackTrace');
        }
      },

      // Finalized batch callback - fires when batch is flushed (25m or 30s)
      // Updates the current batch's pin SNR to best value, then clears batch tracking
      onRxEntry: (entry) async {
        try {
          debugLog('[APP] ========== BATCH FLUSH CALLBACK ==========');
          debugLog(
              '[APP] Finalized RX entry (best SNR): repeater=${entry.repeaterId}, '
              'snr=${entry.snr ?? 'null'}, location=${entry.lat.toStringAsFixed(5)},${entry.lon.toStringAsFixed(5)}');

          final repeaterKey = entry.repeaterId.toUpperCase();

          // Find the most recent pin for this repeater (created in current batch)
          // Search from end since newest pins are at the end
          int lastPinIndex = -1;
          for (int i = _rxPings.length - 1; i >= 0; i--) {
            if (_rxPings[i].repeaterId.toUpperCase() == repeaterKey) {
              lastPinIndex = i;
              break;
            }
          }

          if (lastPinIndex != -1) {
            // Update the pin's SNR to the best from this batch
            final existingPin = _rxPings[lastPinIndex];
            // Only update if new SNR is non-null and better (null never replaces non-null)
            final shouldUpdateSnr =
                entry.snr != null && entry.snr! > existingPin.snr;
            if (shouldUpdateSnr) {
              // A better SNR updates this batch's pin, not a new observation.
              if (_hiddenMarkerTimes.contains(existingPin.timestamp)) {
                _hiddenMarkerTimes.add(entry.timestamp);
              }
              _rxPings[lastPinIndex] = RxPing(
                latitude: existingPin.latitude, // KEEP batch start location
                longitude: existingPin.longitude, // KEEP batch start location
                repeaterId: entry.repeaterId,
                timestamp: entry.timestamp,
                snr: entry.snr ??
                    existingPin.snr, // UPDATE to best SNR from batch
                rssi: entry.rssi ?? existingPin.rssi,
                pathHops: existingPin.pathHops,
              );
              debugLog(
                  '[APP] Updated RX pin SNR for repeater=${entry.repeaterId}: '
                  '${existingPin.snr.toStringAsFixed(2)} -> ${entry.snr?.toStringAsFixed(2) ?? 'null'}');
            } else {
              debugLog(
                  '[APP] RX pin SNR unchanged for repeater=${entry.repeaterId}: '
                  'batch best ${entry.snr?.toStringAsFixed(2) ?? 'null'} <= pin ${existingPin.snr.toStringAsFixed(2)}');
            }
          } else {
            // Edge case: pin not found (should have been created in onObservation)
            final newRxPing = RxPing(
              latitude: entry.lat,
              longitude: entry.lon,
              repeaterId: entry.repeaterId,
              timestamp: entry.timestamp,
              snr: entry.snr ?? 0.0,
              rssi: entry.rssi ?? 0,
              pathHops: entry.displayHops,
            );
            _rxPings.add(newRxPing);
            if (_rxPings.length > _maxMapPins) _rxPings.removeAt(0);
            debugLog(
                '[APP] Created FALLBACK RX pin for repeater=${entry.repeaterId} '
                'at ${entry.lat.toStringAsFixed(5)},${entry.lon.toStringAsFixed(5)}');
          }

          // Clear from batch tracking - allows new pin in next batch
          final wasPresent = _currentBatchRepeaters.contains(repeaterKey);
          _currentBatchRepeaters.remove(repeaterKey);
          debugLog('[APP] Cleared batch tracking for ${entry.repeaterId}: '
              'wasPresent=$wasPresent, remaining=${_currentBatchRepeaters.length}');

          // Create RxLogEntry for log tab
          final rxLogEntry = RxLogEntry(
            timestamp: entry.timestamp,
            repeaterId: entry.repeaterId,
            snr: entry.snr,
            rssi: entry.rssi,
            pathLength: entry.pathLength,
            header: entry.header,
            latitude: entry.lat,
            longitude: entry.lon,
            pathHops: entry.displayHops,
          );

          // Add to RX log entries
          _rxLogEntries.add(rxLogEntry);
          if (_rxLogEntries.length > _maxLogEntries) _rxLogEntries.removeAt(0);
          _siriObservationRevision++;
          debugLog('[APP] Added RX log entry: repeater=${entry.repeaterId}, '
              'snr=${entry.snr ?? 'null'}, pathLen=${entry.pathLength}');

          // Update RX overlay slot with this RX observation
          if (entry.snr != null) {
            _updateRxOverlaySlot(entry.repeaterId, entry.snr!);
          }

          // Note: RX count is incremented in onObservation when pin is created (immediate feedback)

          // Enqueue to API with formatted heard_repeats string
          // Format: "repeaterId(snr)" e.g. "4e(12.25)" or "4e(null)" for CARpeater pass-through
          final heardRepeats = entry.snr != null
              ? '${entry.repeaterId}(${entry.snr!.toStringAsFixed(2)})'
              : '${entry.repeaterId}(null)';
          await _apiQueueService.enqueueRx(
            latitude: entry.lat,
            longitude: entry.lon,
            heardRepeats: heardRepeats,
            timestamp: entry.timestamp.millisecondsSinceEpoch ~/ 1000,
            repeaterId: entry.repeaterId,
            externalAntenna: _preferences.externalAntenna,
            noiseFloor: _meshCoreConnection?.lastNoiseFloor,
            power: _preferences.powerLevel,
            altitude: entry.altitude.meters,
            altitudeRef: entry.altitude.wireReference,
            altitudeAccuracy: entry.altitude.accuracy,
          );

          // Update UI (throttled — dense mesh RX must not churn the map)
          _notifyMapThrottled();
        } catch (e, stackTrace) {
          debugError('[APP] Error in finalized RX entry callback: $e');
          debugError('[APP] Stack trace: $stackTrace');
        }
      },

      getGpsLocation: () {
        final pos = _gpsService.lastPosition;
        if (pos == null) return null;
        return (
          lat: pos.latitude,
          lon: pos.longitude,
          altitude: _gpsService.fixAltitudeOf(pos),
        );
      },

      // Log carpeater drops to error log (without navigating to error tab)
      onCarpeaterDrop: (String repeaterId, String reason) {
        debugLog('[APP] Carpeater drop: repeater=$repeaterId, reason=$reason');
        logError('RX Dropped\nPossible carpeater: $repeaterId\n$reason',
            severity: ErrorSeverity.warning, autoSwitch: false);
      },

      // Explain RX silence when there's no GPS fix (#340): without this the RX
      // counter quietly stops and the app appears "offline despite Internet".
      onNoGpsDrop: () {
        debugLog('[APP] RX not logged: no GPS fix available');
        logError(
            'RX not logged\nNo GPS fix — waiting for location.\n'
            'Detection resumes automatically once GPS is restored.',
            severity: ErrorSeverity.warning,
            autoSwitch: false);
      },
    );

    // Create packet validator with ALL allowed channels (#wardriving, #testing, #ottawa, Public)
    final allowedChannelsData = ChannelService.getAllowedChannelsForValidator();
    final allowedChannels = <int, ChannelInfo>{};
    for (final entry in allowedChannelsData.entries) {
      allowedChannels[entry.key] = ChannelInfo(
        channelName: entry.value.channelName,
        key: entry.value.key,
        hash: entry.value.hash,
      );
    }
    debugLog(
        '[APP] PacketValidator configured with ${allowedChannels.length} channels: '
        '${allowedChannelsData.values.map((c) => c.channelName).join(', ')}');
    final validator = PacketValidator(
      serverCodec: () => _apiService.receiveCodec,
      allowedChannels: allowedChannels,
      disableRssiFilter: _preferences.disableRssiFilter,
    );

    _rxLogger!.carpeaterKeys = _ownCarpeaterKeys;

    // Create unified handler
    _unifiedRxHandler = UnifiedRxHandler(
      txTracker: _txTracker!,
      rxLogger: _rxLogger!,
      validator: validator,
    );

    final handler = _unifiedRxHandler!;
    handler.onAdvert = (metadata) {
      if (!_autoPingEnabled ||
          _pingService?.autoPingEnabled != true ||
          !isConnected ||
          isPendingDisable ||
          _disconnectCleanupDepth > 0 ||
          _gpsService.isAirborne ||
          _scopeLifecycle.modeSwitching ||
          _isZoneTransferInProgress ||
          _isAutoReconnecting ||
          _liveSessionRecoveryInFlight != null) {
        return;
      }
      final pos = _gpsService.lastPosition;
      final radio = liveRadioConfig;
      if (pos == null ||
          !pos.accuracy.isFinite ||
          !pos.latitude.isFinite ||
          !pos.longitude.isFinite ||
          pos.latitude.abs() > 90 ||
          pos.longitude.abs() > 180 ||
          _gpsService.validatePositionForPing(pos) != null) {
        return;
      }
      final packet = _advertCollector.collect(metadata,
          canQueue: _apiQueueService.canRecordAdvert, isCarpeater: (key) {
        final own = _ownCarpeaterKey;
        return _ownCarpeaterKeys.contains(key.toUpperCase()) ||
            (own != null &&
                PacketValidator.isCarpeaterIdMatch(key, own)) ||
            _regionalCarpeaterFilter.matchesKey(key);
      });
      if (packet == null) return;
      final drive = _currentNoiseFloorSession;
      if (drive?.activity != null && zoneCode != null && zoneName != null) {
        final names = (drive!.activity!['zoneNames'] ??= <String, String>{}) as Map;
        names[zoneCode!.toUpperCase()] = zoneName!;
      }
      unawaited(_apiQueueService.enqueueAdvert(
        driveRef: drive?.driveRef,
        packet: packet,
        latitude: pos.latitude,
        longitude: pos.longitude,
        timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        radioFreq: radio,
        expectedGeneration: _apiQueueService.generation,
      ));
    };

    // Subscribe to LogRxData stream
    _logRxDataSubscription =
        _meshCoreConnection!.logRxDataStream.listen((data) {
      if (identical(handler, _unifiedRxHandler)) {
        handler.handlePacket(data.raw, data.snr, data.rssi);
      }
    });

    // Start listening
    _unifiedRxHandler!.startListening();

    debugLog('[APP] Unified RX handler created and listening');
  }

  Future<bool> _configurePreferredWidths(MeshCoreConnection connection,
      int? mode, bool Function() owns) async {
    bool current() => owns() && !_isDisposed && !_userRequestedDisconnect &&
        identical(connection, _meshCoreConnection);
    if (!current()) return false;
    final supported = mode != null && mode >= 0 && mode <= 2;
    if (!identical(connection, _widthConnection)) {
      _widthConnection = connection;
      _widthSession.connect(
          connection.devicePublicKey?.toUpperCase() ?? connection,
          supported ? mode + 1 : null,
          recovering: _isAutoReconnecting);
      _originalPathHashMode = supported ? _widthSession.original! - 1 : null;
      _hopBytes = supported ? mode + 1 : 1;
    }
    final trace = supported ? _preferences.traceBytes : 1;
    if (_traceHopBytes != trace) _targetRepeaterId = null;
    _traceHopBytes = trace;
    _pingService?.traceHopBytes = trace;
    final desired = _desiredPathBytes;
    _pathApplyFailed = false;
    if (supported) {
      final ok = await _widthSession.apply(
          desired, (bytes) => connection.applyPathWidth(bytes, current));
      if (!current() || desired != _desiredPathBytes) return false;
      if (!ok) {
        _pathApplyFailed = true;
        logError('The radio did not confirm Path Bytes. Reconnect to try again.',
            severity: ErrorSeverity.warning, autoSwitch: false);
        notifyListeners();
        return false;
      }
      _hopBytes = desired;
    } else if (enforceHopBytes) {
      _pendingPathHashWarning =
          (hopBytes: desired, reason: 'firmware_unsupported');
    }
    _pingService?.hopBytes = _hopBytes;
    notifyListeners();
    return true;
  }

  /// Configure multi-byte path hash mode on the radio during connection
  /// Reads device's current mode, determines effective mode, and sends command if needed
  Future<bool> _configurePathHashMode({
    bool Function()? owns,
    bool preserveTraceHopBytes = false,
  }) async {
    bool stillOwns() => owns?.call() ?? true;
    final connection = _meshCoreConnection;
    final deviceInfo = connection?.deviceInfo;
    if (deviceInfo == null) return stillOwns();
    if (!stillOwns()) return false;
    if (ServerConfig.isAlpha) {
      return _configurePreferredWidths(connection!, deviceInfo.pathHashMode, stillOwns);
    }
    final savedTraceHopBytes = _traceHopBytes;

    // Capture what the radio is CURRENTLY doing before resetting to firmware
    // default — during zone transfer this reflects the previous zone's mode
    final currentRuntimeHopBytes = _hopBytes;

    // Keep replacements local until every asynchronous radio operation proves
    // this recovery still owns the companion.
    final originalPathHashMode = deviceInfo.pathHashMode;
    final deviceMode = originalPathHashMode ?? 0;
    final deviceHopBytes = deviceMode + 1;
    var refreshedHopBytes = originalPathHashMode == null ? 1 : deviceHopBytes;
    var refreshedTraceHopBytes = originalPathHashMode == null
        ? 1
        : (deviceHopBytes == 3 ? 4 : deviceHopBytes);

    final policy = resolvePathHashModePolicy(
      deviceHopBytes: deviceHopBytes,
      currentRuntimeHopBytes: currentRuntimeHopBytes,
      enforcedHopBytes: _apiService.apiHopBytes,
      enforceHopBytes: enforceHopBytes,
    );
    final desiredHopBytes = policy.desiredHopBytes;

    if (policy.needsRadioWrite && originalPathHashMode != null) {
      // Need to change the radio's path hash mode
      try {
        await connection!.setPathHashMode(desiredHopBytes - 1);
        if (!stillOwns()) return false;
        refreshedHopBytes = desiredHopBytes;
        if (!preserveTraceHopBytes) {
          refreshedTraceHopBytes = desiredHopBytes == 3 ? 4 : desiredHopBytes;
        }
        debugLog(
            '[PATH] Set path hash mode: radio was $currentRuntimeHopBytes-byte, now $desiredHopBytes-byte (trace: $refreshedTraceHopBytes-byte)');

        // Show warning popup if changing from 1-byte to multi-byte
        if (deviceMode == 0 && desiredHopBytes > 1) {
          final reason = enforceHopBytes
              ? 'set by your regional admin'
              : 'set in your app preferences';
          _pendingPathHashWarning = (hopBytes: desiredHopBytes, reason: reason);
          notifyListeners();
        }
      } catch (e) {
        debugError('[PATH] Failed to set path hash mode: $e');
        return false;
      }
    } else if (originalPathHashMode == null && desiredHopBytes > 1) {
      // Old firmware doesn't support multi-byte paths — warn user, fall back to 1-byte
      debugWarn(
          '[PATH] Device firmware does not report path_hash_mode, cannot set $desiredHopBytes-byte paths');
      if (enforceHopBytes) {
        _pendingPathHashWarning =
            (hopBytes: desiredHopBytes, reason: 'firmware_unsupported');
        notifyListeners();
      }
    } else {
      refreshedHopBytes = desiredHopBytes;
      if (!preserveTraceHopBytes) {
        refreshedTraceHopBytes = desiredHopBytes == 3 ? 4 : desiredHopBytes;
      }
      debugLog(
          '[PATH] Path hash mode OK: radio=$currentRuntimeHopBytes-byte, desired=$desiredHopBytes-byte');
    }
    if (!stillOwns()) return false;
    _originalPathHashMode = originalPathHashMode;
    _hopBytes = refreshedHopBytes;
    if (preserveTraceHopBytes) {
      _traceHopBytes = savedTraceHopBytes;
    } else {
      _traceHopBytes = refreshedTraceHopBytes;
    }
    final pingService = _pingService;
    pingService?.hopBytes = _hopBytes;
    pingService?.traceHopBytes = _traceHopBytes;
    debugLog(
        '[PATH] Refreshed path widths: TX=$_hopBytes-byte, trace=$_traceHopBytes-byte');
    return true;
  }

  /// Restore radio to original path hash mode on clean disconnect
  /// Skipped if the user manually changed the setting — they know what they're doing
  Future<void> _restorePathHashMode() async {
    if (_originalPathHashMode == null) return;

    if (ServerConfig.isAlpha) {
      final connection = _widthConnection;
      if (connection == null || !identical(connection, _meshCoreConnection)) return;
      final ok = await _widthSession.restore((bytes) =>
          connection.applyPathWidth(bytes, () =>
              identical(connection, _meshCoreConnection) && !_isDisposed));
      if (!ok) {
        logError('Could not restore the original Path Bytes. Check the radio setting.',
            severity: ErrorSeverity.warning);
      }
      _widthConnection = null;
      return;
    }
    if (_userChangedPathMode) {
      debugLog(
          '[PATH] User manually changed path mode, not restoring on disconnect');
      _originalPathHashMode = null;
      _userChangedPathMode = false;
      return;
    }

    final originalMode = _originalPathHashMode!;
    final originalHopBytes = originalMode + 1;

    // Compare current runtime mode against what the device had before we changed it
    if (_hopBytes != originalHopBytes) {
      try {
        await _meshCoreConnection?.setPathHashMode(originalMode);
        debugLog(
            '[PATH] Restored path hash mode to original: $originalHopBytes-byte');
      } catch (e) {
        debugError('[PATH] Failed to restore path hash mode: $e');
      }
    } else {
      debugLog(
          '[PATH] Path mode unchanged from original ($originalHopBytes-byte), no restore needed');
    }
    _originalPathHashMode = null;
    _userChangedPathMode = false;
  }

  /// Send path hash mode to radio immediately when user changes setting while connected
  void _applyLivePathHashMode(int newHopBytes) {
    if (_originalPathHashMode == null) {
      // Old firmware — can't send command, show warning
      debugWarn('[PATH] Cannot change path mode: firmware does not support it');
      _pendingPathHashWarning =
          (hopBytes: newHopBytes, reason: 'firmware_unsupported');
      _hopBytes = 1; // Force back to 1
      notifyListeners();
      return;
    }

    _hopBytes = newHopBytes;
    _userChangedPathMode = true;
    _pingService?.hopBytes = newHopBytes;
    // Auto-map trace bytes when TX bytes change (3→4, others stay same)
    final oldTraceHopBytes = _traceHopBytes;
    _traceHopBytes = newHopBytes == 3 ? 4 : newHopBytes;
    _pingService?.traceHopBytes = _traceHopBytes;
    // Clear target repeater if trace bytes changed — old hex ID has wrong byte length
    if (_traceHopBytes != oldTraceHopBytes) {
      _targetRepeaterId = null;
    }
    final mode = newHopBytes - 1; // Convert 1/2/3 → mode 0/1/2
    _meshCoreConnection?.setPathHashMode(mode);
    debugLog(
        '[PATH] User changed path mode to $newHopBytes-byte (trace: $_traceHopBytes-byte, sent to radio)');
    notifyListeners();
  }

  /// Set hop bytes (called from settings UI). Each companion device may differ.
  void setHopBytes(int value) {
    if (ServerConfig.isAlpha) {
      if ((value != 2 && value != 3) || autoPingEnabled ||
          (isConnected && (!supportsMultiBytePaths || enforceHopBytes))) {
        return;
      }
      _preferences = _preferences.copyWith(pathBytes: value);
      _savePreferences();
      if (isConnected) unawaited(_configurePathHashMode());
      notifyListeners();
      return;
    }
    if (value < 1 || value > 3) return;
    if (value == _hopBytes) return;

    if (isConnected) {
      _applyLivePathHashMode(value);
    } else {
      _hopBytes = value;
      notifyListeners();
    }
  }

  /// Set trace hop bytes (called from settings UI). Valid values: 1, 2, 4.
  void setTraceHopBytes(int value) {
    if (ServerConfig.isAlpha) {
      if ((value != 2 && value != 4) || autoPingEnabled ||
          (isConnected && !supportsMultiBytePaths)) {
        return;
      }
      _preferences = _preferences.copyWith(traceBytes: value);
      _savePreferences();
      if (!isConnected) {
        notifyListeners();
        return;
      }
    }
    if (value != 1 && value != 2 && value != 4) return;
    if (value == _traceHopBytes) return;
    _traceHopBytes = value;
    _pingService?.traceHopBytes = value;
    // Clear target repeater — old hex ID has wrong byte length
    _targetRepeaterId = null;
    debugLog('[TRACE] User changed trace bytes to $value');
    notifyListeners();
  }

  /// Pending path hash warning data (for UI to show dialog)
  ({int hopBytes, String reason})? _pendingPathHashWarning;
  ({int hopBytes, String reason})? get pendingPathHashWarning =>
      _pendingPathHashWarning;

  /// Clear the pending warning after UI has shown it
  void clearPathHashWarning() {
    _pendingPathHashWarning = null;
  }

  /// In-flight full-cleanup future so a connection workflow re-run (#500)
  /// can wait for the disconnect-event cleanup to settle before reconnecting.
  /// Cleared on completion so a long-finished cleanup is never mistaken for
  /// one belonging to the current failure.
  Future<void>? _fullCleanupInFlight;

  Future<void> _fullDisconnectCleanup({
    Map<String, dynamic>? releaseExtras,
    bool flushQueue = true,
  }) {
    _siriGpsStart.cancel();
    late final Future<void> cleanup;
    // Counted before the call: its synchronous prefix runs inside it and can
    // already notify.
    _disconnectCleanupDepth++;
    cleanup = _fullDisconnectCleanupImpl(
      releaseExtras: releaseExtras,
      flushQueue: flushQueue,
    ).whenComplete(() {
      if (identical(_fullCleanupInFlight, cleanup)) {
        _fullCleanupInFlight = null;
      }
      _disconnectCleanupDepth--;
      if (!_isDisposed) _syncGpsWithPolicy('disconnect cleanup done');
    });
    _fullCleanupInFlight = cleanup;
    return cleanup;
  }

  /// A connect is running or has connected.
  bool get _connectLive =>
      _isConnecting || _connectionStep == ConnectionStep.connected;

  Future<void> _fullDisconnectCleanupImpl({
    Map<String, dynamic>? releaseExtras,
    bool flushQueue = true,
  }) async {
    _finishLiveActivitySession();
    // Guard against double cleanup (e.g., reconnect timeout + BLE disconnect event)
    if (_connectionStep == ConnectionStep.disconnected) {
      debugLog('[CONN] Already disconnected, skipping duplicate cleanup');
      return;
    }
    _cancelPendingAutoPingRestore();
    _scopeLifecycle.onEvent(ScopeStopEvent.disconnectCleanup);
    _isConnecting = false;
    _connectionStep = ConnectionStep.disconnected;
    // Connect is enabled again from here, so a connect the user starts during
    // the awaits below can install its own connection before this cleanup
    // ends. The end disposes only what is current now (see there).
    final cleanupGeneration = _connectGeneration;
    final cleanupConnection = _meshCoreConnection;
    final cleanupPingService = _pingService;
    final cleanupTransport = _activeTransport;
    final cleanupTransportSubscription = _transportConnectionSubscription;

    // Cancel any active zone grace period
    _cancelZoneGraceTimers();
    _isInZoneGracePeriod = false;
    _zoneGraceSecondsRemaining = 0;
    _autoPingWasEnabledBeforeGrace = false;

    _apiService.disableHeartbeat();
    debugLog('[CONN] Heartbeat disabled due to disconnect');

    // Stop zone refresh timer
    _stopZoneRefreshTimer();

    // Stop auto-ping timers
    _autoPingTimer.stop();
    _rxWindowTimer.stop();
    _cooldownTimer.stop();
    if (_autoPingEnabled) {
      if (!_userRequestedDisconnect) {
        _playDisconnectAlert(DateTime.now());
      }
      _autoPingEnabled = false;
      _resetIdleAutoStop();
      debugLog('[AUTO] Auto-ping disabled due to disconnect');
    }

    await _stopAndSettlePings();
    // End noise floor session on BLE disconnect
    await _endNoiseFloorSession();

    // Stop RX logger
    try {
      await _rxLogger?.stopWardriving(trigger: 'ble_disconnect');
    } catch (e) {
      debugError('[RX LOG] Final RX flush after radio loss failed: $e');
    }

    // Save offline pings, as disconnect() does. The noise floor session above
    // is already stored, so skipping this left a drive in History with no
    // offline file once the unsaved pings were gone (no-op with no pings).
    await _saveOfflineSession();

    // Force upload any pending items BEFORE releasing session
    if (flushQueue && _apiService.hasSession && !_preferences.offlineMode) {
      await _finishOnlineUploads();
    } else if (_apiService.hasSession) {
      debugLog('[CONN] Dropping the preserved API queue without a flush');
    }

    // Clear any remaining items and stop batch timer
    await _apiQueueService.clearOnDisconnect();

    // Release API session (best effort - don't block on failure).
    // A connect the user started during the awaits above may already hold
    // the session (the server hands the same key the same id), so only
    // release it when nothing has connected since this cleanup began. An
    // unreleased session expires on the server.
    final releaseOwned = cleanupOwnsCurrentConnection(
      cleanupGeneration: cleanupGeneration,
      currentGeneration: _connectGeneration,
      newerConnectLive: _connectLive,
    );
    if (!releaseOwned && _apiService.hasSession) {
      debugLog('[CONN] Not releasing the API session: a newer connect owns it');
    }
    if (releaseOwned && _devicePublicKey != null && _apiService.hasSession) {
      debugLog('[CONN] Releasing API session due to disconnect');
      try {
        await _apiService.requestAuth(
          reason: 'disconnect',
          publicKey: _devicePublicKey!,
          extras: releaseExtras,
        );
        debugLog('[CONN] API session released successfully');
      } catch (e) {
        debugError('[CONN] Failed to release API session: $e');
      }
    }

    _forgetProfile();
    _syncRecentCoverage(sessionEnded: true);

    _clearOverlayState();

    await closeRepeaterAdminSession();

    if (cleanupOwnsCurrentConnection(
      cleanupGeneration: cleanupGeneration,
      currentGeneration: _connectGeneration,
      newerConnectLive: _connectLive,
    )) {
      // Nothing is connected or connecting since the cleanup started, so
      // what is current is this cleanup's to dispose, and so is anything it
      // started with that a failed connect has since swapped out.
      if (!identical(_meshCoreConnection, cleanupConnection)) {
        cleanupConnection?.dispose();
      }
      if (!identical(_pingService, cleanupPingService)) {
        cleanupPingService?.dispose();
      }
      if (!identical(
          _transportConnectionSubscription, cleanupTransportSubscription)) {
        cleanupTransportSubscription?.cancel();
      }
      if (cleanupTransport != null &&
          cleanupTransport != _bluetoothService &&
          !identical(_activeTransport, cleanupTransport)) {
        cleanupTransport.dispose();
      }
      _meshCoreConnection?.dispose();
      _meshCoreConnection = null;
      _pingService?.dispose();
      _pingService = null;

      // Clean up non-BLE transport
      _transportConnectionSubscription?.cancel();
      _transportConnectionSubscription = null;
      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;
    } else {
      // A connect started during this cleanup owns the current objects.
      // Dispose only the ones this cleanup started with, where the new
      // connect has not taken them over (the shared BLE service, say).
      debugLog('[CONN] A newer connect started during disconnect cleanup, '
          'leaving its connection alone');
      if (!identical(_meshCoreConnection, cleanupConnection)) {
        cleanupConnection?.dispose();
      }
      if (!identical(_pingService, cleanupPingService)) {
        cleanupPingService?.dispose();
      }
      if (!identical(
          _transportConnectionSubscription, cleanupTransportSubscription)) {
        cleanupTransportSubscription?.cancel();
      }
      if (cleanupTransport != null &&
          cleanupTransport != _bluetoothService &&
          !identical(_activeTransport, cleanupTransport)) {
        cleanupTransport.dispose();
      }
    }

    // A reconnect keeps the foreground service running (see
    // _startAutoReconnect), and nothing else stops it once the reconnect is
    // given up, or when a drop skips the reconnect (USB, no remembered
    // radio). Stop it last, after the queue upload and session release above,
    // so the process is not frozen in the background halfway through them.
    // Android's session service runs for the whole radio session, so it stays
    // up when the session carries on past this cleanup (a connect re-run).
    if (shouldStopServiceAtCleanupEnd(
      followsConnection: BackgroundServiceManager.followsConnection,
      sessionActive: _sessionActive,
    )) {
      await BackgroundServiceManager.stopService();
    }
  }

  /// A queue write already in progress owns the TX completion gate. Stop
  /// the scheduler first and join that write before replacing its session.
  Future<bool> _stopAndSettlePings(
      {PingService? service, bool crossingBorder = false}) async {
    final target = service ?? _pingService;
    if (target == null) return true;
    try {
      await target
          .forceDisableAutoPing(crossingBorder: crossingBorder)
          .timeout(const Duration(seconds: 5));
      await target.waitForTxWindow().timeout(const Duration(seconds: 5));
      return true;
    } on TimeoutException {
      if (identical(target, _pingService)) _apiService.pauseTransmissions();
      logError(
          'Could not finish the pending radio observation. Check storage.');
      return false;
    }
  }

  /// A drop can interrupt the last echo window or even the last preflight.
  /// The reconnect lane owns the terminal action while the link is down.
  @visibleForTesting
  Future<bool> settleReconnectPings(PingService? service) async {
    final owner = _apiService.driveOwner;
    final session = _apiService.sessionId;
    if (!await _stopAndSettlePings(service: service)) return false;
    if (owner == null ||
        owner != _apiService.driveOwner ||
        session != _apiService.sessionId) {
      return true;
    }
    if (_apiService.pingCounter < 2047 &&
        service?.exhaustedSession != session) {
      return true;
    }
    logError(_getErrorMessage('session_limit', null),
        severity: ErrorSeverity.warning);
    return false;
  }

  bool get _mayRestoreAuto =>
      _autoPingEnabled &&
      !_autoPingStopping &&
      _pingService?.resumeAfterDrop == true;

  /// Start auto-reconnect after unexpected transport disconnect
  Future<void> _startAutoReconnect() async {
    final resume = _mayRestoreAuto;
    _siriGpsStart.cancel();
    // Counted at the drop, before the waits below.
    final keepsDropping = _reconnectFlapGuard.onDrop(DateTime.now());
    _scopeLifecycle.onEvent(ScopeStopEvent.autoReconnect);
    _invalidateLiveSessionRecovery();
    await _waitForLiveSessionRecovery();
    // Defensive: cancel zone grace period if active
    if (_isInZoneGracePeriod) {
      _cancelZoneGraceTimers();
      _isInZoneGracePeriod = false;
      _zoneGraceSecondsRemaining = 0;
      _autoPingWasEnabledBeforeGrace = false;
    }
    _cancelPendingAutoPingRestore();
    _cancelIdleDisconnectTimer();
    _isAutoReconnecting = true;
    _reconnectAttempt = 0;
    _reconnectBudgetSpent = false;
    _reconnectStartedAt = DateTime.now();
    _connectionStep = ConnectionStep.reconnecting;

    // Remember auto-ping state before cleanup
    _autoPingWasEnabled = resume && _mayRestoreAuto;
    _autoModeBeforeReconnect = _autoMode;

    // Stop auto-ping timers (don't dispose)
    _autoPingTimer.stop();
    _rxWindowTimer.stop();
    _cooldownTimer.stop();
    _autoPingEnabled = false;
    // A transport failure is not evidence of movement.
    if (!ServerConfig.isAlpha) _resetIdleAutoStop();

    // Stop heartbeat
    _apiService.disableHeartbeat();

    // Preserve noise floor session for continuation after reconnect
    // (will be ended by _fullDisconnectCleanup if reconnect fails)

    // The terminal counter wins over a reconnect restore. The abandon
    // path flushes and releases the session on the already-dead link.
    final resumeDrive = await settleReconnectPings(_pingService);
    if (!_isAutoReconnecting || _isDisposed || _userRequestedDisconnect) return;
    if (!resumeDrive) {
      _abandonAutoReconnect(alert: false);
      return;
    }
    await _rxLogger?.stopWardriving(trigger: 'reconnect');

    // KEEP the foreground service running. On Android it is the only thing
    // holding the process alive, and stopping it here froze the app within
    // about three seconds: every Dart timer stalled with it, including the 30
    // second timeout armed below, so a reconnect that should have given up
    // after 30 seconds gave up 18 to 21 minutes later, when the user picked
    // the phone back up. That is what played the disconnect alert on return
    // to the car instead of at the radio going out of range. The abandon path
    // stops the service through _fullDisconnectCleanup, and a success that
    // restores auto-ping updates this notification rather than starting a
    // second service. The notification reads Reconnecting from here (see
    // _serviceNotificationNow).
    final reconnecting = _serviceNotificationNow();
    await BackgroundServiceManager.updateNotification(
      title: reconnecting.title,
      body: reconnecting.body,
      keepAwake: _keepServiceAwake,
    );

    // Clean up dead BLE-dependent objects
    _logRxDataSubscription?.cancel();
    _logRxDataSubscription = null;
    _unifiedRxHandler?.dispose();
    _unifiedRxHandler = null;
    _txTracker = null;
    _rxLogger = null;
    await _noiseFloorSubscription?.cancel();
    _noiseFloorSubscription = null;
    await _batterySubscription?.cancel();
    _batterySubscription = null;
    // Before the connection is disposed, so the session's own
    // abortPendingAdmin() still has a live object to abort against. A
    // successful reconnect closes nothing of its own, so without this a BLE
    // flap left the session holding a disposed connection and the ping
    // controls locked for the rest of the run.
    await closeRepeaterAdminSession();
    _meshCoreConnection?.dispose();
    _meshCoreConnection = null;
    _pingService?.dispose();
    _pingService = null;

    // Do NOT release API session or clear API queue
    debugLog(
        '[CONN] Auto-reconnect: preserved API session, cleaned up BLE objects');

    notifyListeners();

    // Airborne block: never retry into a flight. This sits below the prep so
    // the abandonment sees the same state as a timeout or max-attempts one
    // (foreground service stopped, RX-side objects disposed); at the top of
    // the method _fullDisconnectCleanup would have left both behind.
    if (_gpsService.isAirborne) {
      debugLog('[CONN] Not auto-reconnecting: GPS says aircraft');
      _abandonAutoReconnectForAirborne();
      return;
    }

    // A link that reconnects and drops again within seconds, time after time,
    // would otherwise loop for as long as the user let it, with no alert.
    if (keepsDropping) {
      debugWarn('[CONN] Radio dropped ${_reconnectFlapGuard.flaps} times in '
          'a row within ${_reconnectFlapGuard.window.inSeconds}s of '
          'reconnecting, giving up');
      logError(
          'Disconnected: the radio kept dropping right after reconnecting. '
          'Check its power and battery.',
          severity: ErrorSeverity.error);
      _abandonAutoReconnect();
      return;
    }

    // Start overall timeout
    _reconnectTimeoutTimer = Timer(_autoReconnectBudget, () {
      final armed = _reconnectStartedAt;
      final late = armed == null
          ? ''
          : ' (armed ${DateTime.now().difference(armed).inSeconds}s ago)';
      debugLog('[CONN] Auto-reconnect timed out after '
          '${_autoReconnectBudget.inSeconds}s$late');
      if (reconnectBudgetGivesConnectGrace(
          connectInFlight: _reconnectConnectInFlight != null,
          graceUsed: _reconnectBudgetSpent)) {
        _reconnectBudgetSpent = true;
        debugLog('[CONN] A connect is still in flight, giving it '
            '${_reconnectInFlightGrace.inSeconds}s more');
        _reconnectTimeoutTimer = Timer(_reconnectInFlightGrace, () {
          debugLog('[CONN] Auto-reconnect grace ran out');
          _abandonAutoReconnect();
        });
        return;
      }
      _abandonAutoReconnect();
    });

    // Start first attempt
    _attemptReconnect();
  }

  /// Attempt a single reconnection
  void _attemptReconnect() {
    if (_reconnectBudgetSpent) {
      debugLog('[CONN] Auto-reconnect: budget spent, not retrying');
      _abandonAutoReconnect();
      return;
    }
    if (_reconnectAttempt >= _maxReconnectAttempts) {
      debugLog(
          '[CONN] Auto-reconnect: max attempts reached ($_maxReconnectAttempts)');
      _abandonAutoReconnect();
      return;
    }

    _reconnectAttempt++;
    debugLog(
        '[CONN] Auto-reconnect attempt $_reconnectAttempt of $_maxReconnectAttempts');
    notifyListeners();

    _reconnectTimer = Timer(_reconnectDelay, () async {
      if (!_isAutoReconnecting) return; // Cancelled while waiting
      if (_gpsService.isAirborne) {
        debugLog('[CONN] Auto-reconnect abandoned: GPS says aircraft');
        _abandonAutoReconnectForAirborne();
        return;
      }
      // Cheap re-read, no prompt: the session started precise, so this only
      // catches Precise Location turned off while the radio was away.
      final precise = await _preciseLocationGate.allowsConnect(
        platform: PreciseLocationGate.currentPlatform,
        simulatorEnabled: _gpsService.isSimulatorEnabled,
        canPrompt: false,
        entry: 'auto-reconnect',
      );
      if (!_isAutoReconnecting) return; // Cancelled during the read
      if (!precise) {
        _abandonAutoReconnectForImpreciseLocation();
        return;
      }

      final attempt = _ReconnectConnectAttempt();
      try {
        debugLog(
            '[CONN] Auto-reconnect: calling reconnectToRememberedDevice()');
        _reconnectConnectInFlight = attempt;
        try {
          await reconnectToRememberedDevice();
        } finally {
          if (identical(_reconnectConnectInFlight, attempt)) {
            _reconnectConnectInFlight = null;
          }
        }

        // Timeout or cancel fired while connection was in-flight. Disconnect
        // an orphaned connection, but only one that is this attempt's own:
        // after a cancel the user may already be on a newer connection, and
        // a newer reconnect may own the state by now.
        if (attempt.abandonedAtGeneration != null || !_isAutoReconnecting) {
          if (shouldDisconnectOrphanedReconnect(
            abandonedAtGeneration: attempt.abandonedAtGeneration,
            currentGeneration: _connectGeneration,
            connected: _connectionStep == ConnectionStep.connected,
          )) {
            debugLog(
                '[CONN] Auto-reconnect completed after timeout — disconnecting orphaned connection');
            disconnect();
          } else {
            debugLog('[CONN] Auto-reconnect attempt ended after the '
                'reconnect was over, leaving the current connection alone');
          }
          return;
        }

        // If we get here and connection step is 'connected', success!
        if (_connectionStep == ConnectionStep.connected) {
          debugLog(
              '[CONN] Auto-reconnect succeeded on attempt $_reconnectAttempt');
          await _onReconnectSuccess();
        } else if (attempt.needsPairing) {
          debugLog('[CONN] Stopping reconnect until the companion is paired');
          _abandonAutoReconnect();
        } else if (_isAutoReconnecting) {
          // Connection failed but didn't throw - try again
          debugLog(
              '[CONN] Auto-reconnect: connection did not complete, retrying...');
          _connectionStep = ConnectionStep.reconnecting;
          notifyListeners();
          _attemptReconnect();
        }
      } catch (e) {
        debugError(
            '[CONN] Auto-reconnect attempt $_reconnectAttempt failed: $e');
        if (attempt.abandonedAtGeneration == null && _isAutoReconnecting) {
          // Reset step back to reconnecting for UI
          _connectionStep = ConnectionStep.reconnecting;
          _connectionError = null;
          notifyListeners();
          _attemptReconnect();
        }
      }
    });
  }

  /// Start 15-minute idle disconnect timer.
  /// Fires if user does not send a manual ping or start auto-ping within 15 minutes.
  void _startIdleDisconnectTimer() {
    _idleDisconnectTimer?.cancel();
    _idleDisconnectTimer = Timer(_idleDisconnectTimeout, () {
      if (!isConnected || _autoPingEnabled) return;
      debugLog('[IDLE] 15-minute idle timeout reached — disconnecting');
      logError('Disconnected: 15 minutes of inactivity',
          severity: ErrorSeverity.warning);
      disconnect();
    });
    debugLog(
        '[IDLE] Idle disconnect timer started (${_idleDisconnectTimeout.inMinutes} min)');
  }

  /// Cancel the idle disconnect timer
  void _cancelIdleDisconnectTimer() {
    if (_idleDisconnectTimer != null) {
      _idleDisconnectTimer!.cancel();
      _idleDisconnectTimer = null;
      debugLog('[IDLE] Idle disconnect timer cancelled');
    }
  }

  /// Called when auto-reconnect succeeds
  Future<void> _onReconnectSuccess() async {
    _reconnectFlapGuard.onReconnectSuccess(DateTime.now());
    // Cancel timers
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectTimeoutTimer?.cancel();
    _reconnectTimeoutTimer = null;

    // The connect workflow's step 6 POSTs /auth on every reconnect (the
    // server reuses a live session, else mints one), so an online reconnect
    // lands with a session and this branch is not taken. It is the backstop
    // for the one state that must never persist: connected, online, and no
    // session (a group handoff superseded in its release-to-mint gap). Ends
    // as the abandon path does when the session cannot be had, before the
    // reconnect state below is cleared so that path sees it as today.
    if (!_preferences.offlineMode && !_apiService.hasSession) {
      if (!await _reacquireSessionAfterReconnect()) return;
    }

    final wasAutoPing = _autoPingWasEnabled;
    final previousMode = _autoModeBeforeReconnect;

    // Clear reconnect state
    _isAutoReconnecting = false;
    _reconnectAttempt = 0;
    _reconnectBudgetSpent = false;
    _reconnectStartedAt = null;
    _autoPingWasEnabled = false;

    debugLog(
        '[CONN] Auto-reconnect complete, restoring state (autoPing=$wasAutoPing, mode=$previousMode)');

    // Restore auto-ping if it was active
    if (wasAutoPing) {
      final restoreGeneration = _reconnectRestoreGeneration;
      // Use a short delay to ensure connection is fully set up
      _restoreAutoPingTimer?.cancel();
      _restoreAutoPingTimer = Timer(const Duration(milliseconds: 500), () {
        _restoreAutoPingTimer = null;
        if (_isDisposed ||
            restoreGeneration != _reconnectRestoreGeneration ||
            _userRequestedDisconnect ||
            _connectionStep != ConnectionStep.connected ||
            _pingService == null) {
          debugLog(
              '[CONN] Skipping delayed auto-ping restore (stale or disconnected state)');
          return;
        }

        if (!_autoPingEnabled) {
          _cooldownTimer.stop();
          _pingService!.clearCooldown();
          toggleAutoPing(previousMode, restore: true);
          debugLog(
              '[CONN] Auto-ping restored after reconnect (mode=$previousMode)');
        }
      });
    } else {
      // iOS: no auto-ping to restore, so nothing needs the per-mode service
      // any more. _startAutoReconnect deliberately left it running to keep
      // the process alive through the reconnect window; without this it
      // would sit there for a link that is already back up. Android's session
      // service runs for the whole connection, and the notify below turns its
      // notification back to Connected.
      if (!BackgroundServiceManager.followsConnection) {
        unawaited(BackgroundServiceManager.stopService());
      }
      // No auto-ping to restore — start idle timer
      _startIdleDisconnectTimer();
    }

    notifyListeners();
  }

  /// Re-acquires an API session for a reconnected radio that has none, the
  /// way a live session is replaced (`_mintAndApplyReplacementSession`, the
  /// recovery's and the handoff's back half), then re-arms what the connect
  /// path's session branch arms: session zone, zone refresh timer, keepalive.
  /// False means the reconnect ended here (or was superseded): with the
  /// radio still connected, through the live-link path; with the link gone,
  /// by handing back to the ordinary auto-reconnect.
  Future<bool> _reacquireSessionAfterReconnect() async {
    final connection = _meshCoreConnection;
    final publicKey = _devicePublicKey;
    final zone = zoneCode;
    if (connection == null ||
        publicKey == null ||
        zone == null ||
        zone.isEmpty) {
      debugError('[CONN] Reconnected without an API session and no zone to '
          're-join: ending the session');
      await _abandonReconnectOnLiveLink(
          'no region to re-join after reconnecting');
      return false;
    }
    debugWarn('[CONN] Reconnected without an API session: re-acquiring one '
        'in $zone');
    // _ownsSessionRecovery reads !_isAutoReconnecting, which is still set
    // here on purpose (the abandon path reads the reconnect state), so the
    // ownership test is the reconnect's own.
    bool owns() =>
        !_isDisposed &&
        _isAutoReconnecting &&
        _hasUploadAccess &&
        !_userRequestedDisconnect &&
        !_preferences.offlineMode &&
        _connectionStep == ConnectionStep.connected &&
        identical(_meshCoreConnection, connection) &&
        _devicePublicKey == publicKey;
    final result = await _mintAndApplyReplacementSession(
      connection: connection,
      publicKey: publicKey,
      iataCode: zone,
      owns: owns,
      tag: '[CONN]',
      what: 'reconnect',
    );
    // The step does not change on a transport drop, and the BLE listener
    // leaves a drop alone while _isAutoReconnecting is set (an attempt's own
    // failure is the usual cause), so a link lost during the POST above is
    // read off the transport itself rather than off owns().
    final linkUp =
        _activeTransport?.connectionStatus == ConnectionStatus.connected;
    switch (reconnectBackstopOutcome(
      superseded: result == SessionRecoveryResult.superseded,
      minted: result == SessionRecoveryResult.recovered,
      linkUp: linkUp,
    )) {
      case ReconnectBackstopOutcome.superseded:
        return false;
      case ReconnectBackstopOutcome.handBackToReconnect:
        debugWarn('[CONN] Link dropped while re-acquiring a session after '
            'reconnect (mint ${result.name}): reconnecting again');
        await _restartAutoReconnectAfterBackstop();
        return false;
      case ReconnectBackstopOutcome.abandonOnLiveLink:
        debugError('[CONN] Could not re-acquire a session after reconnect: '
            'ending the session');
        await _abandonReconnectOnLiveLink(
            'could not re-acquire a session after reconnecting');
        return false;
      case ReconnectBackstopOutcome.restore:
        break;
    }
    _sessionZoneCode = _apiService.sessionOrigin ?? zone;
    _sessionGroupCode = zoneGroupCode;
    _startZoneRefreshTimer();
    _apiService.enableHeartbeat(
      gpsProvider: () {
        final pos = _gpsService.lastPosition;
        if (pos == null) return null;
        return (lat: pos.latitude, lon: pos.longitude);
      },
    );
    debugLog('[CONN] Session re-acquired after reconnect in $zone');
    return true;
  }

  /// Ends a reconnect that landed with the radio connected but no session,
  /// the way a failed visible transfer's auth does: through `disconnect()`,
  /// which deletes the channel while BLE is still up (Rule 8), restores the
  /// radio's name and path mode, and closes the transport.
  /// `_abandonAutoReconnect` assumes a dead link and does none of that, so
  /// taken here it showed Disconnected with the radio still connected and
  /// the channel still on it, and a later Connect could stumble on the open
  /// link. The abandon's alert is kept, dated to the drop as there, and the
  /// reason goes to the error log so the user learns why the session ended.
  Future<void> _abandonReconnectOnLiveLink(String why) async {
    if (_autoPingWasEnabled) {
      _playDisconnectAlert(_reconnectStartedAt ?? DateTime.now());
    }
    logError('Disconnected: $why', severity: ErrorSeverity.error);
    await disconnect();
  }

  /// Hands a reconnect whose link dropped during the session backstop back
  /// to the ordinary auto-reconnect. The BLE listener already saw the drop
  /// and, with `_isAutoReconnecting` still set, left it to an attempt that
  /// was no longer running, and `_onReconnectSuccess` cancelled the reconnect
  /// timers before the backstop ran, so nothing else restarts it. The
  /// auto-ping state captured at the original drop is carried over:
  /// `_startAutoReconnect` reads it from `_autoPingEnabled`, which the
  /// backstop never got as far as restoring.
  Future<void> _restartAutoReconnectAfterBackstop() async {
    final wasAutoPing = _autoPingWasEnabled;
    final previousMode = _autoModeBeforeReconnect;
    _isAutoReconnecting = false;
    _reconnectAttempt = 0;
    await _startAutoReconnect();
    // The airborne branch inside abandons at once and has already cleared
    // this state; only a reconnect that is actually running takes it back.
    if (_isAutoReconnecting) {
      _autoPingWasEnabled = wasAutoPing;
      _autoModeBeforeReconnect = previousMode;
    }
  }

  /// Cancel auto-reconnect (called from UI cancel button)
  void cancelAutoReconnect() {
    debugLog('[CONN] Auto-reconnect cancelled by user');
    // The user ended it, so the "stopped unexpectedly" alert would be wrong.
    _abandonAutoReconnect(alert: false);
  }

  /// Abandon auto-reconnect and do full cleanup. [releaseExtras] rides on the
  /// session release; [flushQueue] false drops the preserved queue instead of
  /// uploading it first. [alert] false skips the disconnect alert (a user
  /// cancel).
  void _abandonAutoReconnect({
    bool alert = true,
    Map<String, dynamic>? releaseExtras,
    bool flushQueue = true,
  }) {
    // Cancel timers
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectTimeoutTimer?.cancel();
    _reconnectTimeoutTimer = null;
    _cancelPendingAutoPingRestore();
    _reconnectBudgetSpent = false;

    // Supersede a connect still in flight, so that when it ends it touches
    // nothing a newer connection owns (the shared BLE transport, the step).
    final inFlight = _reconnectConnectInFlight;
    _reconnectConnectInFlight = null;
    if (inFlight != null) {
      _connectGeneration++;
      inFlight.abandonedAtGeneration = _connectGeneration;
      _bleTransportConnecting = false;
      // The reconnect's prep already disposed the connection from before the
      // drop, so one here is the stale attempt's own. Dispose it now, not at
      // the end of the cleanup below: that is several awaits away (queue
      // flush, session release), and until then a failing workflow would
      // still disconnect the shared transport, dropping a connect the user
      // starts meanwhile, and its frames would go out on that new link.
      final stale = _meshCoreConnection;
      if (stale != null) {
        debugLog('[CONN] Disposing the abandoned reconnect\'s connection');
        _meshCoreConnection = null;
        stale.dispose();
      }
    }

    // Alert if auto-ping was running before disconnect. Dated to the BLE drop,
    // not to now: this runs off the 30 second timeout, which does not tick
    // while the OS has the process frozen.
    final droppedAt = _reconnectStartedAt ?? DateTime.now();
    if (alert && _autoPingWasEnabled) {
      _playDisconnectAlert(droppedAt);
    }

    // Clear reconnect state
    _isAutoReconnecting = false;
    _reconnectAttempt = 0;
    _reconnectStartedAt = null;
    _autoPingWasEnabled = false;
    _reconnectFlapGuard.reset();

    // Reset antenna and power settings so user must choose again on next connect
    _antennaRestoredFromDevice = false;
    _powerRestoredFromDevice = false;
    _preferences = _preferences.copyWith(
        externalAntenna: false, externalAntennaSet: false);
    _savePreferences();

    _forgetProfile();

    // Do full disconnect cleanup (releases API session, etc.)
    _fullDisconnectCleanup(
        releaseExtras: releaseExtras, flushQueue: flushQueue);

    // After the cleanup's synchronous start has marked the step disconnected,
    // so the drop this causes on a half-open link reads as already handled.
    // The cleanup leaves a BLE link up (it only disposes other transports),
    // and the stale connect would otherwise finish onto it or keep it open.
    if (inFlight != null &&
        _rememberedDevice?.transportType == TransportType.ble) {
      debugLog('[CONN] Cancelling the in-flight reconnect connect');
      unawaited(_bluetoothService.cancelConnect().catchError((Object e) {
        debugWarn('[CONN] Cancelling the in-flight reconnect failed: $e');
      }));
    }
    notifyListeners();
  }

  /// Abandon a reconnect because the phone is in an aircraft: the same alert,
  /// error-log entry and release telemetry as _endSessionForAirborne, and the
  /// preserved queue is dropped rather than flushed, as disconnect() does.
  void _abandonAutoReconnectForAirborne() {
    final info = _airborneReleaseInfo();
    debugError(
        '[GPS] Airborne detected (${info.detail}), abandoning auto-reconnect');
    // _abandonAutoReconnect only alerts when auto-ping was running.
    if (!_autoPingWasEnabled) {
      _playDisconnectAlert(_reconnectStartedAt ?? DateTime.now());
    }
    logError(
        'Session ended: wardriving from an aircraft is not allowed\n${info.detail}');
    _abandonAutoReconnect(releaseExtras: info.extras, flushQueue: false);
  }

  /// Disconnect from current device.
  ///
  /// [flushQueue] uploads what is still queued before the session is
  /// released: the user's own Disconnect and Close App set it. Teardowns the
  /// server or a block forced (session error, maintenance, airborne) leave it
  /// off, so their queue is dropped as before.
  Future<void> disconnect({
    bool closeApp = true,
    Map<String, dynamic>? releaseExtras,
    bool flushQueue = false,
  }) async {
    final serverRevision = ServerConfig.revision.value;
    var refreshReleasedSlot = false;
    _siriGpsStart.cancel();
    if (_verifying) {
      cancelVerification();
    } else {
      _verificationAttempt++;
    }
    try {
      _finishLiveActivitySession();
      _invalidateLiveSessionRecovery();
      // Mark as user-requested so BLE disconnect listener doesn't trigger auto-reconnect
      _userRequestedDisconnect = true;

      // Immediate UI feedback
      _connectionStep = ConnectionStep.disconnecting;
      notifyListeners();

      // Release the sign gate before any teardown write (advert-name restore,
      // path-hash restore, flood scope) is parked behind it.
      // Ahead of the recovery wait below, not after it: the wait can take
      // seconds, and a live sign holding the gate for all of them is exactly
      // what aborting first is meant to prevent.
      _meshCoreConnection?.abortPendingSign();
      _meshCoreConnection?.abortPendingAdmin();
      _scopeLifecycle.onEvent(ScopeStopEvent.userDisconnect);
      // awaitSessionRecoveryBounded swallows its own timeout but rethrows
      // anything else, and a recovery that throws must never abandon the
      // teardown with the radio still up: the user asked to disconnect.
      try {
        await _waitForLiveSessionRecovery();
      } catch (e) {
        debugWarn('[SESSION] recovery wait failed, continuing disconnect: $e');
      }

      await closeRepeaterAdminSession();

      // Cancel idle disconnect timer
      _cancelIdleDisconnectTimer();

      // Cancel any active auto-reconnect
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _reconnectTimeoutTimer?.cancel();
      _reconnectTimeoutTimer = null;
      _cancelPendingAutoPingRestore();
      _isAutoReconnecting = false;
      // An attempt still in flight may close what it connects, but not a
      // connection the user starts after this (that bumps the generation).
      _reconnectConnectInFlight?.abandonedAtGeneration ??= _connectGeneration;
      _reconnectAttempt = 0;
      _reconnectStartedAt = null;
      _autoPingWasEnabled = false;
      _reconnectFlapGuard.reset();

      // Cancel any active zone grace period
      _cancelZoneGraceTimers();
      _isInZoneGracePeriod = false;
      _zoneGraceSecondsRemaining = 0;
      _autoPingWasEnabledBeforeGrace = false;

      // Disable heartbeat immediately on disconnect
      _apiService.disableHeartbeat();

      // Stop zone refresh timer
      _stopZoneRefreshTimer();

      // Stop auto-ping if running (before releasing session)
      await _stopAndSettlePings();
      if (_autoPingEnabled) {
        _autoPingEnabled = false;
        _resetIdleAutoStop();
      }

      // End noise floor session on disconnect
      await _endNoiseFloorSession();

      // Stop iOS's per-mode service. Android's session service stops once the
      // session is over (below), after the upload and the session release, so
      // the process is not frozen halfway through them.
      if (!BackgroundServiceManager.followsConnection) {
        await BackgroundServiceManager.stopService();
      }

      // Stop all countdown timers
      _cooldownTimer.stop();
      _autoPingTimer.stop();
      _rxWindowTimer.stop();

      // Stop RX wardriving if active (flushes batches to queue). Awaited so the
      // batches are queued before the upload below; a failed flush must not
      // abandon the teardown.
      try {
        await _rxLogger?.stopWardriving(trigger: 'disconnect');
      } catch (e) {
        debugError('[RX LOG] Final RX flush on disconnect failed: $e');
      }

      // Save offline pings before clearing queue (no-op if not in offline mode or no pings)
      await _saveOfflineSession();

      // Send what is still queued while the session is valid. The last TX
      // waits 5 s for its upload and an RX batch up to 15 s, so a Disconnect
      // tap inside that window used to drop them. Bounded so the tap stays
      // quick on a bad network.
      if (flushQueue && _apiService.hasSession && !_preferences.offlineMode) {
        await _finishOnlineUploads();
      }

      // Stop uploads. Failed signed saves retain the owner-specific queue.
      await _apiQueueService.clearOnDisconnect();

      // Release API session (best effort - always cleanup locally)
      if (_devicePublicKey != null && _apiService.hasSession) {
        debugLog('[APP] Releasing API session');
        try {
          final release = await _apiService.requestAuth(
            reason: 'disconnect',
            publicKey: _devicePublicKey!,
            extras: releaseExtras,
          );
          if (release?['success'] == true && !_apiService.hasSession) {
            refreshReleasedSlot = flushQueue &&
                (_isCheckingZone ||
                    _slotEstimate.needsRefreshOnRelease(_currentZone));
            _slotEstimate.release();
            debugLog('[APP] API session released successfully');
          }
        } catch (e) {
          debugError('[APP] Failed to release API session: $e');
          // Continue with disconnect anyway
        }
      }

      // Restore original path hash mode before disconnect (while BLE still connected)
      await _restorePathHashMode();

      // Clear flood scope before disconnect (safety — BLE disconnect resets radio state anyway)
      try {
        await _meshCoreConnection?.clearFloodScope();
      } catch (e) {
        debugLog('[CONN] Failed to clear flood scope: $e');
      }

      // Cleanup unified RX handler and TX tracker
      _logRxDataSubscription?.cancel();
      _logRxDataSubscription = null;
      _unifiedRxHandler?.dispose();
      _unifiedRxHandler = null;
      _txTracker = null; // TxTracker is disposed by UnifiedRxHandler
      _rxLogger = null; // RxLogger is disposed by UnifiedRxHandler

      await _meshCoreConnection?.disconnect();

      // Cancel stream subscriptions
      await _noiseFloorSubscription?.cancel();
      _noiseFloorSubscription = null;
      await _batterySubscription?.cancel();
      _batterySubscription = null;

      // Clean up non-BLE transport (TCP/USB instances are owned by us, not shared)
      _transportConnectionSubscription?.cancel();
      _transportConnectionSubscription = null;
      if (_activeTransport != null && _activeTransport != _bluetoothService) {
        _activeTransport!.dispose();
      }
      _activeTransport = null;

      // Restore transport tab selection so connection screen shows the right tab
      if (_rememberedDevice != null) {
        _selectedTransport = _rememberedDevice!.transportType;
      }

      _meshCoreConnection?.dispose();
      _meshCoreConnection = null;
      _pingService?.dispose();
      _pingService = null;

      _connectionStep = ConnectionStep.disconnected;
      _deviceModel = null;
      _manufacturerString = null;
      _firmwareVersionString = null;
      _forgetProfile();
      _devicePublicKey = null;
      _offlineContactUri = null;
      _displayDeviceName = null;
      _antennaRestoredFromDevice = false;
      _powerRestoredFromDevice = false;
      _preferences = _preferences.copyWith(
          externalAntenna: false, externalAntennaSet: false);
      _savePreferences();
      _currentNoiseFloor = null;
      _currentBatteryPercent = null;
      _authType = null;
      _originalPathHashMode = null;
      _widthConnection = null;
      _pathApplyFailed = false;
      _userChangedPathMode = false;
      _hopBytes = 1;
      _traceHopBytes = 1;

      // Clear regional channels (keeps only Public) and scope
      ChannelService.clearRegionalChannels();
      _regionalChannels = [];
      _scope = null;

      // Clear user-original preference tracking
      _userOriginalAutoPingInterval = null;
      _userOriginalHybridMode = null;
      _userOriginalDiscDrop = null;
      _userOriginalFloodTraffic = null;
      _syncRecentCoverage(sessionEnded: true);

      // Clear zone transfer state
      _sessionZoneCode = null;
      _admittedMember = null;
      _floodPermission.invalidate();
      _floodProblem = null;
      _sessionGroupCode = null;
      _isZoneTransferInProgress = false;
      _zoneTransferFrom = null;
      _zoneTransferTo = null;

      // Clear discovered devices so user must scan fresh
      _discoveredDevices = [];

      // Reset user-requested flag
      _userRequestedDisconnect = false;

      notifyListeners();

      // Auto-exit app if preference is enabled (Android only). The airborne
      // block passes closeApp: false so its explanation stays on screen.
      if (closeApp &&
          !hasUnsavedSessions &&
          _preferences.closeAppAfterDisconnect &&
          Platform.isAndroid) {
        debugLog(
            '[APP] Auto-closing app after disconnect (preference enabled)');
        // Small delay to ensure cleanup completes. Same stop as exitApp(), for
        // a session service still running with no radio session.
        Future.delayed(const Duration(milliseconds: 500), () async {
          await BackgroundServiceManager.stopLiveService(
              'close after disconnect');
          SystemNavigator.pop();
        });
      } else if (refreshReleasedSlot &&
          serverRevision == ServerConfig.revision.value) {
        _refreshReleasedSlot();
      }
    } finally {
      // Android's session service stops once the session is over, after the
      // upload and the session release above. In a finally, so a throw
      // part-way cannot leave it running. That throw leaves the step at
      // disconnecting, which still reads as a live session, so the guard only
      // asks whether another session (a reconnect, a connect re-run) has
      // taken over. Not awaited: the stop is sent at once.
      if (BackgroundServiceManager.followsConnection &&
          shouldStopServiceAtCleanupEnd(
            followsConnection: BackgroundServiceManager.followsConnection,
            sessionActive: radioSessionActive(
              step: _connectionStep == ConnectionStep.disconnecting
                  ? ConnectionStep.disconnected
                  : _connectionStep,
              autoReconnecting: _isAutoReconnecting,
              connectRerunPending: _connectRerunPending,
            ),
          )) {
        unawaited(BackgroundServiceManager.stopService());
      }
    }
  }

  // ============================================
  // Ping Controls
  // ============================================

  /// Get current ping validation status (for auto mode - uses 25m distance check)
  PingValidation get pingValidation {
    return _pingService?.canPing() ?? PingValidation.notConnected;
  }

  /// Get manual ping validation status (no distance check, 15s cooldown)
  PingValidation get manualPingValidation {
    return _pingService?.canPingManual() ?? PingValidation.notConnected;
  }

  /// Get auto mode validation status (excludes distance check)
  /// Allows starting auto mode while stationary - pings will be skipped until user moves
  PingValidation get autoModeValidation {
    return _pingService?.canStartAutoMode() ?? PingValidation.notConnected;
  }

  /// Send a manual TX ping
  Future<bool> sendPing({bool Function()? shouldAbortBeforeTransmit}) async {
    final service = _pingService;
    final connection = _meshCoreConnection;
    _siriGpsStart.cancel();
    if (ServerConfig.isAlpha && !wardrivingManualReady) return false;
    if (offlineMode ||
        listeningOnly ||
        _autoPingStarting ||
        !txAllowed ||
        !floodTrafficEnabled) {
      return false;
    }
    if (_pingService == null) return false;
    if (_isAutoReconnecting) {
      debugLog('[PING] Ignoring ping during auto-reconnect');
      return false;
    }

    // Ignore re-taps while a ping is already being sent (prevents the
    // double-tap / concurrent-heartbeat storm during the session check)
    if (_isPingSending) {
      debugLog('[PING] Ignoring tap — ping already sending');
      return false;
    }

    if (_repeaterAdminSession != null) {
      debugLog('[RADMIN] Ignoring ping while a repeater admin session is open');
      return false;
    }

    // Set sending state immediately for instant UI feedback, BEFORE the
    // (awaited, network) session check so the button locks the moment it's tapped
    _isPingSending = true;
    notifyListeners();

    var ownsLiveActivity = false;
    var keepLiveActivity = false;
    try {
      // Check session validity before starting (skip in offline mode)
      if (!_preferences.offlineMode) {
        final sessionCheck = await _checkSessionBeforeAction();
        if (!sessionCheck) return false;
      }

      // The awaited session check can outlast the deadline an external surface
      // is holding a person on. This is the last point before RF, so an expired
      // request stops here rather than transmitting after Siri said it failed.
      if (shouldAbortBeforeTransmit?.call() ?? false) {
        _lastSessionCheckFailureReason = ExternalCommandReason.commandExpired;
        return false;
      }

      if (!identical(service, _pingService) ||
          !identical(connection, _meshCoreConnection) ||
          !_radioPermit(RadioAction.manualFlood).allowed()) {
        return false;
      }
      // Reset idle disconnect timer (user is actively pinging)
      if (!_autoPingEnabled) _startIdleDisconnectTimer();

      debugLog('[PING] Sending manual TX ping');
      ownsLiveActivity = !_liveActivitySessionActive;
      if (ownsLiveActivity) {
        _startLiveActivitySession(manual: true);
      }
      final sent = await _pingService!.sendTxPing(
        manual: true,
        shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
      );
      // The gate can also fire inside the send, after its own awaited work.
      // Without this the caller hears the generic "couldn't send the ping"
      // instead of being told the request simply arrived too late.
      if (!sent && _pingService!.transmitAbortedByDeadline) {
        _lastSessionCheckFailureReason = ExternalCommandReason.commandExpired;
      }
      keepLiveActivity = sent;
      return sent;
    } finally {
      if (ownsLiveActivity && !keepLiveActivity) {
        _finishLiveActivitySession();
      }
      // Clear sending state on every path: session-check failure, exception,
      // or success (RX window timer takes over showing the listening state)
      _isPingSending = false;
      notifyListeners();
    }
  }

  Future<SessionRecoveryResult> _recoverExpiredLiveSession(
      {CarpeaterReport? report}) {
    final inFlight = _liveSessionRecoveryInFlight;
    switch (resolveSessionRecoveryJoin(
      groupHandoffOwnsSlot: _groupHandoffOwnsRecoverySlot,
      recoveryInFlight: inFlight != null,
    )) {
      case SessionRecoveryJoin.supersededByHandoff:
        // The handoff's own drain is one of the lanes that can ask here, and
        // the in-flight future is the handoff: joining it would deadlock
        // both. Every lane reads superseded as "ended quietly" (the upload
        // comes back held with no retry spent), and the handoff mints the
        // replacement session itself.
        debugLog('[SESSION] session_expired during a group handoff: the '
            'handoff mints the replacement');
        return Future.value(SessionRecoveryResult.superseded);
      case SessionRecoveryJoin.joinInFlight:
        return inFlight!;
      case SessionRecoveryJoin.startNew:
        break;
    }

    final generation = _sessionRecoveryGeneration;
    late final Future<SessionRecoveryResult> recovery;
    recovery = _recoverExpiredLiveSessionImpl(generation, report).whenComplete(() {
      if (identical(_liveSessionRecoveryInFlight, recovery)) {
        _liveSessionRecoveryInFlight = null;
      }
    });
    _liveSessionRecoveryInFlight = recovery;
    return recovery;
  }

  void _invalidateLiveSessionRecovery() {
    _sessionRecoveryGeneration++;
  }

  Future<void> _waitForLiveSessionRecovery() async {
    final recovery = _liveSessionRecoveryInFlight;
    if (recovery == null) return;
    if (!await awaitSessionRecoveryBounded(recovery)) {
      debugWarn('[SESSION] Recovery still running after '
          '${sessionRecoveryWaitTimeout.inSeconds}s, continuing without it');
    }
  }

  bool _ownsSessionRecovery(
    int generation,
    MeshCoreConnection connection,
    String publicKey,
  ) =>
      !_isDisposed &&
      generation == _sessionRecoveryGeneration &&
      _hasUploadAccess &&
      !_preferences.offlineMode &&
      !_isConnecting &&
      !_isAutoReconnecting &&
      !_isZoneTransferInProgress &&
      _connectionStep == ConnectionStep.connected &&
      identical(_meshCoreConnection, connection) &&
      _devicePublicKey == publicKey;

  Future<SessionRecoveryResult> _recoverExpiredLiveSessionImpl(
      int generation, CarpeaterReport? report) async {
    final connection = _meshCoreConnection;
    final publicKey = _devicePublicKey;
    final pingService = _pingService;
    if (connection == null ||
        publicKey == null ||
        pingService == null ||
        !_ownsSessionRecovery(generation, connection, publicKey) ||
        _currentPosition == null) {
      debugWarn(
          '[SESSION] Refusing expired-session recovery outside a live connection');
      return SessionRecoveryResult.superseded;
    }

    final member = zoneCode;
    final owner = _apiService.driveOwner;
    bool owns() => _ownsSessionRecovery(generation, connection, publicKey) &&
        (report == null ||
            (owner != null && _apiService.driveCurrent &&
             owner == _apiService.driveOwner && member == zoneCode &&
             member == _admittedMember && !_userRequestedDisconnect));
    pingService.setSessionRecoveryInProgress(true);
    try {
      // A TX already sent carries the old wire tag until its listening window
      // queues it. Do not clean stale tags or install a new session before it
      // reaches the queue.
      await pingService.waitForTxWindow();
      if (!owns()) {
        debugWarn('[SESSION] Recovery invalidated while waiting for TX window');
        return SessionRecoveryResult.superseded;
      }

      final result = await _mintAndApplyReplacementSession(
        connection: connection,
        publicKey: publicKey,
        // The zone the session belongs to, not the zone the phone is in: a
        // recovery that ran while a handoff was deferred behind it would
        // otherwise mint in the new member with _sessionZoneCode still on the
        // old one, and the next tick's handoff would release that fresh
        // session and mint again.
        iataCode: (ServerConfig.isAlpha ? zoneCode : _sessionZoneCode) ??
            zoneCode ?? _preferences.iataCode,
        owns: owns,
        report: report,
        tag: '[SESSION]',
        what: 'live session refresh',
      );
      if (result == SessionRecoveryResult.recovered) notifyListeners();
      return result;
    } finally {
      pingService.setSessionRecoveryInProgress(false);
    }
  }

  /// Mints a replacement session for the live companion in [iataCode] and
  /// applies its answer (channels, validator, flood scope, zone policies,
  /// path hash mode): the back half shared by an expired-session recovery
  /// and a group handoff. [owns] is re-read after every await; once it reads
  /// false the caller's successor owns the cleanup, and any session minted
  /// here is released without being awaited (that release is a second /auth
  /// POST that can sit for 30 s, and the successor is blocked on this
  /// settling). `failed` never leaves a minted session behind. [tag] and
  /// [what] name the caller in the logs. [fix] is the position to send; when
  /// null it is picked here.
  Future<SessionRecoveryResult> _mintAndApplyReplacementSession({
    required MeshCoreConnection connection,
    required String publicKey,
    required String? iataCode,
    required bool Function() owns,
    required String tag,
    required String what,
    CarpeaterReport? report,
    Position? fix,
  }) async {
    final deviceName = (connection.selfInfo?.name ??
            connectedDeviceName?.replaceFirst('MeshCore-', ''));
    if (deviceName == null || deviceName.isEmpty) {
      debugWarn('$tag Refusing $what without a device name');
      return SessionRecoveryResult.failed;
    }
    // The fix the connect /auth picks ([fix] when the caller picked it
    // already): a coarse current fix sent as-is is refused gps_inaccurate,
    // and a refused recovery ends the drive.
    final position = fix ?? await _pickAuthFix();
    if (!owns()) return SessionRecoveryResult.superseded;
    if (position == null) {
      debugWarn('$tag Refusing $what without a position');
      return SessionRecoveryResult.failed;
    }

    final model = connection.deviceModel?.manufacturer ??
        connection.deviceInfo?.manufacturer ??
        'Unknown';
    debugLog('$tag Re-authenticating live companion for $what');
    Map<String, dynamic>? result;
    try {
      result = await _apiService.requestAuth(
        reason: 'connect',
        changeCarpeaterReport: report,
        requestFlood: report == null ? _requestFlood : scopedFloodsActive,
        floodScope: _personalScope,
        publicKey: publicKey,
        who: deviceName,
        appVersion: _appVersion,
        power: _preferences.powerLevel,
        iataCode: iataCode,
        model: model,
        radioFreq: connection.selfInfo?.radioConfigApi,
        lat: position.latitude,
        lon: position.longitude,
        accuracyMeters: position.accuracy,
        shouldStoreSession: owns,
        configureBeforeTransmit: true,
      );
    } catch (e) {
      if (!owns()) {
        debugLog('$tag Stale re-authentication failure ignored');
        return SessionRecoveryResult.superseded;
      }
      debugError('$tag Live re-authentication failed: $e');
      return SessionRecoveryResult.failed;
    }
    final generation = _apiService.driveGeneration;
    final replacementSessionId = result?['session_id'] as String?;
    if (!owns()) {
      unawaited(_releaseRecoveredSession(publicKey, replacementSessionId));
      return SessionRecoveryResult.superseded;
    }
    if (result == null || result['success'] != true) {
      debugWarn('$tag Live re-authentication was not accepted: '
          '${result?['reason'] ?? 'no answer'}');
      return SessionRecoveryResult.failed;
    }
    if (replacementSessionId == null ||
        _apiService.sessionId != replacementSessionId) {
      // Ownership held through the POST (checked just above), so a success
      // answer with no session id, or one the store did not take, is a
      // malformed answer rather than a lost race: a failure, with any id the
      // server did mint released. The lost-ownership case stays superseded.
      debugWarn('$tag Re-authentication answered success without a usable '
          'session id');
      unawaited(_releaseRecoveredSession(publicKey, replacementSessionId));
      return SessionRecoveryResult.failed;
    }

    try {
      if (result['type'] is String) _authType = result['type'] as String;
      _syncZoneCapacityFromAuth(result);
      final applied =
          await _applyRecoveredSessionConfiguration(connection, owns);
      if (!owns()) {
        unawaited(_releaseRecoveredSession(publicKey, replacementSessionId));
        return SessionRecoveryResult.superseded;
      }
      if (!applied) {
        _apiService.pauseTransmissions();
        await _releaseRecoveredSession(publicKey, replacementSessionId);
        if (!owns()) return SessionRecoveryResult.superseded;
        return SessionRecoveryResult.failed;
      }
    } catch (e) {
      if (!owns()) {
        unawaited(_releaseRecoveredSession(publicKey, replacementSessionId));
        return SessionRecoveryResult.superseded;
      }
      debugError('$tag Failed to apply replacement session: $e');
      _apiService.pauseTransmissions();
      await _releaseRecoveredSession(publicKey, replacementSessionId);
      if (!owns()) return SessionRecoveryResult.superseded;
      return SessionRecoveryResult.failed;
    }
    if (!_apiService.confirmConfiguration(generation)) {
      return SessionRecoveryResult.superseded;
    }
    _sessionZoneCode = _apiService.sessionOrigin ?? _sessionZoneCode;
    return SessionRecoveryResult.recovered;
  }

  Future<void> _releaseRecoveredSession(
      String publicKey, String? sessionId) async {
    if (sessionId == null || sessionId.isEmpty) return;
    // A newer admission can reuse this same ID. A superseded attempt must
    // never close its successor's session. The current owner handles teardown.
    if (_apiService.installation != null &&
        _apiService.sessionId == sessionId) {
      return;
    }
    debugWarn('[SESSION] Releasing replacement session that was not applied');
    try {
      await _apiService.requestAuth(
        reason: 'disconnect',
        publicKey: publicKey,
        sessionId: sessionId,
      );
    } catch (e) {
      debugError('[SESSION] Failed to release replacement session: $e');
    }
  }

  /// Apply the live settings supplied by a replacement auth without touching
  /// the companion connection or the current auto-ping lane.
  Future<bool> _applyRecoveredSessionConfiguration(
    MeshCoreConnection connection,
    bool Function() owns,
  ) async {
    if (!owns()) return false;
    await ChannelService.setRegionalChannels(_apiService.channels);
    if (!owns()) return false;
    _regionalChannels = ChannelService.getRegionalChannelNames();
    debugLog('[SESSION] Refreshed regional channels: $_regionalChannels');

    final handler = _unifiedRxHandler;
    if (handler != null) {
      final source = ChannelService.getAllowedChannelsForValidator();
      final allowed = <int, ChannelInfo>{};
      for (final entry in source.entries) {
        allowed[entry.key] = ChannelInfo(
          channelName: entry.value.channelName,
          key: entry.value.key,
          hash: entry.value.hash,
        );
      }
      handler.updateValidator(PacketValidator(
        serverCodec: () => _apiService.receiveCodec,
        allowedChannels: allowed,
        disableRssiFilter: _preferences.disableRssiFilter,
      ));
      debugLog(
          '[SESSION] PacketValidator refreshed with ${allowed.length} channels');
    }

    if (!ServerConfig.isAlpha) {
      final scope = _apiService.scopes.isEmpty ? null : _apiService.scopes.first;
      final isWildcard = scope == null || scope == '*' || scope == '#*';
      if (isWildcard) {
        if (_scope != null) {
          await connection.clearFloodScope();
          if (!owns()) return false;
        }
        _scope = null;
      } else {
        final scopeName = scope;
        final bareScope =
            scopeName.startsWith('#') ? scopeName.substring(1) : scopeName;
        await connection.setFloodScope(CryptoService.deriveScopeKey(bareScope));
        if (!owns()) return false;
        _scope = '#$bareScope';
      }
    }

    var updated = _preferences;
    if (_userOriginalAutoPingInterval != null) {
      updated =
          updated.copyWith(autoPingInterval: _userOriginalAutoPingInterval!);
    }
    if (_userOriginalHybridMode != null) {
      updated = updated.copyWith(hybridModeEnabled: _userOriginalHybridMode!);
    }
    if (_userOriginalDiscDrop != null) {
      updated = updated.copyWith(discDropEnabled: _userOriginalDiscDrop!);
    }
    if (_userOriginalFloodTraffic != null) {
      updated =
          updated.copyWith(floodTrafficEnabled: _userOriginalFloodTraffic!);
    }
    if (_apiService.enforceHybrid) {
      updated = updated.copyWith(hybridModeEnabled: true);
    }
    if (_apiService.enforceDiscDrop) {
      updated = updated.copyWith(discDropEnabled: true);
    }
    if (!ServerConfig.isAlpha) {
      updated = updated.copyWith(floodTrafficEnabled: !_apiService.floodDisabled);
    }
    if (!ServerConfig.isAlpha && updated.autoPingInterval < _apiService.minModeInterval) {
      updated = updated.copyWith(autoPingInterval: _apiService.minModeInterval);
    }
    _preferences = updated;
    // Reapplying the same interval would restart a running Trace timer.
    if (!ServerConfig.isAlpha) {
      _pingService?.setAutoPingInterval(updated.autoPingInterval * 1000);
    }
    if (!await _configurePathHashMode(
      owns: owns,
      preserveTraceHopBytes: true,
    )) {
      return false;
    }
    if (!owns()) return false;
    if (ServerConfig.isAlpha) {
      await _applyGrantedFloodScope(connection, owns);
      if (!owns()) return false;
    }
    _syncRecentCoverage();
    if (!owns()) return false;
    return true;
  }

  /// Runs a hidden handoff through the same single slot a session-expiry
  /// recovery uses, so disconnect, auto-reconnect, Offline Mode and dispose
  /// already supersede it and wait for it (bounded), and a session_expired
  /// arriving meanwhile joins it instead of starting a second swap.
  Future<void> _startGroupHandoff(
      String newZoneCode, String newZoneName) async {
    final generation = _sessionRecoveryGeneration;
    // Set before the handoff starts (its first statements run synchronously)
    // and cleared with the slot, so no session_expired can join it.
    _groupHandoffOwnsRecoverySlot = true;
    late final Future<SessionRecoveryResult> handoff;
    handoff = _handOffWithinGroup(generation, newZoneCode).whenComplete(() {
      _groupHandoffOwnsRecoverySlot = false;
      if (identical(_liveSessionRecoveryInFlight, handoff)) {
        _liveSessionRecoveryInFlight = null;
      }
    });
    _liveSessionRecoveryInFlight = handoff;
    SessionRecoveryResult result;
    try {
      result = await handoff;
    } catch (e) {
      // Nothing awaits this method (the status handler fires it and moves
      // on), so a throw here would be an unhandled error. The TX hold is
      // released by the handoff's own finally; treat it as a failure.
      debugError('[ZONE] Group handoff threw: $e');
      result = SessionRecoveryResult.failed;
    }
    if (_isDisposed) return;
    if (result == SessionRecoveryResult.recovered) {
      await _remapAutoModeAfterHandoff(newZoneCode);
      return;
    }
    // A failed handoff has released the old session, and the app must not
    // stay connected without one: re-mint in the zone the phone is in NOW
    // (a later tick may have moved it to a third member, or back into the
    // old one; the visible transfer just auths in its target), or, with no
    // zone to re-join, end the session the way a failed visible transfer
    // does.
    final fallbackZone = zoneCode;
    switch (groupHandoffFollowUp(
      failed: result == SessionRecoveryResult.failed,
      connected: isConnected,
      offlineMode: _preferences.offlineMode,
      inZoneGracePeriod: _isInZoneGracePeriod,
      zoneCode: fallbackZone,
    )) {
      case GroupHandoffFollowUp.transfer:
        final fallbackName = _currentZone?['name'] as String? ?? 'Unknown';
        debugWarn('[ZONE] Group handoff failed, falling back to a full '
            'zone transfer to $fallbackZone');
        await _handleZoneTransfer(fallbackZone!, fallbackName);
      case GroupHandoffFollowUp.disconnect:
        debugError('[ZONE] Group handoff failed with no zone to re-join: '
            'ending the session');
        logError('Zone transfer failed: no zone to re-join',
            severity: ErrorSeverity.error);
        await disconnect();
      case GroupHandoffFollowUp.none:
        break;
    }
  }

  /// A hidden handoff that lands in a member with no TX capacity cannot
  /// leave Active or Hybrid transmitting into refusals. This is the one case
  /// a handoff changes what is on screen: the mode is switched the way the
  /// visible transfer's restore resolves it (`_resolveAutoModeForZone`,
  /// Discovery when the member allows RX), with a line in the error log that
  /// says why. Runs once the handoff has settled, so the TX hold is released
  /// and the recovery slot is free for the session check a start makes.
  Future<void> _remapAutoModeAfterHandoff(String newZoneCode) async {
    if (!_canResumeDiscovery ||
        _apiService.txAllowed ||
        !_autoPingEnabled ||
        _pingService == null) {
      return;
    }
    final current = _autoMode;
    if (current != AutoMode.active && current != AutoMode.hybrid) return;
    // A stop the user already asked for outranks the remap (the external
    // lanes' stillStopping rule): the switch below goes through the mode
    // start, which force-disables the running mode and drops a parked
    // disable, so the Stop would be lost and a fresh discovery would go out.
    // Nothing is awaited between here and the switch, so one read suffices.
    if (isPendingDisable) {
      debugLog('[ZONE] $newZoneCode is at TX capacity, but a stop is '
          'pending: leaving the mode to it');
      return;
    }
    final resolved = _resolveAutoModeForZone(current);
    if (resolved == current) {
      debugWarn('[ZONE] $newZoneCode allows neither TX nor RX; '
          '${current.displayName} mode left running');
      return;
    }
    final resolvedName = resolved.displayName;
    debugLog('[ZONE] $newZoneCode is at TX capacity: switching '
        '${current.displayName} mode to $resolvedName');
    logError(
        'TX stopped: $newZoneCode, the region you drove into, is at Active '
        'Wardrive capacity. Switched to $resolvedName mode.',
        severity: ErrorSeverity.warning,
        autoSwitch: false);
    // The switch goes through the ordinary mode start, which the shared
    // cooldown would refuse; the visible transfer's restore clears it the
    // same way.
    _cooldownTimer.stop();
    _pingService!.clearCooldown();
    final switched = await toggleAutoPing(resolved);
    if (!switched) {
      debugWarn('[ZONE] Mode switch to $resolvedName was refused');
    }
  }

  /// Moves a live session to another member of its own region group without
  /// the user seeing it: hold new TX, let an on-air TX queue its old wire
  /// tag, upload everything queued under the old session, release it, open
  /// a session in [newZoneCode], and apply that answer the way a session
  /// recovery does. Auto-ping keeps its schedule; a send that comes due
  /// meanwhile bows out and re-arms (the recovery hold).
  ///
  /// `failed` means the caller should fall back to the visible transfer.
  /// `superseded` means something else (disconnect, reconnect, Offline Mode,
  /// zone grace, dispose) took over and owns the cleanup.
  Future<SessionRecoveryResult> _handOffWithinGroup(
      int generation, String newZoneCode) async {
    final connection = _meshCoreConnection;
    final publicKey = _devicePublicKey;
    final pingService = _pingService;
    final oldZone = _sessionZoneCode;
    if (connection == null ||
        publicKey == null ||
        pingService == null ||
        _currentPosition == null ||
        _isInZoneGracePeriod ||
        !_ownsSessionRecovery(generation, connection, publicKey)) {
      debugWarn('[ZONE] Refusing group handoff outside a live session');
      return SessionRecoveryResult.superseded;
    }
    // Zone grace keeps the session, clears the queue and disables the
    // heartbeat without bumping the recovery generation, and its re-entry
    // runs the visible transfer, so a handoff still running then belongs
    // to it.
    bool owns() =>
        _ownsSessionRecovery(generation, connection, publicKey) &&
        !_isInZoneGracePeriod;
    // Every exit past the keepPolicy release that does not end with a stored
    // session forgets the kept zone policy, as a plain release would have:
    // every superseding owner gates its own release on hasSession, so nothing
    // else would. A successor that already minted its own session keeps it,
    // and one still minting overwrites every field.
    SessionRecoveryResult withoutSession(SessionRecoveryResult result) {
      if (!_apiService.hasSession) _apiService.clearSession();
      return result;
    }

    debugLog('[ZONE] Group handoff: $oldZone -> $newZoneCode '
        '(group $_sessionGroupCode)');
    // A scope runner holding the radio lease stops before the session
    // changes, as it does for the visible transfer.
    _scopeLifecycle.onEvent(ScopeStopEvent.zoneTransfer);
    pingService.setSessionRecoveryInProgress(true);
    // The queue's own timers must not start a batch under the session this
    // is about to release: a batch that lands after the server closed it
    // answers bad_session, which ends the connection. Explicit drains below
    // still run. Resumed in the finally on every path.
    _apiQueueService.pauseScheduledUploads();
    try {
      // A TX already sent carries the old wire tag until its listening
      // window queues it. Nothing below may run before it reaches the queue.
      await pingService.waitForTxWindow();
      if (!owns()) return SessionRecoveryResult.superseded;

      // Everything queued so far belongs to the old session: TX items carry
      // its wire tags, which the server only accepts under that session.
      // Each round first waits for an upload already on the wire, since the
      // queue silently skips a second one. If the old session has lapsed the
      // drain comes back held (its session_expired is answered superseded,
      // see _recoverExpiredLiveSession), nothing shrinks, and the loop moves
      // on to release and mint, which is right for a lapsed session.
      await _rxLogger?.flushAllBatches(trigger: 'zone_handoff');
      if (!owns()) return SessionRecoveryResult.superseded;
      for (var round = 0;
          round < 5 && _apiQueueService.queueSize > 0;
          round++) {
        await _apiQueueService.waitForUploadToFinish();
        if (!owns()) return SessionRecoveryResult.superseded;
        final before = _apiQueueService.queueSize;
        try {
          await _apiQueueService.forceUploadWithHoldWait();
        } catch (e) {
          debugError('[ZONE] Group handoff drain failed: $e');
          break;
        }
        if (!owns()) return SessionRecoveryResult.superseded;
        if (_apiQueueService.queueSize >= before) break;
      }
      debugLog('[ZONE] Group handoff drained, '
          '${_apiQueueService.queueSize} item(s) left');
      // Nothing of ours is on the wire past this point: the timers are held
      // and the drain was awaited. A batch another lane put out is waited
      // for (bounded) so it is answered before the session closes.
      if (!await _apiQueueService.waitForUploadToFinish()) {
        debugWarn('[ZONE] Group handoff releasing with an upload still on '
            'the wire');
      }
      if (!owns()) return SessionRecoveryResult.superseded;

      // Picked before the release: a coarse fix can wait a few seconds for a
      // better one, and that wait must not sit in the gap with no session.
      final authFix = await _pickAuthFix();
      if (!owns()) return SessionRecoveryResult.superseded;

      final previousId = _apiService.sessionId;
      // Signed Alpha admission transfers the member while retaining the session holder.
      if (_apiService.hasSession &&
          !(ServerConfig.isAlpha && _apiService.installation != null)) {
        // keepPolicy: the UI reads txAllowed, the channels and the enforce
        // flags on every notify, and a plain release zeroes them for the two
        // round trips until the mint stores its answer (the Active button
        // vanished and the status bar read "at capacity"). The mint
        // overwrites every kept field; a handoff that ends without a session
        // clears them in full below. requestAuth never throws (a failed POST
        // answers null), so the answer is checked rather than caught.
        final released = await _apiService.requestAuth(
          reason: 'disconnect',
          publicKey: publicKey,
          extras: const {'disconnect_cause': 'zone_transfer'},
          keepPolicy: true,
        );
        if (released == null || released['success'] != true) {
          debugWarn('[ZONE] Group handoff release not confirmed: '
              '${released?['reason'] ?? 'no answer'}');
        }
        if (!owns()) return withoutSession(SessionRecoveryResult.superseded);
      }
      final minted = await _mintAndApplyReplacementSession(
        connection: connection,
        publicKey: publicKey,
        iataCode: newZoneCode,
        owns: owns,
        tag: '[ZONE]',
        what: 'group handoff',
        fix: authFix,
      );
      if (minted != SessionRecoveryResult.recovered) {
        return withoutSession(minted);
      }

      // A lost release can return the same session and its original zone.
      if (_apiService.sessionId != previousId) {
        await _onSessionReplaced();
        if (!owns()) return withoutSession(SessionRecoveryResult.superseded);
      }
      _sessionZoneCode = _apiService.sessionOrigin ?? newZoneCode;
      _sessionGroupCode = zoneGroupCode;
      // The release cancelled the keepalive timers with the old session and
      // a connect auth never schedules one itself, so re-arm the lane the way
      // the visible transfer does; it schedules from the new expires_at.
      _apiService.enableHeartbeat(
        gpsProvider: () {
          final pos = _gpsService.lastPosition;
          if (pos == null) return null;
          return (lat: pos.latitude, lon: pos.longitude);
        },
      );
      // The scope stop above ended the periodic repeater refresh while the
      // mode kept running. The new auth usually re-arms it through the gate
      // change; this covers the case where the gate never flipped.
      if (_isPassiveOrHybridModeRunning &&
          !_scopeLifecycle.repeaterRefreshTimerRunning) {
        _startScopeRepeaterRefreshForRunningMode();
      }
      debugLog('[ZONE] Group handoff complete: $oldZone -> $newZoneCode');
      notifyListeners();
      return SessionRecoveryResult.recovered;
    } finally {
      _apiQueueService.resumeScheduledUploads();
      pingService.setSessionRecoveryInProgress(false);
    }
  }

  /// Everything a new session id makes stale. One definition, two callers:
  /// `onSessionIdChanged` (a connect auth that replaced a held id) and the
  /// group handoff, whose keepPolicy release nulls the id first so that hook
  /// never fires for it. A wire tag only re-derives under the session that
  /// minted it, so the tagged TX still queued are dropped rather than
  /// uploaded as claims the server would skip while reporting success; and
  /// the server credits one deferred square per session id, so a square
  /// reported under the old session is owed again under the new one.
  Future<void> _onSessionReplaced() async {
    // Signed binding prunes stale tags by session id before publishing.
    if (_apiService.installation == null) {
      await _apiQueueService.dropStaleTaggedItems();
    }
    _recentCoverage.clearDeferred();
  }

  Future<bool> _checkSessionBeforeAction() async {
    _lastSessionCheckFailureReason = null;
    // A group handoff has released the old session and not yet stored the
    // new one for two round trips, and checkSessionValid answers no_session
    // in that gap: a tap, a Start or a Siri/watch Start landing there was
    // refused with "session has ended" for a session that was only moving.
    // Wait for the handoff (bounded, as every other waiter on that slot is)
    // and check the session it minted. The handoff never reaches this
    // method while it holds the slot (its remap runs after the slot is
    // cleared), so the wait cannot be on itself.
    if (sessionCheckWaitsForHandoff(
      groupHandoffOwnsSlot: _groupHandoffOwnsRecoverySlot,
      recoveryInFlight: _liveSessionRecoveryInFlight != null,
    )) {
      debugLog('[SESSION] Session check waiting for the group handoff');
      try {
        await _waitForLiveSessionRecovery();
      } catch (e) {
        debugWarn('[SESSION] Handoff failed while the session check waited '
            'for it, checking anyway: $e');
      }
    }
    final pos = _gpsService.lastPosition;
    final result = await _apiService.checkSessionValid(
      lat: pos?.latitude,
      lon: pos?.longitude,
    );

    if (!result.isValid) {
      _lastSessionCheckFailureReason = _sessionCheckFailureMessage(
        result.reason,
        result.message,
      );
      debugWarn(
          '[API] Session check failed: ${result.reason} - ${result.message ?? "Session expired"}');
      // Note: onSessionError callback will trigger disconnect for critical errors
      return false;
    }
    return true;
  }

  ExternalCommandReason _sessionCheckFailureMessage(
    String? reason,
    String? message,
  ) {
    // Use the watch's existing "Flood unavailable" wording for zone_full.
    if (reason == 'zone_full') return ExternalCommandReason.passiveOnly;
    // A lapsed session is a real state, not a mystery. Say so plainly rather
    // than leak the raw "No active session" server string into a spoken Siri
    // sentence, which reads as a denial that any session ever ran.
    if (reason == 'no_session') {
      return const ExternalCommandReason.other(
        "MeshMapper's session has ended. Open the app and try again.",
      );
    }

    final serverMessage = message?.trim();
    if (serverMessage != null && serverMessage.isNotEmpty) {
      return ExternalCommandReason.other(serverMessage);
    }
    return ExternalCommandReason.other(_getErrorMessage(reason, null));
  }

  // In-memory only. A picker can promote the last full key if still local.
  String? _recentRepeaterKey;
  String? get recentRepeaterKey => _recentRepeaterKey;

  Future<bool> applyTraceTarget(String id, {required bool switching,
      String? fullKey}) async {
    if (!isConnected || isAutoReconnecting || isPendingDisable ||
        isRepeaterAdminActive || isAutoPingStarting || _autoPingStopping ||
        id.length != traceHopBytes * 2 || !RegExp(r'^[0-9A-F]+$').hasMatch(id)) {
      return false;
    }
    if (switching) {
      if (!isTargetedModeRunning || _pingService?.switchTraceTarget(id) != true) {
        return false;
      }
    } else if (autoPingEnabled || !sessionStartAvailability(AutoMode.targeted).allowed) {
      return false;
    }
    _recentRepeaterKey = fullKey?.toUpperCase();
    setTargetRepeaterId(id);
    if (switching) return true;
    return toggleAutoPing(AutoMode.targeted);
  }

  /// Set the target repeater ID for targeted mode
  void setTargetRepeaterId(String? id) {
    _targetRepeaterId = id;
    notifyListeners();
  }

  // ---------------- Repeater administrators ----------------

  /// Open the one live repeater admin session, or refuse with the reason in
  /// [repeaterAdminBlockReason]. While it is open the ping controls are
  /// locked (sendPing and toggleAutoPing refuse) until [closeRepeaterAdminSession].
  Future<RepeaterAdminSession?> openRepeaterAdminSession(
      RepeaterTarget target) async {
    final reason = repeaterAdminBlockReason;
    if (reason != null) {
      debugLog('[RADMIN] Session refused for ${target.shortId}: $reason');
      return null;
    }
    final connection = _meshCoreConnection;
    if (connection == null) {
      debugLog('[RADMIN] Session refused: no connection object');
      return null;
    }
    final session = RepeaterAdminSession(
      connection: connection,
      target: target,
      hopBytes: effectiveHopBytes,
      hopNameFor: repeaterNameForHop,
      neighbourNameFor: repeaterNameForPrefix,
    );
    _repeaterAdminSession = session;
    if (ServerConfig.isAlpha) _recentRepeaterKey = target.hexId;
    _cancelIdleDisconnectTimer();
    notifyListeners();
    return session;
  }

  /// Every exit path lands here: user close, error, disconnect, dispose.
  Future<void> closeRepeaterAdminSession() async {
    final session = _repeaterAdminSession;
    if (session == null) return;
    _repeaterAdminSession = null;
    // close(), never dispose(): the sheet's ListenableBuilder may still be
    // attached for one more frame, and it rebuilds to the disconnected view
    // when it sees the provider's session go null.
    session.close();
    if (isConnected) _startIdleDisconnectTimer();
    notifyListeners();
    debugLog('[RADMIN] Session released, ping controls unlocked');
  }

  /// Prove admin over the mesh (ClaimModule), then post the claim.
  Future<RepeaterAdminResult> claimRepeater() async {
    final session = _repeaterAdminSession;
    if (session == null) {
      return const RepeaterAdminResult.failed(RepeaterAdminFailureKind.invalid,
          message: 'No repeater session is open.');
    }
    if (_preferences.offlineMode || !_apiService.hasSession) {
      return const RepeaterAdminResult.failed(
          RepeaterAdminFailureKind.noSession);
    }
    final Map<String, dynamic> proof;
    try {
      proof = await ClaimModule().run(session);
    } on RepeaterAdminFailure catch (e) {
      return RepeaterAdminResult.failed(RepeaterAdminFailureKind.notAdmin,
          message: e.message);
    } catch (e) {
      // The radio lane throws more than RepeaterAdminFailure: a disposed
      // connection raises a bare StateError, which used to reach the sheet
      // unhandled.
      debugError('[RADMIN] Claim failed before the request: $e');
      return const RepeaterAdminResult.failed(RepeaterAdminFailureKind.invalid,
          message: 'Something went wrong talking to the radio.');
    }
    final lapsed = await _repeaterAdminSessionCheck('claim');
    if (lapsed != null) return lapsed;
    final result = await _repeaterAdminApi.claim(session.target.hexId, proof);
    if (result.ok) {
      debugLog('[RADMIN] Claimed ${session.target.shortId}: '
          'administrators=${result.administrators.length}');
      // Fetch the repeater's zone from the server, never the phone's zone.
      await _reconcileRepeaterClaims(reason: 'after claim');
    } else {
      debugWarn('[RADMIN] Claim refused: ${result.failure.name}');
    }
    return result;
  }

  Future<RepeaterAdminResult> unclaimRepeater(String repeaterHex) async {
    if (_preferences.offlineMode || !_apiService.hasSession) {
      return const RepeaterAdminResult.failed(
          RepeaterAdminFailureKind.noSession);
    }
    final lapsed = await _repeaterAdminSessionCheck('unclaim');
    if (lapsed != null) return lapsed;
    final result = await RepeaterClaimUnclaim(
      request: _repeaterAdminApi.unclaim,
      companionPublicKey: () => _devicePublicKey,
      cache: () => _repeaterClaimsCache,
      replaceCache: (cache) => _repeaterClaimsCache = cache,
      notify: notifyListeners,
      persist: () => unawaited(_saveRepeaterClaims()),
    ).run(repeaterHex);
    if (result.ok) {
      debugLog('[RADMIN] Unclaimed ${repeaterHex.substring(0, 8)}');
    }
    return result;
  }

  /// Post the neighbour pages the session holds (NeighboursModule): however
  /// many the user loaded, with the repeater's own total beside them.
  Future<RepeaterAdminResult> uploadRepeaterNeighbours() async {
    final session = _repeaterAdminSession;
    if (session == null) {
      return const RepeaterAdminResult.failed(RepeaterAdminFailureKind.invalid,
          message: 'No repeater session is open.');
    }
    if (_preferences.offlineMode || !_apiService.hasSession) {
      return const RepeaterAdminResult.failed(
          RepeaterAdminFailureKind.noSession);
    }
    final Map<String, dynamic> table;
    try {
      table = await NeighboursModule().run(session);
    } on RepeaterAdminFailure catch (e) {
      return RepeaterAdminResult.failed(RepeaterAdminFailureKind.invalid,
          message: e.message);
    } catch (e) {
      debugError('[RADMIN] Neighbours read failed before the request: $e');
      return const RepeaterAdminResult.failed(RepeaterAdminFailureKind.invalid,
          message: 'Something went wrong talking to the radio.');
    }
    final lapsed = await _repeaterAdminSessionCheck('neighbours');
    if (lapsed != null) return lapsed;
    final result =
        await _repeaterAdminApi.neighbours(session.target.hexId, table);
    if (result.ok) {
      debugLog('[RADMIN] Neighbours uploaded for ${session.target.shortId}: '
          'resolved=${result.resolved} unresolved=${result.unresolved}');
    }
    return result;
  }

  /// The /repeater door reports an expired session but never recovers it,
  /// and an idle app's keepalive stops once the session lapses. So run the
  /// same session check a Start or manual ping runs first
  /// ([ApiService.checkSessionValid]), which recovers a lapsed session and
  /// restarts its keepalive. Callers have already refused Offline Mode.
  /// Returns null when the request may go ahead.
  Future<RepeaterAdminResult?> _repeaterAdminSessionCheck(String action) async {
    final pos = _gpsService.lastPosition;
    final check = await _apiService.checkSessionValid(
      lat: pos?.latitude,
      lon: pos?.longitude,
    );
    if (check.isValid) return null;
    debugWarn('[RADMIN] Session check failed before $action '
        '(${check.reason}), not sending');
    return RepeaterAdminResult.failed(check.reason == 'no_response'
        ? RepeaterAdminFailureKind.network
        : RepeaterAdminFailureKind.sessionExpired);
  }

  Future<String?> readRepeaterPassword(String hex) =>
      _repeaterPasswordStore.readRepeaterPassword(hex);
  Future<void> rememberRepeaterPassword(String hex, String password) =>
      _repeaterPasswordStore.writeRepeaterPassword(hex, password);
  Future<void> forgetRepeaterPassword(String hex) =>
      _repeaterPasswordStore.deleteRepeaterPassword(hex);

  /// Replace the connected companion's cached claims from the server's
  /// `mine` action. Non-fatal: a refusal or an old server leaves the cache.
  Future<void> _reconcileRepeaterClaims({required String reason}) async {
    if (kIsWeb) return;
    final key = _devicePublicKey?.toUpperCase();
    if (key == null || !_apiService.hasSession || _preferences.offlineMode) {
      return;
    }
    try {
      final result = await _repeaterAdminApi.mine();
      if (!result.ok) {
        debugLog(
            '[RADMIN] Claims reconcile ($reason) skipped: ${result.failure.name}');
        return;
      }
      final replacement = _repeaterClaimsCache.replaceForCurrent(
        requestKey: key,
        currentKey: _devicePublicKey,
        claims: result.claims,
      );
      if (replacement == null) {
        debugLog('[RADMIN] Claims reconcile ($reason) discarded after '
            'companion changed');
        return;
      }
      _repeaterClaimsCache = replacement;
      debugLog('[RADMIN] Claims reconciled ($reason): ${result.claims.length}');
      notifyListeners();
      await _saveRepeaterClaims();
    } catch (e) {
      debugWarn('[RADMIN] Claims reconcile failed: $e');
    }
  }

  Future<void> _loadRepeaterClaims() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      final raw = box.get(_repeaterClaimsKey);
      if (raw is! String) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final out = <String, List<RepeaterClaim>>{};
      decoded.forEach((pubkey, rows) {
        if (pubkey is! String || rows is! List) return;
        out[pubkey.toUpperCase()] = [
          for (final row in rows)
            if (row is Map<String, dynamic>)
              if (RepeaterClaim.tryFromJson(row) case final c?) c,
        ];
      });
      _repeaterClaimsCache = RepeaterClaimsCache(out);
      debugLog('[RADMIN] Loaded cached claims for ${out.length} companion(s)');
    } catch (e) {
      debugError('[RADMIN] Failed to load cached claims: $e');
      _repeaterClaimsCache = RepeaterClaimsCache({});
    }
  }

  Future<void> _saveRepeaterClaims() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      final encoded = jsonEncode(_repeaterClaimsCache.snapshot
          .map((k, v) => MapEntry(k, v.map((c) => c.toJson()).toList())));
      await box.put(_repeaterClaimsKey, encoded);
      await box.flush();
    } catch (e) {
      debugError('[RADMIN] Failed to cache claims: $e');
    }
  }

  void _updateIdleAutoStop() {
    if (!autoStopAfterIdle) return;
    // Background pings can supply a newer fix than the position stream.
    final position = ServerConfig.isAlpha
        ? _gpsService.lastPosition ?? _currentPosition
        : _currentPosition;
    if (position != null && _idleClock.expired(position, DateTime.now())) {
      _triggerIdleAutoStop();
    }
  }

  void _resetIdleAutoStop() => _idleClock.reset();

  /// Auto-stop auto-ping after prolonged idle (no movement)
  void _triggerIdleAutoStop() {
    if (!_autoPingEnabled) return;
    // Now, not when the 30 minute deadline passed. The idle stop is checked on
    // each GPS fix rather than fired by a timer, and pinging really is stopping
    // at this instant, so the alert is not describing anything stale.
    _playDisconnectAlert(DateTime.now());
    final elapsed = _idleClock.since != null
        ? DateTime.now().difference(_idleClock.since!).inMinutes
        : 30;
    debugLog('[AUTO] Auto-stop triggered: idle for $elapsed minutes');
    logError('Auto-ping stopped: no movement for 30 minutes',
        severity: ErrorSeverity.warning, autoSwitch: false);
    _resetIdleAutoStop();
    toggleAutoPing(_autoMode);
  }

  bool _airborneEndInFlight = false;

  /// Whether the GPS service currently holds the airborne latch.
  bool get isAirborne => _gpsService.isAirborne;

  /// What set the latch, for the Connect screen: "Your altitude is 10000m."
  /// or "You are moving at 300 km/h." Null while the latch is clear.
  String? get airborneCause {
    final gate = _gpsService.airborneGate;
    if (!_gpsService.isAirborne || gate == null) return null;
    return airborneCauseText(
      gate: gate,
      altitudeMeters: _gpsService.airborneAltitude,
      speedMetersPerSecond: _gpsService.airborneSpeed,
      isImperial: _preferences.isImperial,
    );
  }

  /// Airborne block, level-triggered: end the session whenever the GPS says
  /// aircraft while a session is live. Level rather than edge so a connect
  /// that started before the latch is caught on the first fix after it
  /// completes. Returns true when it ended a session.
  Future<bool> _checkAirborne() async {
    if (!_gpsService.isAirborne || !isConnected || _airborneEndInFlight) {
      return false;
    }
    // The step flips to connected from the workflow's step callback while
    // _postConnectionSetup is still running against the live link; a
    // disconnect inside that window nulls objects the setup is about to use.
    // The next fix, a second later, catches it.
    if (_isConnecting) return false;
    // A zone transfer re-acquires a session after its awaits with no
    // cancellation check, so a disconnect underneath it would be undone.
    // Transfers finish in seconds and the next fix re-fires this.
    if (_isZoneTransferInProgress) {
      debugLog(
          '[GPS] Airborne, deferring the session end until the zone transfer completes');
      return false;
    }
    await _endSessionForAirborne();
    return true;
  }

  /// End the session because the phone is in an aircraft. Same shape as
  /// _triggerIdleAutoStop, but goes all the way to disconnect().
  Future<void> _endSessionForAirborne() async {
    // Before the first await: GPS ticks overlap and disconnect() is not
    // re-entrant. Cleared in finally because disconnect() can throw mid-way.
    _airborneEndInFlight = true;
    _scopeLifecycle.onEvent(ScopeStopEvent.airborne);
    try {
      final info = _airborneReleaseInfo();
      debugError('[GPS] Airborne detected (${info.detail}), ending session');
      _playDisconnectAlert(DateTime.now());
      logError(
          'Session ended: wardriving from an aircraft is not allowed\n${info.detail}');
      // Whatever is still queued is the last 30 s before detection, the part
      // most likely contaminated: disconnect() drops it. Offline Mode keeps
      // the whole drive, as it does for any disconnect.
      await disconnect(closeApp: false, releaseExtras: info.extras);
    } catch (e) {
      debugError('[GPS] Airborne session end failed: $e');
    } finally {
      _airborneEndInFlight = false;
    }
  }

  /// The readings of the fix that set the latch, as user-facing text in the
  /// user's units and as the telemetry the session release carries. See
  /// airborneReleaseInfo for the wire contract.
  ({String detail, Map<String, dynamic> extras}) _airborneReleaseInfo() {
    final altitude = _gpsService.airborneAltitude;
    return airborneReleaseInfo(
      gate: _gpsService.airborneGate ??
          (altitude != null ? AirborneGate.altitude : AirborneGate.speed),
      altitudeMeters: altitude,
      speedMetersPerSecond: _gpsService.airborneSpeed,
      isImperial: _preferences.isImperial,
    );
  }

  /// Airborne block at the front door. True when the connect must not start.
  ///
  /// Sets no connectionError on purpose: the Connection screen's Airborne
  /// panel already explains the refusal, and an error message set here would
  /// outlive the landing (it is only cleared by the next connect attempt).
  bool _refuseConnectIfAirborne() {
    if (!_gpsService.isAirborne) return false;
    debugWarn('[APP] Connect refused: GPS says aircraft');
    notifyListeners();
    return true;
  }

  /// Precise Location block at the front door. True when the connect must not
  /// start. See `lib/services/precise_location_gate.dart`.
  ///
  /// Asks for precise location at most once per tap (iOS temporary full
  /// accuracy, or the Android fine re-request through
  /// [preciseLocationUpgradeRequester]) and only while the app is on screen.
  /// A refusal raises [preciseLocationPromptDue] for the explanation dialog
  /// and sets no connectionError, like the airborne block. Auto-reconnect
  /// skips this: [_attemptReconnect] re-reads the accuracy itself, without a
  /// prompt. Starts no GPS; an Android upgrade only restarts a stream that is
  /// already running, so its fixes come in precise.
  Future<bool> _refuseConnectIfImprecise(
      String entry, int serverRevision) async {
    if (_isAutoReconnecting) return false;
    if (_preciseLocationCheckInFlight) {
      debugLog('[CONN] Precise location check already in progress, '
          'ignoring duplicate tap');
      return true;
    }
    _preciseLocationCheckInFlight = true;
    _connectRefusedForPreciseLocation = false;
    var upgradeRequested = false;
    try {
      final upgrade = preciseLocationUpgradeRequester;
      final allowed = await _preciseLocationGate.allowsConnect(
        platform: PreciseLocationGate.currentPlatform,
        simulatorEnabled: _gpsService.isSimulatorEnabled,
        canPrompt:
            WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
        requestFineLocation: upgrade == null
            ? null
            : () {
                upgradeRequested = true;
                return upgrade();
              },
        entry: entry,
      );
      if (_isDisposed || !_serverOperations.connectionCurrent(serverRevision)) {
        return true;
      }
      if (!allowed) {
        _connectRefusedForPreciseLocation = true;
        _preciseLocationPromptDue = true;
        notifyListeners();
        return true;
      }
      if (upgradeRequested && _gpsService.isWatching) {
        debugLog('[GPS] Fine location granted, restarting the running '
            'stream for precise fixes');
        await restartGpsAfterPermission(keepTracking: true);
      }
      if (_isConnecting) {
        debugLog('[APP] Connection started during the precise location '
            'check, ignoring this tap');
        return true;
      }
      return false;
    } finally {
      _preciseLocationCheckInFlight = false;
    }
  }

  /// Ends an auto-reconnect whose location accuracy dropped to approximate
  /// while the radio was away. Same shape as the airborne abandon.
  void _abandonAutoReconnectForImpreciseLocation() {
    debugError('[GPS] Location accuracy is reduced, abandoning '
        'auto-reconnect');
    if (!_autoPingWasEnabled) {
      _playDisconnectAlert(_reconnectStartedAt ?? DateTime.now());
    }
    logError('Session ended: Precise Location is off, so your position is '
        'too rough to map coverage.');
    _preciseLocationPromptDue = true;
    _abandonAutoReconnect();
  }

  /// The finishing half of an auto-mode stop, with the radio still connected.
  ///
  /// Shared by the three paths that end a mode: the inline teardown in
  /// [toggleAutoPing] (nothing in flight), the drain PingService hands back
  /// after a parked disable, and the Offline Mode hot switch
  /// ([_stopAutoPingGracefully]). Each used to carry its own copy, so what a
  /// stop left behind depended on which one ran: the hot switch stopped the
  /// 5 second cooldown the drain had just armed, and wrote the offline session
  /// file a second time.
  ///
  /// [rxTrigger] names the stop in the RX logger's flush. [keepHeartbeat] is
  /// true for a user stop, where the session stays valid while the radio sits
  /// connected and idle and the 15 minute idle disconnect is what ends it, and
  /// false for the hot switch, which is leaving this session behind either
  /// way. [armCooldown] is false only for the drain, where PingService armed
  /// the shared 5 second cooldown itself before handing back.
  Future<void> _finishAutoPingStop({
    required String rxTrigger,
    bool keepHeartbeat = true,
    bool armCooldown = true,
  }) async {
    // Stop TX echo tracking so a late timer callback cannot start a ping after
    // the mode is gone.
    await _pingService?.stopEchoTracking();
    // Stop RX wardriving (flushes batches).
    await _rxLogger?.stopWardriving(trigger: rxTrigger);

    // iOS's service runs per mode. Android's runs for the whole connection,
    // and the next notify turns its notification back to Connected.
    if (!BackgroundServiceManager.followsConnection) {
      await BackgroundServiceManager.stopService();
    }

    // Stop the countdowns, or "Next ping in Xs" keeps running after the stop.
    _autoPingTimer.stop();
    _rxWindowTimer.stop();

    // The mode is ending: the periodic scope-discovery repeater refresh
    // (Discovery or Hybrid only) has nothing left to run for.
    _scopeLifecycle.stopRepeaterRefreshTimer();

    if (_preferences.offlineMode && !_modeSwitchOwnsOfflineSave) {
      await _saveOfflineSession();
    }

    final ending = _currentNoiseFloorSession;
    await _endNoiseFloorSession();
    if (ending?.activity != null && rxTrigger != 'mode_switch' &&
        !_modeSwitchOwnsOfflineSave) {
      _finishedDrive = ending;
    }

    if (!keepHeartbeat) _apiService.disableHeartbeat();

    // The user is idle again, so the 15 minute idle disconnect takes over.
    _startIdleDisconnectTimer();

    _autoPingEnabled = false;
    _resetIdleAutoStop();
    _finishLiveActivitySession();

    // Clear the top-heard overlay on stop.
    _clearOverlayState();

    if (armCooldown) {
      // The shared cooldown includes Discovery because starting it can
      // immediately put another zero-hop request on the air.
      _cooldownTimer.start(5000);
      debugLog(
          '[${_autoMode.displayName.toUpperCase()} MODE] Shared cooldown started (5s) - blocks TX Ping and every auto mode');
    }
  }

  /// Toggle auto-ping mode (Active, Discovery, Hybrid, or Trace)
  /// Returns false if a start is blocked by the shared 5 second cooldown that
  /// follows any stop. Every mode is gated by it, Discovery included.
  Future<bool> toggleAutoPing(
    AutoMode mode, {
    bool Function()? shouldAbortBeforeTransmit,
    bool restore = false,
  }) async {
    // A phone or watch action supersedes a pending Siri start. A deferred
    // start clears its own wait before entering the normal start path.
    _siriGpsStart.cancel();
    if (_pingService == null) return false;

    if (ServerConfig.isAlpha && mode.needsFloodSlot) return false;
    final isPassive = mode == AutoMode.passive;
    final isHybrid = mode == AutoMode.hybrid;
    final isTargeted = mode == AutoMode.targeted;

    // If currently running the same mode, stop it (always allow stopping)
    if (_autoPingEnabled && _autoMode == mode) {
      // A second tap while the inline teardown below is still running. The
      // latch is set without a notify (the first frame that shows it is the
      // one after the teardown), so the button still reads enabled for those
      // few hundred milliseconds and a double tap gets here. Siri and the
      // watch read the latch directly and were already refused; this is the
      // same answer for the phone, without painting a Stopping flash for it.
      if (_autoPingStopping) return false;
      debugLog('[PING] Stopping auto mode: ${mode.name}');
      // Held for the whole branch, including the inline teardown below, which
      // parks no disable of its own and so left the session reading as running
      // across its three awaits while _autoPingEnabled was still true. A second
      // Stop landing there re-ran the whole teardown and re-armed the 5 second
      // cooldown from zero.
      _autoPingStopping = true;
      try {
        // Try graceful disable first - this queues disable if ping is in progress
        if (!await _pingService!.disableAutoPing()) return false;
        _autoPingWasEnabled = false;
        _cancelPendingAutoPingRestore();

        // If ping was in progress, disableAutoPing() queued the disable
        // Just update UI state - actual disable happens after RX window
        if (_pingService!.pendingDisable) {
          debugLog('[PING] Disable pending, will complete after RX window');
          // Don't change _autoPingEnabled yet - let RX window complete
          // But notify listeners so UI can grey out buttons and show "Stopping..."
          notifyListeners();
          return true;
        }

        // No ping in progress - immediate disable path. The shared finish
        // keeps the heartbeat (it stays on while connected to prevent session
        // expiry) and arms the 5 second cooldown.
        await _finishAutoPingStop(rxTrigger: 'user_stop');
      } finally {
        // Cleared on every exit, the parked-disable return included: from
        // there PingService.pendingDisable carries the stopping state, and
        // the drain re-raises this latch when it clears that flag.
        _autoPingStopping = false;
      }
    } else {
      // Ignore re-taps while a start is already in flight (prevents the
      // double-tap / concurrent-heartbeat storm during the session check)
      bool canStartNow() =>
          restore || !listeningOnly || (isPassive && _canResumeDiscovery);
      if (_autoPingStarting ||
          _isPingSending ||
          mode.needsFloodSlot &&
              (offlineMode || !floodTrafficEnabled || !txAllowed) ||
          !canStartNow()) {
        return false;
      }
      final service = _pingService;
      final connection = _meshCoreConnection;
      final offline = offlineMode;
      bool current() =>
          (!mode.needsFloodSlot || txAllowed && floodTrafficEnabled) &&
          identical(service, _pingService) &&
          isConnected &&
          identical(connection, _meshCoreConnection) &&
          offline == offlineMode &&
          !_userRequestedDisconnect &&
          !_isDisposed &&
          !_isAutoReconnecting &&
          (offline || _hasUploadAccess && _apiService.driveCurrent) &&
          canStartNow();

      if (_repeaterAdminSession != null) {
        debugLog(
            '[${mode.displayName.toUpperCase()} MODE] Start blocked by an open '
            'repeater admin session');
        return false;
      }

      // Block starting while the shared cooldown runs. Every mode, Discovery
      // included: it is the other half of the stop cooldown above, and the
      // buttons have always been greyed out here for Discovery too, so this only
      // closes the programmatic route (Siri, the watch, an idle auto-stop
      // restart) that could still slip through.
      //
      // Checked here, ahead of the starting latch, rather than after the
      // awaited session check. A refused start has no business spending a
      // /wardrive POST first, and the cancel of the idle-disconnect timer
      // below it has nothing to restart it, so a blocked tap used to leave the
      // session without its idle timeout. Discovery is the button people toggle
      // most, so the widened gate would have made that easy to hit.
      if (_cooldownTimer.isRunning) {
        debugLog(
            '[${mode.displayName.toUpperCase()} MODE] Start blocked by shared cooldown');
        return false;
      }

      // Set starting state immediately for instant UI feedback, BEFORE the
      // (awaited, network) session check so the buttons lock the moment it's tapped
      _autoPingStarting = true;
      notifyListeners();

      try {
        // Cancel idle disconnect timer — auto-ping keeps the session active
        _cancelIdleDisconnectTimer();

        // Check session validity before starting (skip in offline mode)
        if (!offline && !restore) {
          final sessionCheck = await _checkSessionBeforeAction();
          if (!sessionCheck) return false;
        }

        // The awaited session check can outlast the deadline an external
        // surface is holding a person on. Stop here, before any existing mode
        // is torn down, so an expired request never starts a session the
        // person was already told did not start.
        if (shouldAbortBeforeTransmit?.call() ?? false) {
          _lastSessionCheckFailureReason = ExternalCommandReason.commandExpired;
          return false;
        }

        if (!current()) return false;
        // Stop any existing mode first
        if (_autoPingEnabled) {
          await _pingService!.forceDisableAutoPing();
          // Stop TX echo tracking to prevent late timer callbacks
          await _pingService!.stopEchoTracking();
          await _rxLogger?.stopWardriving(trigger: 'mode_switch');
          // iOS only: Android's session service stays up across the switch.
          if (!BackgroundServiceManager.followsConnection) {
            await BackgroundServiceManager.stopService();
          }
          // Stop countdown timers when switching modes
          _autoPingTimer.stop();
          _rxWindowTimer.stop();
          // Clear top-heard overlay on mode switch
          _clearOverlayState();
          // Stop the scope-discovery periodic repeater refresh (Discovery or
          // Hybrid may not be the mode ending here); restarted below if the
          // new mode is Discovery or Hybrid.
          _scopeLifecycle.stopRepeaterRefreshTimer();
          // Save offline session if offline mode is enabled
          if (_preferences.offlineMode) {
            await _saveOfflineSession();
          }
          // End existing noise floor session before starting new mode
          await _endNoiseFloorSession();
        }

        if (!current()) return false;
        // Start new mode
        debugLog('[PING] Starting auto mode: ${mode.name}');
        _autoMode = mode;

        // Set interval from user preferences before starting
        final intervalMs = _preferences.autoPingInterval * 1000;
        _pingService!.setAutoPingInterval(intervalMs);
        debugLog(
            '[PING] Using interval from preferences: ${_preferences.autoPingInterval}s (${intervalMs}ms)');

        // Taken before the call, not after it: enableAutoPing sends and records
        // the session's first discovery before returning, and an observation
        // the session made must not fall outside the session's own boundary.
        final sessionStartedAt = DateTime.now();
        // The first schedule callback can set the GPS anchor before this
        // await completes. Preserve that fix, also across zone and link changes.
        if (ServerConfig.isAlpha && (!restore || _idleClock.since == null)) {
          _resetIdleAutoStop();
          _idleClock.since = sessionStartedAt;
        }
        final started = await _pingService!.enableAutoPing(
          restore: ServerConfig.isAlpha && restore,
          passiveMode: isPassive,
          hybridMode: isHybrid,
          targetedMode: isTargeted,
          targetRepeaterId: isTargeted ? _targetRepeaterId : null,
          shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
        );
        if (!started) {
          if (_pingService!.transmitAbortedByDeadline) {
            _lastSessionCheckFailureReason =
                ExternalCommandReason.commandExpired;
          }
          // Blocked by cooldown or already enabled
          if (_pingService!.isInCooldown()) {
            debugLog(
                '[PING] Auto mode start blocked by cooldown (${_pingService!.getRemainingCooldownSeconds()}s remaining)');
          } else {
            debugLog('[PING] Auto mode start blocked');
          }
          return false;
        }
        if (!current()) {
          await service?.forceDisableAutoPing();
          return false;
        }
        // Start RX wardriving for all modes
        // Reference: state.rxTracking.isWardriving = true in wardrive.js
        if (!ServerConfig.isAlpha || _currentNoiseFloorSession == null) {
          _advertCollector.reset();
        }
        _rxLogger?.startWardriving();
        _autoPingEnabled = true;
        if (!ServerConfig.isAlpha) _idleClock.since = DateTime.now();
        _startLiveActivitySession(startedAt: sessionStartedAt);
        if (isPassive || isHybrid) {
          _startScopeRepeaterRefreshForRunningMode();
        }

        // Start noise floor session for graph tracking. The label is the
        // enum's own name (active/passive/hybrid/targeted).
        _startNoiseFloorSession(mode.name, startedAt: sessionStartedAt);

        // Enable heartbeat for all auto-ping modes (not offline mode)
        // Heartbeat sends keepalive ~1 min before session expiry (4 min timer)
        // Active/Hybrid pings renew session when moving, but heartbeat is the
        // safety net when stationary (25m distance filter skips TX pings)
        if (!_preferences.offlineMode) {
          _apiService.enableHeartbeat(
            gpsProvider: () {
              // Provide current GPS coordinates for heartbeat (matching wardrive.js)
              final pos = _gpsService.lastPosition;
              if (pos == null) return null;
              return (lat: pos.latitude, lon: pos.longitude);
            },
          );
          debugLog('[HEARTBEAT] Enabled for ${mode.name} Mode');
        }

        // Start iOS's per-mode service for continuous operation. Android's
        // session service is already up for the connection (only
        // _syncConnectionService starts it), so it only takes the mode's
        // notification and wake lock.
        final n = androidNotificationContent(
          listeningOnly: listeningOnly,
          mode: mode,
          stats: _pingStats,
          queueSize: _queueSize,
        );
        if (BackgroundServiceManager.followsConnection) {
          await BackgroundServiceManager.updateNotification(
            title: n.title,
            body: n.body,
            keepAwake: _keepServiceAwake,
          );
        } else {
          await BackgroundServiceManager.startService(
            title: n.title,
            body: n.body,
            keepAwake: _keepServiceAwake,
          );
        }
      } finally {
        _startingDeferredHistory.clear();
        // Clear starting state on every path (session/cooldown/blocked early
        // returns, exceptions, and success) so the buttons never stay disabled
        _autoPingStarting = false;
        // The idle disconnect timer was cancelled at the top of this block. A
        // start that did not come up (a failed session check, which a cellular
        // dead spot is enough for; an expired external deadline; a refused
        // enable) has to give it back, or the radio sits connected with no
        // idle timeout until the user does something else. Restarting rather
        // than never cancelling keeps the 15 minute timer from firing into the
        // middle of a start. Skipped when the failure itself disconnected.
        if (!_autoPingEnabled && isConnected) _startIdleDisconnectTimer();
        notifyListeners();
      }
    }

    notifyListeners();
    return true;
  }

  // Keep observations available to logs, stats and History. Snapshot the
  // timestamps already on the map, so late replies cannot restore cleared pins.
  final _hiddenMarkerTimes = <DateTime>{};
  int _markerClearRevision = 0;
  int get markerClearRevision => _markerClearRevision;
  bool isLiveMarkerHidden(DateTime time) => _hiddenMarkerTimes.contains(time);

  void clearLivePingMarkers() {
    _hiddenMarkerTimes
      ..clear()
      ..addAll(_txPings.map((p) => p.timestamp))
      ..addAll(_rxPings.map((p) => p.timestamp))
      ..addAll(_discLogEntries.map((p) => p.timestamp))
      ..addAll(_traceLogEntries.map((p) => p.timestamp))
      ..addAll(_deferredPingMarkers.map((p) => p.timestamp));
    _dashboardLookup = null;
    _scopeMarkers.clear();
    _markerClearRevision++;
    _notifyMapNow();
  }

  /// Clear ping markers from map
  void clearPings() {
    _txPings.clear();
    _rxPings.clear();
    _discLogEntries.clear();
    _traceLogEntries.clear();
    _scopeLog.clear();
    _dashboardLookup = null;
    _scopeMarkers.clear();
    _scopeMarkerRevision++;
    _deferredPingMarkers.clear();
    _lastDeferredMarkerLat = null;
    _lastDeferredMarkerLon = null;
    _siriObservationRevision++;
    _clearOverlayState();
    _pingService?.resetStats();
    _notifyMapNow();
  }

  /// Clear log entries
  void clearLogs() {
    _txLogEntries.clear();
    _rxLogEntries.clear();
    _discLogEntries.clear();
    _traceLogEntries.clear();
    _scopeLog.clear();
    _dashboardLookup = null;
    _scopeMarkers.clear();
    _scopeMarkerRevision++;
    _deferredPingMarkers.clear();
    _lastDeferredMarkerLat = null;
    _lastDeferredMarkerLon = null;
    _siriObservationRevision++;
    _errorLogEntries.clear();
    _errorsSeen = _errorsLogged;
    _clearOverlayState();
    _notifyMapNow();
  }

  /// Withdraw a Discovery entry whose write or listening window was interrupted.
  void _removeDiscLogEntry(DiscLogEntry entry) {
    final before = _discLogEntries.length;
    _discLogEntries.removeWhere((e) => identical(e, entry));
    if (_discLogEntries.length == before) return;
    _siriObservationRevision++;
    debugLog('[APP] Incomplete Discovery log entry withdrawn');
    _notifyMapNow();
  }

  /// Add a discovery log entry (from Discovery Mode)
  void _addDiscLogEntry(DiscLogEntry entry) {
    _discLogEntries.insert(0, entry);
    if (_discLogEntries.length > _maxLogEntries) {
      _discLogEntries.removeLast();
    }
    _siriObservationRevision++;
    debugLog(
        '[APP] Discovery log entry added: ${entry.nodeCount} nodes discovered');
    _notifyMapNow();
  }

  /// Add a trace log entry (from Trace Mode)
  void _addTraceLogEntry(TraceLogEntry entry) {
    _traceLogEntries.insert(0, entry);
    if (_traceLogEntries.length > _maxLogEntries) {
      _traceLogEntries.removeLast();
    }
    _siriObservationRevision++;
    debugLog(
        '[APP] Trace log entry added: target=${entry.targetRepeaterId}, success=${entry.success}');

    // The entry arrives unfinished; the Top Heard box learns the target when
    // the window closes, in onTraceWindowComplete.
    _notifyMapNow();
  }

  /// Add a scope request log entry (from a Discovery/Hybrid Mode sweep).
  /// Scope markers update the map separately at send and completion.
  void _addScopeLogEntry(ScopeLogEntry entry) {
    _scopeLog.add(entry);
    debugLog('[SCOPES] Log entry added: outcome=${entry.outcome.name}');
    // The status bar's Scopes chip: one per repeater that answered.
    if (entry.outcome == ScopeLogOutcome.answered ||
        entry.outcome == ScopeLogOutcome.withheldHourlyCap) {
      _pingService?.recordScopeAnswer();
    }
    notifyListeners();
  }

  /// Log a user-facing error message
  /// Set [autoSwitch] to false to log without navigating to error log tab
  void logError(String message,
      {ErrorSeverity severity = ErrorSeverity.error, bool autoSwitch = true}) {
    _errorLogEntries.add(UserErrorEntry(
      timestamp: DateTime.now(),
      message: message,
      severity: severity,
    ));
    if (_errorLogEntries.length > _maxErrorEntries) {
      _errorLogEntries.removeAt(0);
    }
    _errorsLogged++;
    // Already looking at the Errors tab: it is seen as it arrives.
    if (_errorLogOnScreen) _errorsSeen = _errorsLogged;
    if (autoSwitch) {
      _requestErrorLogSwitch = true; // Auto-switch to error log
    }
    notifyListeners();
  }

  // ============================================
  // Queue Controls
  // ============================================

  /// Force upload queued pings
  Future<void> forceUploadQueue() async {
    await _apiQueueService.forceUpload();
  }

  /// Clear the queue. False when a save, a connection or a final discard
  /// still owns it: nothing was removed and the driver is told to retry.
  Future<bool> clearQueue() async {
    try {
      await _apiQueueService.clear();
      return true;
    } on OfflineSaveException {
      logError('The queue is busy. Nothing was cleared. Try again shortly.',
          severity: ErrorSeverity.warning, autoSwitch: false);
      return false;
    } finally {
      notifyListeners();
    }
  }

  // ============================================
  // Offline Mode
  // ============================================

  /// Toggle offline mode
  ///
  /// Returns a record with:
  /// - `success`: true if mode was changed successfully
  /// - `error`: optional error message if mode switch failed
  ///
  /// When connected, performs hot-switch between modes:
  /// - Online → Offline: waits for ping, flushes queue, releases API session
  /// - Offline → Online: waits for ping, saves offline session, requests new auth
  Future<({bool success, String? error})> setOfflineMode(bool enabled) async {
    if (isSwitchingServer) {
      return (success: false, error: 'The server is being changed.');
    }
    if (_isSwitchingMode) {
      return (success: false, error: 'A mode switch is already in progress.');
    }
    // If already in requested mode, nothing to do
    if (_preferences.offlineMode == enabled) {
      debugLog('[APP] Already in ${enabled ? 'offline' : 'online'} mode');
      return (success: true, error: null);
    }

    // If not connected, simple mode change
    if (!isConnected) {
      return _setOfflineModeSimple(enabled);
    }

    // Hot-switch while connected
    return enabled ? await _switchToOfflineMode() : await _switchToOnlineMode();
  }

  /// Simple offline mode change (when not connected)
  ({bool success, String? error}) _setOfflineModeSimple(bool enabled) {
    _preferences = _preferences.copyWith(offlineMode: enabled);
    _apiQueueService.offlineMode = enabled;
    debugLog('[APP] Offline mode ${enabled ? 'enabled' : 'disabled'}');

    if (enabled) {
      // Cancel zone check retries — offline mode doesn't need zone validation
      _clearZoneCheckError();
      _isCheckingZone = false;
      _stopMaintenancePolling();
      // Start periodic auto-save to prevent data loss from app kill
      _startOfflineAutoSaveTimer();
      // Clear zone data when entering offline mode
      _inZone = null;
      _currentZone = null;
      _nearestZone = null;
      _lastZoneCheckPosition = null;
      _borderLoader.forget();
      _regionBorders.clear();
      debugLog('[GEOFENCE] Cleared zone data for offline mode');
    } else {
      // Stop auto-save timer when leaving offline mode
      _stopOfflineAutoSaveTimer();
      unawaited(_refreshAlphaUpdate());
      // Re-check zone status when exiting offline mode
      if (_currentPosition != null) {
        debugLog(
            '[GEOFENCE] Re-checking zone status after offline mode disabled');
        checkZoneStatus();
      }
    }

    notifyListeners();
    return (success: true, error: null);
  }

  /// Switch from online to offline mode while connected
  Future<({bool success, String? error})> _switchToOfflineMode() async {
    debugLog('[APP] Hot-switching to offline mode while connected');
    // Before the first await: the gate still reads open until Offline Mode
    // is set at the end, so no new scope runner may start in between.
    _scopeLifecycle.beginModeSwitch(ScopeStopEvent.offlineSwitch);
    try {
      return await _switchToOfflineModeSteps();
    } finally {
      _scopeLifecycle.endModeSwitch();
    }
  }

  Future<({bool success, String? error})> _switchToOfflineModeSteps() async {
    _isSwitchingMode = true;
    _modeSwitchError = null;
    _invalidateLiveSessionRecovery();
    notifyListeners();

    String? pausedSession;
    try {
      await _waitForLiveSessionRecovery();
      await _stopAutoPingGracefully(keepHeartbeat: true);
      if (!isConnected) {
        return (success: false, error: 'The radio disconnected.');
      }

      // Stop writers before taking the same bounded snapshot as Disconnect.
      // A refused write leaves the live session in charge of the queue.
      if (_apiService.hasSession) {
        final generation = _apiQueueService.generation;
        pausedSession = _apiService.sessionId;
        final saved = await _finishOnlineUploads(switching: true);
        if (!saved ||
            !isConnected ||
            generation != _apiQueueService.generation ||
            pausedSession != _apiService.sessionId) {
          _modeSwitchError = 'Could not finish pending uploads. '
              'Check storage and connection, then retry Offline Mode.';
          return (success: false, error: _modeSwitchError);
        }
        if (_apiService.installation == null) await _apiQueueService.clear();
        if (!isConnected || pausedSession != _apiService.sessionId) {
          return (success: false, error: 'The connection changed.');
        }
      } else if (_apiQueueService.hasLiveRecords) {
        _modeSwitchError = 'Pending uploads have no active session.';
        return (success: false, error: _modeSwitchError);
      }
      _apiService.disableHeartbeat();

      // 4. Release API session
      if (_devicePublicKey != null && _apiService.hasSession) {
        debugLog('[APP] Releasing API session for offline mode');
        try {
          await _apiService.requestAuth(
            reason: 'disconnect',
            publicKey: _devicePublicKey!,
          );
          debugLog('[APP] API session released successfully');
        } catch (e) {
          debugError('[APP] Failed to release API session: $e');
          // Continue anyway - session will timeout naturally
        }
      }

      if (!isConnected) {
        return (success: false, error: 'The radio disconnected.');
      }
      _preferences = _preferences.copyWith(offlineMode: true);
      _apiQueueService.offlineMode = true;

      // 5b. Start periodic auto-save to prevent data loss from app kill
      _startOfflineAutoSaveTimer();

      // 5c. Cancel zone check retries and maintenance polling
      _clearZoneCheckError();
      _isCheckingZone = false;
      _stopMaintenancePolling();

      // 6. Clear zone data
      _inZone = null;
      _currentZone = null;
      _nearestZone = null;
      _lastZoneCheckPosition = null;
      _borderLoader.forget();
      _regionBorders.clear();
      debugLog('[GEOFENCE] Cleared zone data for offline mode');

      // Smart Pinging has no server to ask in Offline Mode.
      _syncRecentCoverage();

      if (ServerConfig.isAlpha) await _configurePathHashMode();
      debugLog('[APP] Successfully switched to offline mode');
      return (success: true, error: null);
    } catch (e) {
      debugError('[APP] Error switching to offline mode: $e');
      _modeSwitchError = 'Failed to switch to offline mode: $e';
      return (success: false, error: _modeSwitchError);
    } finally {
      // Keep live advert intake paused until the offline buffer owns new
      // records. A failed handoff resumes uploads on the original session.
      if (isConnected &&
          pausedSession != null &&
          (_preferences.offlineMode ||
              pausedSession == _apiService.sessionId)) {
        _apiQueueService.resumeScheduledUploads();
      }
      _isSwitchingMode = false;
      notifyListeners();
    }
  }

  /// Switch from offline to online mode while connected
  Future<({bool success, String? error})> _switchToOnlineMode() async {
    debugLog('[APP] Hot-switching to online mode while connected');
    // No scope runner starts while the switch runs; the new session's gate
    // decides once it is over.
    _scopeLifecycle.beginModeSwitch(ScopeStopEvent.onlineSwitch);
    try {
      final result = await _switchToOnlineModeSteps();
      if (result.success) unawaited(_refreshAlphaUpdate());
      return result;
    } finally {
      _scopeLifecycle.endModeSwitch();
    }
  }

  /// Asks the server whether this spot is in a zone without touching any
  /// state, so a Go Online the zone check would refuse is refused before it
  /// stops wardriving. Null means go ahead; otherwise the error to show. Only
  /// a definite refusal blocks: an in-zone answer still goes through the full
  /// zone check and auth below.
  Future<String?> _goOnlineZonePreflight() async {
    final position = await _pickAuthFix();
    if (position == null) return null;
    final result = await _apiService.checkZoneStatus(
      lat: position.latitude,
      lon: position.longitude,
      accuracyMeters: position.accuracy,
      appVersion: _appVersion,
      radioFreq: liveRadioConfig ?? _lastRadioConfig,
    );
    if (result == null || result['reason'] == 'network_error') {
      debugError('[APP] Cannot switch to online mode: zone check got no '
          'answer');
      throw unavailable;
    }
    if (result['success'] != true) {
      final reason = result['reason'] as String?;
      debugError('[APP] Cannot switch to online mode: zone check refused '
          '($reason)');
      return _getErrorMessage(reason, result['message'] as String?);
    }
    if (result['in_zone'] == false) {
      debugError('[APP] Cannot switch to online mode: not in a zone');
      return goOnlineOutsideZoneMessage(
          result['nearest_zone'] as Map<String, dynamic>?,
          isImperial: _preferences.isImperial);
    }
    if (result['in_zone'] != true) {
      return _getErrorMessage('outside_zone', null);
    }
    return null;
  }

  Future<({bool success, String? error})> _switchToOnlineModeSteps() async {
    _isSwitchingMode = true;
    _modeSwitchError = null;
    var switchSucceeded = false;
    notifyListeners();

    try {
      // Every check that can refuse the switch runs before anything stops.
      // A refusal used to land after wardriving had stopped and the offline
      // session had been closed, so each failed tap ended the drive and split
      // it into another file.
      final deviceName = (_meshCoreConnection?.selfInfo?.name ??
              connectedDeviceName?.replaceFirst('MeshCore-', ''));

      if (deviceName == null || deviceName.isEmpty) {
        debugError(
            '[APP] Cannot switch to online mode: no device name available');
        _modeSwitchError = 'Device name not available';
        return (success: false, error: _modeSwitchError);
      }

      if (_devicePublicKey == null) {
        debugError(
            '[APP] Cannot switch to online mode: no public key available');
        _modeSwitchError = 'Device public key not available';
        return (success: false, error: _modeSwitchError);
      }

      if (!await _allowProfileUpload(_devicePublicKey)) {
        _modeSwitchError = 'Check Profile Visibility in Account & Access before going online.';
        return (success:false, error:_modeSwitchError);
      }
      if (_currentPosition == null) {
        debugError('[APP] Cannot switch to online mode: no GPS position');
        _modeSwitchError = 'GPS position required for online mode';
        return (success: false, error: _modeSwitchError);
      }

      final generation = _connectGeneration;
      final revision = ServerConfig.revision.value;
      bool current() =>
          !_isDisposed &&
          isConnected &&
          offlineMode &&
          generation == _connectGeneration &&
          _serverOperations.connectionCurrent(revision);
      // A retry here must repeat the zone check, before opening a drive.
      final attempt = _verificationAttempt;
      bool checking() => current() && attempt == _verificationAttempt;
      while (checking()) {
        try {
          final zoneRefusal = await _goOnlineZonePreflight();
          if (zoneRefusal == null) break;
          _modeSwitchError = zoneRefusal;
          return (success: false, error: _modeSwitchError);
        } on GrantFailure catch (failure) {
          final choice = await _promptVerification(
              failure, checking, VerificationAction.checkZone);
          if (choice != StartChoice.retry) return (success: false, error: null);
        }
      }
      if (!checking()) return (success: false, error: null);

      final access = await _verifyAccess(
          current: current, action: VerificationAction.goOnline);
      if (!current() || access != StartChoice.online) {
        // The verification dialog already explained why we stayed offline.
        return (success: false, error: null);
      }

      _authorizedBy = grants;
      _authorizedEpoch = grants?.authorityEpoch;
      bool sameAttempt() =>
          !_isDisposed &&
          isConnected &&
          generation == _connectGeneration &&
          _serverOperations.connectionCurrent(revision);
      bool stillAuthorized() => sameAttempt() && _hasUploadAccess;

      // 1. Gracefully stop auto-ping if running (waits for RX window to complete)
      await _stopAutoPingGracefully();
      if (!stillAuthorized()) {
        return (success: false, error: 'Upload access changed');
      }

      // 2. Save accumulated offline pings as session file. The only save on
      //    this path: the stop above holds its own back so the file is written
      //    once, here, after everything it flushed has landed in the queue.
      if (!await _saveOfflineSession() || hasUnsavedSessions) {
        _modeSwitchError = _saveWarning;
        return (success: false, error: _modeSwitchError);
      }

      // Clear offline mode before zone check so checkZoneStatus() doesn't skip the API call
      if (!stillAuthorized()) {
        return (success: false, error: 'Upload access changed');
      }
      _preferences = _preferences.copyWith(offlineMode: false);
      _apiQueueService.offlineMode = false;

      debugLog('[APP] Re-checking zone status before auth...');
      await checkZoneStatus();

      if (zoneCode == null) {
        debugError('[APP] Cannot switch to online mode: not in a zone');
        _modeSwitchError = _inZone == false
            ? goOnlineOutsideZoneMessage(_nearestZone,
                isImperial: _preferences.isImperial)
            : zoneCheckErrorReason == 'network'
                ? serverUnreachable
                : 'Could not determine your zone. Check GPS and internet connection.';
        return (success: false, error: _modeSwitchError);
      }

      // ============================================================
      // STAGE 1: Try existing public_key authentication
      // ============================================================
      debugLog(
          '[APP] Stage 1: Attempting auth with public_key: ${_devicePublicKey!.substring(0, 16)}...');

      final modelString = _meshCoreConnection?.deviceModel?.manufacturer ??
          _meshCoreConnection?.deviceInfo?.manufacturer ??
          'Unknown';

      // The connect /auth's fix choice: the raw current fix is refused
      // gps_inaccurate when it is coarse, and by now wardriving has stopped.
      final authFix = await _pickAuthFix() ?? _currentPosition!;

      var result = await _admit(
        () => _apiService.requestAuth(
          reason: 'connect',
          requestFlood: _requestFlood,
          floodScope: _personalScope,
          shouldStoreSession: stillAuthorized,
          configureBeforeTransmit: true,
          publicKey: _devicePublicKey!,
          who: deviceName,
          appVersion: _appVersion,
          power: _preferences.powerLevel,
          iataCode: zoneCode ?? _preferences.iataCode,
          model: modelString,
          radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
          lat: authFix.latitude,
          lon: authFix.longitude,
          accuracyMeters: authFix.accuracy,
        ),
        current: sameAttempt,
        action: VerificationAction.goOnline,
      );
      if (result?['reason'] == 'upload_paused') {
        return (success: false, error: null);
      }

      // Check for maintenance mode
      if (result != null && result['maintenance'] == true) {
        _maintenanceMode = true;
        _maintenanceMessage = result['maintenance_message'] as String?;
        _maintenanceUrl = result['maintenance_url'] as String?;
        debugLog(
            '[MAINTENANCE] Auth returned maintenance: $_maintenanceMessage');
        _startMaintenancePolling();
        notifyListeners();
        _modeSwitchError =
            _maintenanceMessage ?? 'Service is under maintenance';
        return (success: false, error: _modeSwitchError);
      }

      // Check if Stage 1 succeeded
      if (result != null && result['success'] == true) {
        debugLog('[APP] Stage 1 succeeded: authenticated via public_key');
        if (result['type'] != null) {
          _authType = result['type'] as String;
          debugLog('[APP] Auth type: $_authType');
          notifyListeners();
        }
        _syncZoneCapacityFromAuth(result);
      } else if (result == null) {
        // API unreachable (null = network/timeout error)
        debugError('[APP] API unreachable - network error');
        _modeSwitchError = serverUnreachable;
        return (success: false, error: _modeSwitchError);
      } else {
        final stage1Reason = result['reason'] as String?;
        debugLog('[APP] Stage 1 declined: $stage1Reason');
        if (stage1Reason != 'unknown_device') {
          _modeSwitchError =
              _getErrorMessage(stage1Reason, result['message'] as String?);
          return (success: false, error: _modeSwitchError);
        }

        debugLog('[APP] Stage 2: Attempting registration via contact_uri...');

        String? contactUri;
        try {
          debugLog('[APP] Requesting signed contact URI from device...');
          contactUri = await _meshCoreConnection!.exportContact();
          debugLog('[APP] Received registration contact');
        } catch (e) {
          debugError('[APP] Failed to get contact URI from device: $e');
          _modeSwitchError = radioExportFailed;
          return (success: false, error: _modeSwitchError);
        }

        final registerResult = await _admit(
          () => _apiService.requestAuth(
            reason: 'register',
            requestFlood: _requestFlood,
            floodScope: _personalScope,
            publicKey: _devicePublicKey,
            shouldStoreSession: stillAuthorized,
            configureBeforeTransmit: true,
            contactUri: contactUri,
            who: deviceName,
            appVersion: _appVersion,
            power: _preferences.powerLevel,
            iataCode: zoneCode ?? _preferences.iataCode,
            model: modelString,
            radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
            lat: authFix.latitude,
            lon: authFix.longitude,
            accuracyMeters: authFix.accuracy,
          ),
          current: sameAttempt,
          action: VerificationAction.goOnline,
        );

        if (registerResult == null) {
          debugError('[APP] Stage 2 failed: network error (API unreachable)');
          _modeSwitchError = serverUnreachable;
          return (success: false, error: _modeSwitchError);
        }

        if (registerResult['reason'] == 'upload_paused') {
          return (success: false, error: null);
        }
        if (registerResult['success'] != true) {
          final serverReason =
              registerResult['reason'] as String? ?? 'registration_failed';
          final serverMessage = registerResult['message'] as String?;
          debugError(
              '[APP] Stage 2 failed: $serverReason - ${serverMessage ?? 'no message'}');
          _modeSwitchError = serverMessage ?? 'Registration rejected by server';
          return (success: false, error: _modeSwitchError);
        }

        // Registration successful
        debugLog('[APP] Stage 2 succeeded: registered and authenticated');
        if (registerResult['type'] != null) {
          _authType = registerResult['type'] as String;
          debugLog('[APP] Auth type: $_authType');
          notifyListeners();
        }
        _syncZoneCapacityFromAuth(registerResult);

        result = registerResult;
      }

      if (!stillAuthorized()) {
        return (success: false, error: 'Upload access changed');
      }

      // Keep the drive blocked until the new scope, hop width and receive
      // filters are applied, including after a contact registration.
      final drive = _apiService.driveGeneration;
      final connection = _meshCoreConnection;
      final radio = _devicePublicKey;
      final session = _apiService.sessionId;
      bool owns() =>
          stillAuthorized() &&
          identical(connection, _meshCoreConnection) &&
          drive == _apiService.driveGeneration &&
          session == _apiService.sessionId;
      if (connection == null || radio == null || session == null || !owns()) {
        return (success: false, error: 'The connection changed.');
      }
      try {
        final applied =
            await _applyRecoveredSessionConfiguration(connection, owns);
        if (!applied || !owns() || !_apiService.confirmConfiguration(drive)) {
          _modeSwitchError =
              'Could not apply regional radio settings. You are still offline.';
          return (success: false, error: _modeSwitchError);
        }
        switchSucceeded = true;
      } finally {
        if (!switchSucceeded && owns()) {
          _apiService.pauseTransmissions();
          await _apiService.requestAuth(reason: 'disconnect', publicKey: radio);
        }
      }
      _stopOfflineAutoSaveTimer();
      // Track session zone for zone-to-zone transfer detection
      _sessionZoneCode = _apiService.sessionOrigin ?? zoneCode;
      _sessionGroupCode = zoneGroupCode;

      // Smart Pinging follows the new session and zone.
      _syncRecentCoverage();

      debugLog('[APP] Successfully switched to online mode');
      return (success: true, error: null);
    } catch (e) {
      debugError('[APP] Error switching to online mode: $e');
      _modeSwitchError = 'Failed to switch to online mode: $e';
      return (success: false, error: _modeSwitchError);
    } finally {
      if (!switchSucceeded) {
        _preferences = _preferences.copyWith(offlineMode: true);
        _apiQueueService.offlineMode = true;
      }
      _isSwitchingMode = false;
      notifyListeners();
    }
  }

  /// Gracefully stop auto-ping mode if running, waiting for RX window to complete
  /// This prevents data loss by letting the TX echo tracking finish naturally
  Future<void> _stopAutoPingGracefully({bool keepHeartbeat = false}) async {
    if (!_autoPingEnabled || _pingService == null) return;

    debugLog('[APP] Gracefully stopping auto-ping mode for mode switch');

    // The switch owns the offline session save from here until this method
    // returns: the drain below runs on PingService's own callback, and both
    // of them saving wrote the file twice.
    _modeSwitchOwnsOfflineSave = true;
    try {
      // 1. Request graceful disable (sets pendingDisable if ping in progress)
      //    This prevents new pings from being scheduled after RX window ends
      await _pingService!.disableAutoPing();
      notifyListeners(); // UI shows "Stopping..." state

      // 2. Wait for TX echo tracking / RX window to finish naturally (~7
      //    seconds). Don't wait for the cooldown: proceed as soon as the RX
      //    window ends. A parked disable drains during this wait and runs the
      //    shared finish itself; running it again below is what makes the two
      //    sub-cases end in the same state.
      await _waitForPingToComplete();

      // 3. The discovery countdown is the one timer the user stop paths leave
      //    alone, because a discovery window that is still open belongs to the
      //    session being torn down here.
      _discoveryWindowTimer.stop();

      // 4. A switch to offline can still be refused if storage fails. Keep
      //    the live heartbeat until that handoff succeeds.
      //    The 5 second cooldown is armed and LEFT RUNNING
      //    (this used to stop it, including the one the drain had just armed),
      //    so a mode cannot be restarted into the switch.
      await _finishAutoPingStop(
        rxTrigger: 'mode_switch',
        keepHeartbeat: keepHeartbeat,
      );
    } finally {
      _modeSwitchOwnsOfflineSave = false;
    }
    debugLog('[APP] Auto-ping mode stopped gracefully');
    notifyListeners();
  }

  /// Wait for any ping operation to complete (TX sending or RX window)
  Future<void> _waitForPingToComplete() async {
    const pollInterval = Duration(milliseconds: 100);
    const maxWaitTime = Duration(seconds: 10); // Safety timeout
    final startTime = DateTime.now();

    while (isPingInProgress) {
      if (DateTime.now().difference(startTime) > maxWaitTime) {
        debugWarn('[APP] Timeout waiting for ping to complete');
        break;
      }
      debugLog('[APP] Waiting for ping to complete...');
      await Future.delayed(pollInterval);
    }
  }

  /// Retry switching to online mode after a failed attempt
  Future<({bool success, String? error})> retryOnlineMode() async {
    if (!isConnected) {
      return (success: false, error: 'Not connected to device');
    }
    if (!_preferences.offlineMode) {
      return (success: true, error: null); // Already online
    }
    return _switchToOnlineMode();
  }

  /// Device name recorded on an offline session.
  ///
  /// Existing recordings retain their original names, even after migration.
  String? get _offlineDeviceName => (_meshCoreConnection?.selfInfo?.name ??
          connectedDeviceName?.replaceFirst('MeshCore-', '') ??
          // A reconnect that gave up has already dropped the connection.
          _displayDeviceName);

  /// For ordinary disconnects and switching offline. Forced drops, including
  /// stationary revocation, must never be turned into offline uploads.
  Future<bool> _finishOnlineUploads({bool switching = false}) async {
    // A physical disconnect may interrupt a mode switch. Do not snapshot
    // the same live queue twice. Retry a refused switch as a final save.
    final active = _finishingUploads;
    if (active != null) {
      final saved = await active;
      if (saved || switching) return saved;
    }
    final saving = _preserveOnlineUploads(switching: switching);
    _finishingUploads = saving;
    try {
      return await saving;
    } finally {
      if (identical(_finishingUploads, saving)) _finishingUploads = null;
    }
  }

  Future<bool>? _finishingUploads;

  Future<bool> _preserveOnlineUploads({required bool switching}) async {
    final generation = _apiQueueService.generation;
    final id = _apiService.sessionId;
    final key = _devicePublicKey;
    final name = _offlineDeviceName;
    final contact = _offlineContactUri;
    final config = liveRadioConfig ?? _lastRadioConfig;
    try {
      final result = await drainForDisconnect(_apiQueueService, _apiService);
      if (result.tagged > 0) {
        debugLog(
            '[SESSION] Excluded ${result.tagged} tagged pings from offline storage');
      }
      var count = result.pending.length;
      if (_apiService.installation != null) {
        if (generation != _apiQueueService.generation ||
            id != _apiService.sessionId) {
          return false;
        }
        if (count == 0 && result.tagged == 0) return true;
        count = await _apiQueueService.transferForDisconnect(
          _offlineSessionService,
          devicePublicKey: key,
          deviceName: name,
          contactUri: contact,
          radioConfig: config,
          deviceModel: _manufacturerString,
          powerLevel: _preferences.powerLevel,
          appVersion: _appVersion,
        );
      } else if (count > 0) {
        await _offlineSessionService.saveSession(
          result.pending,
          retainOnFailure: !switching,
          devicePublicKey: key,
          deviceName: name,
          contactUri: contact,
          radioConfig: config,
          deviceModel: _manufacturerString,
          powerLevel: _preferences.powerLevel,
          appVersion: _appVersion,
        );
      }
      if (count == 0) return true;
      logError(
        'Upload unconfirmed. Saved $count pending records in '
        'Settings > Data > Offline Sessions. Check the map before retrying.',
        severity: ErrorSeverity.warning,
        autoSwitch: false,
      );
      return true;
    } catch (e) {
      debugError('[APP] Failed to preserve pending uploads: $e');
      if (!switching) {
        logError(hasUnsavedSessions
            ? _saveWarning
            : 'Could not save pending uploads.');
      }
      return false;
    }
  }

  @visibleForTesting
  ApiQueueService get recordingQueue => _apiQueueService;

  /// The save that Disconnect runs before it releases the session.
  @visibleForTesting
  Future<bool> finishOnlineUploads() => _finishOnlineUploads();
  @visibleForTesting
  Future<bool> finishRecording() => _saveOfflineSession();

  void _attachRecording() {
    _apiQueueService.onUploadHeld = (rows) {
      // Say only what happens: these rows are in no queue and no offline
      // session, and the server is asked about them at the next connection
      // of the same radio and account.
      logError(
          'An upload of $rows ${rows == 1 ? 'record' : 'records'} was sent '
          'but not confirmed. ${rows == 1 ? 'It is' : 'They are'} kept on '
          'this phone, outside Offline Sessions, and checked with the server '
          'when this radio and account connect again.',
          severity: ErrorSeverity.warning,
          autoSwitch: false);
    };
    _apiQueueService.onUploadDropped = (rows) {
      logError(
          '$rows unconfirmed ${rows == 1 ? 'record was' : 'records were'} '
          'removed. The server can no longer say whether '
          '${rows == 1 ? 'it' : 'they'} arrived: more than 90 days passed, '
          'or the account or the upload key of this app changed.',
          severity: ErrorSeverity.warning,
          autoSwitch: false);
    };
    if (!_offlineSessionService.signed) return;
    _apiQueueService.recordings = _offlineSessionService;
    _apiQueueService.onOfflineRow = () async {
      if (_finalOfflineSave != null) await _finalOfflineSave;
      if (!_isDisposed && _apiQueueService.offlinePingCount > 0) {
        await _writeOfflineSnapshot(finalize: false);
      }
    };
  }

  Future<bool>? _finalOfflineSave;

  Future<bool> _saveOfflineSession() {
    return _finalOfflineSave ??= _writeOfflineSnapshot(finalize: true)
        .whenComplete(() => _finalOfflineSave = null);
  }

  Future<bool> _writeOfflineSnapshot({required bool finalize}) async {
    final pings = _apiQueueService.getOfflinePingsSnapshot();
    if (pings.isEmpty) {
      if (finalize) _offlineSessionService.finalizeCurrentSession();
      return true;
    }
    var saved = true;
    try {
      await _offlineSessionService.updateCurrentSession(
        pings,
        retainOnFailure: finalize,
        finalize: finalize,
        devicePublicKey: _devicePublicKey,
        deviceName: _offlineDeviceName,
        contactUri: _offlineContactUri,
        radioConfig: liveRadioConfig ?? _lastRadioConfig,
        deviceModel: _meshCoreConnection?.deviceModel?.manufacturer ??
            _meshCoreConnection?.deviceInfo?.manufacturer ??
            _manufacturerString,
        powerLevel: _preferences.powerLevel,
        appVersion: _appVersion,
      );
    } on OfflineSaveException catch (error) {
      saved = false;
      logError(finalize && hasUnsavedSessions
          ? _saveWarning
          : 'Auto-save failed. Keep MeshMapper open while it retries.');
      if (!finalize || !error.retained) return false;
    }
    if (finalize) {
      // Only release the captured prefix once the store owns it, either
      // durably or in the explicit retry snapshot with its original device.
      _apiQueueService.acknowledgeOfflinePings(pings);
      _offlineSessionService.finalizeCurrentSession();
      notifyListeners();
    }
    return saved;
  }

  void _autoSaveOfflinePings() {
    if (!_preferences.offlineMode ||
        _finalOfflineSave != null ||
        _apiQueueService.offlinePingCount == 0) {
      return;
    }
    unawaited(_writeOfflineSnapshot(finalize: false));
  }

  void _startOfflineAutoSaveTimer() {
    _offlineAutoSaveTimer?.cancel();
    _offlineAutoSaveTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      _autoSaveOfflinePings();
    });
    debugLog('[OFFLINE] Auto-save timer started (60s interval)');
  }

  void _stopOfflineAutoSaveTimer() {
    if (_offlineAutoSaveTimer != null) {
      _offlineAutoSaveTimer!.cancel();
      _offlineAutoSaveTimer = null;
      debugLog('[OFFLINE] Auto-save timer stopped');
    }
  }

  /// Upload a stored offline session
  Future<bool> uploadOfflineSession(String filename) async {
    final session = _offlineSessionService.sessionForUpload(filename);
    if (session == null) return false;
    final rows = session.data['pings'];
    if (rows is! List || rows.any((row) => row is! Map)) return false;
    // Mobile uploads always authenticate the saved drive separately.
    if (!kIsWeb || rows.any((row) => row['type'] == 'ADVERT')) {
      return await uploadOfflineSessionWithAuth(filename) ==
          OfflineUploadResult.success;
    }
    if (profileUploadHeld(session.devicePublicKey)) return false;
    if (!_serverOperations.beginUpload()) return false;
    notifyListeners();
    try {
      final pings = withoutUnlabelledAltitude(
          rows.map((p) => Map<String, dynamic>.from(p as Map)).toList());

      if (pings.isEmpty) {
        debugLog('[APP] Session has no pings: $filename');
        return false;
      }

      final result = await _apiService.uploadBatch(pings);
      if (!_serverOperations.uploadCurrent) return false;
      final success = result == UploadResult.success;
      if (success) {
        // Delete the session file on successful upload
        await _offlineSessionService.deleteSession(filename, expected: session);
        debugLog(
            '[API] Uploaded and deleted offline session: $filename (${pings.length} pings)');
      } else {
        debugError('[API] Failed to upload offline session: $filename');
      }
      notifyListeners();
      return success;
    } catch (e) {
      debugError('[API] Error uploading offline session $filename: $e');
      return false;
    } finally {
      _serverOperations.finishUpload();
      notifyListeners();
    }
  }

  /// Upload an offline session with authenticated API session
  /// Uses stored device credentials to authenticate before uploading.
  /// Session is fully isolated from the shared ApiService state — offline uploads
  /// never touch _sessionId and cannot trigger BLE disconnect on failure.
  ///
  /// @param onProgress Optional callback for progress updates (e.g., "Batch 1/3")
  /// Returns the result of the upload operation
  Future<OfflineUploadResult> uploadOfflineSessionWithAuth(
    String filename, {
    void Function(String status)? onProgress,
    ValueChanged<AppUpdateRequirement>? onUpdateRequired,
  }) async {
    if (hasUnsavedSessions) return OfflineUploadResult.storageError;
    if (isRecordingSession(filename)) return OfflineUploadResult.recording;
    if (!_serverOperations.beginUpload()) {
      return isSwitchingServer
          ? OfflineUploadResult.serverChanging
          : OfflineUploadResult.uploadInProgress;
    }
    notifyListeners();
    try {
      return await _uploadOfflineSessionIsolated(filename,
          onProgress: onProgress, onUpdateRequired: onUpdateRequired);
    } on OfflineSessionChanged {
      return OfflineUploadResult.sessionChanged;
    } on OfflineSaveException {
      if (hasUnsavedSessions) logError(_saveWarning);
      return OfflineUploadResult.storageError;
    } finally {
      _serverOperations.finishUpload();
      notifyListeners();
    }
  }

  Future<OfflineUploadResult> _uploadRecording(
      OfflineSession original,
      ValueChanged<String>? progress,
      ValueChanged<AppUpdateRequirement>? update) async {
    final position = _currentPosition;
    if (position == null || !GpsService.isAccurateForZoneCheck(position)) {
      return OfflineUploadResult.gpsRequired;
    }
    final mapping = _apiService.installation;
    if (!_offlineSessionService.signed || original.source == null) {
      return OfflineUploadResult.localOnly;
    }
    if (mapping == null) return OfflineUploadResult.authFailed;
    final session = await _offlineSessionService.finishRecording(original);
    final attempt = _verificationAttempt;
    bool active() =>
        !_isDisposed &&
        _serverOperations.uploadCurrent &&
        !profileUploadHeld(session.devicePublicKey) &&
        attempt == _verificationAttempt;
    try {
      final file = await RecordingManifest.seal(session);
      bool valid() =>
          active() &&
          identical(
              session, _offlineSessionService.getSession(session.filename));
      if (!valid()) throw const OfflineSessionChanged();
      final access = await _verifyAccess(
          current: valid, action: VerificationAction.upload);
      final auth = grants;
      if (!valid()) throw const OfflineSessionChanged();
      if (access != StartChoice.online || auth == null) {
        // The verification prompt already gave the reason.
        return OfflineUploadResult.verificationRefused;
      }
      final epoch = auth.authorityEpoch;
      final upload = RecordingUpload(
          onDiscoveries: ServerConfig.isAlpha ? _saveDiscoveries : null,
          session: session,
          store: _offlineSessionService,
          auth: auth,
          mapping: mapping,
          version: _appVersion,
          progress: progress,
          iata: zoneCode ?? _preferences.iataCode,
          coords: {
            'lat': position.latitude,
            'lng': position.longitude,
            'accuracy_m': position.accuracy,
            'timestamp': auth.nowSeconds
          },
          current: () =>
              active() && grants == auth && epoch == auth.authorityEpoch,
          maintenance: (message, url) {
            if (!active()) return;
            _maintenanceMode = true;
            _maintenanceMessage = message;
            _maintenanceUrl = url;
            _startMaintenancePolling();
            notifyListeners();
          },
          forward: (data, n, radio, admission) =>
              _forwardOfflineBatchToCustomApi(data,
                  batchNum: n, publicKey: radio, auth: admission));
      final response = await _admit(() async {
        final grant = await auth.requireGrant(AuthScope.mapping);
        final result = await upload.resumeRecording(file, grant);
        return {'success': result == UploadResult.success, 'result': result};
      },
          current: () =>
              active() &&
              grants == auth &&
              identical(upload.session,
                  _offlineSessionService.getSession(session.filename)),
          action: VerificationAction.upload,
          updateCallback: update != null);
      if (response?['reason'] == 'outofdate') {
        if (update != null) {
          final requirement = await _buildAppUpdateRequirement(
              _getErrorMessage('outofdate', null), null);
          if (active()) update(requirement);
        }
        return OfflineUploadResult.updateRequired;
      }
      if (response?['success'] == true) return OfflineUploadResult.success;
      if (response?['reason'] == 'upload_paused') {
        // A verification refusal has its own explanation. The radio does
        // not need to advertise.
        return OfflineUploadResult.verificationRefused;
      }
      if (response?['result'] == UploadResult.retryable) {
        return OfflineUploadResult.partialFailure;
      }
      return OfflineUploadResult.authFailed;
    } on OfflineSessionChanged {
      rethrow;
    } on OfflineSaveException {
      rethrow;
    } catch (_) {
      return OfflineUploadResult.localOnly;
    }
  }

  /// Internal implementation of offline session upload with isolated session
  Future<OfflineUploadResult> _uploadOfflineSessionIsolated(
    String filename, {
    void Function(String status)? onProgress,
    ValueChanged<AppUpdateRequirement>? onUpdateRequired,
  }) async {
    // 1. Get session with stored device credentials
    final session = _offlineSessionService.sessionForUpload(filename);
    if (session == null) {
      debugLog('[OFFLINE] Session not found: $filename');
      return OfflineUploadResult.notFound;
    }

    if (!await _allowProfileUpload(session.devicePublicKey)) {
      return OfflineUploadResult.privacyPending;
    }
    if (!identical(session, _offlineSessionService.getSession(filename))) {
      return OfflineUploadResult.sessionChanged;
    }
    if (!kIsWeb) {
      return _uploadRecording(session, onProgress, onUpdateRequired);
    }

    // Each network step and acknowledgement must still refer to the same
    // drive and server. Only our own persisted reordering changes the snapshot.
    var snapshot = session;
    GrantCoordinator? owner;
    int? epoch;
    bool sameRecording() =>
        !_isDisposed &&
        _serverOperations.uploadCurrent &&
        !profileUploadHeld(session.devicePublicKey) &&
        identical(snapshot, _offlineSessionService.getSession(filename)) &&
        (owner == null || identical(grants, owner));
    bool valid() =>
        sameRecording() && (owner == null || epoch == owner.authorityEpoch);
    void checkUpload() {
      if (!valid()) {
        throw const OfflineSessionChanged();
      }
    }

    // Check if session has pings
    final sessionData = session.data;
    final pings = (sessionData['pings'] as List<dynamic>?)
        ?.map((p) => offlinePowerRow(p as Map))
        .toList();

    if (pings == null || pings.isEmpty) {
      debugLog('[OFFLINE] Session has no pings: $filename');
      return OfflineUploadResult.invalidSession;
    }

    final access =
        await _verifyAccess(current: valid, action: VerificationAction.upload);
    owner = grants;
    epoch = owner?.authorityEpoch;
    checkUpload();
    if (access != StartChoice.online) return OfflineUploadResult.authFailed;

    final publicKey = session.devicePublicKey;
    final deviceName = session.deviceName;
    if (publicKey == null || deviceName == null || deviceName.isEmpty) {
      return OfflineUploadResult.invalidSession;
    }

    onProgress?.call('Authenticating...');

    // 3. Check GPS before auth — the server requires current coordinates for geo-auth
    if (_currentPosition == null) {
      debugError(
          '[OFFLINE] Upload requires GPS - location services not available');
      return OfflineUploadResult.gpsRequired;
    }

    // 4. Authenticate with offline_mode: true, skipSessionStore: true
    //    This prevents writing to shared _sessionId/_txAllowed/etc.
    // Use the device/radio metadata snapshotted when the session was recorded so the upload
    // matches a live session (feature parity); fall back to current values for legacy
    // sessions saved before these fields were captured.
    final uploadModel = session.deviceModel ?? 'Offline Upload';
    final uploadPower =
        reportingWatts(session.powerLevel ?? _preferences.powerLevel);
    final recordingVersion = session.appVersion ?? _appVersion;
    debugLog(
        '[OFFLINE] Authenticating for offline upload with device: $deviceName '
        '(model: $uploadModel, power: ${outputDbm(uploadPower)} dBm, ver: $recordingVersion)');
    // Retry the auth on transient network/timeout errors — requestAuth returns null
    // on a TimeoutException. A single slow first request shouldn't abort the upload
    // and surface a misleading "auth failed" (mirrors the batch-upload retry below).
    const authRetryBackoff = [2, 4]; // seconds, after the initial attempt
    Map<String, dynamic>? authResult;
    for (var attempt = 0;; attempt++) {
      checkUpload();
      authResult = await _admit(
        () => _apiService.requestAuth(
          reason: 'connect',
          publicKey: publicKey,
          who: deviceName,
          appVersion: recordingVersion,
          power: uploadPower,
          iataCode: zoneCode ?? _preferences.iataCode,
          model: uploadModel,
          radioFreq: session.radioConfig,
          lat: _currentPosition?.latitude,
          lon: _currentPosition?.longitude,
          accuracyMeters: _currentPosition?.accuracy,
          offlineMode: true,
          skipSessionStore: true,
          shouldStoreSession: valid,
        ),
        current: sameRecording,
        action: VerificationAction.upload,
        updateCallback: onUpdateRequired != null,
      );
      if (authResult != null) {
        break; // got a response (success OR a real rejection)
      }
      if (attempt >= authRetryBackoff.length) break; // retries exhausted
      final delay = authRetryBackoff[attempt];
      debugWarn(
          '[OFFLINE] Auth network error, retry ${attempt + 1}/${authRetryBackoff.length} after ${delay}s');
      onProgress?.call('Authenticating (retry ${attempt + 1})...');
      await Future.delayed(Duration(seconds: delay));
    }

    Map<String, dynamic>? effectiveAuth = authResult;

    if (authResult == null) {
      debugError('[OFFLINE] Auth failed: network error after retries');
      return OfflineUploadResult.networkError;
    }

    // An offline rejection must not replace a live connection's error state.
    Future<OfflineUploadResult> rejected(Map<String, dynamic> response) async {
      if (response['reason'] != 'outofdate') {
        return OfflineUploadResult.authFailed;
      }
      final message = response['message'] as String?;
      if (onUpdateRequired != null) {
        final requirement = await _buildAppUpdateRequirement(
            _getErrorMessage('outofdate', message), message);
        if (sameRecording()) onUpdateRequired(requirement);
      }
      return OfflineUploadResult.updateRequired;
    }

    if (authResult['success'] != true) {
      final reason = authResult['reason'] as String? ?? 'unknown';
      debugLog('[OFFLINE] Stage 1 failed: $reason');

      // Stage 2: If unknown_device and we have a stored contactUri, attempt registration
      if (reason == 'unknown_device' && session.contactUri != null) {
        debugLog(
            '[OFFLINE] Stage 2: Attempting registration via stored contact URI...');
        checkUpload();
        final registerResult = await _admit(
          () => _apiService.requestAuth(
            reason: 'register',
            contactUri: session.contactUri,
            who: deviceName,
            appVersion: recordingVersion,
            power: uploadPower,
            iataCode: zoneCode ?? _preferences.iataCode,
            model: uploadModel,
            radioFreq: session.radioConfig,
            lat: _currentPosition?.latitude,
            lon: _currentPosition?.longitude,
            accuracyMeters: _currentPosition?.accuracy,
            offlineMode: true,
            skipSessionStore: true,
            shouldStoreSession: valid,
          ),
          current: sameRecording,
          action: VerificationAction.upload,
          updateCallback: onUpdateRequired != null,
        );

        if (registerResult == null) {
          debugError('[OFFLINE] Stage 2 registration network error');
          return OfflineUploadResult.networkError;
        }
        if (registerResult['success'] != true) {
          final regReason = registerResult['reason'] as String? ?? 'unknown';
          debugError('[OFFLINE] Stage 2 registration failed: $regReason');
          return rejected(registerResult);
        }

        debugLog(
            '[OFFLINE] Stage 2 succeeded: device registered for offline upload');
        effectiveAuth = registerResult;
      } else {
        debugError('[OFFLINE] Auth failed: $reason');
        return rejected(authResult);
      }
    }

    // Extract session_id into local variable — never stored in shared state
    final offlineSessionId = effectiveAuth!['session_id'] as String?;
    final uploadPublicKey = publicKey;
    if (offlineSessionId == null) {
      debugError('[OFFLINE] Auth succeeded but no session_id in response');
      return OfflineUploadResult.authFailed;
    }

    debugLog('[OFFLINE] Authenticated with isolated session');

    try {
      // Server can take several seconds to make a freshly-created offline session
      // visible to /wardrive (read-after-write propagation). Give it a brief settle,
      // then give the first batch a longer retry window. Once a batch lands,
      // the session is valid for the rest.
      await Future.delayed(const Duration(seconds: 2));

      // Accumulate the server's per-region placement summary across all batches so the uploaded
      // session can show where its pings landed (e.g. "DSA 88 · EMA 157 · too far 3"). Offline
      // uploads route each ping to its own region server-side; these come back per batch.
      final placementTotals = <String, int>{...?session.placementCounts};
      var tooFarTotal = session.tooFarRegion ?? 0;
      void accumulatePlacement(Map<String, dynamic> resp) {
        final pc = resp['placement_counts'];
        if (pc is Map) {
          pc.forEach((k, v) {
            final n = (v is int) ? v : (int.tryParse('$v') ?? 0);
            placementTotals[k.toString()] =
                (placementTotals[k.toString()] ?? 0) + n;
          });
        }
        final tf = resp['too_far_region'];
        if (tf is int) {
          tooFarTotal += tf;
        } else if (tf != null) {
          tooFarTotal += int.tryParse('$tf') ?? 0;
        }
      }

      // Backoff (seconds) for session-propagation / transient errors. The first batch
      // absorbs the session-propagation delay, so it gets a much longer budget than
      // later batches (which only see a session error if it genuinely expired/revoked).
      const firstBatchBackoff = [2, 3, 4, 5, 6, 8, 10];
      const laterBatchBackoff = [2, 4];

      // 4. Strip SCOPES rows the upload auth cannot accept (ruling 6: the
      //    door only closes when the key itself is absent, never on
      //    `scope_discovery: false`, since the server accepts a verified
      //    answer whatever the flag says), move every remaining SCOPES row
      //    after every other row (DISC before SCOPES: the server records a
      //    chunk's DISC-heard keys before it checks any SCOPES in it, but
      //    refuses a SCOPES whose DISC only arrives in a LATER chunk), persist
      //    that order BEFORE the first chunk is built, then upload in chunks
      //    of 50, stopping at the first that does not succeed. Persisting
      //    before chunking (not after, and not only when something was
      //    stripped) is the point of `runOfflineChunkedUpload`: the
      //    partial-upload cleanup below removes a PREFIX of the STORED rows
      //    by uploaded count, so that prefix only lines up with what was
      //    actually sent when the file already holds the same order that was
      //    chunked.
      checkUpload();
      final chunkedResult = await runOfflineChunkedUpload(
        pings,
        scopeDiscoveryOffered: effectiveAuth.containsKey('scope_discovery'),
        batchSize: 50,
        persistRows: (orderedRows) async {
          checkUpload();
          final updated = await _offlineSessionService
              .replacePings(filename, orderedRows, expected: snapshot);
          if (updated == null) throw const OfflineSessionChanged();
          snapshot = updated;
        },
        uploadChunk: (chunk, chunkNumber, totalChunks) async {
          onProgress?.call('Batch $chunkNumber/$totalChunks');

          final backoff =
              chunkNumber == 1 ? firstBatchBackoff : laterBatchBackoff;
          Future<UploadResult> send() async {
            checkUpload();
            final response = await _apiService.uploadBatchWithSessionId(
                chunk, offlineSessionId,
                onResponse: accumulatePlacement);
            checkUpload();
            return response;
          }

          var result = await send();

          // Retry only session-propagation / transient errors. nonRetryable
          // (data/zone/key) errors are NOT retried: we stop and preserve instead.
          for (var retry = 0;
              retry < backoff.length &&
                  (result == UploadResult.sessionError ||
                      result == UploadResult.retryable);
              retry++) {
            final delay = backoff[retry];
            final kind =
                result == UploadResult.sessionError ? 'session' : 'transient';
            debugLog(
                '[OFFLINE] Batch $chunkNumber $kind error, retry ${retry + 1}/${backoff.length} after ${delay}s');
            onProgress
                ?.call('Batch $chunkNumber/$totalChunks (retry ${retry + 1})');
            await Future.delayed(Duration(seconds: delay));
            result = await send();
          }

          if (result == UploadResult.success) {
            debugLog(
                '[OFFLINE] Uploaded batch $chunkNumber: ${chunk.length} pings');
            return true;
          }

          // Any non-success after retries: STOP and preserve the remaining pings.
          // We never discard un-uploaded data, it stays in the file for a later retry.
          final stopReason = result == UploadResult.sessionError
              ? 'session error'
              : result == UploadResult.nonRetryable
                  ? 'data/zone error'
                  : 'network error';
          debugWarn(
              '[OFFLINE] Batch $chunkNumber stopped ($stopReason), preserving remaining pings');
          return false;
        },
        forwardChunk: (chunk, chunkNumber) => _forwardOfflineBatchToCustomApi(
          chunk,
          batchNum: chunkNumber,
          publicKey: uploadPublicKey,
          auth: effectiveAuth!,
        ),
      );

      final orderedPings = chunkedResult.orderedRows;
      final uploadedCount = chunkedResult.uploadedCount;
      if (chunkedResult.removedScopesCount > 0) {
        debugLog(
            '[OFFLINE] Stripped ${chunkedResult.removedScopesCount} SCOPES '
            'item(s): the upload auth did not offer scope discovery');
      }

      // Delay after posting before disconnect
      await Future.delayed(const Duration(seconds: 1));

      onProgress?.call('Finalizing...');
      checkUpload();

      // Remove only acknowledged rows. Keep everything else for a later retry.
      final remainingPings = orderedPings.length - uploadedCount;

      if (remainingPings <= 0) {
        await _offlineSessionService.markAsUploaded(
          filename,
          expected: snapshot,
          placementCounts: placementTotals.isNotEmpty ? placementTotals : null,
          tooFarRegion: tooFarTotal,
        );
        debugLog(
            '[OFFLINE] Session complete: $uploadedCount uploaded from $filename');
        notifyListeners();
        return OfflineUploadResult.success;
      } else {
        if (uploadedCount > 0) {
          await _offlineSessionService.removeProcessedPings(
            filename,
            uploadedCount,
            expected: snapshot,
            placementCounts: placementTotals,
            tooFarRegion: tooFarTotal,
          );
          debugLog(
              '[OFFLINE] Removed $uploadedCount uploaded pings, $remainingPings preserved in $filename');
        }
        debugWarn(
            '[OFFLINE] Partial upload: $uploadedCount uploaded, $remainingPings preserved in $filename');
        notifyListeners();
        return OfflineUploadResult.partialFailure;
      }
    } finally {
      // Never send an old session ID to a different server, even on cleanup.
      if (_serverOperations.uploadCurrent) {
        try {
          await _apiService.requestAuth(
            reason: 'disconnect',
            publicKey: publicKey,
            sessionId: offlineSessionId,
          );
        } catch (e) {
          debugWarn(
              '[OFFLINE] Could not release upload session: ${e.runtimeType}');
        }
      }
    }
  }

  /// Forward a successfully uploaded offline batch to the Custom API endpoint.
  ///
  /// The whole batch is stamped with the upload-location zone (the fresh
  /// /auth at the current GPS position), not where the pings were recorded —
  /// the client cannot compute per-ping zones for sessions that span regions.
  void _forwardOfflineBatchToCustomApi(
    List<Map<String, dynamic>> batch, {
    required int batchNum,
    required String publicKey,
    required Map<String, dynamic> auth,
  }) {
    final contact =
        publicKey.length >= 8 ? publicKey.substring(0, 8).toUpperCase() : null;
    var iata = zoneCode ?? _preferences.iataCode;
    final zone = auth['zone'];
    if (zone is Map && zone['code'] != null) {
      iata = zone['code'].toString();
    }
    debugLog('[OFFLINE] Custom API forward for batch $batchNum '
        '(${batch.length} pings, contact=$contact, iata=$iata)');
    _customApiService.forwardPings(
      batch,
      contactOverride: contact,
      iataOverride: iata,
      source: 'offline',
    );
  }

  /// Delete an offline session without uploading
  Future<void> deleteOfflineSession(String filename) async {
    if (isUploadingOfflineSession ||
        isRecordingSession(filename) ||
        hasUnsavedSessions ||
        isSwitchingServer) {
      return;
    }
    await _offlineSessionService.deleteSession(filename);
    notifyListeners();
  }

  /// Clear all offline sessions
  Future<void> clearOfflineSessions() async {
    if (isUploadingOfflineSession ||
        hasUnsavedSessions ||
        isSwitchingServer ||
        offlineSessions.any((s) => isRecordingSession(s.filename))) {
      return;
    }
    await _offlineSessionService.clearAll();
    notifyListeners();
  }

  // ============================================
  // User Preferences
  // ============================================

  /// Update user preferences
  void updatePreferences(UserPreferences preferences) {
    final liveActivityLayoutChanged =
        preferences.liveActivityShowNames != _preferences.liveActivityShowNames;
    debugLog(
        '[APP] Preferences updated: externalAntennaSet=${preferences.externalAntennaSet}, '
        'externalAntenna=${preferences.externalAntenna}, autoPowerSet=${preferences.autoPowerSet}');

    _preferences = preferences;
    if (ServerConfig.isAlpha) _pingService?.refreshWardrivingPermission();
    _scopeLifecycle.onGateChanged(_scopeGateInputs,
        passiveOrHybridRunning: _isPassiveOrHybridModeRunning,
        startRepeaterRefresh: _startScopeRepeaterRefreshForRunningMode);

    // Update user-original baseline when user changes zone-overridable settings
    if (_userOriginalAutoPingInterval != null) {
      _userOriginalAutoPingInterval = preferences.autoPingInterval;
      _userOriginalHybridMode = preferences.hybridModeEnabled;
      _userOriginalDiscDrop = preferences.discDropEnabled;
      _userOriginalFloodTraffic = preferences.floodTrafficEnabled;
    }

    // Clear restored flags — user is making a manual choice now
    _antennaRestoredFromDevice = false;
    _powerRestoredFromDevice = false;

    final deviceName = displayDeviceName;
    if (deviceName != null && preferences.externalAntennaSet) {
      _deviceAntennaPreferences[deviceName] = preferences.externalAntenna;
      _saveDeviceAntennaPreferences();
      debugLog(
          '[APP] Saved antenna preference for "$deviceName": ${preferences.externalAntenna ? "external" : "device"}');
    }

    // Persist power override per device name
    if (deviceName != null &&
        preferences.powerLevelSet &&
        !preferences.autoPowerSet) {
      _devicePowerOverrides[deviceName] = {
        'power_dbm': preferences.powerDbm,
        'powerLevel': preferences.powerLevel,
        'txPower': preferences.txPower,
      };
      _saveDevicePowerOverrides();
      debugLog(
          '[APP] Saved power override for "$deviceName": ${preferences.powerDbm} dBm');
    } else if (deviceName != null && preferences.autoPowerSet) {
      // User re-selected the auto-detected value — clear any saved override
      if (_devicePowerOverrides.remove(deviceName) != null) {
        _saveDevicePowerOverrides();
        debugLog(
            '[APP] Cleared power override for "$deviceName" (auto-detected selected)');
      }
    }

    // Propagate RSSI filter setting to live trackers/validators
    _syncRssiFilterSetting(preferences.disableRssiFilter);

    // Propagate CARpeater prefix to live trackers
    _syncCarpeaterFilter();

    // A full key set by hand or from the picker answers the re-entry prompt.
    if ((_ownCarpeaterKeys.isNotEmpty || _preferences.carpeaterPublicKey != null) &&
        _carpeaterReentryPending) {
      unawaited(dismissCarpeaterReentry());
    }

    // Propagate min ping distance to GpsService and PingService
    _gpsService
        .setMinPingDistance(preferences.minPingDistanceMeters.toDouble());
    PingService.currentMinDistance = preferences.minPingDistanceMeters;

    // Smart Pinging follows the user's switch, window and coverage grid.
    _syncRecentCoverage();

    // Marker-style / GPS-marker prefs can change here — bump the map.
    _notifyMapNow();
    // The Live Activity row layout follows a preference now. Only that flip
    // schedules a sync (the snapshot build walks the full ping history, too
    // expensive for unrelated toggles), and the flag sits in the urgency key,
    // which is what carries it past the 15 second non-urgent floor.
    if (liveActivityLayoutChanged) {
      _scheduleLiveActivitySync(immediate: true);
    }
    _savePreferences();
  }

  /// Push the user's own CARpeater and the regional list into the API
  /// service and the live trackers. Called after every preference change,
  /// every auth answer and at startup. The trackers' regional closures read
  /// [_regionalCarpeaterFilter] live, so only the own key needs pushing.
  void _syncCarpeaterFilter() {
    final own = _ownCarpeaterKey;
    _apiService.carpeaterKey = own;
    final keys = _ownCarpeaterKeys;
    _apiService.carpeaterKeys = keys.toList(growable: false);
    _regionalCarpeaterFilter = RegionalCarpeaterFilter(
        keys: _regionalCarpeaters, ownKey: own, ownKeys: keys);
    debugLog(
        '[APP] CARpeater filter: own=${_pkPrefix(own)}, regional=${_regionalCarpeaters.length}, dropped=${_regionalCarpeaterFilter.dropSet.length}');
    if (_txTracker != null) _txTracker!.carpeaterPrefix = own;
    if (_rxLogger != null) _rxLogger!.carpeaterPrefix = own;
    _txTracker?.carpeaterKeys = keys;
    _rxLogger?.carpeaterKeys = keys;
  }

  /// Push the effective Smart Pinging settings into the lookup. Active only
  /// with a live session in a known zone and not in Offline Mode (no server
  /// to ask). Safe to call often: an unchanged configuration keeps the cache.
  ///
  /// Pass [sessionEnded] on a disconnect path to force the lookup off. The
  /// GPS stream outlives the session and would otherwise keep fetching tiles
  /// forever, and the release call can fail, leaving hasApiSession stale.
  void _syncRecentCoverage({bool sessionEnded = false}) {
    _recentCoverage.configure(
      // The region's site, or the group's: the same tiles the overlay paints.
      zone: coverageHostCode,
      gridSize: _preferences.coverageGridSize,
      days: smartPingDays,
      radioKey: radioFilterKey,
      floodOnly: smartPingFloodOnly,
      // A group handoff has no session for its two round trips; the lookup
      // keeps its tiles, marks and banked ping through that gap.
      enabled: !sessionEnded &&
          smartPingEnabled &&
          (hasApiSession || _groupHandoffOwnsRecoverySlot) &&
          !_preferences.offlineMode,
    );
    final p = _currentPosition;
    if (p != null && _recentCoverage.isActive) {
      unawaited(_recentCoverage.onPosition(p.latitude, p.longitude));
    }
    // With the lookup off, isCovered answers 'clear' for every fix, which
    // would release a held ping on the next GPS tick. Nothing may sit in the
    // bank once Smart Pinging is not the thing holding it.
    if (!_recentCoverage.isActive) {
      _pingService?.clearBankedPing();
    }
  }

  /// Propagate disableRssiFilter to all active trackers and validators
  void _syncRssiFilterSetting(bool disableRssiFilter) {
    if (_txTracker != null) {
      _txTracker!.disableRssiFilter = disableRssiFilter;
    }
    if (_unifiedRxHandler != null) {
      final oldValidator = _unifiedRxHandler!.validator;
      final newValidator = PacketValidator(
        serverCodec: () => _apiService.receiveCodec,
        allowedChannels: oldValidator.allowedChannels,
        disableRssiFilter: disableRssiFilter,
      );
      _unifiedRxHandler!.updateValidator(newValidator);
    }
    if (_pingService != null) {
      _pingService!.disableRssiFilter = disableRssiFilter;
    }
  }

  /// Set developer mode (unlocked by tapping version 7 times)
  /// Turns developer mode on or off. Returns null on success, or a sentence
  /// saying why it was refused.
  ///
  /// In an internal build, turning it off returns to Live and sets the stored
  /// choice back to Live, so the dev server is never active outside
  /// developer mode. That is a change of server, refused under the same
  /// rule as any other (see [serverChangeBlockedReason]).
  Future<String?> setDeveloperMode(bool enabled) async {
    if (!_preferencesWritable) return 'Preferences are unavailable.';
    if (isSwitchingServer || _developerModeWrite != null) {
      return 'The server setting is being changed.';
    }
    if (!enabled && !ServerConfig.serverLocked) {
      return _saveServerChoice(
        ServerSettings.live,
        disableDeveloperMode: true,
      );
    }
    final completion = _developerModeWrite = Completer<void>();
    try {
      final box = await Hive.openBox(_preferencesBoxName, crashRecovery: false)
          .timeout(const Duration(seconds: 5));
      if (ServerConfig.serverLocked) {
        await _serverSettingsStore.saveLockedDeveloperMode(box, enabled);
        _lockedDeveloperMode = enabled;
      } else {
        await box.put('preferences',
            _preferences.copyWith(developerModeEnabled: true).toJson());
        _preferences = _preferences.copyWith(developerModeEnabled: true);
      }
      return null;
    } catch (e) {
      debugWarn(
          '[SERVER] Developer Mode preference unavailable (${e.runtimeType})');
      return 'The setting could not be saved.';
    } finally {
      _developerModeWrite = null;
      completion.complete();
      if (!_isDisposed) notifyListeners();
    }
  }

  // ============================================
  // Server (Developer Tools)
  // ============================================

  /// What is stored on the Developer Tools page.
  ServerSettings get serverSettings => _serverSettings;

  /// True while the app talks to the dev server instead of Live.
  bool get devServerActive => ServerConfig.isDev;

  /// Base domain of the server the app talks to now.
  String get serverName => ServerConfig.baseDomain;

  String get _badKeyMessage => badKeyMessage();

  /// Why the server cannot be changed right now, or null when it can.
  String? get serverChangeBlockedReason {
    if (ServerConfig.serverLocked) return 'This build has a fixed server.';
    if (isSwitchingServer) return 'The server is being changed.';
    return _serverChangeBlock;
  }

  String? get _serverChangeBlock {
    if (hasUnsavedSessions) return _saveWarning;
    if (_offlineSessionService.isSaving ||
        _finalOfflineSave != null ||
        _disconnectCleanupDepth > 0 ||
        _isSwitchingMode) {
      return 'Wait for the drive to finish saving before changing the server.';
    }
    return serverSwitchBlockReason(
      radioConnected: isConnected,
      connecting: _isConnecting ||
          _connectionStep != ConnectionStep.disconnected ||
          _isAutoReconnecting ||
          _connectRerunPending,
      sessionActive:
          _apiService.hasSession || _autoPingEnabled || _autoPingStarting,
      queuedUploads: _apiQueueService.pendingLiveRecordCount,
      uploading: _apiQueueService.isUploading || isUploadingOfflineSession,
      unsavedOfflinePings: _apiQueueService.offlinePingCount,
    );
  }

  /// Stores the developer's server choice and, when it names a different
  /// server than the active one, switches to it. Returns null on success or
  /// a sentence saying why nothing was changed.
  ///
  /// Developer Mode must be enabled to select Dev.
  Future<String?> setServer(ServerSettings wanted) => _saveServerChoice(wanted);

  Future<String?> _saveServerChoice(ServerSettings next,
      {bool disableDeveloperMode = false}) async {
    if (ServerConfig.serverLocked) return 'This build has a fixed server.';
    if (!_preferencesWritable) return 'Preferences are unavailable.';
    if (isSwitchingServer || _developerModeWrite != null) {
      return 'The server setting is being changed.';
    }
    if (next.dev && !_preferences.developerModeEnabled) {
      return 'Enable Developer Mode before using Dev.';
    }
    final changesServer = next.environment != ServerConfig.environment;
    final blocked = changesServer ? _serverChangeBlock : null;
    if (!_serverOperations.beginSwitch(blockedReason: blocked)) {
      if (blocked != null) return blocked;
      return 'Wait for the upload to finish before changing the server.';
    }
    notifyListeners();
    try {
      final box = await Hive.openBox(_preferencesBoxName, crashRecovery: false)
          .timeout(const Duration(seconds: 5));
      if (changesServer) {
        final blocked = _serverChangeBlock;
        if (blocked != null) return blocked;
      }
      if (disableDeveloperMode) {
        final completion = _developerModeWrite = Completer<void>();
        try {
          await _serverSettingsStore.disableDeveloperMode(
              box, _preferences.toJson());
          _preferences = _preferences.copyWith(developerModeEnabled: false);
        } finally {
          _developerModeWrite = null;
          completion.complete();
        }
      } else {
        await _serverSettingsStore.save(box, next, canCommit: () {
          // Check again after opening preferences.
          return !changesServer || _serverChangeBlock == null;
        });
      }
      _serverSettings = next;
      if (changesServer) await _switchServer(next);
    } catch (e) {
      debugError('[SERVER] Server change failed: ${e.runtimeType}');
      return 'The setting could not be saved.';
    } finally {
      _serverOperations.finishSwitch();
      if (!_isDisposed) notifyListeners();
    }
    return null;
  }

  /// Checks Dev's public status without changing the active server.
  Future<String> testServer() async {
    if (ServerConfig.serverLocked) return 'This build has a fixed server.';
    final position = _currentPosition;
    if (position == null) {
      return 'No GPS fix yet. The test asks the server where you are, so '
          'wait for a fix and try again.';
    }
    final client = http.Client();
    try {
      return await probeDevServer(
        client: client,
        lat: position.latitude,
        lon: position.longitude,
        accuracyMeters: position.accuracy,
        appVersion: _appVersion,
      );
    } finally {
      client.close();
    }
  }

  /// Leaves the active server for the one [settings] describe. Only called
  /// with nothing of the old server in flight (see
  /// [serverChangeBlockedReason]).
  ///
  /// Everything held in memory that came from the old server is dropped
  /// BEFORE the new one becomes active, and everything stored per server is
  /// then read again under the new server's names, so nothing recorded on or
  /// learned from one server is ever sent to, or shown for, the other.
  Future<void> _switchServer(ServerSettings settings) async {
    final from = ServerConfig.baseDomain;

    _installationLoadEpoch++;
    _grants?.dispose();
    _grants = null;
    _authorizedBy = null;
    final previousStore = _installationStore;
    _installationStore = null;
    await previousStore?.close();
    _apiService.resetForServerChange();

    _clearZoneCheckError();
    _stopMaintenancePolling();
    _maintenanceMode = false;
    _maintenanceMessage = null;
    _maintenanceUrl = null;
    _inZone = null;
    _currentZone = null;
    _nearestZone = null;
    _lastZoneCheckPosition = null;
    _authType = null;
    _borderLoader.forget();
    _regionBorders.clear();
    _tileRefresh.cancel();
    clearCoveragePatch();
    _syncRecentCoverage();
    _invalidateRepeatersForContext();

    _portalAccount = null;
    _portalLinkedPubkeys = [];
    _portalCompanions = [];
    _portalOverview = null;
    _portalLinkDeclinedDevices = {};
    _portalSignInError = null;
    _regionalCarpeaters = const [];
    _repeaterClaimsCache = RepeaterClaimsCache({});

    if (DebugFileLogger.isEnabled) {
      try {
        await DebugFileLogger.disable();
      } catch (e) {
        debugWarn('[SERVER] Log close failed (${e.runtimeType})');
      }
    }
    ServerConfig.use(settings.environment);
    await _loadProfileRequests();
    await _initDebugLogs();
    debugLog(
        '[SERVER] Server changed from $from to ${ServerConfig.baseDomain}');

    try {
      await _portalAccountService.reloadForServer();
    } catch (e) {
      debugWarn('[ACCOUNT] Reload after a server change failed: '
          '${e.runtimeType}');
    }
    await _reloadInstallationStore();
    await _loadPortalAccountState();
    await _loadRegionalCarpeaters();
    await _loadRepeaterClaims();
    await _loadScopeDiscoveryState();
    try {
      await _deviceModelService.reloadForServer();
    } catch (e) {
      debugError('[MODEL] Device catalog reload failed: $e');
    }
    _offlineSessionService.onServerChanged();
    await _restoreQueueTransfers();

    if (_isDisposed) return;
    _notifyMapNow();
    notifyListeners();
    if (_currentPosition != null && !_preferences.offlineMode) {
      unawaited(checkZoneStatus());
    }
  }

  void _onGrantChanged() {
    if (_isDisposed) return;
    // A rotated key or another account can never read an older record.
    _apiQueueService.enrollmentChanged();
    final status = grants?.status;
    if (status == AuthStatus.radioRevoked &&
        grants?.radioSession != _apiService.sessionId) {
      return;
    }
    final changed =
        status == AuthStatus.radioRevoked || status != _lastUploadStatus;
    if ((_isConnecting || _isSwitchingMode) && !canCompleteConnection) {
      _apiService.clearSession();
    }
    if (_apiService.hasSession && !_apiService.driveCurrent) {
      _apiService.pauseTransmissions();
      _cancelPendingAutoPingRestore();
    }
    _lastUploadStatus = status;
    if (changed &&
        isConnected &&
        !offlineMode &&
        !_stoppingUploads &&
        status != null &&
        status != AuthStatus.verificationUnavailable &&
        status != AuthStatus.rateLimited &&
        status != AuthStatus.grantExpired) {
      _stoppingUploads = true;
      _cancelPendingAutoPingRestore();
      _autoPingWasEnabled = false;
      _autoPingWasEnabledBeforeGrace = false;
      _apiService.disableHeartbeat();
      unawaited(_stopAutoPingGracefully().catchError((Object _) {
        debugWarn('[AUTH] Could not finish pausing the radio');
      }).whenComplete(() => _stoppingUploads = false));
      logError(
          grants?.clockOff == true
              ? "Uploads paused. Check the phone's date and time."
              : 'Uploads paused. Check Settings > Installation Status.',
          severity: ErrorSeverity.warning,
          autoSwitch: false);
    }
    notifyListeners();
  }

  void _checkConnectionAccess() {
    if (!canCompleteConnection) {
      throw Exception('AUTH_FAILED:upload_paused:Upload access changed');
    }
  }

  /// A refusal during admission belongs to the attempt that initiated it.
  /// It can itself invalidate the grant, so distinguish an abandoned attempt
  /// from a changed epoch before offering the driver an action.
  Future<Map<String, dynamic>?> _admit(
    Future<Map<String, dynamic>?> Function() send, {
    required bool Function() current,
    bool interactive = true,
    required VerificationAction action,
    bool updateCallback = false,
  }) async {
    final saved = action == VerificationAction.upload;
    const paused = {
      'success': false,
      'reason': 'upload_paused',
      'message': 'Upload access wasn’t verified. Try again when you’re ready.',
    };
    final auth = grants;
    final attempt = _verificationAttempt;
    bool active() =>
        current() && identical(grants, auth) && attempt == _verificationAttempt;
    var retryProof = false;
    while (active()) {
      final epoch = auth?.authorityEpoch;
      try {
        if (retryProof && auth != null) {
          // A grant can expire between preflight and admission. Retry the
          // unfinished proof explicitly before attempting the send again.
          await auth.verifyAgain();
          if (!active() || epoch != auth.authorityEpoch) return paused;
        }
        return await send();
      } on GrantFailure catch (failure) {
        if (!active() ||
            !interactive ||
            auth == null ||
            epoch != auth.authorityEpoch && auth.status != failure.status) {
          return paused;
        }
        final refusedAt = auth.authorityEpoch;
        bool stillCurrent() => active() && refusedAt == auth.authorityEpoch;
        final update = failure.status == AuthStatus.updateRequired ||
            failure.status == AuthStatus.buildBlocked;
        if (saved && update && updateCallback) {
          return {'success': false, 'reason': 'outofdate'};
        }
        final choice = await _promptVerification(failure, stillCurrent, action);
        if (!stillCurrent()) return paused;
        if (action == VerificationAction.connect &&
            choice == StartChoice.offline) {
          _meshCoreConnection?.onRequestAuth = null;
          _setOfflineModeSimple(true);
          return {'success': false, 'reason': 'record_offline'};
        }
        if (saved && update) {
          return {'success': false, 'reason': 'outofdate'};
        }
        if (choice != StartChoice.retry || auth.retryAfter != null) {
          if (action == VerificationAction.connect &&
              failure.status == AuthStatus.verificationUnavailable &&
              failure.androidKeyRetry == null) {
            return {
              'success': false,
              'reason': 'network_error',
              'message': verificationUnavailable,
            };
          }
          return paused;
        }
        retryProof = auth.needsRecovery;
        if (epoch != refusedAt) {
          // An explicit retry may obtain new proof, but this attempt was
          // invalidated. It must never start a drive with the new identity.
          try {
            await auth.verifyAgain();
          } on GrantFailure catch (next) {
            if (active()) {
              await _promptVerification(
                  next, active, VerificationAction.recheck);
            }
          }
          return paused;
        }
      }
    }
    return paused;
  }

  Future<StartChoice?> _promptVerification(GrantFailure failure,
      bool Function() current, VerificationAction action) async {
    if (!current()) return null;
    final update = failure.status == AuthStatus.updateRequired ||
            failure.status == AuthStatus.buildBlocked
        ? await _buildAppUpdateRequirement('Update required', null)
        : null;
    if (!current()) return null;
    return verificationPrompt?.call(failure, action, update?.link);
  }

  Future<StartChoice?> _verifyAccess({
    required bool Function() current,
    required VerificationAction action,
    bool interactive = true,
  }) async {
    if (kIsWeb) return StartChoice.online;
    Future<StartChoice?> prompt(GrantFailure failure) async =>
        interactive ? _promptVerification(failure, current, action) : null;
    while (current()) {
      if (grants == null) await _reloadInstallationStore();
      if (!current()) return null;
      final coordinator = grants;
      if (coordinator != null) {
        return coordinator.authorizeStart(
            prompt: prompt,
            current: current,
            timeout: _verificationTimeout,
            allowOffline: interactive && action == VerificationAction.connect);
      }
      final choice = await prompt(unavailable);
      if (choice != StartChoice.retry) return choice;
    }
    return null;
  }

  void cancelVerification() {
    _verificationAttempt++;
    _verifying = false;
    notifyListeners();
  }

  /// Acquire upload permission before touching a radio. A driver who
  /// chose Offline Mode needs neither a credential nor a network request.
  @visibleForTesting
  Future<bool> authorizeConnection(int revision) async {
    if (_verifying) return false;
    if (_requests?.explained == false) {
      final before = _verificationAttempt;
      if (!await _explainUpgrade() || before != _verificationAttempt ||
          !_serverOperations.connectionCurrent(revision)) {
        return false;
      }
    }
    if (kIsWeb || offlineMode) return true;
    final attempt = ++_verificationAttempt;
    final generation = _connectGeneration;
    final reconnecting = _isAutoReconnecting;
    bool current() =>
        !_isDisposed &&
        !_exitInProgress &&
        !offlineMode &&
        attempt == _verificationAttempt &&
        generation == _connectGeneration &&
        _isAutoReconnecting == reconnecting &&
        _serverOperations.connectionCurrent(revision);
    _verifying = true;
    notifyListeners();
    try {
      final choice = await _verifyAccess(
          current: current,
          action: VerificationAction.connect,
          interactive: !reconnecting);
      if (!current() || _refuseConnectIfAirborne()) return false;
      if (choice == StartChoice.offline && !reconnecting) {
        return _setOfflineModeSimple(true).success;
      }
      if (choice != StartChoice.online || grants == null) return false;
      _authorizedBy = grants;
      _authorizedEpoch = grants!.authorityEpoch;
      return true;
    } finally {
      if (attempt == _verificationAttempt && !_isDisposed) {
        _verifying = false;
        notifyListeners();
      }
    }
  }

  Future<void> _reloadInstallationStore() async {
    if (kIsWeb) return;
    final epoch = ++_installationLoadEpoch;
    final revision = ServerConfig.revision.value;
    final audience = ServerConfig.environment.audience;
    try {
      final store = await AuthStore.open(audience);
      String build = _appVersion;
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          final info = await PackageInfo.fromPlatform()
              .timeout(const Duration(seconds: 2));
          const stamp = String.fromEnvironment('APP_VERSION');
          build = '${info.version}/${info.buildNumber}/$stamp/'
              '${info.updateTime?.millisecondsSinceEpoch}';
        } catch (_) {
          // An unknown build must refresh Android evidence on the next launch.
          build = const Uuid().v4();
        }
      }
      if (_isDisposed ||
          epoch != _installationLoadEpoch ||
          revision != ServerConfig.revision.value) {
        await store.close();
        return;
      }
      final previous = _installationStore;
      _grants?.dispose();
      _installationStore = store;
      _grants = GrantCoordinator(
        store: store,
        platform: defaultTargetPlatform == TargetPlatform.iOS
            ? AuthPlatform.ios
            : AuthPlatform.android,
        portal: _portalAccountService,
        build: build,
      )..addListener(_onGrantChanged);
      await previous?.close();
      _apiQueueService.enrollmentChanged();
    } on AuthStoreException catch (e) {
      debugWarn('[AUTH] Installation storage unavailable (${e.failure.name})');
    }
  }

  /// Set map style (dark, light, satellite) and persist.
  /// The base map style is map-rendered state: `MapWidget._buildMap` reads
  /// `preferences.mapStyle` and feeds it to `MapLibreMap.styleString`, but the
  /// map is isolated behind the `mapRevision` Selector (see Critical Rule 9) and
  /// uses `context.read`. Plain `notifyListeners()` leaves `mapRevision`
  /// untouched, so the map never rebuilds and the new style never reaches the
  /// native `setStyle` — the log fires but the map stays on the old style. Bump
  /// the revision via `_notifyMapNow()` so the rebuild applies the style.
  void setMapStyle(String style) {
    _preferences = _preferences.copyWith(mapStyle: style);
    debugLog('[MAP] Map style set to $style');
    _notifyMapNow();
    _savePreferences();
  }

  /// Set coverage overlay opacity (0.3 to 1.0) and persist.
  /// This is UI-only state and must NOT bump mapRevision: a rebuild per slider
  /// step would relayout the map platform view. MapWidget picks the new value
  /// up through its direct provider listener (`_onCoverageOpacityNotify`) and
  /// pushes it into the live fill layers via setLayerProperties, so the overlay
  /// fades without a rebuild. A build() watcher cannot do this, because the map
  /// sits behind the mapRevision Selector and never rebuilds here (#434).
  /// Lower bound of 0.3 prevents the overlay from disappearing entirely.
  void setCoverageOverlayOpacity(double opacity) {
    final clamped = opacity.clamp(0.3, 1.0);
    _preferences = _preferences.copyWith(coverageOverlayOpacity: clamped);
    debugLog(
        '[MAP] Coverage overlay opacity set to ${clamped.toStringAsFixed(2)}');
    notifyListeners();
    _savePreferences();
  }

  // A display change must not refresh the radio gates or the drive settings.
  void setShowScopeDiscoveryMarkers(bool value) {
    if (_preferences.showScopeDiscoveryMarkers == value) return;
    _preferences = _preferences.copyWith(showScopeDiscoveryMarkers: value);
    _notifyMapNow();
    _savePreferences();
  }

  /// Show or hide the dashed lines from a selected repeater to the coverage
  /// squares that heard it, and persist. Like the opacity above this must NOT
  /// bump mapRevision: nothing in MapWidget.build() reads it. MapWidget redraws
  /// or clears the lines of the selected repeater from its direct provider
  /// listener (`_onRepeaterCoverageLinesNotify`), so the change shows straight
  /// away, even while the Settings tab is in front of the map.
  void setShowRepeaterCoverageLines(bool value) {
    _preferences = _preferences.copyWith(showRepeaterCoverageLines: value);
    debugLog('[MAP] Repeater coverage lines set to $value');
    notifyListeners();
    _savePreferences();
  }

  /// Set app theme mode (dark/light) and persist
  void setThemeMode(String mode) {
    _preferences = _preferences.copyWith(themeMode: mode);
    debugLog('[THEME] Theme mode set to $mode');
    notifyListeners();
    _savePreferences();
  }

  /// Set color vision type for accessibility and persist
  void setColorVisionType(String type) {
    _preferences = _preferences.copyWith(colorVisionType: type);
    PingColors.setColorVisionType(
      ColorVisionType.values.firstWhere((e) => e.name == type,
          orElse: () => ColorVisionType.none),
    );
    debugLog('[A11Y] Color vision type set to $type');
    // Map-rendered state: the CVD palette recolours both the coverage overlay
    // (detected via `overlayPrefChanged` in `MapWidget._buildMap`) and the ping
    // markers (`PingColors`). Both only re-apply on a map rebuild, which is
    // gated by `mapRevision` (Critical Rule 9) — plain `notifyListeners()` would
    // update the preference but leave the map on the old colours. Bump the
    // revision via `_notifyMapNow()` so the rebuild applies the new palette.
    _notifyMapNow();
    _savePreferences();
  }

  /// Set unit system preference (metric or imperial)
  void setUnitSystem(String system) {
    _preferences = _preferences.copyWith(unitSystem: system);
    debugLog('[UI] Unit system set to $system');
    notifyListeners();
    _savePreferences();
  }

  /// Set close app after disconnect preference (Android only)
  void setCloseAppAfterDisconnect(bool value) {
    _preferences = _preferences.copyWith(closeAppAfterDisconnect: value);
    debugLog('[APP] Close app after disconnect set to: $value');
    notifyListeners();
    _savePreferences();
  }

  /// Set map auto-follow preference and persist
  void setMapAutoFollow(bool value) {
    _preferences = _preferences.copyWith(mapAutoFollow: value);
    debugLog('[MAP] Map auto-follow set to $value');
    notifyListeners();
    _savePreferences();
  }

  /// Set map always-north preference and persist
  void setMapAlwaysNorth(bool value) {
    _preferences = _preferences.copyWith(mapAlwaysNorth: value);
    debugLog('[MAP] Map always-north set to $value');
    notifyListeners();
    _savePreferences();
  }

  /// Set map rotation-locked preference and persist
  void setMapRotationLocked(bool value) {
    _preferences = _preferences.copyWith(mapRotationLocked: value);
    debugLog('[MAP] Map rotation-locked set to $value');
    notifyListeners();
    _savePreferences();
  }

  /// Toggle sound notifications on/off
  Future<void> toggleSoundEnabled() async {
    await _audioService.toggle();
    await _requestSoundNotificationPermission();
    notifyListeners();
  }

  /// Set sound notifications enabled state
  Future<void> setSoundEnabled(bool enabled) async {
    await _audioService.setEnabled(enabled);
    await _requestSoundNotificationPermission();
    notifyListeners();
  }

  /// Set TX sound enabled state (ping sent / discovery sent)
  Future<void> setTxSoundEnabled(bool enabled) async {
    await _audioService.setTxEnabled(enabled);
    await _requestSoundNotificationPermission();
    notifyListeners();
  }

  /// Set RX sound enabled state (repeater echo / RX observation)
  Future<void> setRxSoundEnabled(bool enabled) async {
    await _audioService.setRxEnabled(enabled);
    await _requestSoundNotificationPermission();
    notifyListeners();
  }

  /// Set disconnect alert enabled state
  Future<void> setDisconnectAlertEnabled(bool enabled) async {
    _preferences = _preferences.copyWith(disconnectAlertEnabled: enabled);
    await _savePreferences();
    await _requestSoundNotificationPermission();
    debugLog('[AUDIO] Disconnect alert ${enabled ? 'enabled' : 'disabled'}');
    notifyListeners();
  }

  Future<void> _requestSoundNotificationPermission() async {
    if (_audioService.isEnabled &&
        (_audioService.isTxEnabled ||
            _audioService.isRxEnabled ||
            _preferences.disconnectAlertEnabled)) {
      await _soundNotifications.requestPermission();
    }
  }

  /// Broadcast my coordinates: when true, TX pings put real GPS on the air
  /// (legacy). When false (default), pings broadcast the privacy-preserving wire
  /// tag and coords travel only via the API.
  int _privacyRevision = 0;
  Future<void> setBroadcastCoords(bool enabled) async {
    if (ServerConfig.isAlpha) return;
    if (_preferences.broadcastCoords != enabled) _privacyRevision++;
    _preferences = _preferences.copyWith(broadcastCoords: enabled);
    await _savePreferences();
    debugLog(
        '[PING] Broadcast coordinates ${enabled ? 'enabled' : 'disabled'}');
    notifyListeners();
  }

  /// Play disconnect alert if enabled (triple beep for unexpected ping stop).
  ///
  /// [occurredAt] is when the thing being reported actually happened, NOT when
  /// this runs. The two are the same for anything driven by an event, but the
  /// reconnect abandon and the idle auto-stop are driven by timers, and a timer
  /// does not run while the OS has the process frozen. A beep that arrives 20
  /// minutes late describes a problem the user has already walked back to, so
  /// it is replaced by an error-log entry that says when it really happened.
  void _playDisconnectAlert(DateTime occurredAt) {
    if (!_audioService.isEnabled || !_preferences.disconnectAlertEnabled) {
      return;
    }
    final age = DateTime.now().difference(occurredAt);
    if (!shouldPlayDisconnectAlert(age)) {
      debugWarn(
          '[AUDIO] Disconnect alert is ${age.inSeconds}s stale, not beeping '
          '(the app was suspended)');
      logError(staleDisconnectAlertMessage(age),
          severity: ErrorSeverity.warning, autoSwitch: false);
      return;
    }
    debugLog(
        '[AUDIO] Delivering disconnect alert: automatic mode stopped unexpectedly');
    unawaited(_soundNotifications.play(
      lifecycleState: WidgetsBinding.instance.lifecycleState,
      playAudio: _audioService.playAlertSound,
    ));
  }

  ScopeMarker? _mapScopeRequest;

  // Consume once so rebuilding the map cannot reopen an old sheet.
  ScopeMarker? takeMapScopeRequest() {
    final marker = _mapScopeRequest;
    _mapScopeRequest = null;
    if (!_preferences.showScopeDiscoveryMarkers || !_scopeMarkers.contains(marker)) {
      return null;
    }
    return marker;
  }

  /// Navigate to coordinates on map (triggered from log entries)
  void navigateToMapCoordinates(double latitude, double longitude,
      {ScopeMarker? scopeRequest}) {
    _mapScopeRequest = scopeRequest;
    _mapNavigationTarget = (lat: latitude, lon: longitude);
    _mapNavigationTrigger++; // Increment to trigger listeners
    _requestMapTabSwitch = true; // Request tab switch
    // Map-relevant: the build()-side nav block reads mapNavigationTrigger, so
    // the map must rebuild for the camera jump to fire (GPS no longer forces
    // frequent rebuilds after the position/map-rebuild decouple).
    _notifyMapNow();
  }

  /// Clear the map tab switch request (called by main scaffold after switching)
  void clearMapTabSwitchRequest() {
    _requestMapTabSwitch = false;
  }

  /// Clear the error log switch request (called by log screen after switching)
  void clearErrorLogSwitchRequest() {
    _requestErrorLogSwitch = false;
  }

  // ============================================
  // API Error Handling
  // ============================================

  /// Handle API error codes with user-friendly messages
  /// Returns a user-friendly message for the error code
  String _getErrorMessage(String? reason, String? serverMessage,
      {String? subReason}) {
    // Stationary revoke: the server's message names the actual cause and the
    // window it measured, which the hardcoded text below cannot. Show it as-is.
    if (reason == 'session_revoked' &&
        subReason == 'stationary' &&
        serverMessage != null &&
        serverMessage.isNotEmpty) {
      return serverMessage;
    }
    switch (reason) {
      case 'registration_failed':
        return serverMessage ?? radioRegistrationFailed;
      case 'unknown_device':
        return 'Unknown device. Please advertise yourself on the mesh using the official MeshCore app.';
      case 'outside_zone':
        return 'Not in any wardriving zone. Move closer to a zone and try again.';
      case 'zone_disabled':
        return 'This zone is currently disabled. Try again later.';
      case 'zone_full':
        return 'No TX slot for this session. Discovery and Trace are available.';
      case 'gps_stale':
        return "Your phone's clock is out of sync. Turn on automatic date and time in your phone settings.";
      case 'gps_inaccurate':
        return 'GPS signal is weak (need <50m). Waiting for a stronger signal...';
      case 'bad_key':
        return _badKeyMessage;
      case 'invalid_request':
        return serverMessage ?? 'Invalid request to API.';
      case 'session_expired':
        return 'Session has expired. Please reconnect.';
      case 'session_limit':
        return 'Reached session limit. Please reconnect to continue.';
      case 'bad_session':
        return 'Invalid session. Please reconnect.';
      case 'outofdate':
        return 'This version of the app is out of date, update the MeshMapper '
            'app on your phone to keep wardriving.';
      case 'session_invalid':
        return 'Session is invalid. Please reconnect.';
      case 'session_revoked':
        return 'Session was revoked. Please reconnect.';
      case 'invalid_key':
        return _badKeyMessage;
      case 'unauthorized':
        return 'Unauthorized. Please reconnect.';
      case 'rate_limited':
        return 'Rate limited. Please slow down.';
      case 'maintenance':
        return 'Service is under maintenance. Try again later.';
      case 'network_error':
        return serverUnreachable;
      case 'clock_error':
        return serverMessage ??
            'Device clock error. Power-cycle your device to reset it.';
      default:
        return serverMessage ?? 'Unknown error occurred.';
    }
  }

  /// Handle session error from wardrive/heartbeat API calls
  /// This may trigger auto-disconnect
  Future<void> handleSessionError(String? reason, String? message,
      {String? subReason}) async {
    // A teardown is already running. Its last upload can be answered with a
    // session error, and acting on that answer would start a second
    // disconnect inside the first and pop the error tab over it.
    if (_userRequestedDisconnect &&
        _connectionStep == ConnectionStep.disconnecting) {
      debugLog('[SESSION] $reason during disconnect, already tearing down');
      return;
    }

    final userMessage = _getErrorMessage(reason, message, subReason: subReason);
    final isStationaryRevoke =
        reason == 'session_revoked' && subReason == 'stationary';

    // Session ping-counter exhausted (wire tag's 11-bit cap). The session is still
    // valid here, so flush the queue under it BEFORE disconnecting: clearOnDisconnect()
    // drops pending pings, and token-ping wire tags would fail validation if re-uploaded
    // later under a new session.
    if (reason == 'session_limit') {
      debugError('[SESSION] $userMessage');
      logError(userMessage, severity: ErrorSeverity.warning);
      try {
        await _apiQueueService.flushQueue();
      } catch (e) {
        debugError(
            '[SESSION] Queue flush before session-limit disconnect failed: $e');
      }
      await disconnect();
      return;
    }

    // Rate limiting should warn but not disconnect (per PORTED_APP behavior)
    if (reason == 'rate_limited') {
      debugWarn(
          '[API] Rate limited - continuing without disconnect: $userMessage');
      return;
    }

    // Zone grace period: intercept outside_zone during active session
    if (reason == 'outside_zone' && _isInZoneGracePeriod) {
      debugLog(
          '[ZONE GRACE] outside_zone during grace period — already handling');
      return;
    }
    if (reason == 'outside_zone' && isConnected && !_isInZoneGracePeriod) {
      debugLog('[ZONE GRACE] outside_zone — entering grace period');
      await _startZoneGracePeriod();
      return;
    }

    // Log error. A stationary revoke is the guard working as designed (a
    // surveyor pacing one spot trips it), so it warns rather than alarms.
    debugError('[API] Session error: $reason - $userMessage');
    logError(userMessage,
        severity:
            isStationaryRevoke ? ErrorSeverity.warning : ErrorSeverity.error);

    // Session errors that require disconnect
    const sessionErrors = {
      'session_expired',
      'session_invalid',
      'session_revoked',
      'bad_session',
    };

    // Authorization errors that require disconnect
    const authErrors = {
      'invalid_key',
      'unauthorized',
      'bad_key',
    };

    // Zone errors that require disconnect
    const zoneErrors = {
      'outside_zone',
      'zone_full',
      'zone_disabled',
    };

    // Handle errors that require disconnect
    if (sessionErrors.contains(reason) ||
        authErrors.contains(reason) ||
        zoneErrors.contains(reason)) {
      debugLog('[API] Session error requires disconnect: $reason');

      // Preserve queued wardrive data to offline storage before disconnect clears it.
      // NOT on a stationary revoke: those pings were earned sitting still, and
      // preserving them just re-uploads them through the offline path later,
      // which is exactly what the guard exists to stop. disconnect() below
      // clears the queue, so skipping the snapshot is the drop.
      if (isStationaryRevoke) {
        // The signed terminal callback already fenced and drained this owner.
        debugLog(
            '[SESSION] Stationary revoke: dropping ${_apiQueueService.queueSize} queued pings instead of preserving them');
      } else if (sessionErrors.contains(reason)) {
        try {
          // Land the per-repeater RX batches in the queue FIRST. disconnect()
          // below flushes them too, but only after this snapshot has been
          // taken and right before it clears the queue, so without this the
          // best observation for every currently audible repeater is lost.
          await _rxLogger?.stopWardriving(trigger: 'session_expiry');

          final int count;
          if (_apiService.installation != null &&
              _apiQueueService.isTransferring) {
            // This refusal answered a retry made by a save that is already
            // running. That save keeps every row and reports what it did.
            count = 0;
          } else if (_apiService.installation != null) {
            await _stopAndSettlePings();
            count = await _apiQueueService.transferForDisconnect(
              _offlineSessionService,
              devicePublicKey: _devicePublicKey,
              deviceName: _offlineDeviceName,
              contactUri: _offlineContactUri,
              radioConfig: liveRadioConfig ?? _lastRadioConfig,
              deviceModel: _manufacturerString,
              powerLevel: _preferences.powerLevel,
              appVersion: _appVersion,
            );
          } else {
            final queuedPings = await _apiQueueService.extractAllAsJson();
            count = queuedPings.length;
            if (count > 0) {
              await _offlineSessionService.saveSession(
                queuedPings,
                retainOnFailure: true,
                devicePublicKey: _devicePublicKey,
                deviceName: _offlineDeviceName,
                contactUri: _offlineContactUri,
                radioConfig: _meshCoreConnection?.selfInfo?.radioConfigApi,
              );
            }
          }
          if (count > 0) {
            logError(
                'Saved $count pending records in '
                'Settings > Data > Offline Sessions.',
                severity: ErrorSeverity.warning,
                autoSwitch: false);
            debugLog(
                '[APP] Preserved $count queued pings to offline storage on session expiry');
          }
        } catch (e) {
          debugError('[APP] Failed to preserve queue to offline storage: $e');
          logError(hasUnsavedSessions
              ? _saveWarning
              : 'Could not save pending uploads.');
        }
      }

      // Don't call requestAuth disconnect - session is already invalid on server
      // Just cleanup locally and disconnect
      await disconnect();
    }
  }

  /// Handle maintenance mode while connected - end session and log error
  Future<void> _handleMaintenanceModeConnected(
      String message, String? url) async {
    debugLog('[MAINTENANCE] Ending session due to maintenance mode');

    // Alert if auto-ping was running (maintenance is not user-initiated)
    if (_autoPingEnabled) {
      _playDisconnectAlert(DateTime.now());
    }

    // Log to error log (this sets _requestErrorLogSwitch = true)
    logError('Maintenance Mode Enabled: $message',
        severity: ErrorSeverity.warning);

    // Disconnect (ends session, cleans up)
    await disconnect();

    // Update maintenance state for UI
    _maintenanceMode = true;
    _maintenanceMessage = message;
    _maintenanceUrl = url;

    // Start polling to detect when maintenance ends
    _startMaintenancePolling();

    notifyListeners();
  }

  /// Clear maintenance mode when API returns normal response
  void _clearMaintenanceMode() {
    if (_maintenanceMode) {
      debugLog('[MAINTENANCE] Mode cleared');
      _maintenanceMode = false;
      _maintenanceMessage = null;
      _maintenanceUrl = null;
      _stopMaintenancePolling();
      notifyListeners();
    }
  }

  /// Start periodic polling to check if maintenance mode has ended
  void _startMaintenancePolling() {
    _maintenanceCheckTimer?.cancel();
    _maintenanceCheckTimer =
        Timer.periodic(const Duration(seconds: 30), (_) async {
      if (!_maintenanceMode) {
        _maintenanceCheckTimer?.cancel();
        _maintenanceCheckTimer = null;
        return;
      }
      debugLog('[MAINTENANCE] Polling to check if maintenance ended...');
      await checkZoneStatus();
    });
    debugLog('[MAINTENANCE] Started 30s polling for maintenance end');
  }

  /// Stop maintenance polling
  void _stopMaintenancePolling() {
    _maintenanceCheckTimer?.cancel();
    _maintenanceCheckTimer = null;
  }

  /// How long the connect /auth waits for a fix the server will accept.
  static const Duration _authFixWait = Duration(seconds: 4);

  /// The fix the connect /auth sends. The current one when it is accurate
  /// enough (50 m), else the newest accurate fix from the last 60 s, else
  /// the first accurate one within [_authFixWait]. Falls back to the current
  /// fix, so the server answers exactly as it did before this check existed.
  Future<Position?> _pickAuthFix() async {
    final current = _currentPosition;
    if (current != null && GpsService.isAccurateForZoneCheck(current)) {
      return current;
    }
    final currentText = current == null
        ? 'no fix'
        : '${current.accuracy.toStringAsFixed(0)}m fix';
    final recent = _gpsService.bestRecentZoneCheckFix();
    if (recent != null) {
      debugLog('[GPS] [AUTH] Current $currentText too coarse, using a recent '
          '${recent.accuracy.toStringAsFixed(1)}m fix');
      return recent;
    }
    debugLog('[GPS] [AUTH] Current $currentText too coarse, waiting up to '
        '${_authFixWait.inSeconds}s for a more accurate one');
    final waited = await _gpsService.waitForZoneCheckFix(_authFixWait);
    if (waited != null) {
      debugLog('[GPS] [AUTH] Got a ${waited.accuracy.toStringAsFixed(1)}m fix');
      return waited;
    }
    debugWarn('[GPS] [AUTH] No accurate fix within '
        '${_authFixWait.inSeconds}s, sending the current $currentText');
    return current;
  }

  // ============================================
  // GPS Validation
  // ============================================

  /// Maximum age for GPS data in API calls (60 seconds)
  static const int _maxGpsAgeSeconds = 60;

  /// Maximum acceptable GPS accuracy for API calls (50 meters)
  static const double _maxGpsAccuracyMeters = 50.0;

  /// Validate GPS position for API calls
  /// Returns (isValid, errorMessage, errorCode) tuple
  ({bool isValid, String? errorMessage, String? errorCode}) _validateGps(
      Position? position) {
    if (position == null) {
      return (
        isValid: false,
        errorMessage: 'No GPS position available',
        errorCode: 'no_gps',
      );
    }

    // Check staleness
    final ageSeconds = DateTime.now().difference(position.timestamp).inSeconds;
    if (ageSeconds > _maxGpsAgeSeconds) {
      return (
        isValid: false,
        errorMessage:
            'GPS data is ${ageSeconds}s old (max ${_maxGpsAgeSeconds}s)',
        errorCode: 'gps_stale',
      );
    }

    // Check accuracy
    if (position.accuracy > _maxGpsAccuracyMeters) {
      return (
        isValid: false,
        errorMessage:
            'GPS accuracy is ${position.accuracy.toStringAsFixed(0)}m (max ${_maxGpsAccuracyMeters.toStringAsFixed(0)}m)',
        errorCode: 'gps_inaccurate',
      );
    }

    return (isValid: true, errorMessage: null, errorCode: null);
  }

  /// Check if current GPS position is valid for API calls
  bool get isGpsValidForApi {
    final validation = _validateGps(_currentPosition);
    return validation.isValid;
  }

  // ============================================
  // Zone Status (Pre-Flight Checks)
  // ============================================

  /// App version for API calls (uses AppConstants.appVersion as single source of truth)
  static String get _appVersion => AppConstants.appVersion;

  /// Zone check distance threshold (100 meters)
  static const double _zoneCheckDistanceThreshold = 100.0;

  /// Check if zone status should be re-checked based on GPS movement
  bool _shouldRecheckZone(Position position) {
    if (_lastZoneCheckPosition == null) return true;

    final distance = Geolocator.distanceBetween(
      _lastZoneCheckPosition!.latitude,
      _lastZoneCheckPosition!.longitude,
      position.latitude,
      position.longitude,
    );

    return distance >= _zoneCheckDistanceThreshold;
  }

  /// Schedule a zone check retry with countdown timer for UI feedback
  void _scheduleZoneCheckRetry(
      {required int seconds, required String error, required String reason}) {
    // Cancel any existing timers
    _zoneCheckRetryTimer?.cancel();
    _zoneCheckCountdownTimer?.cancel();

    _zoneCheckError = error;
    _zoneCheckErrorReason = reason;
    _zoneCheckRetryCountdown = seconds;
    notifyListeners();

    // Single timer: ticks every 1s, retries at 0
    _zoneCheckCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      // Held while GPS is off in the background with no radio: the retry
      // would read location. The countdown picks up where it was once the app
      // is back on screen and GPS runs again.
      if (_gpsStoppedByPolicy) return;
      _zoneCheckRetryCountdown--;
      notifyListeners();
      if (_zoneCheckRetryCountdown <= 0) {
        // Cancel timers but keep error message visible during retry
        _zoneCheckCountdownTimer?.cancel();
        _zoneCheckCountdownTimer = null;
        _zoneCheckRetryTimer?.cancel();
        _zoneCheckRetryTimer = null;
        checkZoneStatus();
      }
    });
  }

  /// Clear zone check error state and cancel retry timers
  void _clearZoneCheckError() {
    _zoneCheckRetryTimer?.cancel();
    _zoneCheckCountdownTimer?.cancel();
    _zoneCheckRetryTimer = null;
    _zoneCheckCountdownTimer = null;
    _zoneCheckError = null;
    _zoneCheckErrorReason = null;
    _zoneCheckRetryCountdown = 0;
    _zoneCheckNetworkFailures = 0;
    // Don't notifyListeners here — caller will do it or checkZoneStatus will
  }

  /// A zone check was held back because no fix is accurate enough yet.
  /// Before the first zone result this shows the existing Weak GPS Signal
  /// state and arms its 10 s retry (whose fresh read is what finds a better
  /// fix on a phone standing still). Once a zone result is known it stays,
  /// and nothing is surfaced. Re-arming is skipped while that wait is
  /// already counting down, so a stream of coarse fixes cannot reset it.
  void _noteZoneCheckWaitingForGps(Position position) {
    if (_inZone != null) return;
    // A no-answer retry keeps its backed-off slot: replacing it with this
    // 10 s wait made a coarse fix cut the backoff short.
    if (_zoneCheckCountdownTimer != null &&
        (_zoneCheckErrorReason == 'gps_inaccurate' ||
            _zoneCheckErrorReason == 'network')) {
      return;
    }
    final accuracy = position.accuracy.toStringAsFixed(0);
    final max = GpsService.maxAccuracyMetersForZoneCheck.toStringAsFixed(0);
    debugLog('[GPS] Waiting for a more accurate fix before the zone check '
        '(${accuracy}m, max ${max}m)');
    unawaited(_refreshLocationAccuracyReduced());
    _scheduleZoneCheckRetry(
      seconds: 10,
      error: 'GPS accuracy is ${accuracy}m (max ${max}m). '
          'Waiting for a more accurate fix.',
      reason: 'gps_inaccurate',
    );
  }

  int? _refreshAfterZoneCheck;

  void _refreshReleasedSlot() {
    if (_isDisposed ||
        _exitInProgress ||
        isSwitchingServer ||
        _sessionActive ||
        _preferences.offlineMode ||
        _gpsStoppedByPolicy ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    if (_isCheckingZone) {
      _refreshAfterZoneCheck = ServerConfig.revision.value;
    } else {
      unawaited(checkZoneStatus());
    }
  }

  /// Check zone status via API
  /// Should be called on app launch and every 100m of GPS movement while disconnected
  Future<void> checkZoneStatus() async {
    debugLog('[GEOFENCE] checkZoneStatus() called');
    debugLog(
        '[GEOFENCE] Pre-check state: inZone=$_inZone, isCheckingZone=$_isCheckingZone, '
        'hasPosition=${_currentPosition != null}, gpsStatus=$_gpsStatus');

    if (_currentPosition == null) {
      debugLog(
          '[GEOFENCE] Cannot check zone status: no GPS position (gpsStatus=$_gpsStatus)');
      return;
    }

    if (_preferences.offlineMode) {
      debugLog('[GEOFENCE] Skipping zone check: offline mode enabled');
      return;
    }

    if (_isCheckingZone) {
      debugLog(
          '[GEOFENCE] Zone check already in progress, skipping duplicate call');
      return;
    }

    debugLog(
        '[GEOFENCE] Starting zone check - setting isCheckingZone=true (previous inZone=$_inZone)');
    _isCheckingZone = true;
    // Don't clear error or notify here — keep current error view visible during retry
    // to avoid a full-screen flash. Error is cleared in finally block on success,
    // or overwritten by _scheduleZoneCheckRetry on failure.

    try {
      // Never send a fix the server will refuse for accuracy. Use the current
      // fix when it is good enough, else the newest good one from the last
      // 60 s, else one fresh hardware read (the stream is quiet while the
      // phone stands still, which is how a retry finds a better fix).
      final current = _currentPosition!;
      var position = GpsService.isAccurateForZoneCheck(current)
          ? current
          : _gpsService.bestRecentZoneCheckFix();
      if (position == null) {
        if (_gpsStoppedByPolicy) {
          // GPS is off in the background with no radio, and a fresh read
          // would use location anyway. Once GPS runs again, its restart and
          // its fixes recheck the zone.
          debugLog('[GPS] Zone check skipped: GPS is off in the background');
          return;
        }
        final fresh = await _gpsService.getFreshPosition();
        if (fresh != null && GpsService.isAccurateForZoneCheck(fresh)) {
          position = fresh;
        }
      }
      if (position == null) {
        debugLog('[GPS] Zone check held: fix accuracy '
            '${current.accuracy.toStringAsFixed(0)}m (max '
            '${GpsService.maxAccuracyMetersForZoneCheck.toStringAsFixed(0)}m), '
            'waiting for a more accurate fix');
        _noteZoneCheckWaitingForGps(current);
        return;
      }
      if (!identical(position, current)) {
        debugLog('[GPS] Zone check using a recent accurate fix '
            '(${position.accuracy.toStringAsFixed(1)}m) instead of the current '
            '${current.accuracy.toStringAsFixed(0)}m one');
      }

      debugLog(
          '[GEOFENCE] Making API call to check zone at ${position.latitude.toStringAsFixed(5)}, '
          '${position.longitude.toStringAsFixed(5)} (accuracy: ${position.accuracy.toStringAsFixed(1)}m)');

      final serverRevision = ServerConfig.revision.value;
      final result = await _apiService.checkZoneStatus(
        lat: position.latitude,
        lon: position.longitude,
        accuracyMeters: position.accuracy,
        appVersion: _appVersion,
        radioFreq: liveRadioConfig ?? _lastRadioConfig,
      );
      if (ServerConfig.revision.value != serverRevision) {
        // The server changed while this was on the wire: the answer is the
        // old server's and says nothing about the new one. Ask again.
        debugLog('[GEOFENCE] Zone answer dropped: the server changed');
        scheduleMicrotask(() {
          if (!_isDisposed) unawaited(checkZoneStatus());
        });
        return;
      }

      debugLog(
          '[GEOFENCE] API response received: ${result != null ? 'valid' : 'null'}');

      if (result == null) {
        // Update position even on failure to prevent zone check flooding
        // (without this, every GPS update re-triggers a zone check while driving)
        _lastZoneCheckPosition = position;
        final retrySeconds =
            zoneCheckNetworkRetrySeconds(++_zoneCheckNetworkFailures);
        debugError('[GEOFENCE] Zone status check failed: no response from API '
            '(retry in ${retrySeconds}s)');
        _scheduleZoneCheckRetry(
          seconds: retrySeconds,
          error: serverUnreachable,
          reason: 'network',
        );
        return;
      }

      // Got a real response — clear any previous retry error state
      _clearZoneCheckError();

      // Check for maintenance mode FIRST
      if (result['maintenance'] == true) {
        _maintenanceMode = true;
        _maintenanceMessage = result['maintenance_message'] as String?;
        _maintenanceUrl = result['maintenance_url'] as String?;
        debugLog(
            '[MAINTENANCE] Zone check returned maintenance: $_maintenanceMessage');

        // Start polling to detect when maintenance ends
        _startMaintenancePolling();

        notifyListeners();
        return; // Don't process zone data
      }

      // Clear maintenance if normal response
      _clearMaintenanceMode();

      _lastZoneCheckPosition = position;

      final success = result['success'] == true;
      if (!success) {
        final reason = result['reason'] as String?;
        final message =
            result['message'] as String? ?? 'Zone status check failed';
        debugError(
            '[GEOFENCE] Zone status check failed: reason=$reason, message=$message');

        if (reason == 'gps_inaccurate' && _inZone != null) {
          // A zone result is already known and stands. A refused weak fix
          // says nothing about the zone, so it must not replace that result
          // with "GPS Unavailable"; the next accurate fix rechecks.
          debugWarn('[GEOFENCE] gps_inaccurate on a recheck, keeping the '
              'last zone result (inZone=$_inZone)');
        } else if (reason == 'gps_inaccurate') {
          logError('Weak GPS Signal\n$message', autoSwitch: false);
          // Schedule a retry so we don't depend solely on the GPS stream firing
          // again — on first launch the stream may stall on a low-accuracy fix
          // and the coverage tile overlay would never load.
          _scheduleZoneCheckRetry(
              seconds: 10, error: message, reason: 'gps_inaccurate');
        } else if (reason == 'gps_stale') {
          // The server rejected the position age, which means the phone clock
          // disagrees with real time. Name the clock, not the GPS.
          logError(
              'Phone Clock Out of Sync\nTurn on automatic date and time in '
              'your phone settings.\n($message)',
              autoSwitch: false);
          _scheduleZoneCheckRetry(
              seconds: 10, error: message, reason: 'gps_stale');
        } else if (reason == 'zone_disabled') {
          final errorMsg = _getErrorMessage(reason, message);
          logError(errorMsg);
          _scheduleZoneCheckRetry(
              seconds: 30, error: errorMsg, reason: reason!);
        } else if (reason == 'bad_key' || reason == 'invalid_request') {
          final errorMsg = _getErrorMessage(reason, message);
          logError(errorMsg);
          _scheduleZoneCheckRetry(
              seconds: 60, error: errorMsg, reason: reason!);
        } else {
          // Unknown server errors — use server message
          _scheduleZoneCheckRetry(
              seconds: 15, error: message, reason: 'server_error');
        }

        return;
      }

      _inZone = result['in_zone'] == true;

      if (_inZone!) {
        final newZone = result['zone'] as Map<String, dynamic>?;
        final newZoneCode = newZone?['code'] as String? ?? '';
        final newZoneName = newZone?['name'] ?? 'Unknown';

        // Detect zone-to-zone transition during active session. A move to
        // another member of the session's own region group is handed off
        // without the user seeing it; anything else is the visible transfer.
        final move = classifyZoneMove(
          sessionZone: ServerConfig.isAlpha ? _admittedMember : _sessionZoneCode,
          sessionGroup: _sessionGroupCode,
          newZone: newZoneCode,
          newGroup: parseZoneGroup(newZone)?.code,
        );
        if (isConnected &&
            !_preferences.offlineMode &&
            move != ZoneMove.none &&
            !_isInZoneGracePeriod &&
            !_isZoneTransferInProgress) {
          final previousGroup = zoneGroupCode;
          _currentZone = newZone;
          _noteZoneGroupChange(previousGroup);
          _invalidateRepeatersForContext();
          _nearestZone = null;
          _syncRecentCoverage();
          if (ServerConfig.isAlpha) {
            _floodPermission.invalidate();
            _scope = null;
            _pingService?.refreshWardrivingPermission();
          }
          if (move == ZoneMove.hiddenHandoff) {
            // A later tick while the handoff runs still reads the old
            // session zone, so it lands here again and must not start a
            // second swap; the running one owns the move.
            if (_liveSessionRecoveryInFlight != null) {
              debugLog('[ZONE] Group handoff deferred: a session swap is '
                  'already running');
              return;
            }
            unawaited(_startGroupHandoff(newZoneCode, newZoneName));
            return;
          }
          await _handleZoneTransfer(newZoneCode, newZoneName);
          return;
        }

        final previousGroup = zoneGroupCode;
        _currentZone = newZone;
        if (ServerConfig.isAlpha && isConnected && !offlineMode &&
            _floodPermission.active(_admittedMember, _apiService.floodScope) &&
            !scopedFloodsActive) {
          _floodPermission.pause();
          _scope = null;
        }
        if (ServerConfig.isAlpha) _pingService?.refreshWardrivingPermission();
        _noteZoneGroupChange(previousGroup);
        _invalidateRepeatersForContext();
        _nearestZone = null;
        // The lookup is keyed on the zone, so re-sync whenever it moves.
        _syncRecentCoverage();

        final staleHours = result['stale_repeater_hours'];
        if (staleHours is int && staleHours > 0) {
          if (Repeater.staleHoursFallback != staleHours) {
            Repeater.staleHoursFallback = staleHours;
            _siriRepeaterCatalogRevision++;
          }
          debugLog('[GEOFENCE] Zone stale repeater threshold: ${staleHours}h');
        }

        debugLog('[GEOFENCE] In zone: $newZoneName ($newZoneCode)');

        if (newZoneCode.isNotEmpty) {
          _fetchRepeatersForZone(
              newZoneCode); // fire-and-forget — don't block zone check
          _fetchBorderPolygons(newZoneCode, fix: position); // fire-and-forget
        }
      } else {
        _currentZone = null;
        _borderLoader.forget();
        _regionBorders.clear();
        _syncRecentCoverage();
        _nearestZone = result['nearest_zone'] as Map<String, dynamic>?;
        final nearestName = _nearestZone?['name'] ?? 'Unknown';
        final distanceKm =
            (_nearestZone?['distance_km'] as num?)?.toStringAsFixed(1) ?? '?';
        debugWarn(
            '[GEOFENCE] Outside zone. Nearest: $nearestName (${distanceKm}km away)');

        // Clear repeaters when exiting zone
        _invalidateRepeatersForContext();
      }
    } catch (e) {
      debugError('[GEOFENCE] Zone status check error: $e');
    } finally {
      _isCheckingZone = false;
      final pendingRefresh = _refreshAfterZoneCheck;
      _refreshAfterZoneCheck = null;
      if (pendingRefresh == ServerConfig.revision.value) {
        scheduleMicrotask(() {
          if (pendingRefresh == ServerConfig.revision.value) {
            _refreshReleasedSlot();
          }
        });
      }
      debugLog(
          '[GEOFENCE] Zone check complete - final state: inZone=$_inZone, isCheckingZone=$_isCheckingZone, '
          'zoneName=${_currentZone?['name']}, zoneCode=${_currentZone?['code']}');
      notifyListeners();
    }
  }

  /// Sync zone capacity display with auth result.
  /// The /status API (pre-connection) and /auth API (during connection) can
  /// return different capacity views. This keeps the connection screen's slot
  /// display consistent with the map tab's txAllowed flag.
  void _syncZoneCapacityFromAuth(Map<String, dynamic> authResult) {
    if (_currentZone == null) return;

    // If auth response includes slot data, use it directly (forward-compatible)
    if (authResult.containsKey('slots_available')) {
      _currentZone!['slots_available'] = authResult['slots_available'];
      debugLog(
          '[CAPACITY] Updated slots_available from auth: ${authResult['slots_available']}');
    }
    if (authResult.containsKey('slots_max')) {
      _currentZone!['slots_max'] = authResult['slots_max'];
      debugLog(
          '[CAPACITY] Updated slots_max from auth: ${authResult['slots_max']}');
    }
    // /auth resolves flood for the live radio preset, so it outranks a
    // /status answer that may have used a stale cached preset.
    if (authResult.containsKey('flood_disabled')) {
      _currentZone!['flood_disabled'] = authResult['flood_disabled'] == true;
      debugLog('[CAPACITY] Updated flood_disabled from auth: '
          '${authResult['flood_disabled']}');
    }

    // Radio availability says nothing about regional capacity.
    if (ServerConfig.isAlpha) {
      final zone = authResult['zone'];
      _admittedMember = zone is Map ? zone['code'] as String? : null;
      if (_admittedMember == zoneCode) {
        if (_apiService.wardrivingScopeKnown) {
          _currentZone!['wardriving_scope'] = _apiService.wardrivingScope;
        } else {
          _currentZone!.remove('wardriving_scope');
        }
      }
    }
    if (authResult['reason'] == 'rx_only' ||
        (ServerConfig.isAlpha && authResult['tx_allowed'] != true &&
            authResult['reason'] != 'zone_full')) {
      _slotEstimate.admit(_currentZone!, authResult);
      notifyListeners();
      return;
    }
    // Sync at_capacity with tx_allowed
    final authTxAllowed = authResult['tx_allowed'] == true;
    _currentZone!['at_capacity'] = !authTxAllowed;

    // If auth says TX not allowed and server didn't provide slot data, set slots to 0
    if (!authTxAllowed && !authResult.containsKey('slots_available')) {
      _currentZone!['slots_available'] = 0;
      debugLog(
          '[CAPACITY] Zone at TX capacity per auth, set slots_available=0');
    }

    _slotEstimate.admit(_currentZone!, authResult);
    notifyListeners();
  }

  /// Start periodic zone status refresh while connected.
  /// Keeps slot counts and capacity status fresh during a session.
  void _startZoneRefreshTimer() {
    _zoneRefreshTimer?.cancel();
    _zoneRefreshTimer = Timer.periodic(const Duration(seconds: 60), (_) async {
      if (!isConnected || _preferences.offlineMode) {
        _zoneRefreshTimer?.cancel();
        _zoneRefreshTimer = null;
        return;
      }
      debugLog('[CAPACITY] Periodic zone refresh');
      await checkZoneStatus();
    });
    debugLog('[CAPACITY] Started 60s zone refresh timer');
  }

  /// Stop zone status refresh timer.
  void _stopZoneRefreshTimer() {
    _zoneRefreshTimer?.cancel();
    _zoneRefreshTimer = null;
  }

  // ============================================
  // Zone Grace Period
  // ============================================

  /// Cancel all zone grace period timers.
  void _cancelZoneGraceTimers() {
    _zoneGraceEndsAt = null;
    _zoneGraceTimer?.cancel();
    _zoneGraceTimer = null;
    _zoneGracePollingTimer?.cancel();
    _zoneGracePollingTimer = null;
    _zoneGraceCountdownTimer?.cancel();
    _zoneGraceCountdownTimer = null;
  }

  /// Enter zone grace period when outside_zone is detected during an active session.
  /// Pauses wardriving but keeps BLE and API session alive.
  /// Polls for zone re-entry every 5s; auto-disconnects after 5 minutes.
  Future<void> _startZoneGracePeriod() async {
    if (_isInZoneGracePeriod) return;
    _isInZoneGracePeriod = true;
    debugLog(
        '[ZONE GRACE] Entering zone grace period (${_zoneGraceTimeout.inMinutes}m timeout)');
    logError('Left wardriving zone. Searching for nearby zone...',
        severity: ErrorSeverity.warning, autoSwitch: false);

    // Save auto-ping state for restoration on zone re-entry
    _autoPingWasEnabledBeforeGrace = _mayRestoreAuto;
    _autoModeBeforeGrace = _autoMode;

    // Stop auto-ping timers and disable
    _autoPingTimer.stop();
    _rxWindowTimer.stop();
    _cooldownTimer.stop();
    if (_autoPingEnabled) {
      _autoPingEnabled = false;
      if (!ServerConfig.isAlpha) _resetIdleAutoStop();
      await _stopAndSettlePings(crossingBorder: ServerConfig.isAlpha);
      // This disables the mode without going through the normal stop
      // (_finishAutoPingStop), so the periodic scope-discovery repeater
      // refresh timer needs its own stop here too.
      _scopeLifecycle.stopRepeaterRefreshTimer();
      debugLog('[ZONE GRACE] Auto-ping paused');
    }

    // Disable heartbeat (no point while outside zone)
    _apiService.disableHeartbeat();

    // Stop RX logger (no session context for RX data)
    _rxLogger?.stopWardriving(trigger: 'zone_grace');

    // Stop zone refresh timer (replaced by 5s grace polling)
    _stopZoneRefreshTimer();

    // Cancel idle disconnect timer
    _cancelIdleDisconnectTimer();

    // Stop iOS's per-mode service. Android's session service stays up: the
    // radio is still connected, and its notification reads Outside zone.
    if (!BackgroundServiceManager.followsConnection) {
      await BackgroundServiceManager.stopService();
    }

    // Clear API queue — items have gap-GPS coords that would be rejected again
    await _apiQueueService.clearOnDisconnect();

    // Keep alive: BLE, _meshCoreConnection, _pingService, _unifiedRxHandler,
    // noise floor, and API session (backend auto-transfers on zone re-entry)

    // Start 5-minute countdown. Keep an absolute deadline so ActivityKit can
    // render the timer without receiving an update every second.
    _zoneGraceEndsAt = DateTime.now().add(_zoneGraceTimeout);
    _zoneGraceSecondsRemaining = _zoneGraceTimeout.inSeconds;

    // Overall timeout — abandon grace period after 5 minutes
    _zoneGraceTimer = Timer(_zoneGraceTimeout, () {
      debugLog('[ZONE GRACE] Timeout expired — abandoning');
      _abandonZoneGracePeriod();
    });

    // 1-second countdown tick for UI
    _zoneGraceCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_zoneGraceSecondsRemaining > 0) {
        _zoneGraceSecondsRemaining--;
        notifyListeners();
      }
    });

    // Trigger immediate zone check, then start 5-second polling
    _pollZoneDuringGracePeriod();
    _zoneGracePollingTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _pollZoneDuringGracePeriod();
    });

    notifyListeners();
  }

  /// Poll zone status during grace period (called every 5s).
  Future<void> _pollZoneDuringGracePeriod() async {
    if (!_isInZoneGracePeriod) {
      _zoneGracePollingTimer?.cancel();
      _zoneGracePollingTimer = null;
      return;
    }

    debugLog('[ZONE GRACE] Polling zone status...');
    try {
      await checkZoneStatus();
    } catch (e) {
      debugWarn('[ZONE GRACE] Zone check failed: $e');
      return; // Retry on next tick
    }

    // checkZoneStatus updates _inZone and calls notifyListeners (overlay auto-updates)
    if (_inZone == true) {
      final reEnteredZoneCode = _currentZone?['code'] as String? ?? '';
      debugLog(
          '[ZONE GRACE] Zone re-entered: ${_currentZone?['name']} ($reEnteredZoneCode)');

      // If re-entering a DIFFERENT zone, do a full zone transfer instead of simple resume
      if (_sessionZoneCode != null &&
          reEnteredZoneCode.isNotEmpty &&
          reEnteredZoneCode != _sessionZoneCode) {
        debugLog(
            '[ZONE GRACE] Re-entered different zone ($reEnteredZoneCode vs session $_sessionZoneCode) — transferring');
        _cancelZoneGraceTimers();
        _isInZoneGracePeriod = false;
        _zoneGraceSecondsRemaining = 0;
        final savedAutoPing = _autoPingWasEnabledBeforeGrace;
        final savedMode = _autoModeBeforeGrace;
        _autoPingWasEnabledBeforeGrace = false;
        await _handleZoneTransfer(
            reEnteredZoneCode, _currentZone?['name'] ?? 'Unknown',
            wasAutoPingOverride: savedAutoPing,
            previousModeOverride: savedMode);
        return;
      }

      await _onZoneGraceReEntry();
    }
  }

  /// Zone re-entered during grace period — resume wardriving.
  /// Session is preserved; backend auto-transfers to the new zone.
  Future<void> _onZoneGraceReEntry() async {
    _cancelZoneGraceTimers();

    final wasAutoPing = _autoPingWasEnabledBeforeGrace;
    final previousMode = _autoModeBeforeGrace;

    // Clear grace state
    _isInZoneGracePeriod = false;
    _zoneGraceSecondsRemaining = 0;
    _autoPingWasEnabledBeforeGrace = false;

    debugLog(
        '[ZONE GRACE] Resuming wardriving (autoPing=$wasAutoPing, mode=$previousMode)');
    logError('Re-entered wardriving zone. Resuming...',
        severity: ErrorSeverity.info, autoSwitch: false);

    // Re-enable heartbeat
    _apiService.enableHeartbeat(
      gpsProvider: () {
        final pos = _gpsService.lastPosition;
        if (pos == null) return null;
        return (lat: pos.latitude, lon: pos.longitude);
      },
    );

    // Restart zone refresh timer (60s)
    _startZoneRefreshTimer();

    // Prepare API queue for fresh data
    await _apiQueueService.clearBeforeConnect();

    // Restore auto-ping if it was active
    if (wasAutoPing) {
      _restoreAutoPingTimer?.cancel();
      _restoreAutoPingTimer = Timer(const Duration(milliseconds: 500), () {
        _restoreAutoPingTimer = null;
        if (_isDisposed ||
            _userRequestedDisconnect ||
            _connectionStep != ConnectionStep.connected ||
            _pingService == null) {
          debugLog(
              '[ZONE GRACE] Skipping auto-ping restore (stale or disconnected state)');
          return;
        }
        if (!_autoPingEnabled) {
          _cooldownTimer.stop();
          _pingService!.clearCooldown();
          final resolvedMode = _resolveAutoModeForZone(previousMode);
          debugLog('[ZONE GRACE] Mode resolved: $previousMode → $resolvedMode');
          toggleAutoPing(resolvedMode, restore: true);
        }
      });
    } else {
      _startIdleDisconnectTimer();
    }

    notifyListeners();
  }

  /// Abandon zone grace period — timeout, failure, or BLE disconnect.
  Future<void> _abandonZoneGracePeriod() async {
    _cancelZoneGraceTimers();

    if (_autoPingWasEnabledBeforeGrace) {
      _playDisconnectAlert(DateTime.now());
    }

    // Clear grace state
    _isInZoneGracePeriod = false;
    _zoneGraceSecondsRemaining = 0;
    _autoPingWasEnabledBeforeGrace = false;

    debugLog('[ZONE GRACE] Abandoned — performing full disconnect');

    // Full disconnect cleanup
    await disconnect();
  }

  /// Cancel zone grace period (user-triggered from UI cancel button).
  Future<void> cancelZoneGracePeriod() async {
    debugLog('[ZONE GRACE] Cancelled by user');
    await _abandonZoneGracePeriod();
  }

  bool get _canResumeDiscovery =>
      !listeningOnly || _apiService.canResumeDiscovery;

  AutoMode _resolveAutoModeForZone(AutoMode desired) => resolveZoneRestoreMode(
        desired,
        txAllowed: _apiService.txAllowed,
        discoveryAllowed: _apiService.rxAllowed && _canResumeDiscovery,
        enforceHybrid: _apiService.enforceHybrid,
        preferredHybrid: _userOriginalHybridMode == true,
      );

  // ============================================
  // Zone-to-Zone Transfer
  // ============================================

  /// Handle zone-to-zone transfer during active wardriving session.
  /// Releases old zone session and acquires new session for target zone.
  /// Preserves BLE connection and radio configuration.
  Future<void> _handleZoneTransfer(String newZoneCode, String newZoneName,
      {bool? wasAutoPingOverride, AutoMode? previousModeOverride}) async {
    if (_isZoneTransferInProgress) {
      debugLog('[ZONE] Transfer already in progress, skipping');
      return;
    }

    final authority = grants;
    final epoch = authority?.authorityEpoch;
    final connection = _meshCoreConnection;
    final radio = _devicePublicKey;
    final generation = _connectGeneration;
    bool sameDrive() =>
        !_isDisposed &&
        isConnected &&
        _hasUploadAccess &&
        !_userRequestedDisconnect &&
        !offlineMode &&
        identical(grants, authority) &&
        epoch == authority?.authorityEpoch &&
        identical(connection, _meshCoreConnection) &&
        radio == _devicePublicKey &&
        generation == _connectGeneration;
    bool owns() => _isZoneTransferInProgress && sameDrive();
    final oldZoneCode = _sessionZoneCode ?? 'unknown';
    _isZoneTransferInProgress = true;
    _scopeLifecycle.onEvent(ScopeStopEvent.zoneTransfer);
    _zoneTransferFrom = oldZoneCode;
    _zoneTransferTo = newZoneCode;
    _invalidateLiveSessionRecovery();
    await _waitForLiveSessionRecovery();
    debugLog('[ZONE] Starting zone transfer: $oldZoneCode → $newZoneCode');
    notifyListeners();

    try {
      if (!owns()) return;
      // 1. Save auto-ping state for restoration
      // Prefer overrides from grace period (where provider state was already cleared)
      final wasAutoPing = wasAutoPingOverride ?? _mayRestoreAuto;
      final previousMode = previousModeOverride ?? _autoMode;

      // 2. Pause auto-ping and wardriving activity
      _autoPingTimer.stop();
      _rxWindowTimer.stop();
      _cooldownTimer.stop();
      if (_autoPingEnabled) {
        _autoPingEnabled = false;
        if (!ServerConfig.isAlpha) _resetIdleAutoStop();
        await _stopAndSettlePings(crossingBorder: ServerConfig.isAlpha);
        if (!owns()) return;
        debugLog('[ZONE] Auto-ping paused for zone transfer');
      }

      // 3. Disable heartbeat (old session is about to be released)
      _apiService.disableHeartbeat();

      // 4. Stop RX logger (no valid session context during transfer)
      await _rxLogger?.stopWardriving(trigger: 'zone_transfer');

      // 5. Stop zone refresh timer (we're handling the zone change now)
      _stopZoneRefreshTimer();

      // 6. Cancel idle disconnect timer
      _cancelIdleDisconnectTimer();

      // 7. Clear API queue (items were created for old zone's session)
      await _apiQueueService.clearOnDisconnect();
      if (!owns()) return;

      // 8. Release old session (best effort)
      if (_devicePublicKey != null && _apiService.hasSession) {
        debugLog('[ZONE] Releasing old session for zone $oldZoneCode');
        try {
          await _apiService.requestAuth(
            reason: 'disconnect',
            publicKey: _devicePublicKey!,
            extras: const {'disconnect_cause': 'zone_transfer'},
          );
          debugLog('[ZONE] Old session released');
        } catch (e) {
          debugError('[ZONE] Failed to release old session: $e');
        }
      }

      if (!owns()) return;
      // 9. Acquire new session for target zone
      final deviceName = (_meshCoreConnection?.selfInfo?.name ??
              connectedDeviceName?.replaceFirst('MeshCore-', ''));

      if (_devicePublicKey == null ||
          deviceName == null ||
          _currentPosition == null) {
        debugError('[ZONE] Cannot transfer: missing device key, name, or GPS');
        await disconnect();
        return;
      }

      debugLog('[ZONE] Requesting auth for zone $newZoneCode');
      final modelString = _meshCoreConnection?.deviceModel?.manufacturer ??
          _meshCoreConnection?.deviceInfo?.manufacturer ??
          'Unknown';
      var result = await _apiService.requestAuth(
        reason: 'connect',
        requestFlood: _requestFlood,
        floodScope: _personalScope,
        shouldStoreSession: owns,
        publicKey: _devicePublicKey!,
        who: deviceName,
        appVersion: _appVersion,
        power: _preferences.powerLevel,
        iataCode: newZoneCode,
        model: modelString,
        radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
        lat: _currentPosition!.latitude,
        lon: _currentPosition!.longitude,
        accuracyMeters: _currentPosition!.accuracy,
      );

      if (!owns()) return;
      // 10. Check auth result
      if (result == null) {
        debugError('[ZONE] Auth failed for zone $newZoneCode: network error');
        logError('Zone transfer failed: unable to reach server',
            severity: ErrorSeverity.error);
        await disconnect();
        return;
      }

      if (result['maintenance'] == true) {
        _maintenanceMode = true;
        _maintenanceMessage = result['maintenance_message'] as String?;
        _maintenanceUrl = result['maintenance_url'] as String?;
        _startMaintenancePolling();
        notifyListeners();
        await disconnect();
        return;
      }

      if (result['success'] != true) {
        final reason = result['reason'] as String? ?? 'unknown';
        final message = result['message'] as String? ?? 'Auth failed';
        debugError(
            '[ZONE] Auth failed for zone $newZoneCode: $reason - $message');

        // Stage 2: unknown_device → register via signed contact URI (mirrors initial connect)
        if (reason == 'unknown_device' && _meshCoreConnection != null) {
          debugLog(
              '[ZONE] Stage 2: Attempting registration via contact_uri for zone $newZoneCode');

          String? contactUri;
          try {
            contactUri = await _meshCoreConnection!.exportContact();
            if (!owns()) return;
            debugLog('[ZONE] Received registration contact');
          } catch (e) {
            debugError('[ZONE] Stage 2 failed: could not export contact: $e');
            logError('Zone transfer failed: $message',
                severity: ErrorSeverity.error);
            await disconnect();
            return;
          }

          final registerResult = await _apiService.requestAuth(
            reason: 'register',
            requestFlood: _requestFlood,
            floodScope: _personalScope,
            publicKey: radio,
            shouldStoreSession: owns,
            contactUri: contactUri,
            who: deviceName,
            appVersion: _appVersion,
            power: _preferences.powerLevel,
            iataCode: newZoneCode,
            model: modelString,
            radioFreq: _meshCoreConnection?.selfInfo?.radioConfigApi,
            lat: _currentPosition!.latitude,
            lon: _currentPosition!.longitude,
            accuracyMeters: _currentPosition!.accuracy,
          );

          if (!owns()) return;
          if (registerResult == null) {
            debugError('[ZONE] Stage 2 failed: network error');
            logError('Zone transfer failed: unable to register with server',
                severity: ErrorSeverity.error);
            await disconnect();
            return;
          }

          if (registerResult['success'] != true) {
            final regReason =
                registerResult['reason'] as String? ?? 'registration_failed';
            final regMessage = registerResult['message'] as String? ??
                'Registration rejected by server';
            debugError('[ZONE] Stage 2 failed: $regReason - $regMessage');
            logError('Zone transfer failed: $regMessage',
                severity: ErrorSeverity.error);
            await disconnect();
            return;
          }

          debugLog(
              '[ZONE] Stage 2 succeeded: registered for zone $newZoneCode');
          result = registerResult;
        } else {
          logError('Zone transfer failed: $message',
              severity: ErrorSeverity.error);
          await disconnect();
          return;
        }
      }

      // 11. Auth succeeded — update session zone code
      _sessionZoneCode = _apiService.sessionOrigin ?? newZoneCode;
      _sessionGroupCode = zoneGroupCode;
      debugLog('[ZONE] Auth succeeded for zone $newZoneCode');

      if (result['type'] != null) {
        _authType = result['type'] as String;
      }

      _syncZoneCapacityFromAuth(result);

      // 12. Update regional channels from new auth response
      final apiChannels = _apiService.channels;
      await ChannelService.setRegionalChannels(apiChannels);
      if (!owns()) return;
      _regionalChannels = ChannelService.getRegionalChannelNames();
      debugLog('[ZONE] Regional channels updated: $_regionalChannels');

      // 13. Update PacketValidator with new channel configuration
      if (_unifiedRxHandler != null) {
        final allowedChannelsData =
            ChannelService.getAllowedChannelsForValidator();
        final allowedChannels = <int, ChannelInfo>{};
        for (final entry in allowedChannelsData.entries) {
          allowedChannels[entry.key] = ChannelInfo(
            channelName: entry.value.channelName,
            key: entry.value.key,
            hash: entry.value.hash,
          );
        }
        final newValidator = PacketValidator(
          serverCodec: () => _apiService.receiveCodec,
          allowedChannels: allowedChannels,
          disableRssiFilter: _preferences.disableRssiFilter,
        );
        _unifiedRxHandler!.updateValidator(newValidator);
        debugLog(
            '[ZONE] PacketValidator updated with ${allowedChannels.length} channels');
      }

      // 14. Update flood scope from new auth response
      if (!ServerConfig.isAlpha) {
        final apiScopes = _apiService.scopes;
        final firstScope = apiScopes.isNotEmpty ? apiScopes.first : null;
        final isWildcard =
            firstScope == null || firstScope == '*' || firstScope == '#*';
        if (!isWildcard) {
          final scopeName = firstScope;
          _scope = scopeName.startsWith('#') ? scopeName : '#$scopeName';
          final scopeKey = CryptoService.deriveScopeKey(scopeName);
          debugLog('[ZONE] Setting flood scope: $scopeName');
          await _meshCoreConnection!.setFloodScope(scopeKey);
          if (!owns()) return;
        } else {
          if (_scope != null) {
            try {
              await _meshCoreConnection?.clearFloodScope();
              if (!owns()) return;
            } catch (e) {
              debugLog('[ZONE] Failed to clear flood scope: $e');
            }
          }
          _scope = null;
          debugLog('[ZONE] No regional scope, using the companion default');
        }

        // 15. Restore user's original preferences, then apply new zone's policies
      }

      if (_userOriginalAutoPingInterval != null) {
        _preferences = _preferences.copyWith(
            autoPingInterval: _userOriginalAutoPingInterval!);
      }
      if (_userOriginalHybridMode != null) {
        _preferences =
            _preferences.copyWith(hybridModeEnabled: _userOriginalHybridMode!);
      }
      if (_userOriginalDiscDrop != null) {
        _preferences =
            _preferences.copyWith(discDropEnabled: _userOriginalDiscDrop!);
      }
      if (_userOriginalFloodTraffic != null) {
        _preferences = _preferences.copyWith(
            floodTrafficEnabled: _userOriginalFloodTraffic!);
      }
      debugLog(
          '[ZONE] Preferences restored to user baseline before applying new zone policies');

      if (_apiService.enforceHybrid && !_preferences.hybridModeEnabled) {
        _preferences = _preferences.copyWith(hybridModeEnabled: true);
        debugLog('[ZONE] Hybrid mode force-enabled by new zone admin');
      }
      if (_apiService.enforceDiscDrop && !_preferences.discDropEnabled) {
        _preferences = _preferences.copyWith(discDropEnabled: true);
        debugLog('[ZONE] Discovery drop force-enabled by new zone admin');
      }
      final shouldEnableFlood = !_apiService.floodDisabled;
      if (!ServerConfig.isAlpha && _preferences.floodTrafficEnabled != shouldEnableFlood) {
        _preferences =
            _preferences.copyWith(floodTrafficEnabled: shouldEnableFlood);
        debugLog(shouldEnableFlood
            ? '[ZONE] Flood traffic auto-enabled (new zone permits)'
            : '[ZONE] Flood traffic disabled by new zone admin');
      }
      if (!ServerConfig.isAlpha && _preferences.autoPingInterval < _apiService.minModeInterval) {
        _preferences = _preferences.copyWith(
            autoPingInterval: _apiService.minModeInterval);
        debugLog(
            '[ZONE] Auto-ping interval bumped to ${_apiService.minModeInterval}s by new zone admin');
      }

      _syncRecentCoverage();

      // 16. Reconfigure path hash mode if new zone requires different hop bytes
      await _configurePathHashMode(owns: owns);
      if (!owns()) return;
      if (ServerConfig.isAlpha) {
        await _applyGrantedFloodScope(_meshCoreConnection!, owns);
        if (!owns()) return;
      }
      if (_pingService != null) {
        _pingService!.hopBytes = effectiveHopBytes;
        _pingService!.traceHopBytes = _traceHopBytes;
      }

      // 17. Fetch repeaters for the new zone
      _invalidateRepeatersForContext();
      await _fetchRepeatersForZone(newZoneCode);
      if (!owns()) return;

      // Boundary polygons for the new zone. A context or hash the loader
      // already holds keeps its borders (or comes from the cache); anything
      // else clears them just before the request.
      _fetchBorderPolygons(newZoneCode); // fire-and-forget

      // 18. Re-enable heartbeat
      _apiService.enableHeartbeat(
        gpsProvider: () {
          final pos = _gpsService.lastPosition;
          if (pos == null) return null;
          return (lat: pos.latitude, lon: pos.longitude);
        },
      );

      // 19. Restart zone refresh timer
      _startZoneRefreshTimer();

      // 20. Prepare API queue for fresh data in new zone
      await _apiQueueService.clearBeforeConnect();
      if (!owns()) return;

      // 21. Restore auto-ping if it was active
      if (wasAutoPing) {
        _restoreAutoPingTimer?.cancel();
        _restoreAutoPingTimer = Timer(const Duration(milliseconds: 500), () {
          _restoreAutoPingTimer = null;
          if (!sameDrive() ||
              _userRequestedDisconnect ||
              _connectionStep != ConnectionStep.connected ||
              _pingService == null) {
            debugLog(
                '[ZONE] Skipping auto-ping restore (stale or disconnected state)');
            return;
          }
          if (!_autoPingEnabled) {
            _cooldownTimer.stop();
            _pingService!.clearCooldown();
            final resolvedMode = _resolveAutoModeForZone(previousMode);
            debugLog(
                '[ZONE] Mode resolved for new zone: $previousMode → $resolvedMode');
            toggleAutoPing(resolvedMode, restore: true);
          }
        });
      } else {
        _startIdleDisconnectTimer();
      }

      debugLog('[ZONE] Zone transfer complete: $oldZoneCode → $newZoneCode');
    } catch (e) {
      if (!owns()) return;
      debugError('[ZONE] Zone transfer error: $e');
      logError('Zone transfer failed: $e', severity: ErrorSeverity.error);
      await disconnect();
    } finally {
      _isZoneTransferInProgress = false;
      _zoneTransferFrom = null;
      _zoneTransferTo = null;
      notifyListeners();
    }
  }

  /// Cancel zone transfer (user-triggered from UI cancel button).
  Future<void> cancelZoneTransfer() async {
    debugLog('[ZONE] Zone transfer cancelled by user');
    _isZoneTransferInProgress = false;
    _zoneTransferFrom = null;
    _zoneTransferTo = null;
    await disconnect();
  }

  /// Ruling 10: the connect-time, mode-start and periodic repeater refresh
  /// for scope discovery. A list that lands after the context (the zone, or
  /// its group) or the radio preset moved is dropped. Only one refresh runs
  /// at a time; a call while one is already in flight is a no-op.
  ///
  /// The fetch goes to the member's site ([iata]); the list is keyed on
  /// [_repeaterContextKey], so a move between members of one group neither
  /// discards an in-flight answer nor reads as a new zone for the map.
  Future<void> _refreshRepeatersForScopes(String iata) async {
    final key = _repeaterContextKey;
    if (key == null) return;
    if (_scopeRepeaterRefreshInFlight) {
      debugLog('[SCOPES] Repeater list refresh for zone $iata skipped: '
          'one is already in flight');
      return;
    }
    _scopeRepeaterRefreshInFlight = true;
    try {
      debugLog('[SCOPES] Refreshing the repeater list for zone $iata');
      final preset = radioFilterKey;
      final fetched = await _scopeLifecycle.resultIfStillCurrent(
        fetch: _apiService.fetchRepeaters(iata),
        zone: key,
        preset: preset,
        currentZone: () => _repeaterContextKey,
        currentPreset: () => radioFilterKey,
      );
      if (_isDisposed) return;
      final refreshedState = _repeaterListState.afterFetch(
        fetched: fetched,
        requestedZone: key,
        requestedPreset: preset,
        currentZone: _repeaterContextKey,
        currentPreset: radioFilterKey,
        now: DateTime.now(),
      );
      if (identical(refreshedState, _repeaterListState)) return;
      final refreshed = refreshedState.repeaters;
      // Wanted for its scope stamps: when nothing the map draws moved, the
      // map is not rebuilt for it (Rule 9).
      final mapChanged = !_repeatersLoaded ||
          _repeatersLoadedForIata != key ||
          scopeRefreshChangesMap(_repeaters, refreshed);
      _repeaterListState = refreshedState;
      _repeaterConflictHexIds = rcConflictHexIds(_repeaters);
      _siriRepeaterCatalogRevision++;
      debugLog('[SCOPES] Repeater list refreshed (${_repeaters.length}'
          '${mapChanged ? '' : ', nothing on the map changed'})');
      if (mapChanged) {
        _notifyMapNow();
      } else {
        notifyListeners();
      }
    } finally {
      _scopeRepeaterRefreshInFlight = false;
    }
  }

  /// Discovery or Hybrid mode just started: refreshes the repeater list at
  /// once when it is already older than [scopeListRefreshOnStartAge]
  /// (rather than waiting for the connect-time refresh or the first
  /// periodic tick to catch it), then arms the periodic refresh
  /// ([scopeListRefreshPeriod]) for as long as the mode keeps running.
  /// Both are gated on [scopeDiscoveryActive] (gate open, not offline,
  /// firmware at or above the floor), so a user without scope discovery
  /// sees no change in traffic. The timer itself is stopped wherever the
  /// mode stops or the connection goes (`toggleAutoPing`'s mode switch,
  /// `_finishAutoPingStop`, and every `ScopeLifecycle` stop event).
  void _startScopeRepeaterRefreshForRunningMode() {
    final plan = scopeModeStartRefreshPlan(
        active: scopeDiscoveryActive,
        zone: zoneCode,
        loadedAt: _repeatersLoadedAt,
        now: DateTime.now());
    if (!plan.armTimer) return;
    if (plan.refreshNow) {
      debugLog('[SCOPES] Repeater list refresh on mode start (older than '
          '${scopeListRefreshOnStartAge.inMinutes}m)');
      unawaited(_refreshRepeatersForScopes(zoneCode!));
    }
    _scopeLifecycle.startRepeaterRefreshTimer(scopeListRefreshPeriod, () {
      if (!scopePeriodicRefreshShouldRun(
          active: scopeDiscoveryActive,
          passiveOrHybridRunning: _isPassiveOrHybridModeRunning,
          zone: zoneCode)) {
        return;
      }
      debugLog('[SCOPES] Periodic repeater list refresh '
          '(${scopeListRefreshPeriod.inMinutes}m)');
      unawaited(_refreshRepeatersForScopes(zoneCode!));
    });
  }

  /// Whether Discovery or Hybrid is the mode currently running: the two modes
  /// the scope-discovery repeater refresh (mode-start check, periodic
  /// timer, gate-reopen re-arm) exists for.
  bool get _isPassiveOrHybridModeRunning =>
      _autoPingEnabled &&
      (_autoMode == AutoMode.passive || _autoMode == AutoMode.hybrid);

  /// Builds one sweep's scope runner, or null when scope discovery is not
  /// active. Handed to PingService as its factory.
  ScopeRunner? _buildScopeRunner(
      {required DateTime hardStop, required ScopeCancelToken cancel}) {
    final connection = _meshCoreConnection;
    return _scopeLifecycle.buildRunner(
      gate: _scopeGateInputs,
      connection: connection,
      deviceKey: _devicePublicKey ?? _apiService.sessionId,
      create: (deviceKey, pendingRestores, knownNonContacts) => ScopeRunner(
        radio: MeshCoreScopeRadio(connection!),
        permit: _radioPermit(RadioAction.direct),
        cancel: cancel,
        hardStop: hardStop,
        refreshDays: () => scopeRefreshDays,
        deviceKey: () => _devicePublicKey ?? _apiService.sessionId ?? deviceKey,
        sessionId: () => _apiService.sessionId,
        queueGeneration: () => _apiQueueService.generation,
        serverInfo: _scopeServerInfoFor,
        cache: _scopeQueryCache,
        budget: _scopeHourlyBudget,
        enqueue: (answer, ctx) => _apiQueueService.enqueueScopes(
          publicKeyHex: answer.keyHex,
          scopes: answer.scopes,
          lat: answer.lat,
          lon: answer.lon,
          timestamp: answer.timestampSec,
          expectedGeneration: ctx.queueGeneration,
          radioFreq: liveRadioConfig,
        ),
        onCacheStamped: () => unawaited(_scopeCacheWriter.schedule()),
        nowSec: () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
        currentPosition: () {
          final p = _currentPosition;
          return p == null ? null : (lat: p.latitude, lon: p.longitude);
        },
        stillWanted: _scopeStillWanted,
        onActiveChanged: _scopeLifecycle.setRequestActive,
        onLogged: _addScopeLogEntry,
        onMarker: ServerConfig.isAlpha ? _addScopeMarker : null,
        pendingRestores: pendingRestores,
        knownNonContacts: knownNonContacts,
        cannotAskNonContacts: () => connection.scopeCannotAskNonContacts,
      ),
    );
  }

  /// Mode on, gate active, not airborne, not mid mode switch, zone transfer
  /// or reconnect.
  bool _scopeStillWanted() {
    final ping = _pingService;
    return ping != null &&
        !listeningOnly &&
        isConnected &&
        ping.autoPingEnabled &&
        (ping.isPassiveMode || ping.isHybridMode) &&
        scopeDiscoveryActive &&
        !_gpsService.isAirborne &&
        !_scopeLifecycle.modeSwitching &&
        !_isZoneTransferInProgress &&
        !_isAutoReconnecting;
  }

  ({bool onList, int? checkedAt}) _scopeServerInfoFor(String keyHex) {
    if (!identical(_scopeServerInfoSource, _repeaters)) {
      _scopeServerInfo = scopeServerInfoMap(_repeaters);
      _scopeServerInfoSource = _repeaters;
    }
    return scopeServerInfoFor(_scopeServerInfo, keyHex);
  }

  Future<void> _loadScopeDiscoveryState() async {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    Map<String, dynamic>? cacheJson;
    Map<String, dynamic>? budgetJson;
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box != null) {
      try {
        cacheJson = decodeScopeJsonMap(box.get(_scopeQueryCacheKey));
        budgetJson = decodeScopeJsonMap(box.get(_scopeHourBudgetKey));
      } catch (e) {
        debugError('[SCOPES] Failed to load scope state: $e');
      }
    }
    _scopeQueryCache = ScopeQueryCache.fromJson(cacheJson)
      ..prune(nowSec: nowSec, refreshDays: scopeRefreshDays);
    _scopeHourlyBudget = ScopeHourlyBudget.fromJson(budgetJson,
        save: _saveScopeHourBudget, nowSec: nowSec);
  }

  /// The budget's writer. Throws on failure, so the reservation reads as
  /// not saved and its answer is dropped.
  Future<void> _saveScopeHourBudget(Map<String, dynamic> json) async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) throw StateError('preferences box unavailable');
    await box.put(_scopeHourBudgetKey, jsonEncode(json));
    await box.flush();
  }

  Future<void> _saveScopeQueryCache() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) throw StateError('preferences box unavailable');
    await box.put(_scopeQueryCacheKey, jsonEncode(_scopeQueryCache.toJson()));
    await box.flush();
  }

  /// Drop a list as soon as its context (the region, or its group) or preset
  /// ceases to be valid. Same-context failures leave the existing list
  /// untouched.
  void _invalidateRepeatersForContext() {
    final retained =
        _repeaterListState.forContext(_repeaterContextKey, radioFilterKey);
    if (identical(retained, _repeaterListState)) return;
    _repeaterListState = retained;
    _repeaterConflictHexIds = const {};
    _siriRepeaterCatalogRevision++;
    _notifyMapNow();
  }

  /// Fetch repeaters when a zone is discovered, including before connection.
  ///
  /// The fetch goes to the member's site ([iata], which already answers for
  /// the whole group); the list is keyed on [_repeaterContextKey], so a move
  /// between members of one group finds the list already loaded.
  Future<void> _fetchRepeatersForZone(String iata) async {
    if (_isDisposed || zoneCode != iata) return;
    final key = _repeaterContextKey;
    if (key == null) return;
    _invalidateRepeatersForContext();
    if (_repeatersLoaded && _repeatersLoadedForIata == key) return;
    final preset = radioFilterKey;
    final request = (key, preset);
    if (!_repeaterLoadsInFlight.add(request)) return;

    debugLog('[MAP] Fetching repeaters for zone: $iata');
    try {
      final fetchedRepeaters = await _apiService.fetchRepeaters(iata);
      if (_isDisposed) return;
      final refreshed = _repeaterListState.afterFetch(
        fetched: fetchedRepeaters,
        requestedZone: key,
        requestedPreset: preset,
        currentZone: _repeaterContextKey,
        currentPreset: radioFilterKey,
        now: DateTime.now(),
      );
      if (!identical(refreshed, _repeaterListState)) {
        _repeaterListState = refreshed;
        _repeaterConflictHexIds = rcConflictHexIds(_repeaters);
        _siriRepeaterCatalogRevision++;
        debugLog('[MAP] Loaded ${_repeaters.length} repeaters for zone $iata');
        _notifyMapNow();
      } else if (fetchedRepeaters.isEmpty) {
        debugWarn('[MAP] No repeaters returned for zone $iata; '
            'will retry on next zone check');
      }
    } catch (e) {
      debugError('[MAP] Failed to fetch repeaters: $e');
    } finally {
      _repeaterLoadsInFlight.remove(request);
    }
  }

  /// Fetch regional boundary polygons for the current zone.
  /// Called after every successful zone check; [BorderLoader] decides
  /// whether `/border` is actually asked (once per context and
  /// `border_hash`, never two at a time, backing off after a failure). The
  /// context is the zone or its group (see [_repeaterContextKey]); `/border`
  /// already returns every member of a group, so a move between members
  /// keeps the polygons.
  ///
  /// `/border` is sent [fix], the fix `/status` placed the phone with
  /// (default [_lastZoneCheckPosition]), never the live one, which may have
  /// moved on; an answer that does not fit the zone is discarded anyway.
  Future<void> _fetchBorderPolygons(String iata, {Position? fix}) async {
    final key = _repeaterContextKey;
    final position = fix ?? _lastZoneCheckPosition ?? _currentPosition;
    final zone = zoneCode;
    if (key == null || position == null || zone == null) return;
    final members = zoneGroup?.members;
    final hash = _currentZone?['border_hash'];

    var asked = false;
    final result = await _borderLoader.ensure(
      // Per server: one server's saved borders are never shown for another.
      contextKey: ServerConfig.scoped(key),
      borderHash: hash is String && hash.isNotEmpty ? hash : null,
      onStale: _regionBorders.clear,
      accept: (polygons) =>
          bordersFitZone(polygons, zoneCode: zone, groupMembers: members),
      fetch: () {
        asked = true;
        return _apiService.fetchBorderPolygons(
          lat: position.latitude,
          lon: position.longitude,
          appVersion: _appVersion,
        );
      },
    );
    if (_isDisposed) return;
    if (_repeaterContextKey != key) {
      if (result == null && !asked) return;
      // The zone moved on while this ran. Whatever is shown belongs to the
      // old context, so clear it and load the new one now rather than on
      // the next zone tick.
      _borderLoader.forget();
      _regionBorders.clear();
      final next = zoneCode;
      if (next != null && _inZone == true) {
        unawaited(_fetchBorderPolygons(next));
      }
      return;
    }
    if (result == null) return;
    _regionBorders.replace(result);
    debugLog('[BORDER] Loaded ${result.length} polygon(s) for $iata');
  }

  // ============================================
  // Debug File Logging (Mobile Only)
  // ============================================

  /// Reconcile debug file logging with the persisted user preference.
  /// Enabled by default on all builds. `main.dart` already read the
  /// preference and opened (or did not open) the file, so in the normal case
  /// nothing changes here; the two branches only matter when the two reads
  /// disagreed (a transient Hive timeout in main). The flag mirrors what the
  /// logger is really doing, never the preference alone, so the switch can
  /// not read OFF while a file keeps growing.
  Future<void> _initDebugLogs() async {
    if (kIsWeb) return; // File logging not available on web

    try {
      final box = await _openBoxSafely(_preferencesBoxName);
      final wanted =
          DebugFileLogger.wantsFileLogging(box?.get('debug_logs_enabled'));
      if (wanted && !DebugFileLogger.isEnabled) {
        await DebugFileLogger.enable();
      } else if (!wanted && DebugFileLogger.isEnabled) {
        debugLog('[INIT] File logging stopped: preference is off');
        await DebugFileLogger.disable();
      }
    } catch (e) {
      debugError('[INIT] Failed to init debug logs: $e');
    }
    _debugLogsEnabled = DebugFileLogger.isEnabled;
    DebugLogger.setEnabled(_debugLogsEnabled);
    if (_debugLogsEnabled) {
      debugLog('[INIT] Debug logging enabled (${AppConstants.appVersion})');
    }
    final stubs = await DebugFileLogger.deleteStartupStubs();
    if (stubs > 0) {
      debugLog('[INIT] Deleted $stubs startup stub log file(s)');
    }
    // Files from earlier sessions are listed whether or not logging is on,
    // so they can still be viewed, uploaded and deleted.
    await _refreshDebugLogFiles();
  }

  /// Enable debug file logging
  ///
  /// Creates a new log file and starts writing debug output to it.
  /// Also enables console debug logging via DebugLogger.
  Future<void> enableDebugLogs() async {
    if (_debugLogsEnabled) return;

    debugLog('[DEBUG] Enabling debug file logging');
    try {
      await DebugFileLogger.enable();
      _debugLogsEnabled = true;
      DebugLogger.setEnabled(true);
      await _refreshDebugLogFiles();
      // Persist user preference
      final box = await _openBoxSafely(_preferencesBoxName);
      await box?.put('debug_logs_enabled', true);
      notifyListeners();
      debugLog('[DEBUG] Debug file logging enabled');
    } catch (e) {
      debugError('[DEBUG] Failed to enable debug file logging: $e');
    }
  }

  /// Disable debug file logging
  ///
  /// Closes the current log file but does NOT delete it.
  /// Disables console debug logging via DebugLogger.
  Future<void> disableDebugLogs() async {
    if (!_debugLogsEnabled) return;

    debugLog('[DEBUG] Disabling debug file logging');
    try {
      await DebugFileLogger.disable();
      _debugLogsEnabled = false;
      DebugLogger.setEnabled(false);
      // Persist user preference
      final box = await _openBoxSafely(_preferencesBoxName);
      await box?.put('debug_logs_enabled', false);
      notifyListeners();
    } catch (e) {
      debugError('[DEBUG] Failed to disable debug file logging: $e');
    }
  }

  /// Refresh the list of debug log files
  ///
  /// Called after enabling logging or deleting files to update the UI.
  Future<void> _refreshDebugLogFiles() async {
    try {
      _debugLogFiles = await DebugFileLogger.listLogFiles(includeLegacy: true);
      notifyListeners();
    } catch (e) {
      debugError('[DEBUG] Failed to refresh debug log files: $e');
    }
  }

  /// List the debug log files without touching the live log.
  ///
  /// The upload sheet and the feedback dialog list from this; the one
  /// rotation an upload needs happens at submit, in
  /// [prepareDebugLogsForUpload], never on opening a sheet.
  Future<List<File>> listDebugLogFiles() async {
    await _refreshDebugLogFiles();
    return _debugLogFiles.where(DebugFileLogger.ownsFile).toList();
  }

  /// Prepare debug logs for upload by rotating the current log file
  ///
  /// This ensures the files being uploaded are complete and not actively being written to.
  /// Returns the list of files that are safe to upload (excludes the new current log).
  Future<List<File>> prepareDebugLogsForUpload() async {
    try {
      // Rotate the current log file if logging is enabled
      if (_debugLogsEnabled) {
        debugLog('[DEBUG] Rotating log file for upload...');
        await DebugFileLogger.rotateLogFile();
      }

      // Get uploadable files (excludes current log file)
      final files = await DebugFileLogger.listUploadableLogFiles();
      debugLog('[DEBUG] Found ${files.length} log files available for upload');

      // Also refresh the main list
      _debugLogFiles = await DebugFileLogger.listLogFiles(includeLegacy: true);
      notifyListeners();

      return files;
    } catch (e) {
      debugError('[DEBUG] Failed to prepare debug logs for upload: $e');
      return const [];
    }
  }

  /// Preserve the saved choice when starting a fresh log after deletion.
  Future<bool> deleteAllDebugLogs() async {
    final restart = DebugFileLogger.isEnabled;
    var deleted = false;
    try {
      await DebugFileLogger.deleteAll();
      deleted = true;
    } catch (e) {
      debugError('[DEBUG] Failed to delete all debug logs: $e');
    }
    if (restart) {
      try {
        await DebugFileLogger.enable();
      } catch (e) {
        debugError('[DEBUG] Could not restart logging: $e');
      }
    }
    _debugLogsEnabled = DebugFileLogger.isEnabled;
    DebugLogger.setEnabled(_debugLogsEnabled);
    await _refreshDebugLogFiles();
    return deleted;
  }

  /// Share a debug log file
  ///
  /// Uses the native share sheet to allow users to share logs via email, messaging, etc.
  /// [sharePositionOrigin] is the tapped button's global rect, which iPad needs
  /// (see [shareOfflineSession]).
  Future<void> shareDebugLog(File file, {Rect? sharePositionOrigin}) async {
    try {
      final result = await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path)],
          subject: 'MeshMapper Debug Log',
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
      debugLog('[DEBUG] Shared log: ${file.path}, status: ${result.status}');
    } catch (e) {
      debugError('[DEBUG] Failed to share log: $e');
    }
  }

  /// Export an offline session to a file and open the native share sheet (Save
  /// to Files, Drive, email, …) — the mobile equivalent of the web JSON
  /// download. Mirrors [shareDebugLog]; writes the same pretty JSON the web
  /// path produces. Throws on failure so the caller can surface an error.
  ///
  /// [sharePositionOrigin] is the global rect of the tapped button. iPad
  /// anchors the share popover there, and share_plus refuses to open the
  /// sheet on iPad without one.
  Future<void> shareOfflineSession(String filename,
      {Rect? sharePositionOrigin}) async {
    final data = _offlineSessionService.getSessionData(filename);
    if (data == null) {
      throw Exception('Session "$filename" not found');
    }
    final jsonString = offlineSessionJson(data);
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/$filename');
    await file.writeAsString(jsonString);
    final result = await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path)],
        subject: 'MeshMapper Offline Session',
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
    debugLog('[OFFLINE] Shared session: $filename, status: ${result.status}');
  }

  bool _isExportingOfflineSessions = false;

  /// True while Export all is writing its files or its share sheet is open.
  bool get isExportingOfflineSessions => _isExportingOfflineSessions;

  /// Export every stored offline session in one share sheet (#560): one file
  /// per session, the same name and JSON as [shareOfflineSession].
  ///
  /// Only reads the sessions. Nothing is deleted or marked uploaded, whatever
  /// the share sheet's outcome. A dismissed sheet is not an error. Throws on
  /// failure so the caller can surface it; does nothing when there are no
  /// sessions or an export is already running.
  /// [sharePositionOrigin] is the tapped button's global rect (iPad anchor).
  Future<void> shareAllOfflineSessions({Rect? sharePositionOrigin}) async {
    if (_isExportingOfflineSessions) return;
    // Snapshot: an auto-save during the export must not change what is sent.
    final sessions = List<OfflineSession>.of(_offlineSessionService.sessions);
    if (sessions.isEmpty) return;
    _isExportingOfflineSessions = true;
    notifyListeners();
    try {
      debugLog('[OFFLINE] Exporting all ${sessions.length} sessions');
      // Its own folder, emptied first: the last export's copies are gone by
      // now, and a single session share in the temp root is not overwritten.
      // Not deleted after the share, which can return before the receiving
      // app has read the files.
      final temp = await getTemporaryDirectory();
      final dir = Directory('${temp.path}/offline_export');
      if (await dir.exists()) await dir.delete(recursive: true);
      await dir.create(recursive: true);
      final files = await writeOfflineSessionExports(sessions, dir);
      final result = await SharePlus.instance.share(
        ShareParams(
          files: files.map((f) => XFile(f.path)).toList(),
          subject: 'MeshMapper Offline Sessions',
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
      debugLog(
          '[OFFLINE] Shared all ${files.length} sessions, status: ${result.status}');
    } catch (e) {
      debugError('[OFFLINE] Failed to export all sessions: $e');
      rethrow;
    } finally {
      _isExportingOfflineSessions = false;
      notifyListeners();
    }
  }

  /// View a debug log file in-app
  ///
  /// Reads the file contents and stores them for display in a dialog.
  Future<void> viewDebugLog(File file) async {
    try {
      debugLog('[DEBUG] Viewing log: ${file.path}');
      _viewingLogContent = await file.readAsString();
      notifyListeners();
    } catch (e) {
      debugError('[DEBUG] Failed to read log file: $e');
    }
  }

  /// Close the log viewer
  ///
  /// Clears the viewed log content from memory.
  void closeLogViewer() {
    _viewingLogContent = null;
    notifyListeners();
  }

  // ============================================
  // GPS Simulator (Debug/Testing)
  // ============================================

  /// Simulator state tracking
  double _gpsSimulatorSpeed = 50.0;
  double _gpsSimulatorAltitude = 100.0;
  SimulatorPattern _gpsSimulatorPattern = SimulatorPattern.randomWalk;

  /// Check if GPS simulator is enabled
  bool get isGpsSimulatorEnabled => _gpsService.isSimulatorEnabled;

  /// Get current simulator speed
  double get gpsSimulatorSpeed => _gpsSimulatorSpeed;

  /// Get current simulator altitude (meters)
  double get gpsSimulatorAltitude => _gpsSimulatorAltitude;

  /// Get current simulator pattern
  SimulatorPattern get gpsSimulatorPattern => _gpsSimulatorPattern;

  /// Enable GPS simulator for testing
  void enableGpsSimulator() {
    debugLog('[APP] Enabling GPS simulator');
    _gpsService.enableSimulator(
      speed: _gpsSimulatorSpeed,
      altitude: _gpsSimulatorAltitude,
      pattern: _gpsSimulatorPattern,
    );
    notifyListeners();
  }

  /// Disable GPS simulator and return to real GPS
  void disableGpsSimulator() {
    debugLog('[APP] Disabling GPS simulator');
    _gpsService.disableSimulator();
    notifyListeners();
  }

  /// Set GPS simulator speed
  void setGpsSimulatorSpeed(double speed) {
    _gpsSimulatorSpeed = speed;
    if (_gpsService.isSimulatorEnabled) {
      _gpsService.configureSimulator(speed: speed);
    }
    notifyListeners();
  }

  /// Set GPS simulator altitude (meters); lets the airborne block be
  /// exercised on a desk.
  void setGpsSimulatorAltitude(double altitude) {
    _gpsSimulatorAltitude = altitude;
    if (_gpsService.isSimulatorEnabled) {
      _gpsService.configureSimulator(altitude: altitude);
    }
    notifyListeners();
  }

  /// Set GPS simulator pattern
  void setGpsSimulatorPattern(SimulatorPattern pattern) {
    _gpsSimulatorPattern = pattern;
    if (_gpsService.isSimulatorEnabled) {
      _gpsService.configureSimulator(pattern: pattern);
    }
    notifyListeners();
  }

  /// Reset GPS simulator position to Ottawa
  void resetGpsSimulator() {
    _gpsService.simulator.reset();
    notifyListeners();
  }

  /// Check if a route is loaded
  bool get hasSimulatorRoute => _gpsService.simulator.hasRoute;

  /// Get loaded route name
  String? get simulatorRouteName => _gpsService.simulator.routeName;

  /// Get loaded route point count
  int get simulatorRoutePointCount => _gpsService.simulator.routePointCount;

  /// Load a route file (KML or GPX)
  bool loadSimulatorRoute(String content, {String? filename}) {
    final success =
        _gpsService.simulator.loadRoute(content, filename: filename);
    if (success) {
      _gpsSimulatorPattern = SimulatorPattern.route;
      // If simulator is running, it will automatically use the new route
    }
    notifyListeners();
    return success;
  }

  /// Clear loaded route
  void clearSimulatorRoute() {
    _gpsService.simulator.clearRoute();
    if (_gpsSimulatorPattern == SimulatorPattern.route) {
      _gpsSimulatorPattern = SimulatorPattern.randomWalk;
    }
    notifyListeners();
  }

  // ============================================
  // Background Location Permission (iOS)
  // ============================================

  /// Check if "Always" location permission is granted
  Future<bool> hasAlwaysLocationPermission() async {
    return await _gpsService.hasAlwaysPermission();
  }

  /// Request "Always" location permission for background mode
  Future<bool> requestAlwaysLocationPermission() async {
    return await _gpsService.requestAlwaysPermission();
  }

  // ============================================
  // Remembered Device (Mobile Only)
  // ============================================

  static const String _rememberedDeviceBoxName = 'remembered_device';
  static const String _preferencesBoxName = 'user_preferences';
  static const String _onboardingGuideVersionKey =
      'onboarding_guide_version_seen';

  /// Set when the pre-share 6-hex CARpeater prefix was wiped at load. Cleared
  /// when the user sets a full key or says they have no CARpeater. Persisted
  /// under [_carpeaterReentryKey] so the prompt survives a restart.
  static const String _carpeaterReentryKey = 'carpeater_reentry_pending';
  bool _carpeaterReentryPending = false;

  /// True while the user still owes a full CARpeater key after the update.
  bool get carpeaterReentryPending => _carpeaterReentryPending;

  /// The user set a key, or said they have no CARpeater. Forget the prompt.
  Future<void> dismissCarpeaterReentry() async {
    if (!_carpeaterReentryPending) return;
    _carpeaterReentryPending = false;
    debugLog('[APP] CARpeater re-entry prompt dismissed');
    notifyListeners();
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      await box.put(_carpeaterReentryKey, false);
    } catch (e) {
      debugError('[APP] Failed to persist CARpeater re-entry flag: $e');
    }
  }

  /// Set at the end of a fresh connect while the re-entry flag is pending;
  /// MainScaffold shows the dialog once and acknowledges it. Never set on an
  /// auto-reconnect: a BLE flap mid-drive must not pop a dialog.
  bool _carpeaterReentryPromptDue = false;
  bool get carpeaterReentryPromptDue => _carpeaterReentryPromptDue;

  /// Runs the Precise Location check at Connect.
  final PreciseLocationGate _preciseLocationGate = PreciseLocationGate();

  /// Location is granted but only approximate, as last read while a zone
  /// check was held for a coarse fix. The zone check screen then says
  /// Precise Location is off instead of blaming the GPS signal.
  bool _locationAccuracyReduced = false;
  bool get locationAccuracyReduced => _locationAccuracyReduced;

  Future<void> _refreshLocationAccuracyReduced() async {
    final reduced = await _preciseLocationGate.isApproximateOnly(
      platform: PreciseLocationGate.currentPlatform,
      simulatorEnabled: _gpsService.isSimulatorEnabled,
    );
    if (_isDisposed || reduced == _locationAccuracyReduced) return;
    _locationAccuracyReduced = reduced;
    debugLog('[GPS] Location accuracy is '
        '${reduced ? 'approximate only' : 'no longer approximate'}');
    notifyListeners();
  }

  /// Back from the settings with Precise Location turned on: restart a
  /// running stream so its fixes come in precise, as the connect check does.
  Future<void> _recheckLocationAccuracyAfterResume() async {
    if (!_locationAccuracyReduced) return;
    await _refreshLocationAccuracyReduced();
    if (_isDisposed || _locationAccuracyReduced) return;
    if (_gpsService.isWatching) {
      await restartGpsAfterPermission(keepTracking: true);
    }
  }

  bool _preciseLocationCheckInFlight = false;

  /// Set when the last connect tap was refused for approximate location.
  /// Read by the Siri connect answer; reset at the next check.
  bool _connectRefusedForPreciseLocation = false;
  bool _preciseLocationPromptDue = false;

  /// True when a connect was refused (or an auto-reconnect ended) for
  /// approximate location. MainScaffold shows "Precise Location needed".
  bool get preciseLocationPromptDue => _preciseLocationPromptDue;

  void acknowledgePreciseLocationPrompt() {
    _preciseLocationPromptDue = false;
  }

  /// Android: shows the location disclosure and re-requests fine location,
  /// which Android 12+ answers with its "precise" upgrade dialog when only
  /// approximate is granted. Registered by MainScaffold, which owns the
  /// disclosure; null while no screen can show it. Returns true when the
  /// system request was made.
  Future<bool> Function()? preciseLocationUpgradeRequester;

  void acknowledgeCarpeaterReentryPrompt() {
    _carpeaterReentryPromptDue = false;
  }

  /// Open Hive box with timeout and automatic recovery from corruption
  Future<Box<dynamic>?> _openBoxSafely(String boxName) async {
    const timeout = Duration(seconds: 5);
    final preservePreferences = boxName == _preferencesBoxName;

    debugLog('[HIVE] Opening box "$boxName"...');

    try {
      final box =
          await Hive.openBox(boxName, crashRecovery: !preservePreferences)
              .timeout(timeout);
      debugLog('[HIVE] Box "$boxName" opened successfully');
      return box;
    } on TimeoutException {
      if (preservePreferences) {
        debugWarn('[HIVE] Preferences storage timed out');
        return null;
      }
      debugError('[HIVE] Box "$boxName" timed out - attempting recovery');
      return _attemptHiveRecovery(boxName, timeout);
    } catch (e) {
      if (preservePreferences) {
        debugWarn('[HIVE] Preferences storage unavailable (${e.runtimeType})');
        return null;
      }
      debugError('[HIVE] Box "$boxName" failed: $e - attempting recovery');
      return _attemptHiveRecovery(boxName, timeout);
    }
  }

  /// Attempt to recover from Hive corruption
  Future<Box<dynamic>?> _attemptHiveRecovery(
      String boxName, Duration timeout) async {
    try {
      debugLog('[HIVE] Deleting corrupted box "$boxName"...');
      await Hive.deleteBoxFromDisk(boxName);
      debugLog('[HIVE] Retrying open...');

      // Notify user that cleanup happened
      logError('Storage for "$boxName" was corrupted and has been reset');

      final box = await Hive.openBox(boxName).timeout(timeout);
      debugLog('[HIVE] Box "$boxName" opened after recovery');
      return box;
    } catch (e) {
      debugError('[HIVE] Recovery failed for "$boxName": $e');
      logError(
          'Storage for "$boxName" unavailable - some settings may not persist');
      return null;
    }
  }

  /// Load remembered device from Hive storage
  Future<void> _loadRememberedDevice() async {
    try {
      // Skip on web - Web Bluetooth requires user interaction for each connection
      if (kIsWeb) return;

      final box = await _openBoxSafely(_rememberedDeviceBoxName);
      if (box == null) return;

      final json = box.get('device');
      if (json != null) {
        _rememberedDevice =
            RememberedDevice.fromJson(Map<String, dynamic>.from(json));
        _selectedTransport = _rememberedDevice!.transportType;
        debugLog(
            '[APP] Loaded remembered device: ${_rememberedDevice!.name} (${_rememberedDevice!.transportType.name})');
        notifyListeners();
      }
    } catch (e) {
      debugLog('[APP] Failed to load remembered device: $e');
    } finally {
      if (!_rememberedDeviceReady.isCompleted) {
        _rememberedDeviceReady.complete();
      }
    }
  }

  /// Save device for quick reconnection
  Future<void> _saveRememberedDevice(
    DiscoveredDevice device, {
    TransportType transportType = TransportType.ble,
    String? tcpHost,
    int? tcpPort,
    String? serialPortPath,
  }) async {
    if (kIsWeb) return;

    final box = await _openBoxSafely(_rememberedDeviceBoxName);
    if (box == null) return;

    try {
      final remembered = RememberedDevice(
        id: device.id,
        name: device.name,
        lastConnected: DateTime.now(),
        transportType: transportType,
        tcpHost: tcpHost,
        tcpPort: tcpPort,
        serialPortPath: serialPortPath,
      );

      await box.put('device', remembered.toJson());

      _rememberedDevice = remembered;
      debugLog(
          '[APP] Saved remembered device: ${device.name} (${transportType.name})');
      notifyListeners();
    } catch (e) {
      debugLog('[APP] Failed to save remembered device: $e');
    }
  }

  /// Reconnect to remembered device without scanning.
  /// Routes to the correct transport based on the remembered device's type.
  Future<void> reconnectToRememberedDevice() async {
    if (_rememberedDevice == null) return;
    if (kIsWeb) return;

    switch (_rememberedDevice!.transportType) {
      case TransportType.ble:
        final device = DiscoveredDevice(
          id: _rememberedDevice!.id,
          name: _rememberedDevice!.name,
        );
        _bluetoothService.cacheDeviceInfo(device);
        await connectToDevice(device);
        break;
      case TransportType.tcp:
        final host = _rememberedDevice!.tcpHost;
        final port = _rememberedDevice!.tcpPort;
        if (host != null && port != null) {
          await connectViaTcp(host, port);
        } else {
          debugError('[APP] Cannot reconnect via TCP: missing host/port');
        }
        break;
      case TransportType.usbSerial:
        debugLog('[APP] USB Serial reconnect requires user to select device');
        break;
    }
  }

  /// Clear remembered device
  Future<void> clearRememberedDevice() async {
    if (kIsWeb) return;

    final box = await _openBoxSafely(_rememberedDeviceBoxName);
    if (box == null) return;

    try {
      await box.delete('device');
      _rememberedDevice = null;
      debugLog('[APP] Cleared remembered device');
      notifyListeners();
    } catch (e) {
      debugLog('[APP] Failed to clear remembered device: $e');
    }
  }

  // ============================================
  // User Preferences Persistence
  // ============================================

  /// Load user preferences from Hive storage
  Future<void> _loadPreferences() async {
    _preferencesWritable = false;
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) {
      _onboardingGuideProgress = OnboardingGuideProgress.fromStored(null);
      _preferencesLoaded = true;
      notifyListeners();
      return;
    }

    try {
      _lockedDeveloperMode = box.get(ServerSettingsStore.lockedModeKey) == true;
      final json = box.get('preferences');
      if (json != null && json is! Map) {
        throw const FormatException('Invalid saved preferences');
      }
      _onboardingGuideProgress = OnboardingGuideProgress.fromStored(
          box.get(_onboardingGuideVersionKey));
      _driveNoticeDue = ServerConfig.isAlpha && json is Map &&
          !_onboardingGuideProgress.isDue && box.get(_driveNoticeKey) != true;
      _mapViewState = MapViewState.fromStored(box.get(_mapViewStateKey));
      debugLog('[MAP] Loaded map view: $_mapViewState');
      if (json is Map) {
        // The pre-share 6-hex prefix is wiped, not migrated: the filter needs
        // the full key now, and the user is asked for it after the next
        // connect (MainScaffold shows the prompt).
        final stripped = UserPreferences.stripLegacyCarpeater({
          for (final entry in json.entries)
            if (entry.key is String) entry.key as String: entry.value,
        });
        _preferences = UserPreferences.fromJson(stripped.json);
        _preferencesWritable = true;
        if (stripped.wiped) {
          debugLog(
              '[APP] Legacy CARpeater prefix wiped; the filter needs the full key now');
          _carpeaterReentryPending = true;
          await box.put(_carpeaterReentryKey, true);
          await box.put('preferences', _preferences.toJson());
        } else {
          _carpeaterReentryPending = box.get(_carpeaterReentryKey) == true;
        }
        debugLog(
            '[APP] Loaded preferences: interval=${_preferences.autoPingInterval}s, '
            'ignoreCarpeater=${_preferences.ignoreCarpeater}, '
            'carpeaterKey=${_pkPrefix(_preferences.carpeaterPublicKey)}');

        // Apply saved min ping distance to GpsService and PingService
        _gpsService
            .setMinPingDistance(_preferences.minPingDistanceMeters.toDouble());
        PingService.currentMinDistance = _preferences.minPingDistanceMeters;

        // Apply saved color vision type
        PingColors.setColorVisionType(
          ColorVisionType.values.firstWhere(
            (e) => e.name == _preferences.colorVisionType,
            orElse: () => ColorVisionType.none,
          ),
        );
      } else {
        _preferencesWritable = true;
      }
    } catch (e) {
      if (!_onboardingGuideProgress.isLoaded) {
        _onboardingGuideProgress = OnboardingGuideProgress.fromStored(null);
      }
      debugWarn('[APP] Failed to load preferences (${e.runtimeType})');
    }
    _preferencesLoaded = true;
    // A map revision bump, not a plain notify: the map sits behind the
    // mapRevision Selector and applies its saved toggles and the remembered
    // map view on its next build.
    _notifyMapNow();
  }

  // ============================================
  // Map view (zoom, folded panels) persistence
  // ============================================

  static const String _mapViewStateKey = 'map_view_state';
  MapViewState _mapViewState = const MapViewState();

  /// Writes wait until the map has been still for this long, so a pinch (and
  /// the auto-follow camera's idles) ends in one write.
  final Debouncer _mapViewStateSaver =
      Debouncer(const Duration(milliseconds: 1500));

  /// Fold or unfold the control panel (both orientations).
  void setMapControlsMinimized(bool value) =>
      _updateMapViewState(_mapViewState.copyWith(controlsMinimized: value));

  /// Landscape: show or close the control panel.
  void setMapControlPanelShown(bool value) =>
      _updateMapViewState(_mapViewState.copyWith(controlPanelShown: value));

  /// Landscape: open or close the map's control column.
  void setLandscapeMapControlsExpanded(bool value) => _updateMapViewState(
      _mapViewState.copyWith(landscapeMapControlsExpanded: value));

  /// Portrait: open or close the map's control column. No notify: only the
  /// map reads it, and it rebuilds itself on the tap.
  void setMapControlsColumnExpanded(bool value) =>
      _updateMapViewState(_mapViewState.copyWith(mapControlsExpanded: value),
          notify: false);

  /// Remember the zoom the camera settled at. Called by the map on camera
  /// idle outside transient views; repeats at the same zoom are dropped.
  void rememberMapZoom(double zoom) {
    if (!MapViewState.zoomWorthSaving(_mapViewState.zoom, zoom)) return;
    final clamped = MapViewState.clampZoom(zoom);
    if (clamped == null) return;
    _updateMapViewState(_mapViewState.copyWith(zoom: clamped), notify: false);
  }

  void _updateMapViewState(MapViewState next, {bool notify = true}) {
    if (next == _mapViewState) return;
    _mapViewState = next;
    if (notify) notifyListeners();
    // Before the stored value has been read, a write would replace it with
    // the defaults; the change still applies in memory.
    if (!_preferencesLoaded) return;
    _mapViewStateSaver.schedule(() => unawaited(_saveMapViewState()));
  }

  Future<void> _saveMapViewState() async {
    if (_isDisposed) return;
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      await box.put(_mapViewStateKey, _mapViewState.toStorage());
      debugLog('[MAP] Saved map view: $_mapViewState');
    } catch (e) {
      debugError('[MAP] Failed to save map view: $e');
    }
  }

  static const _driveNoticeKey = 'wardriving16Explained';
  bool _driveNoticeDue = false;
  bool get driveNoticeDue => _driveNoticeDue;

  Future<void> dismissDriveNotice() async {
    _driveNoticeDue = false;
    try {
      final box = await _openBoxSafely(_preferencesBoxName);
      await box?.put(_driveNoticeKey, true);
    } catch (e) {
      debugError('[APP] Failed to save wardriving notice: $e');
    }
  }

  Future<bool> completeOnboardingGuide() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return false;
    try {
      await box.put(
        _onboardingGuideVersionKey,
        OnboardingGuideProgress.currentVersion,
      );
      _onboardingGuideProgress = _onboardingGuideProgress.completed();
      if (ServerConfig.isAlpha) await dismissDriveNotice();
      debugLog('[APP] Onboarding guide completed');
      notifyListeners();
      return true;
    } catch (e) {
      debugError('[APP] Failed to persist onboarding guide completion: $e');
      return false;
    }
  }

  Future<void> _loadRegionalCarpeaters() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box != null) {
      try {
        _regionalCarpeaters =
            RegionalCarpeaterFilter.sanitize(box.get(_regionalCarpeatersKey));
        debugLog(
            '[APP] Loaded ${_regionalCarpeaters.length} cached regional CARpeaters');
      } catch (e) {
        debugError('[APP] Failed to load regional CARpeaters: $e');
        _regionalCarpeaters = const [];
      }
    }
    _syncCarpeaterFilter();
  }

  Future<void> _loadRepeaterNicknames() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      _repeaterNicknames =
          RepeaterNicknames.sanitize(box.get(_repeaterNicknamesKey));
      debugLog('[APP] Loaded ${_repeaterNicknames.length} repeater nicknames');
    } catch (e) {
      debugError('[APP] Failed to load repeater nicknames: $e');
      _repeaterNicknames = const {};
    }
  }

  Future<void> _saveRepeaterNicknames() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) {
      debugError('[APP] Repeater nicknames not saved: preferences unavailable');
      return;
    }
    try {
      await box.put(
        _repeaterNicknamesKey,
        RepeaterNicknames.toStorage(_repeaterNicknames),
      );
      await box.flush();
    } catch (e) {
      debugError('[APP] Failed to save repeater nicknames: $e');
    }
  }

  Future<void> _loadLastRadioConfig() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      final v = box.get(_lastRadioConfigKey);
      _lastRadioConfig = v is String && v.isNotEmpty ? v : null;
      if (_lastRadioConfig != null) {
        debugLog('[APP] Last radio config: $_lastRadioConfig');
      }
    } catch (e) {
      debugError('[APP] Failed to load the last radio config: $e');
      _lastRadioConfig = null;
    }
  }

  /// Remember the connected radio's configuration for the reads that run
  /// while disconnected. Called from _postConnectionSetup, once per connect.
  Future<void> _rememberRadioConfig() async {
    final tag = liveRadioConfig;
    if (tag == _lastRadioConfig) return;
    _lastRadioConfig = tag;
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      if (tag == null) {
        await box.delete(_lastRadioConfigKey);
      } else {
        await box.put(_lastRadioConfigKey, tag);
      }
      await box.flush();
      debugLog('[APP] Remembered radio config: ${tag ?? 'none'}');
    } catch (e) {
      debugError('[APP] Failed to remember the radio config: $e');
    }
  }

  /// Every auth answer lands here: replace the cache in full, rebuild the
  /// filter, and surface a cap refusal. A missing field arrives as an empty
  /// list and clears the cache, by design.
  Future<void> _onRegionalCarpeaters(List<String> keys, String? error) async {
    _regionalCarpeaters = List.unmodifiable(keys);
    _syncCarpeaterFilter();
    if (error == 'max_reached') {
      debugLog('[APP] CARpeater not shared: the region is at its cap');
      // Auto-reconnect re-auths on every BLE flap, so a user parked at the cap
      // would get the entry and the toast again on every one. The line above
      // keeps the refusal in the log either way.
      if (!_isAutoReconnecting) {
        const message =
            'You have reported the maximum number of CARpeaters. Contact your regional admin to delete old ones.';
        logError('CARpeater not shared\n$message',
            severity: ErrorSeverity.warning, autoSwitch: false);
        _carpeaterCapNotice = message;
      }
    } else if (error != null) {
      // The app validates before sending, so an `invalid` here is a bug.
      debugError('[APP] Server refused the CARpeater key: $error');
    }
    notifyListeners();
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      await box.put(_regionalCarpeatersKey, _regionalCarpeaters);
      await box.flush();
    } catch (e) {
      debugError('[APP] Failed to cache regional CARpeaters: $e');
    }
  }

  Future<void> _loadWatchPairingPreference() async {
    if (!_watchBridge.isSupportedPlatform) return;

    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;
    try {
      // OR with the in-memory observation because WCSession may report a
      // pairing while startup persistence is still loading. That race must
      // never turn the one-way flag back off.
      final wasPaired = box.get('watch_has_ever_been_paired') == true;
      if (wasPaired && !_hasEverPairedWatch) {
        _hasEverPairedWatch = true;
        _notifyWatchDiagnosticVisibilityChanged();
      }
    } catch (error) {
      debugError('[WATCH] Failed to load pairing history: $error');
    }
  }

  /// Save user preferences to Hive storage
  Future<void> _savePreferences() async {
    if (!_preferencesWritable) return;
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      // A general preferences save must use the committed Developer Mode
      // flag. Disabling it also writes the server selection in the same edit.
      while (_developerModeWrite != null) {
        await _developerModeWrite!.future;
      }
      await box.put('preferences', _preferences.toJson());
      await box.flush();
      debugLog('[APP] Saved preferences');
    } catch (e) {
      debugLog('[APP] Failed to save preferences: $e');
    }
  }

  // ============================================
  // Device Antenna Preferences Persistence
  // ============================================

  /// Load per-device antenna preferences from Hive storage
  Future<void> _loadDeviceAntennaPreferences() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      final raw = box.get('device_antenna_preferences');
      if (raw != null) {
        _deviceAntennaPreferences = Map<String, bool>.from(raw as Map);
        debugLog(
            '[APP] Loaded antenna preferences for ${_deviceAntennaPreferences.length} device(s)');
      }
    } catch (e) {
      debugLog('[APP] Failed to load device antenna preferences: $e');
    }
  }

  /// Save per-device antenna preferences to Hive storage
  Future<void> _saveDeviceAntennaPreferences() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      await box.put('device_antenna_preferences', _deviceAntennaPreferences);
      await box.flush();
    } catch (e) {
      debugLog('[APP] Failed to save device antenna preferences: $e');
    }
  }

  // ============================================
  // Device Power Override Persistence
  // ============================================

  /// Load per-device power overrides from Hive storage
  Future<void> _loadDevicePowerOverrides() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      final raw = box.get('device_power_overrides');
      if (raw != null) {
        _devicePowerOverrides = (raw as Map).map(
          (key, value) =>
              MapEntry(key.toString(), Map<String, dynamic>.from(value as Map)),
        );
        debugLog(
            '[APP] Loaded power overrides for ${_devicePowerOverrides.length} device(s)');
      }
    } catch (e) {
      debugLog('[APP] Failed to load device power overrides: $e');
    }
  }

  /// Save per-device power overrides to Hive storage
  Future<void> _saveDevicePowerOverrides() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      await box.put('device_power_overrides', _devicePowerOverrides);
      await box.flush();
    } catch (e) {
      debugLog('[APP] Failed to save device power overrides: $e');
    }
  }

  // ============================================
  // MyMeshMapper Account Persistence
  // ============================================

  Future<void> _loadPortalAccountState() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      final rawAccount = box.get(ServerConfig.scoped(_portalAccountField));
      if (rawAccount is Map) {
        final cached = PortalAccount.fromCache(rawAccount);
        if (cached != null) {
          _portalAccount = cached;
          _portalAccountService.hydrateAccount(cached);
        }
      }

      final rawCompanions =
          box.get(ServerConfig.scoped(_portalCompanionsField));
      final rawLinked = box.get(ServerConfig.scoped(_portalLinkedPubkeysField));
      if (rawCompanions is List) {
        _portalCompanions = rawCompanions
            .whereType<Map>()
            .map(LinkedPubkey.fromCache)
            .whereType<LinkedPubkey>()
            .toList();
        _portalLinkedPubkeys =
            _portalCompanions.map((entry) => entry.pubkey).toList();
        // The service is the single source of truth for this list, and
        // onAccountChanged mirrors it back WHOLESALE. Seed it too, or the
        // first link/unlink would publish a list built from an empty cache
        // and wipe every radio linked before this launch.
        _portalAccountService.hydrateLinkedCompanions(_portalCompanions);
      } else if (rawLinked is List) {
        // First launch after the update: only the membership list exists.
        // The next `me` fills in labels, names and points.
        _portalLinkedPubkeys =
            rawLinked.map((entry) => entry.toString().toUpperCase()).toList();
        _portalAccountService.hydrateLinkedPubkeys(_portalLinkedPubkeys);
        // Mirror the service's placeholder list so the very first save writes
        // matching keys; an empty portal_companions would win the next load
        // and wipe the membership this branch just restored.
        _portalCompanions = _portalAccountService.linkedPubkeys.toList();
      }

      _portalOverview = PortalOverview.fromCache(
          box.get(ServerConfig.scoped(_portalOverviewField)));
      _portalAccountService.hydrateOverview(_portalOverview);

      final rawDeclined = box.get(ServerConfig.scoped(_portalDeclinedField));
      if (rawDeclined is Map) {
        _portalLinkDeclinedDevices = rawDeclined.map(
          (key, value) => MapEntry(key.toString().toUpperCase(), value == true),
        );
      }

      final rawUnsupported = box.get(_portalSignUnsupportedKey);
      if (rawUnsupported is Map) {
        _portalSignUnsupportedDevices = rawUnsupported.map(
          (key, value) => MapEntry(key.toString().toUpperCase(), value == true),
        );
      }

      debugLog('[ACCOUNT] Loaded state: '
          'account=${_portalAccount?.username ?? 'none'}, '
          'linked=${_portalLinkedPubkeys.length}, '
          'companions=${_portalCompanions.length}, '
          'overview=${_portalOverview == null ? 'none' : 'cached'}, '
          'declined=${_portalLinkDeclinedDevices.length}, '
          'signUnsupported=${_portalSignUnsupportedDevices.length}');
    } catch (e) {
      debugWarn('[ACCOUNT] Failed to load portal account state: $e');
    }
  }

  Future<void> _savePortalAccountState() async {
    final write = _portalCacheWriter.save(
      () => _openBoxSafely(_preferencesBoxName),
      accountFields: {
        _portalAccountField: _portalAccount?.toCache(),
        _portalLinkedPubkeysField: _portalLinkedPubkeys,
        _portalCompanionsField:
            _portalCompanions.map((entry) => entry.toCache()).toList(),
        _portalOverviewField: _portalOverview?.toCache(),
        _portalDeclinedField: _portalLinkDeclinedDevices,
      },
      deviceFields: {_portalSignUnsupportedKey: _portalSignUnsupportedDevices},
    );
    try {
      await write;
    } catch (e) {
      debugWarn(
          '[ACCOUNT] Failed to save portal account state (${e.runtimeType})');
    }
  }

  /// 8-char uppercase prefix — full public keys never reach a log. Duplicated
  /// from `PortalAccountService._pk` on purpose: that one is private and this
  /// is the only redaction the provider is allowed to log a pubkey through.
  String _pkPrefix(String? pubkey) {
    if (pubkey == null || pubkey.isEmpty) return 'none';
    final upper = pubkey.toUpperCase();
    return upper.length <= 8 ? upper : upper.substring(0, 8);
  }

  /// Friendly label sent with `token` and `link` (server caps it at 60).
  String? _portalDeviceLabel() {
    final name = displayDeviceName;
    if (name == null || name.isEmpty) return null;
    return name.length <= 60 ? name : name.substring(0, 60);
  }

  // ============================================
  // MyMeshMapper Account API (UI-facing)
  // ============================================

  /// Open the portal consent page in the system browser.
  Future<bool> beginPortalSignIn() async {
    if (kIsWeb) return false;
    debugLog('[ACCOUNT] Sign-in requested');
    // A retry must not inherit the previous attempt's verdict.
    _portalSignInError = null;
    final attempt = _portalAccountService.beginSignIn();
    notifyListeners();
    return attempt;
  }

  /// Drop the pending sign-in failure once the user has been shown it.
  void clearPortalSignInError() {
    if (_portalSignInError == null) return;
    _portalSignInError = null;
    notifyListeners();
  }

  /// Sign out locally and revoke the token server-side (best effort).
  Future<void> portalSignOut() async {
    debugLog('[ACCOUNT] Sign-out requested');
    await _portalAccountService.logout();
  }

  /// Refresh the identity, linked companions and overview (throttled to
  /// 1/hour unless forced). True when the portal answered and the cache was
  /// replaced; false when the call was throttled, rate limited, or failed.
  Future<bool> refreshPortalAccount({bool force = false}) =>
      _portalAccountService.refreshMe(force: force);

  /// How long the portal has told us to stay off `me`, or null when a refresh
  /// is free to run. The Settings refresh button reads this so a rate-limited
  /// tap says so instead of claiming a refresh that never happened.
  Duration? get portalRefreshBackoff =>
      _portalAccountService.rateLimitBackoff('me');

  /// Clear every persisted decline AND every sign-unsupported verdict, so both
  /// kinds of suppressed radio are offered again.
  ///
  /// The sign-unsupported verdict is sticky by design (a radio without
  /// CMD_SIGN must not be re-asked every connect), but it is a firmware fact,
  /// not a permanent one: a firmware update adds the command. This is the only
  /// user-facing way back, so the in-memory strike counters that feed the
  /// verdict are reset with it — otherwise one more strike would re-latch it.
  Future<void> resetLinkPromptDeclines() async {
    debugLog('[ACCOUNT] Clearing '
        '${_portalLinkDeclinedDevices.length} link decline(s) and '
        '${_portalSignUnsupportedDevices.length} sign-unsupported verdict(s)');
    _portalLinkDeclinedDevices.clear();
    _portalPromptedThisSession.clear();
    _portalSignUnsupportedDevices.clear();
    _portalUnsupportedStrikes.clear();
    _portalBadSignatureStrikes.clear();
    await _savePortalAccountState();
    notifyListeners();
  }

  /// Decide whether to surface the one-tap link prompt for the radio that just
  /// connected. Never throws, never blocks anything, never shows an error.
  Future<void> _maybeOfferDeviceLink() async {
    if (kIsWeb) return;
    final pubkey = _devicePublicKey?.toUpperCase();

    // Time-dependent guards live here so decideLinkFlow() stays pure.
    if (pubkey != null) {
      final retryAfter = _portalLinkRetryAfter[pubkey];
      if (retryAfter != null && DateTime.now().isBefore(retryAfter)) {
        debugLog('[ACCOUNT] Link offer skipped for ${_pkPrefix(pubkey)}: '
            'backing off after a failure');
        return;
      }
      if ((_portalLinkAttempts[pubkey] ?? 0) >= _portalLinkMaxAttempts) {
        debugLog('[ACCOUNT] Link offer skipped for ${_pkPrefix(pubkey)}: '
            'attempt cap reached');
        return;
      }
    }

    final decision = decideLinkFlow(
      loggedIn: isPortalLoggedIn,
      offlineMode: _preferences.offlineMode,
      // _autoPingWasEnabled covers the reconnect path, where auto-ping is
      // restored 500ms after the connection settles.
      autoPingActive: _autoPingEnabled || _autoPingWasEnabled,
      autoReconnecting: _isAutoReconnecting,
      pubkey: pubkey,
      declined: pubkey != null && _portalLinkDeclinedDevices[pubkey] == true,
      linked: pubkey != null && _portalLinkedPubkeys.contains(pubkey),
      signUnsupported:
          pubkey != null && _portalSignUnsupportedDevices[pubkey] == true,
      promptedThisAppSession:
          pubkey != null && _portalPromptedThisSession.contains(pubkey),
    );

    if (decision == LinkFlowDecision.skip) {
      debugLog('[ACCOUNT] Link offer skipped for ${_pkPrefix(pubkey)}');
      return;
    }

    _portalPromptedThisSession.add(pubkey!);
    _portalLinkPromptPubkey = pubkey;
    _portalLinkPromptPending = true;
    debugLog('[ACCOUNT] Offering a device link for ${_pkPrefix(pubkey)}');
    notifyListeners();
  }

  /// The user answered the link prompt.
  Future<PortalLinkOutcome> respondToLinkPrompt(bool accepted) async {
    final pubkey = _portalLinkPromptPubkey;
    _portalLinkPromptPending = false;
    _portalLinkPromptPubkey = null;
    notifyListeners();

    if (pubkey == null) {
      return const PortalLinkOutcome(PortalLinkStatus.skipped);
    }
    if (!accepted) {
      debugLog('[ACCOUNT] Link declined for ${_pkPrefix(pubkey)} — persisting');
      _portalLinkDeclinedDevices[pubkey] = true;
      await _savePortalAccountState();
      notifyListeners();
      return const PortalLinkOutcome(PortalLinkStatus.skipped);
    }
    return _performDeviceLink(pubkey);
  }

  /// "Link now" from Settings. Bypasses the decline list and the backoff cap —
  /// the user asked for this explicitly.
  Future<PortalLinkOutcome> startManualDeviceLink() async {
    final pubkey = _devicePublicKey?.toUpperCase();
    if (kIsWeb || pubkey == null || !isPortalLoggedIn) {
      return const PortalLinkOutcome(PortalLinkStatus.skipped);
    }
    debugLog('[ACCOUNT] Manual link requested for ${_pkPrefix(pubkey)}');

    // The local ladder below is ours to clear; a block the SERVER asked for is
    // not. Knocking on a live 429 re-arms a fresh penalty on the portal's
    // sliding bucket, so an impatient tap would extend the user's own lockout.
    final blocked = _portalAccountService.linkLaneBackoff;
    if (blocked != null) {
      debugLog('[ACCOUNT] Manual link blocked by portal for '
          '${blocked.inSeconds}s');
      return PortalLinkOutcome(PortalLinkStatus.failed, retryAfter: blocked);
    }

    _portalLinkDeclinedDevices.remove(pubkey);
    _portalLinkAttempts.remove(pubkey);
    _portalLinkRetryAfter.remove(pubkey);
    await _savePortalAccountState();
    return _performDeviceLink(pubkey);
  }

  /// Unbind the connected radio from the account.
  Future<bool> unlinkCurrentDevice() async {
    final pubkey = _devicePublicKey?.toUpperCase();
    if (pubkey == null) return false;
    final ok = await _portalAccountService.unlinkDevice(pubkey);
    if (ok) {
      // Belt and braces: the service already mirrored both lists through
      // onAccountChanged before returning, so these normally find nothing.
      _portalLinkedPubkeys.remove(pubkey);
      _portalCompanions.removeWhere((entry) => entry.pubkey == pubkey);
      await _savePortalAccountState();
      notifyListeners();
    }
    return ok;
  }

  /// nonce -> radio signature -> link. Every failure is silent to the user.
  Future<PortalLinkOutcome> _performDeviceLink(String pubkey) async {
    final connection = _meshCoreConnection;
    if (connection == null) {
      return const PortalLinkOutcome(PortalLinkStatus.skipped);
    }

    final nonceHex = await _portalAccountService.requestNonce(pubkey);
    if (nonceHex == null) return _recordLinkFailure(pubkey, 'nonce');

    // Never hand the radio server-supplied bytes without checking their shape.
    // The portal lane is specified as EXACTLY 32 random bytes (64 hex); the
    // radio is a signing oracle, so anything else is refused.
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(nonceHex)) {
      debugWarn('[ACCOUNT] Nonce refused: not 64 hex characters');
      return _recordLinkFailure(pubkey, 'bad_nonce');
    }
    final nonceBytes = hexToBytes(nonceHex);
    if (nonceBytes.length != 32) {
      debugWarn('[ACCOUNT] Nonce refused: ${nonceBytes.length} bytes, '
          'expected 32');
      return _recordLinkFailure(pubkey, 'bad_nonce');
    }

    Uint8List signature;
    try {
      // The radio signs the RAW 32 bytes, never their hex text.
      signature = await connection.sign(nonceBytes);
    } on SignException catch (e) {
      final action = signFailureAction(e.code);
      if (action == SignFailureAction.backoff) {
        // Scope discovery held the radio for the whole wait. That says
        // nothing about the firmware, so no strike: retry on the ladder.
        debugLog('[ACCOUNT] Radio busy with scope discovery for '
            '${_pkPrefix(pubkey)}, backing off');
        return _recordLinkFailure(pubkey, 'sign_busy');
      }
      if (action == SignFailureAction.strike) {
        // Two strikes before this is written down. A stats/battery ERR that
        // was already in flight when the sign started is misattributed as
        // 'unsupported' (see the ERR branch in connection.dart) — one stray
        // ERR must never permanently disable linking for a radio.
        final strikes = (_portalUnsupportedStrikes[pubkey] ?? 0) + 1;
        _portalUnsupportedStrikes[pubkey] = strikes;
        if (strikes >= 2) {
          debugLog('[ACCOUNT] Radio has no CMD_SIGN — link disabled for '
              '${_pkPrefix(pubkey)}');
          _portalSignUnsupportedDevices[pubkey] = true;
          await _savePortalAccountState();
        } else {
          debugLog('[ACCOUNT] CMD_SIGN_START answered ERR for '
              '${_pkPrefix(pubkey)} (strike $strikes of 2) — could be a '
              'stray ERR, not persisting yet');
        }
      } else {
        debugWarn('[ACCOUNT] Sign failed (${e.code}) — staying silent');
      }
      return PortalLinkOutcome(PortalLinkStatus.failed,
          radioCouldNotSign: signFailureNeedsRadioReboot(e.code));
    } catch (e) {
      debugWarn('[ACCOUNT] Sign failed (${e.runtimeType}) — staying silent');
      return const PortalLinkOutcome(PortalLinkStatus.failed);
    }

    // The radio just produced a signature, which disproves "this firmware has
    // no CMD_SIGN". Drop the strike so an earlier stray ERR cannot combine
    // with a later one to condemn a radio that demonstrably signs.
    _portalUnsupportedStrikes.remove(pubkey);

    final result = await _portalAccountService.linkDevice(
      pubkey: pubkey,
      nonce: nonceHex,
      signature: _bytesToHex(signature),
      label: _portalDeviceLabel(),
    );

    switch (result) {
      case LinkSuccess(:final already, :final adopted):
        debugLog(
            '[ACCOUNT] Device linked (already=$already, adopted=$adopted)');
        if (!_portalLinkedPubkeys.contains(pubkey)) {
          _portalLinkedPubkeys.add(pubkey);
        }
        _portalLinkAttempts.remove(pubkey);
        _portalLinkRetryAfter.remove(pubkey);
        // A signature the server accepted retires every "this radio cannot
        // sign" verdict, including one already written to disk — otherwise a
        // single later stray ERR would re-condemn a radio that just linked.
        _portalUnsupportedStrikes.remove(pubkey);
        _portalBadSignatureStrikes.remove(pubkey);
        _portalSignUnsupportedDevices.remove(pubkey);
        await _savePortalAccountState();
        // The overview only moves on `me`: the link answer carries the new
        // radio's own points, not the account total or its awards. Forced,
        // because a link is rare and the user is looking at the page.
        unawaited(_portalAccountService.refreshMe(force: true));
        notifyListeners();
        return PortalLinkOutcome(
          PortalLinkStatus.linked,
          accountName: _portalAccount?.displayName,
          adoptedCount: adopted,
        );

      case LinkAdoptionRequired(:final devices):
        debugLog('[ACCOUNT] Old server refused the link: key sits in a '
            'placeholder group of $devices, browser link needed');
        return PortalLinkOutcome(
          PortalLinkStatus.adoptionRequired,
          adoptionDeviceCount: devices,
        );

      case LinkAlreadyLinkedOtherAccount():
        debugLog('[ACCOUNT] Radio belongs to another account — '
            'persisting a decline so we stop asking');
        _portalLinkDeclinedDevices[pubkey] = true;
        await _savePortalAccountState();
        notifyListeners();
        return const PortalLinkOutcome(
            PortalLinkStatus.alreadyLinkedOtherAccount);

      case LinkUnauthorized():
        debugLog('[ACCOUNT] Link unauthorized — already signed out, silent');
        return const PortalLinkOutcome(PortalLinkStatus.unauthorized);

      case LinkNetworkError(:final detail):
        debugWarn('[ACCOUNT] Link network error: $detail');
        return _recordLinkFailure(pubkey, 'network');

      case LinkServerError(:final code, :final statusCode):
        debugWarn('[ACCOUNT] Link server error: $code (HTTP $statusCode)');
        final outcome = _recordLinkFailure(pubkey, code);
        if (code == 'bad_signature') {
          // Count ONLY bad signatures here. _portalLinkAttempts also holds
          // nonce and network failures, so reading it would let two unrelated
          // network blips plus one genuine rejection condemn the radio.
          final strikes = (_portalBadSignatureStrikes[pubkey] ?? 0) + 1;
          _portalBadSignatureStrikes[pubkey] = strikes;
          if (strikes >= 2) {
            // Repeated bad signatures mean this firmware signs something else.
            // Stop burning rate-limited nonces on it.
            debugLog('[ACCOUNT] Repeated bad_signature — marking sign '
                'unsupported for ${_pkPrefix(pubkey)}');
            _portalSignUnsupportedDevices[pubkey] = true;
            await _savePortalAccountState();
          } else {
            debugLog('[ACCOUNT] Server rejected the signature for '
                '${_pkPrefix(pubkey)} (strike $strikes of 2)');
          }
        }
        return outcome;
    }
  }

  /// Count a failure and schedule the next allowed attempt: 30s, 1m, 2m, 4m,
  /// 8m — the whole ladder, because [_portalLinkMaxAttempts] stops the offer
  /// at 5. The 30m clamp below is a guard for a raised cap, not a step anyone
  /// reaches today. Nothing is shown to the user — the next connection simply
  /// tries again.
  PortalLinkOutcome _recordLinkFailure(String pubkey, String reason) {
    final attempts = (_portalLinkAttempts[pubkey] ?? 0) + 1;
    _portalLinkAttempts[pubkey] = attempts;
    var backoffSeconds = math.min(30 * (1 << (attempts - 1)), 1800);
    // When the failure was a 429 the portal named its own wait, and its
    // buckets re-arm on every request made during a block. Never come back
    // sooner than it asked, even if the ladder says we could.
    final serverBackoff = _portalAccountService.linkLaneBackoff;
    if (serverBackoff != null && serverBackoff.inSeconds > backoffSeconds) {
      backoffSeconds = serverBackoff.inSeconds;
    }
    _portalLinkRetryAfter[pubkey] =
        DateTime.now().add(Duration(seconds: backoffSeconds));
    debugLog('[ACCOUNT] Link attempt $attempts failed ($reason) for '
        '${_pkPrefix(pubkey)} — next try in ${backoffSeconds}s');
    return const PortalLinkOutcome(PortalLinkStatus.failed);
  }

  String _bytesToHex(Uint8List bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  // ============================================
  // Device Real Name Persistence (Anonymous Mode Recovery)
  // ============================================

  Future<void> _loadDeviceRealNames() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      final raw = box.get('device_real_names');
      if (raw != null) {
        _deviceRealNames = Map<String, String>.from(raw as Map);
        debugLog(
            '[APP] Loaded real names for ${_deviceRealNames.length} device(s)');
      }
    } catch (e) {
      debugLog('[APP] Failed to load device real names: $e');
    }
  }

  // ============================================
  // Last Connected Device Persistence
  // ============================================

  /// Load last connected device info from Hive storage
  Future<void> _loadLastConnectedDevice() async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      _lastConnectedDeviceName =
          box.get('last_connected_device_name') as String?;
      _lastConnectedPublicKey = box.get('last_connected_public_key') as String?;
      if (_lastConnectedDeviceName != null) {
        debugLog(
            '[APP] Loaded last connected device: $_lastConnectedDeviceName');
      }
    } catch (e) {
      debugLog('[APP] Failed to load last connected device: $e');
    }
  }

  /// Save last connected device info to Hive storage
  Future<void> _saveLastConnectedDevice(
      String deviceName, String publicKey) async {
    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      await box.put('last_connected_device_name', deviceName);
      await box.put('last_connected_public_key', publicKey);
      _lastConnectedDeviceName = deviceName;
      _lastConnectedPublicKey = publicKey;
      debugLog('[APP] Saved last connected device: $deviceName');
    } catch (e) {
      debugLog('[APP] Failed to save last connected device: $e');
    }
  }

  // ============================================
  // Last Known GPS Position Persistence
  // ============================================

  /// Load last known GPS position from Hive storage for map centering
  Future<void> _loadLastPosition() async {
    try {
      final box = await _openBoxSafely(_preferencesBoxName);
      if (box == null) return;
      final lat = box.get('last_position_lat') as double?;
      final lon = box.get('last_position_lon') as double?;
      if (lat != null && lon != null && isValidLatLng(lat, lon)) {
        _lastKnownPosition = (lat: lat, lon: lon);
        debugLog('[GPS] Loaded last position: $lat, $lon');
      } else if (lat != null && lon != null) {
        debugWarn('[GPS] Ignoring invalid stored last position: $lat, $lon');
      } else {
        debugLog('[GPS] No saved last position');
      }
    } catch (e) {
      debugLog('[GPS] Failed to load last position: $e');
    } finally {
      _lastPositionLoaded = true;
      // A map revision bump, not a plain notify: the map sits behind the
      // mapRevision Selector and is created on its next build.
      _notifyMapNow();
    }
  }

  /// Save last known GPS position to Hive storage (throttled to every 30 seconds)
  Future<void> _saveLastPosition(double lat, double lon) async {
    // Never persist invalid coords — a corrupted last-known position would be
    // loaded as the initial map center on next launch and abort the app.
    if (!isValidLatLng(lat, lon)) {
      debugWarn('[GPS] Skipping save of invalid last position: $lat, $lon');
      return;
    }

    // Throttle saves to every 30 seconds to avoid excessive Hive operations
    final now = DateTime.now();
    if (_lastPositionSaveTime != null &&
        now.difference(_lastPositionSaveTime!) < const Duration(seconds: 30)) {
      return; // Skip save, too soon since last save
    }

    final box = await _openBoxSafely(_preferencesBoxName);
    if (box == null) return;

    try {
      await box.put('last_position_lat', lat);
      await box.put('last_position_lon', lon);
      _lastPositionSaveTime = now;
    } catch (e) {
      debugLog('[GPS] Failed to save last position: $e');
    }
  }

  // ============================================
  // App Exit (Android only)
  // ============================================

  /// Exit the app completely (Android only)
  /// Uses SystemNavigator.pop() which is the recommended way to exit on Android
  Future<void> exitApp() async {
    // The upload before the release can take a few seconds, and a second tap
    // in that window saw isConnected false and closed the app before the
    // session was released and the radio settings restored.
    if (_exitInProgress || _connectionStep == ConnectionStep.disconnecting) {
      debugLog('[APP] Exit or disconnect already in progress');
      return;
    }
    _exitInProgress = true;
    debugLog('[APP] Exit app requested');

    try {
      // Disconnect first if connected. closeApp: false because the exit below
      // already stops the service and closes the app.
      if (isConnected) {
        await disconnect(closeApp: false, flushQueue: true);
      }

      if (hasUnsavedSessions && !await retrySessionSave()) return;

      // disconnect() stops Android's session service when the session ends.
      // This stop also covers one still running with no radio session, and
      // does not wait for MainActivity's own stop when it is destroyed
      // (Android only, a no-op elsewhere).
      await BackgroundServiceManager.stopLiveService('exit app');

      // Exit the app (Android only - iOS doesn't allow programmatic app exit)
      if (Platform.isAndroid) {
        SystemNavigator.pop();
      }
    } finally {
      _exitInProgress = false;
    }
  }

  // ============================================
  // Noise Floor Session Tracking (Graph Feature)
  // ============================================

  static const String _noiseFloorSessionBoxName = 'noise_floor_sessions';

  /// Open noise floor session box with timeout and automatic recovery from corruption
  Future<Box<NoiseFloorSession>?> _openNoiseFloorBoxSafely() async {
    const timeout = Duration(seconds: 5);

    debugLog('[HIVE] Opening typed box "$_noiseFloorSessionBoxName"...');

    try {
      final box =
          await Hive.openBox<NoiseFloorSession>(_noiseFloorSessionBoxName)
              .timeout(timeout);
      debugLog(
          '[HIVE] Typed box "$_noiseFloorSessionBoxName" opened successfully');
      return box;
    } on TimeoutException {
      debugError(
          '[HIVE] Typed box "$_noiseFloorSessionBoxName" timed out - attempting recovery');
      return _attemptNoiseFloorBoxRecovery(timeout);
    } catch (e) {
      debugError(
          '[HIVE] Typed box "$_noiseFloorSessionBoxName" failed: $e - attempting recovery');
      return _attemptNoiseFloorBoxRecovery(timeout);
    }
  }

  /// Attempt to recover from Hive corruption for noise floor box
  Future<Box<NoiseFloorSession>?> _attemptNoiseFloorBoxRecovery(
      Duration timeout) async {
    try {
      debugLog('[HIVE] Deleting corrupted box "$_noiseFloorSessionBoxName"...');
      await Hive.deleteBoxFromDisk(_noiseFloorSessionBoxName);
      debugLog('[HIVE] Retrying open...');

      // Notify user that cleanup happened
      logError(
          'Storage for "$_noiseFloorSessionBoxName" was corrupted and has been reset');

      final box =
          await Hive.openBox<NoiseFloorSession>(_noiseFloorSessionBoxName)
              .timeout(timeout);
      debugLog(
          '[HIVE] Typed box "$_noiseFloorSessionBoxName" opened after recovery');
      return box;
    } catch (e) {
      debugError('[HIVE] Recovery failed for "$_noiseFloorSessionBoxName": $e');
      logError(
          'Storage for "$_noiseFloorSessionBoxName" unavailable - noise floor graphs will not persist');
      return null;
    }
  }

  /// Load stored noise floor sessions from Hive
  NoiseFloorSession? _finishedDrive;
  NoiseFloorSession? takeFinishedDrive() {
    final result = _finishedDrive;
    _finishedDrive = null;
    return result;
  }

  Position? _lastDriveFix;
  void _recordDriveFix(Position fix) {
    if (!_autoPingEnabled || !_gpsService.isAccuracyAcceptableForPing(fix)) return;
    final last = _lastDriveFix;
    if (last != null) {
      if (!fix.timestamp.isAfter(last.timestamp)) return;
      final meters = Geolocator.distanceBetween(
          last.latitude, last.longitude, fix.latitude, fix.longitude);
      if (!meters.isFinite || meters < 10) return;
      final data = _currentNoiseFloorSession!.activity!;
      data['meters'] = (data['meters'] ?? 0.0) + meters;
    }
    _lastDriveFix = fix;
  }

  void _saveActivity(NoiseFloorSession session) {
    final data = session.activity;
    if (data == null) return;
    data.addAll(_pingStats.discovery.toMap());
    data['floods'] = _pingStats.scopedSends;
    data['skipped'] = _pingStats.skipped;
    data['adverts'] = _advertCollector.heard;
  }

  Future<void> _saveDiscoveries(List<RegionalDiscovery> receipts) async {
    if (_isDisposed) return;
    final drives = [
      if (_currentNoiseFloorSession case final drive?) drive,
      ..._storedNoiseFloorSessions,
    ];
    for (final drive in drives) {
      var changed = false;
      for (final receipt in receipts) {
        if (drive.confirm(receipt)) changed = true;
      }
      if (!changed) continue;
      if (drive.isActive) _saveActivity(drive);
      if (!_isDisposed && (identical(drive, _currentNoiseFloorSession) ||
          _storedNoiseFloorSessions.contains(drive))) {
        await _noiseFloorSessionBox?.put(drive.id, drive);
      }
    }
    if (!_isDisposed) notifyListeners();
  }

  Future<Map<int, int>?> currentDriveCoverage(
      NoiseFloorSession session, bool Function() visible) async {
    final coverage = session.coverage;
    bool active() => !_isDisposed && visible() && !_preferences.offlineMode && _preferences.mapTilesEnabled &&
        session.activity?['preset'] == radioFilterKey;
    if (coverage == null || !active()) return null;
    final result = await coverage.compare(
      getGraph: fetchOverlayGraph,
      getTile: (graph, grid, x, y) => _apiService.readDriveTile(
          graph, grid, x, y, recentDays: session.activity?['recentDays'] as int?),
      active: active,
    );
    return active() ? result : null;
  }

  Future<void> _loadNoiseFloorSessions() async {
    _noiseFloorSessionBox = await _openNoiseFloorBoxSafely();
    if (_noiseFloorSessionBox == null) {
      _storedNoiseFloorSessions = [];
      return;
    }

    try {
      // Newest first. A session the app was killed during is closed here.
      _storedNoiseFloorSessions =
          await loadStoredNoiseFloorSessions(_noiseFloorSessionBox!);
      debugLog(
          '[GRAPH] Loaded ${_storedNoiseFloorSessions.length} stored noise floor sessions');
    } catch (e) {
      debugError('[GRAPH] Failed to load noise floor sessions: $e');
      _storedNoiseFloorSessions = [];
    }
  }

  /// Start a new noise floor session when mode is enabled
  void _startNoiseFloorSession(String mode, {DateTime? startedAt}) {
    // Continue existing session if same mode (e.g., after auto-reconnect)
    if (_currentNoiseFloorSession != null &&
        _currentNoiseFloorSession!.isActive &&
        _currentNoiseFloorSession!.mode == mode) {
      debugLog('[GRAPH] Continuing existing $mode noise floor session');
      return;
    }
    _lastDriveFix = null;
    _finishedDrive = null;
    _currentNoiseFloorSession = NoiseFloorSession(
      id: const Uuid().v4(),
      startTime: startedAt ?? DateTime.now(),
      mode: mode,
      activity: ServerConfig.isAlpha && mode != 'targeted' ? <String, dynamic>{
        'recentDays': coverageOverlayDays,
        'grid': _preferences.coverageGridSize,
        'cells': <String, int>{},
        'zone': zoneName ?? displayZoneCode,
        'preset': radioFilterKey,
      } : null,
      markers: List.of(_startingDeferredHistory),
    );
    _startingDeferredHistory.clear();
    _noiseFloorCheckpointTimer?.cancel();
    _noiseFloorCheckpointTimer = Timer.periodic(_noiseFloorCheckpointInterval,
        (_) => unawaited(_checkpointNoiseFloorSession('periodic')));
    debugLog('[GRAPH] Started $mode noise floor session');
    notifyListeners();
  }

  /// Writes the running session to Hive (see [NoiseFloorCheckpoint]). A
  /// launch closes a checkpoint the app never ended.
  Future<void> _checkpointNoiseFloorSession(String why) async {
    final session = _currentNoiseFloorSession;
    if (session == null) return;
    _saveActivity(session);
    try {
      if (await _noiseFloorCheckpoint.write(_noiseFloorSessionBox, session)) {
        debugLog('[GRAPH] Checkpointed session ($why): '
            '${session.samples.length} samples, '
            '${session.markers.length} markers');
      }
    } catch (e) {
      debugError('[GRAPH] Failed to checkpoint noise floor session: $e');
    }
  }

  /// Record a noise floor sample to the current session
  void _recordNoiseFloorSample(int noiseFloor) {
    if (_currentNoiseFloorSession != null) {
      _currentNoiseFloorSession!.samples.add(NoiseFloorSample(
        timestamp: DateTime.now(),
        noiseFloor: noiseFloor,
      ));
      // Don't notify on every sample - too frequent
    }
  }

  /// Record a ping event to the current session
  void recordPingEvent(
    PingEventType type, {
    DateTime? observedAt,
    String? traceTarget,
    double? latitude,
    double? longitude,
    List<MarkerRepeaterInfo>? repeaters,
  }) {
    final host = coverageHostCode;
    if (host != null && latitude != null && longitude != null &&
        type != PingEventType.deferred) {
      _currentNoiseFloorSession?.coverage?.visit(host, latitude, longitude);
    }
    // enableAutoPing can defer its first attempt before the recording session
    // opens. Keep that event until a successful start; failed starts clear it.
    final awaitingStart = _currentNoiseFloorSession == null &&
        _autoPingStarting &&
        type == PingEventType.deferred;
    if ((_currentNoiseFloorSession != null || awaitingStart) &&
        _currentNoiseFloor != null) {
      final markers = awaitingStart
          ? _startingDeferredHistory
          : _currentNoiseFloorSession!.markers;
      markers.add(PingEventMarker(
        timestamp: observedAt ?? DateTime.now(),
        traceTarget: traceTarget,
        type: type,
        noiseFloor: _currentNoiseFloor!,
        latitude: latitude,
        longitude: longitude,
        repeaters: repeaters,
      ));
      debugLog('[GRAPH] Recorded ${type.name} event at ${_currentNoiseFloor}dBm'
          '${repeaters != null && repeaters.isNotEmpty ? " with ${repeaters.length} repeater(s)" : ""}');
      notifyListeners();
    }
  }

  /// End the current session and save to storage
  Future<void> _endNoiseFloorSession() async {
    if (_currentNoiseFloorSession == null) return;

    _noiseFloorCheckpointTimer?.cancel();
    _noiseFloorCheckpointTimer = null;
    _saveActivity(_currentNoiseFloorSession!);
    _currentNoiseFloorSession!.endTime = DateTime.now();
    debugLog(
        '[GRAPH] Ended session: ${_currentNoiseFloorSession!.durationDisplay}, '
        '${_currentNoiseFloorSession!.samples.length} samples, '
        '${_currentNoiseFloorSession!.markers.length} markers');

    // Save to Hive (over its checkpoint, if any) and keep the last 10
    try {
      await saveEndedNoiseFloorSession(_noiseFloorSessionBox,
          _storedNoiseFloorSessions, _currentNoiseFloorSession!);
    } catch (e) {
      debugError('[GRAPH] Failed to save noise floor session: $e');
    }

    _currentNoiseFloorSession = null;
    _driveResponders.clear();
    _lastDriveFix = null;
    notifyListeners();
  }

  /// Clear all stored noise floor sessions
  Future<void> clearStoredNoiseFloorSessions() async {
    try {
      await _noiseFloorSessionBox?.clear();
      _storedNoiseFloorSessions = [];
      debugLog('[GRAPH] Cleared all stored noise floor sessions');
      notifyListeners();
    } catch (e) {
      debugError('[GRAPH] Failed to clear noise floor sessions: $e');
    }
  }

  /// Show a historical session's ping markers on the map
  void viewHistorySessionOnMap(NoiseFloorSession session) {
    final markers = session.markers
        .where((m) => m.latitude != null && m.longitude != null)
        .toList();
    final scopes = ServerConfig.isAlpha
        ? session.scopeRecords.map(ScopeMarker.fromHistory).toList()
        : const <ScopeMarker>[];
    if (markers.isEmpty &&
        (scopes.isEmpty || !_preferences.showScopeDiscoveryMarkers)) {
      return;
    }

    _historyScopeMarkers = scopes;
    _historySessionMarkers = markers;
    _viewingHistorySession = true;
    _requestMapTabSwitch = true;
    debugLog('[GRAPH] Viewing session on map: ${markers.length} markers');
    _notifyMapNow();
  }

  /// Dismiss the history session map view
  void clearHistorySession() {
    if (!_viewingHistorySession) return;
    _historySessionMarkers = null;
    _historyScopeMarkers = const [];
    _viewingHistorySession = false;
    debugLog('[GRAPH] Cleared history session map view');
    _notifyMapNow();
  }

  // ============================================
  // Cleanup
  // ============================================

  void _cancelPendingAutoPingRestore() {
    _restoreAutoPingTimer?.cancel();
    _restoreAutoPingTimer = null;
    _reconnectRestoreGeneration++;
  }

  // ============================================
  // Map rebuild isolation (overheating fix)
  // ============================================
  //
  // The MapWidget (MapLibre GL) is by far the most expensive subtree. It used
  // to rebuild on EVERY notifyListeners() — including high-frequency UI-only
  // notifies (noise floor every 5s, battery, live stats) and the dense-mesh
  // RX-pin storm (10-20x/sec) — which kept the GPU/CPU pinned and overheated
  // the phone. Now the map is wrapped in a Selector keyed on [mapRevision]
  // (see home_screen.dart `_buildLayout`), so it only rebuilds when a
  // map-relevant change bumps the revision. UI-only notifies leave
  // [mapRevision] untouched, so the map stays cached.
  int _mapRevision = 0;

  /// Monotonic counter bumped whenever map-rendered data changes (markers,
  /// position, history view). The map's Selector watches this; UI-only
  /// notifies (noise floor, battery, stats) intentionally do not bump it.
  int get mapRevision => _mapRevision;

  Timer? _mapThrottleTimer;
  bool _mapThrottlePending = false;
  static const Duration _mapThrottleWindow = Duration(milliseconds: 250);

  /// Bump the map revision and notify immediately. Use for low-frequency
  /// map-relevant changes (TX ping added, ping window finalized, GPS position,
  /// history view, marker/log clears, marker-style preference changes).
  void _notifyMapNow() {
    _mapRevision++;
    notifyListeners();
  }

  /// Debug-only store capture mode: waits up to 10 s for the repeater list so
  /// the sample drive hears real repeaters, then loads it. Never awaited by
  /// init.
  Future<void> _seedStoreCapture() async {
    for (var waited = 0;
        _repeaters.isEmpty && waited < 20 && !_isDisposed;
        waited++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (_isDisposed) return;
    final now = DateTime.now();
    applyStoreCaptureSample(buildStoreCaptureSample(
      newest: DateTime(now.year, now.month, now.day, 9, 40),
      repeaters:
          _repeaters.map((r) => (id: r.id, lat: r.lat, lon: r.lon)).toList(),
    ));
    debugLog('[CAPTURE] seeded ${_txPings.length} TX, ${_rxPings.length} RX, '
        'repeaters=${_repeaters.length}');
  }

  /// Debug-only store capture mode: puts the sample drive into the in-memory
  /// lists the Map, Log and History screens read. Writes no Hive box and no
  /// preference, and leaves [connectedDeviceName] alone.
  void applyStoreCaptureSample(StoreCaptureSample s) {
    _txPings
      ..clear()
      ..addAll(s.txPings);
    _rxPings
      ..clear()
      ..addAll(s.rxPings);
    _txLogEntries
      ..clear()
      ..addAll(s.txLog);
    _rxLogEntries
      ..clear()
      ..addAll(s.rxLog);
    _discLogEntries
      ..clear()
      ..addAll(s.disc);
    _traceLogEntries
      ..clear()
      ..addAll(s.trace);
    _storedNoiseFloorSessions.insertAll(0, s.sessions);
    _pingStats = s.stats;
    _currentNoiseFloor = s.noiseFloor;
    _currentBatteryPercent = s.batteryPercent;
    _storeCaptureRadioName = storeCaptureRadioName;
    _notifyMapNow();
  }

  /// Bump the map revision but coalesce notifications to ~4/sec. Use for
  /// high-frequency map-relevant changes (passive RX pins, echo bursts) so a
  /// dense mesh cannot force the map to rebuild 10-20x/sec. The pin data is
  /// updated immediately; only the rebuild signal is throttled.
  void _notifyMapThrottled() {
    _mapRevision++;
    if (_mapThrottleTimer != null) {
      _mapThrottlePending = true;
      return;
    }
    notifyListeners();
    _mapThrottleTimer = Timer(_mapThrottleWindow, () {
      _mapThrottleTimer = null;
      if (_mapThrottlePending) {
        _mapThrottlePending = false;
        notifyListeners();
      }
    });
  }

  @override
  @override
  void notifyListeners() {
    if (_isDisposed) return;
    super.notifyListeners();
    if (_headless) return;
    _syncGpsWithPolicy('state change');
    _syncConnectionService();
    _scheduleLiveActivitySync();
  }

  @override
  void dispose() {
    _isDisposed = true;
    if (_headless) {
      _disposeCountdownTimers();
      _grants?.removeListener(_onGrantChanged);
      _offlineAutoSaveTimer?.cancel();
      _offlineSessionService.dispose();
      _customApiService.dispose();
      _apiQueueService.dispose();
      _apiService.dispose();
      super.dispose();
      return;
    }
    _mapViewStateSaver.cancel();
    _scopeLifecycle.onEvent(ScopeStopEvent.dispose);
    _invalidateLiveSessionRecovery();
    // No notify in dispose: the session just has to let the radio go.
    _repeaterAdminSession?.close();
    _repeaterAdminSession = null;
    if (_timerListenerAttached) {
      _timerListenable.removeListener(_handleLiveActivityTimerChange);
    }
    _liveActivityService.dispose();
    _siriGpsStart.cancel();
    _appIntentBridge.dispose();
    _watchBridge.diagnostics.removeListener(_handleWatchDiagnosticsChanged);
    _watchBridge.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _adapterStateSubscription?.cancel();
    _connectionSubscription?.cancel();
    _gpsStatusSubscription?.cancel();
    _gpsPositionSubscription?.cancel();
    _logRxDataSubscription?.cancel();
    _noiseFloorSubscription?.cancel();
    _batterySubscription?.cancel();
    _maintenanceCheckTimer?.cancel();
    _zoneCheckRetryTimer?.cancel();
    _zoneCheckCountdownTimer?.cancel();
    _reconnectTimer?.cancel();
    _reconnectTimeoutTimer?.cancel();
    _restoreAutoPingTimer?.cancel();
    _idleDisconnectTimer?.cancel();
    _offlineAutoSaveTimer?.cancel();
    _noiseFloorCheckpointTimer?.cancel();
    _zoneRefreshTimer?.cancel();
    _cancelZoneGraceTimers();
    _tileRefresh.cancel();
    _mapThrottleTimer?.cancel();
    _unifiedRxHandler?.dispose();
    _meshCoreConnection?.dispose();
    _pingService?.dispose();
    _gpsService.dispose();
    _apiQueueService.dispose();
    _grants?.dispose();
    unawaited(_installationStore?.close());
    _installationStore = null;
    _customApiService.dispose();
    _portalAccountService.dispose();
    _offlineSessionService.dispose();
    _apiService.dispose();
    _bluetoothService.dispose();
    _audioService.dispose();
    _disposeCountdownTimers();
    super.dispose();
  }
}
