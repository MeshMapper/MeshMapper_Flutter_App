import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:geolocator/geolocator.dart';
import 'package:uuid/uuid.dart';

import '../models/drive_activity.dart';

import '../utils/reporting_watts.dart';
import '../models/connection_state.dart';
import '../models/log_entry.dart';
import '../models/ping_data.dart';
import '../utils/debug_logger_io.dart';
import 'api_queue_service.dart';
import 'audio_service.dart';
import 'countdown_timer_service.dart';
import 'gps_service.dart';
import 'meshcore/connection.dart';
import 'meshcore/disc_tracker.dart';
import 'meshcore/protocol_constants.dart' show DiscoveryConstants;
import 'meshcore/scope_lease.dart' show ScopeCancelToken;
import 'meshcore/trace_tracker.dart';
import 'meshcore/tx_tracker.dart';
import 'app_auth/drive_deadline.dart';
import 'app_auth/tag_reservations.dart';
import '../models/api_queue_item.dart';
import 'meshcore/unified_rx_handler.dart';
import 'recent_coverage_service.dart';
import 'scope_discovery/scope_runner.dart';
import 'server_config.dart';
import 'wakelock_service.dart';
import 'wardriving_schedule.dart';

/// Teardown must not wait on a sign, plugin lock or transport reply. Until
/// submission the invalidated permit makes cancellation definitive. After
/// submission allow a short grace period for a definite platform refusal.
class _TxDispatch {
  final settled = Completer<void>();
  final _abort = Completer<void>();
  bool submitted = false;
  bool cancelled = false;
  Timer? _timeout;

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    if (submitted) {
      _timeout = Timer(const Duration(seconds: 2), () => _abort.complete());
    } else {
      _abort.complete();
    }
  }

  Future<void> wait(Future<void> write) => Future.any([
        write,
        _abort.future.then<void>((_) {
          if (submitted) throw TimeoutException('Radio reply interrupted');
          throw const TransmissionPaused();
        }),
      ]);

  void finish() {
    _timeout?.cancel();
    settled.complete();
  }
}

/// Ping service for TX/RX ping orchestration
/// Ported from wardrive.js ping logic
///
/// TX Flow:
/// 1. Validate GPS lock, 25m min distance (zone validation handled server-side)
/// 2. Start TxTracker to monitor for repeater echoes
/// 3. Send a single group datagram with optional coordinates
/// 4. Start 5-second RX listening window
/// 5. Post to API queue with type "TX"
///
/// RX Flow (via TxTracker):
/// 1. TxTracker receives LogRxData packets via UnifiedRxHandler
/// 2. Validates packet: group data flood, identical payload, repeater path
/// 3. Extracts repeater ID from path (first hop)
/// 4. After window ends, collect results and post to API queue with type "RX"
///
/// Discovery flow in Discovery Mode and the discovery leg of Hybrid:
/// 1. Send a zero-hop discovery request
/// 2. Start the discovery listening window via DiscTracker
/// 3. Collect discovery responses (0x8E packets)
/// 4. After window ends, create log entry and queue DISC API payloads
class PingService {
  /// RX listening window duration (5 seconds - matches cooldown duration)
  static const Duration _rxListeningWindow = Duration(seconds: 5);

  /// Cooldown period between pings (5 seconds)
  static const Duration _autoPingCooldown = Duration(seconds: 5);

  /// Discovery listening window duration (7 seconds)
  static const Duration _discoveryListeningWindow = Duration(seconds: 7);

  /// Discovery request interval (30 seconds - repeaters only respond 4 times per 2 minutes)
  static const Duration _discoveryInterval = Duration(seconds: 30);

  /// Cooldown period between manual pings (15 seconds)
  static const Duration _manualPingCooldown = Duration(seconds: 15);

  // A ping pairs these coordinates with the send time. A cached fix from
  // before a tunnel can still pass the distance and accuracy checks. Allow
  // the three-second GPS read plus two seconds of stream delay.
  static const _maxPingFixAge = Duration(seconds: 5);

  static bool _isCurrentFix(Position position) =>
      DateTime.now().difference(position.timestamp).abs() <= _maxPingFixAge;

  /// Current configured min ping distance (for validation messages)
  static int currentMinDistance = 25;

  /// Skip reason reported when Smart Pinging held an auto send back because
  /// the square is already covered. Read by the countdown and the Live
  /// Activity, so it is named here rather than repeated as a literal.
  static const String skipReasonRecentlyCovered = 'recently covered';

  final GpsService _gpsService;
  final MeshCoreConnection _connection;
  final ApiQueueService _apiQueue;
  final WakelockService _wakelockService;
  final CooldownTimer _cooldownTimer;
  final ManualPingCooldownTimer _manualPingCooldownTimer;
  final RxWindowTimer _rxWindowCountdown;
  final DiscoveryWindowTimer _discoveryWindowCountdown;
  final String _deviceId;
  final TxTracker? _txTracker;
  final AudioService? _audioService;
  final bool Function(String repeaterId)? shouldIgnoreRepeater;

  /// Regional CARpeater check handed to every DiscTracker (full key).
  final bool Function(String pubkeyHex)? isRegionalCarpeaterKey;

  /// Number of bytes per hop in path hash (1, 2, or 3). Passed to DiscTracker for repeater ID length.
  int _hopBytes;

  /// Number of bytes for trace path IDs (1, 2, or 4). Uses bitshift encoding, separate from TX.
  int _traceHopBytes;

  /// Update hop bytes at runtime (e.g. when user changes path mode while connected)
  set hopBytes(int value) => _hopBytes = value;

  /// Update trace hop bytes at runtime (e.g. when user changes trace byte setting)
  set traceHopBytes(int value) => _traceHopBytes = value;

  /// When true, skip RSSI carpeater check in DiscTracker (user setting)
  bool disableRssiFilter;

  /// Unified RX handler reference for routing trace packets
  UnifiedRxHandler? unifiedRxHandler;

  PingStats _stats = const PingStats();
  final Set<String> _driveResponders;
  DateTime? _lastTxTime;
  Timer? _rxWindowTimer;

  // TX ping context for queueing after RX window ends
  int? _pendingTxTimestamp;
  int? _pendingTxNoiseFloor;
  int? _pendingTxPingCounter; // wire-tag ping counter
  String? _pendingTxWireTag; // compact tag without coordinate suffix
  Completer<void>? _txWindowCompletion;
  bool _txWindowFinalizing = false;
  _TxDispatch? _dispatch;
  String? _exhaustedSession;
  String? get exhaustedSession => _exhaustedSession;

  // Ping in progress guard (prevents concurrent BLE GATT errors)
  // Reference: state.pingInProgress in wardrive.js
  bool _pingInProgress = false;
  bool _sessionRecoveryInProgress = false;

  /// Set when an auto TX (an Active tick or Hybrid's TX leg) bowed out at
  /// the recovery hold. The bow-out re-arms the lane at a full interval so
  /// it cannot die; when the hold releases, that leg is pulled in to
  /// [heldTxReleaseDelay] instead, so a TX due during a session swap goes
  /// out about a second after it rather than an interval later.
  bool _txHeldByRecovery = false;

  /// How long after the recovery hold releases a TX it held goes out.
  static const Duration heldTxReleaseDelay = Duration(seconds: 1);

  /// Which auto session a send belongs to. Bumped by [forceDisableAutoPing],
  /// the one stop that clears [_pingInProgress] out from under a send that is
  /// still suspended on its fresh fix. Each lane captures it before that fetch
  /// and bows out afterwards if it moved, WITHOUT touching the flag: by then
  /// the flag is either already clear or held by the next session's first
  /// ping. The mode flags alone cannot tell those apart, because a zone
  /// transfer can re-auth and restart inside the old fetch, and a send that
  /// only re-read the mode then went out alongside the new session's own.
  int _sendEpoch = 0;
  int _automaticEpoch = 0;

  /// Set by [dispose]. The provider disposes this service on a radio drop
  /// without a force disable first, so every scheduler and timer callback
  /// checks it: a send still parked on its fresh fix or BLE write must not
  /// re-arm a lane on a service nobody owns any more.
  bool _disposed = false;

  // Auto-ping mode
  bool _autoPingEnabled = false;
  bool _passiveModeEnabled = false;
  bool _hybridModeEnabled = false;
  bool _targetedModeEnabled = false;
  bool _nextPingIsDiscovery = true; // Start hybrid with discovery
  Timer? _autoTimer;

  // Targeted mode tracking
  TraceTracker? _traceTracker;
  StreamSubscription<Uint8List>? _traceDataSubscription;
  Timer? _targetedTimer;
  int? _nextTraceMs;
  String? _targetRepeaterId;
  Position? _lastTargetedPosition;

  // Pending disable flag - when true, disable will execute after RX window ends
  bool _pendingDisable = false;

  // Last-resort backstop for the flag above. Every path that ends a ping
  // lifecycle (RX/discovery/trace window end, validation skip, failed send)
  // drains the flag itself (#496); this timer only remains for paths nobody
  // has thought of, so a stranded disable can never outlive it (#476).
  Timer? _pendingDisableTimeout;

  /// How long to wait for the real window completion before forcing a parked
  /// disable. Comfortably past the longest legitimate in-flight ping (the 7s
  /// discovery window) so a TX that is already on the air still gets its echoes.
  static const Duration _pendingDisableTimeoutDelay = Duration(seconds: 12);

  // Auto-ping interval in milliseconds (default 30s, options: 15s, 30s, 60s)
  // Reference: getSelectedIntervalMs() in wardrive.js
  int _autoPingIntervalMs = 30000;

  // Skip reason for display during auto mode countdown
  String? _skipReason;

  /// The single deferred ping waiting for a square with no recent coverage.
  ///
  /// Smart Pinging holds a ping back rather than dropping it. Only one is ever
  /// held: a later deferral overwrites an earlier one, so what goes out is
  /// whatever was most recently due. The one exception is Hybrid, where a
  /// held TX ping is never replaced by a discovery: a deferred discovery
  /// leaves it held, and a discovery leg that finds the square not covered
  /// sends the held TX in its place. A held discovery still goes out if a
  /// fresh square comes before any TX ping is deferred.
  BankedPingType? _bankedPing;

  // Discovery tracking
  DiscLogEntry? _lastDiscPing;
  DiscTracker? _discTracker;
  StreamSubscription? _controlDataSubscription;
  Timer? _discoveryTimer;
  Position? _discoveryStartPosition;
  Position?
      _lastDiscoveryPosition; // Track last discovery position for 25m check

  /// The earliest the next discovery can go out, recorded whenever a timer
  /// that leads to one is armed. A conservative bound for the scope runner's
  /// hard stop only: it never changes when any timer fires.
  DateTime? _earliestNextDiscoveryAt;

  /// The live scope runner, if a sweep's runner is still working.
  ScopeRunner? _currentScopeRunner;
  Completer<void>? _scopeAfterFlood;
  bool _sweepCanAsk = false;

  /// Builds the scope runner for one discovery sweep, or returns null when
  /// scope discovery is not active. Set by the provider.
  ScopeRunner? Function(
      {required DateTime hardStop,
      required ScopeCancelToken cancel})? scopeRunnerFactory;

  // Validation callbacks
  bool Function()? checkExternalAntennaConfigured;
  bool Function()? checkPowerLevelConfigured;

  /// Callback to get the external antenna value for API payloads
  bool Function()? getExternalAntenna;

  /// Callback to get the power level in watts (0.16, 0.6, 1.0, 2.0) from user preferences
  double Function()? getPowerLevel;

  /// Smart Pinging: whether the cell under a fix already has recent coverage
  /// for this kind of ping. Consulted by the auto TX validator and the auto
  /// discovery path only. Null (or [RecentCoverage.unknown]) never blocks.
  /// Wired by the provider to [RecentCoverageService.isCovered], asked per
  /// kind: a TX asks with forTx true, a discovery with forTx false.
  RecentCoverage Function(double lat, double lon, BankedPingType kind)?
      checkRecentCoverage;

  /// Whether Smart Pinging is on with a known zone. Diagnostics only: an
  /// inactive lookup answers [RecentCoverage.clear], so the send log needs
  /// this to say why a ping went out.
  bool Function()? isRecentCoverageActive;

  /// Fired once each time smart pinging holds a ping, with the fix that was
  /// validated and which kind of ping was held. The provider dedupes it on
  /// the fixed 300 m grid and queues a DEFER for the square. Synchronous,
  /// and both sites run with the in-progress flag already cleared.
  void Function(double lat, double lon, BankedPingType held)? onPingDeferred;

  /// Callback to check if discovery drop is enabled (failed discoveries → API)
  bool Function()? getDiscDropEnabled;

  /// Callback to check if TX is allowed by API (zone capacity check)
  bool Function()? checkTxAllowed;

  String? Function()? getSessionId;
  Future<IssuedTag?> Function(String, CaptureTx)? reserveTag;
  Future<void> Function(String, int, String?)? finishTag;
  final RadioPermit Function(RadioAction action) radioPermit;
  String? _pendingSession;

  RadioPermit _permit(RadioAction action, int epoch, bool Function()? abort) {
    final manual = action == RadioAction.manualFlood;
    final automatic = _automaticEpoch;
    final permit = radioPermit(action);
    return permit.requiring(() =>
        !_disposed &&
        epoch == _sendEpoch &&
        (manual || automatic == _automaticEpoch && !_pendingDisable) &&
        !_sessionRecoveryInProgress &&
        !_gpsService.isAirborne &&
        _connection.currentStep == ConnectionStep.connected &&
        !_deadlinePassed(abort));
  }

  bool Function()? getBroadcastCoords;

  /// Wired only by the Alpha drive. Null from this callback means direct
  /// requests only. The provider owns admission and confirmed radio scope.
  int? Function()? wardrivingMinimumSeconds;
  String? Function()? wardrivingMember;
  final int Function() wardrivingClock;
  final WardrivingTiming? wardrivingTiming;
  int? _effectiveSeconds;
  bool get _wardriving =>
      wardrivingMinimumSeconds != null && _passiveModeEnabled;

  late final _schedule = WardrivingSchedule(
    nowMs: wardrivingClock,
    timing: wardrivingTiming,
    // The provider supplies the longer of the regional and user intervals.
    preferredFloodSeconds: 30,
    allowed: (action) =>
        _wardriving &&
        !_disposed &&
        !_pendingDisable &&
        !_sessionRecoveryInProgress &&
        (action == RadioAction.direct ||
            (_effectiveSeconds != null &&
                wardrivingMinimumSeconds?.call() == _effectiveSeconds &&
                checkTxAllowed?.call() != false)),
  );

  bool get wardrivingManualReady =>
      _wardriving &&
      !_pingInProgress &&
      !isDiscoveryListening &&
      !isScopeRunnerActive &&
      _schedule.manualReady;

  /// Re-evaluate after a transfer, revocation, confirmed scope or interval
  /// change. The Discovery deadline and actual on-air cooldown survive.
  void refreshWardrivingPermission() {
    if (!_wardriving || !_autoPingEnabled || _pendingDisable) return;
    final interval = wardrivingMinimumSeconds!();
    if (interval == _effectiveSeconds) return;
    cancelScopeRunner('flood permission changed');
    if (_bankedPing == BankedPingType.tx) clearBankedPing();
    _effectiveSeconds = interval;
    if (interval == null) {
      _schedule.pauseFloods();
    } else {
      _schedule.resumeFloods(minimumFloodSeconds: interval);
    }
    _armWardrivingTimer();
  }

  void _armWardrivingTimer() {
    _discoveryTimer?.cancel();
    final next = _schedule.nextDueMs;
    if (next == null || !_wardriving || _pendingDisable || _disposed) return;
    final now = wardrivingClock();
    if (now < 0) return;
    final delay = Duration(milliseconds: next > now ? next - now : 0);
    _earliestNextDiscoveryAt = clock.now().add(delay);
    _discoveryTimer = Timer(delay, _wardrivingTick);
    onAutoPingScheduled?.call(delay.inMilliseconds, _skipReason);
  }

  Future<void> _wardrivingTick({bool Function()? abort}) async {
    if (!_wardriving || !_autoPingEnabled || _pendingDisable || _disposed) {
      return;
    }
    final attempt = _schedule.due();
    _bankedPing = null;
    _skipReason = null;
    _armWardrivingTimer();
    if (attempt == null) return;
    await _runWardrivingAttempt(attempt, abort: abort);
  }

  Future<bool> _runWardrivingAttempt(WardrivingAttempt attempt,
      {bool Function()? abort}) async {
    try {
      if (_pingInProgress ||
          isDiscoveryListening ||
          !_schedule.canDispatch(attempt)) {
        return false;
      }
      if (attempt.action != RadioAction.autoFlood || _scopeAfterFlood == null) {
        cancelScopeRunner('wardriving send');
      }
      if (attempt.action == RadioAction.direct) {
        await _sendDiscoveryRequest(
            attempt: attempt, shouldAbortBeforeTransmit: abort);
        return true;
      }
      return await _sendTxPing(
        manual: attempt.action == RadioAction.manualFlood,
        shouldAbortBeforeTransmit: abort,
        attempt: attempt,
      );
    } finally {
      // No-op for a held or completed attempt. Early returns never leave a
      // pending reservation behind, even on GPS or tag failure.
      _schedule.cancel(attempt);
      _schedule.failed(attempt);
    }
  }

  /// Peek the current per-session ping counter, and react when it is exhausted
  /// (wire tag's 11-bit cap) — AppStateProvider disconnects with a session-limit message.
  int Function()? getPingCounter;
  Future<void> Function()? onSessionLimitReached;

  /// Callback for ping events
  void Function(TxPing)? onTxPing;
  void Function(RxPing)? onRxPing;
  void Function(PingStats)? onStatsUpdated;

  /// Called in real-time when each direct echo is received during tracking window
  /// Parameters: (TxPing txPing, HeardRepeater repeater, bool isNew)
  void Function(TxPing, HeardRepeater, bool isNew)? onEchoReceived;

  /// Called in real-time when each multi-hop echo is received during tracking window
  void Function(TxPing txPing, String repeaterId, double? snr, int? rssi,
      List<String> pathHops, bool isNew)? onMultiHopEchoReceived;

  /// Callback for discovery events
  /// Fires immediately when disc ping is created (like onTxPing)
  void Function(DiscLogEntry)? onDiscPing;

  /// Withdraw a failed write or an interrupted, unanswered Alpha sweep.
  /// Neither supplies a completed result to the map or the upload queue.
  void Function(DiscLogEntry)? onDiscPingAborted;

  /// Called in real-time when each node is discovered during tracking window
  /// Parameters: (DiscLogEntry discPing, DiscoveredNodeEntry nodeEntry, bool isNew)
  void Function(DiscLogEntry, DiscoveredNodeEntry, bool isNew)?
      onDiscNodeDiscovered;

  /// Callback when TX window ends (for noise floor graph)
  /// Parameters: (bool directSuccess, List multiHopEchoes)
  void Function(
      bool directSuccess,
      List<({String repeaterId, double? snr, int? rssi, List<String> pathHops})>
          multiHopEchoes)? onTxWindowComplete;

  /// Callback when discovery window ends (for noise floor graph)
  /// Parameters: (bool success) - true if any nodes discovered, false if none
  void Function(bool success)? onDiscoveryWindowComplete;

  /// Callback when trace window ends (for noise floor graph + log)
  /// Parameters: (TraceResult? result) - null if no response
  void Function(TraceResult? result)? onTraceWindowComplete;

  /// Callback when trace ping is sent (for log entry creation)
  void Function(TraceLogEntry)? onTracePing;

  /// Callback when pingInProgress changes (for immediate UI refresh)
  void Function()? onPingProgressChanged;

  /// Callback when pending disable completes after RX window
  /// AppStateProvider uses this to update its state and cleanup
  Future<void> Function()? onPendingDisableComplete;

  /// Callback for discovery carpeater drops (for quiet error logging)
  /// Wired to DiscTracker.onCarpeaterDrop when discovery mode starts
  void Function(String repeaterId, String reason)? onDiscCarpeaterDrop;

  /// Last TX ping sent (for updating with heard repeaters)
  TxPing? _lastTxPing;

  PingService({
    required this.radioPermit,
    Set<String>? driveResponders,
    PingStats? continuingDrive,
    this.wardrivingClock = elapsedMilliseconds,
    this.wardrivingTiming,
    required GpsService gpsService,
    required MeshCoreConnection connection,
    required ApiQueueService apiQueue,
    required WakelockService wakelockService,
    required CooldownTimer cooldownTimer,
    required ManualPingCooldownTimer manualPingCooldownTimer,
    required RxWindowTimer rxWindowTimer,
    required DiscoveryWindowTimer discoveryWindowTimer,
    required String deviceId,
    TxTracker? txTracker,
    AudioService? audioService,
    this.shouldIgnoreRepeater,
    this.isRegionalCarpeaterKey,
    this.disableRssiFilter = false,
    int hopBytes = 1,
    int traceHopBytes = 1,
  })  : _driveResponders = driveResponders ?? <String>{},
        _gpsService = gpsService,
        _connection = connection,
        _apiQueue = apiQueue,
        _wakelockService = wakelockService,
        _cooldownTimer = cooldownTimer,
        _manualPingCooldownTimer = manualPingCooldownTimer,
        _rxWindowCountdown = rxWindowTimer,
        _discoveryWindowCountdown = discoveryWindowTimer,
        _deviceId = deviceId,
        _txTracker = txTracker,
        _audioService = audioService,
        _hopBytes = hopBytes,
        _traceHopBytes = traceHopBytes {
    if (continuingDrive != null) _stats = continuingDrive;
  }

  /// Get current ping statistics
  PingStats get stats => _stats;

  /// Check if auto-ping is enabled
  bool get autoPingEnabled => _autoPingEnabled;

  /// Never restore a lane whose Stop is waiting for an on-air window.
  bool get resumeAfterDrop =>
      _autoPingEnabled && !_pendingDisable && !_disposed;

  /// Check if a ping is currently in progress
  bool get pingInProgress => _pingInProgress;

  /// Check if Discovery Mode is active (direct requests and RX)
  bool get isPassiveMode => _passiveModeEnabled;

  /// Check if Hybrid Mode is active (alternates discovery + TX)
  bool get isHybridMode => _hybridModeEnabled;

  /// Check if Targeted Mode is active (zero-hop trace to specific repeater)
  bool get isTargetedMode => _targetedModeEnabled;

  /// Check if discovery tracker is currently listening
  bool get isDiscoveryListening => _discTracker?.isListening ?? false;

  /// An unanswered request is still pending until its listening window ends.
  DiscLogEntry? get pendingDiscovery => _lastDiscPing;

  /// Get current auto-ping interval in milliseconds
  int get autoPingIntervalMs => _autoPingIntervalMs;

  /// The earliest the next discovery can go out (see the field).
  @visibleForTesting
  DateTime? get earliestNextDiscoveryAt => _earliestNextDiscoveryAt;

  /// True while a sweep's scope runner is still working.
  bool get isScopeRunnerActive =>
      _currentScopeRunner != null && _scopeAfterFlood == null;

  /// Stops the live scope runner at once: nothing more goes on the air for
  /// it and its badge clears. Called by every stop path, and by the
  /// provider for the paths that end a session without passing through
  /// here (Offline Mode switch, zone transfer, disconnect).
  void cancelScopeRunner(String reason) {
    // A transfer may begin and end during the seven-second listen. Do not
    // ask about those responders from the new member or replacement session.
    _sweepCanAsk = false;
    _scopeAfterFlood = null;
    final runner = _currentScopeRunner;
    if (runner == null) return;
    // Cancel while it is still current, so its badge clears.
    runner.cancel(reason);
    _currentScopeRunner = null;
  }

  /// Hold new TX attempts while a replacement API session is being installed.
  /// Any TX already on air drains through its normal listening window first.
  void setSessionRecoveryInProgress(bool value) {
    _sessionRecoveryInProgress = value;
    // A background scope lookup can hold the radio longer than the named
    // scope command can wait. Let the lease finish its cleanup normally.
    if (value && wardrivingMinimumSeconds != null) {
      cancelScopeRunner('refreshing wardriving permission');
    }
    debugLog(
        '[SESSION] TX ${value ? 'held for session recovery' : 'released after session recovery'}');
    if (value) return;
    final held = _txHeldByRecovery;
    _txHeldByRecovery = false;
    if (!held) return;
    // A ping in flight will schedule its own next; the bow-out's full
    // interval stays as the backstop for anything else.
    if (!_autoPingEnabled || _passiveModeEnabled || _pingInProgress) return;
    debugLog('[SESSION] Re-arming the TX held by the recovery in '
        '${heldTxReleaseDelay.inSeconds}s');
    _rescheduleAutoLane(
        delayMs: heldTxReleaseDelay.inMilliseconds, heldTxLeg: true);
  }

  /// Wait until a transmitted TX has been queued with its original wire tag.
  Future<void> waitForTxWindow() async {
    await _txWindowCompletion?.future;
    await _settling;
  }

  /// Release the recovery gate exactly once when a TX window reaches any
  /// terminal state. A cancelled tracker has no timer callback to do this.
  void _completeTxWindowGate() {
    final completion = _txWindowCompletion;
    if (completion != null && !completion.isCompleted) {
      completion.complete();
    }
    _txWindowCompletion = null;
  }

  /// Check if a disable is pending (waiting for RX window to complete)
  bool get pendingDisable => _pendingDisable;

  /// Get current skip reason (for auto mode display)
  String? get skipReason => _skipReason;

  /// The deferred ping waiting on a fresh square, if any.
  BankedPingType? get bankedPing => _bankedPing;

  /// Drop the deferred ping.
  ///
  /// The provider calls this when Smart Pinging goes inactive. The lookup
  /// answers [RecentCoverage.clear] for every fix once it is off, which would
  /// otherwise release the bank on the next GPS tick.
  void clearBankedPing() {
    if (_bankedPing == null) return;
    debugLog('[PING] Banked ping dropped');
    _bankedPing = null;
  }

  /// Release the deferred ping if this fix has landed in a square with no
  /// recent coverage. Returns true when a ping was actually dispatched.
  ///
  /// Dispatched, not delivered: both send paths take their own fresh fix and
  /// re-validate, so a released ping can still be skipped inside the send.
  ///
  /// Called on every GPS tick (every 10 m of movement), so it returns on the
  /// first line in the ordinary case. The interval timer stays armed as the
  /// backstop until this cancels it.
  bool maybeSendBankedPing(Position position) {
    final banked = _bankedPing;
    if (banked == null) return false;
    if (!_autoPingEnabled || _targetedModeEnabled) return false;
    if (_pendingDisable || _pingInProgress) return false;
    if (_connection.currentStep != ConnectionStep.connected) return false;
    if (isInCooldown()) return false;

    // Checked here rather than trusted to the caller. The provider calls this
    // after its airborne early return, but _checkAirborne has fall-through
    // cases (a zone transfer in progress among them) that leave the latch set,
    // and the discovery send path has no airborne check of its own the way a
    // TX send does through canPing().
    if (_gpsService.isAirborne || !_isCurrentFix(position)) return false;

    // Only a definite 'clear' releases. 'unknown' means no tile has loaded
    // here and the interval tick already fails open; 'clear' is also the
    // answer once Smart Pinging is off, which is why the provider drops the
    // bank when the lookup goes inactive.
    if (checkRecentCoverage?.call(
            position.latitude, position.longitude, banked) !=
        RecentCoverage.clear) {
      return false;
    }
    if (!_bankedDistanceSatisfied(banked, position)) return false;
    if (_wardriving) {
      if (isDiscoveryListening || isScopeRunnerActive) return false;
      final attempt = _schedule.releaseHeld();
      if (attempt == null) return false;
      _bankedPing = null;
      _skipReason = null;
      unawaited(_runWardrivingAttempt(attempt));
      return true;
    }

    _bankedPing = null;
    _skipReason = null;
    _autoTimer?.cancel();
    _autoTimer = null;
    _discoveryTimer?.cancel();
    _discoveryTimer = null;

    // The provider mirrors our schedule in its own countdown, armed from
    // onAutoPingScheduled. This is the one path that cancels a pending
    // schedule without arming another, so it is the one path that has to say
    // so, or the mirror counts down to a deadline that no longer exists until
    // the released ping happens to arm a window.
    onAutoPingCancelled?.call();

    // Set rather than toggle: hybrid flips this in its timer callback, which
    // did not run on this path and has already flipped past the deferred
    // ping. Pinning it to the opposite of what fires keeps the alternation
    // right however many deferrals came before.
    if (banked == BankedPingType.discovery) {
      _nextPingIsDiscovery = false;
      debugLog('[DISC] Releasing banked discovery into a clear square');
      unawaited(_sendDiscoveryRequest());
    } else {
      _nextPingIsDiscovery = true;
      debugLog('[PING] Releasing banked TX ping into a clear square');
      unawaited(_sendAutoPing());
    }
    return true;
  }

  /// The banked ping still owes the minimum distance its own send path
  /// enforces. Releasing into a violation would only re-skip inside the send,
  /// resetting the countdown and spending a GPS read for nothing.
  bool _bankedDistanceSatisfied(BankedPingType banked, Position position) {
    if (banked == BankedPingType.tx) {
      return _gpsService.canPingAtPosition(position);
    }
    final last = _lastDiscoveryPosition;
    if (last == null) return true;
    return Geolocator.distanceBetween(
          last.latitude,
          last.longitude,
          position.latitude,
          position.longitude,
        ) >=
        _gpsService.configuredMinDistance;
  }

  /// Get the manual ping cooldown timer (for UI display)
  ManualPingCooldownTimer get manualPingCooldownTimer =>
      _manualPingCooldownTimer;

  /// Set auto-ping interval (15000, 30000, or 60000 ms)
  /// Reference: getSelectedIntervalMs() in wardrive.js
  void setAutoPingInterval(int intervalMs) {
    // Clamp to valid values: 15s, 30s, or 60s
    if (intervalMs == 15000 || intervalMs == 30000 || intervalMs == 60000) {
      _autoPingIntervalMs = intervalMs;
      debugLog('[PING] Auto-ping interval set to ${intervalMs}ms');
    } else {
      debugWarn('[PING] Invalid interval $intervalMs, defaulting to 30000ms');
      _autoPingIntervalMs = 30000;
    }

    if (_autoTimer != null && !_pingInProgress) {
      _autoTimer?.cancel();
      if (_hybridModeEnabled) {
        _scheduleNextHybridPing();
      } else if (_autoPingEnabled && !_passiveModeEnabled) {
        _scheduleNextAutoPing();
      }
    }
    if (_targetedTimer != null && !_pingInProgress && _targetedModeEnabled) {
      _targetedTimer?.cancel();
      _scheduleNextTargetedPing();
    }
  }

  /// Check if we can send a TX ping now
  PingValidation canPing() {
    // Check connection
    if (_connection.currentStep != ConnectionStep.connected) {
      return PingValidation.notConnected;
    }

    // Check if TX is allowed by API (zone capacity)
    if (checkTxAllowed?.call() == false) {
      return PingValidation.txNotAllowed;
    }

    // Check external antenna configuration
    if (checkExternalAntennaConfigured?.call() == false) {
      return PingValidation.externalAntennaRequired;
    }

    // Check power level configuration (for unknown devices)
    if (checkPowerLevelConfigured?.call() == false) {
      return PingValidation.powerLevelRequired;
    }

    // Check GPS status
    if (_gpsService.status != GpsStatus.locked) {
      debugLog('[PING] GPS status check failed: status=${_gpsService.status}, '
          'lastPosition=${_gpsService.lastPosition != null ? 'available' : 'null'}');
      return PingValidation.noGpsLock;
    }

    // Check GPS position
    final position = _gpsService.lastPosition;
    if (position == null) {
      return PingValidation.noGpsLock;
    }

    // Airborne block: the provider ends the session, this only closes the
    // few-second window before the transport is gone.
    if (_gpsService.isAirborne) {
      return PingValidation.airborne;
    }

    if (!_isCurrentFix(position)) return PingValidation.gpsDataStale;

    // Check GPS accuracy (< 100m)
    // Deliberately silent, like the other two validators. This runs on every
    // provider notify (ping_controls.dart reads it to enable the buttons), so
    // logging here wrote a line per second for as long as GPS stayed poor: 196
    // lines in four minutes, 20% of a reporter's whole debug file (#476). The
    // send paths log the blocking reason instead, once per real attempt.
    if (!_gpsService.isAccuracyAcceptableForPing(position)) {
      return PingValidation.gpsInaccurate;
    }

    // Note: Zone validation is now handled server-side by the API

    // Smart Pinging: a square that already has a recent bidir or disc result
    // defers. BEFORE the distance check so a fix that is both reports covered
    // (Deferred), not too close (Skipped): parked on already mapped ground
    // reads as held, not rate limited, and both Hybrid legs then agree. Banking
    // a too close ping is safe, since the release re-checks the 25 m rule
    // before it ever goes out. Only here (auto): manual pings always send.
    if (checkRecentCoverage?.call(
            position.latitude, position.longitude, BankedPingType.tx) ==
        RecentCoverage.covered) {
      return PingValidation.recentlyCovered;
    }

    // Check minimum distance from last ping
    if (!_gpsService.canPingAtPosition(position)) {
      return PingValidation.tooCloseToLastPing;
    }

    // Check cooldown (5 seconds between pings)
    final lastTx = _lastTxTime;
    if (lastTx != null) {
      final elapsed = clock.now().difference(lastTx);
      if (elapsed < _autoPingCooldown) {
        return PingValidation.cooldownActive;
      }
    }

    return PingValidation.valid;
  }

  /// Check if we can send a manual TX ping now
  /// Same as canPing() but WITHOUT the distance check and uses 15-second manual cooldown
  PingValidation canPingManual() {
    // Check connection
    if (_connection.currentStep != ConnectionStep.connected) {
      return PingValidation.notConnected;
    }

    // Manual pings share the session TX grant with Active and Hybrid.
    if (checkTxAllowed?.call() == false) {
      return PingValidation.txNotAllowed;
    }

    // Check external antenna configuration
    if (checkExternalAntennaConfigured?.call() == false) {
      return PingValidation.externalAntennaRequired;
    }

    // Check power level configuration (for unknown devices)
    if (checkPowerLevelConfigured?.call() == false) {
      return PingValidation.powerLevelRequired;
    }

    // Check GPS status
    if (_gpsService.status != GpsStatus.locked) {
      return PingValidation.noGpsLock;
    }

    // Check GPS position
    final position = _gpsService.lastPosition;
    if (position == null) {
      return PingValidation.noGpsLock;
    }

    // Airborne block: the provider ends the session, this only closes the
    // few-second window before the transport is gone.
    if (_gpsService.isAirborne) {
      return PingValidation.airborne;
    }

    // Check GPS accuracy (< 100m)
    if (!_gpsService.isAccuracyAcceptableForPing(position)) {
      return PingValidation.gpsInaccurate;
    }

    // NO distance check - removed for manual pings

    // 15-second manual cooldown check - use remainingMs for real-time accuracy
    // (isRunning depends on 500ms timer callback, remainingMs checks actual time)
    if (isInManualCooldown()) {
      return PingValidation.manualCooldownActive;
    }

    return PingValidation.valid;
  }

  /// Check if auto mode can be started (excludes distance check)
  /// Allows starting auto mode while stationary - pings will be skipped until user moves
  /// This is the same as canPing() but WITHOUT the tooCloseToLastPing check
  PingValidation canStartAutoMode() {
    // Check connection
    if (_connection.currentStep != ConnectionStep.connected) {
      return PingValidation.notConnected;
    }

    // Check if TX is allowed by API (zone capacity)
    if (checkTxAllowed?.call() == false) {
      return PingValidation.txNotAllowed;
    }

    // Check external antenna configuration
    if (checkExternalAntennaConfigured?.call() == false) {
      return PingValidation.externalAntennaRequired;
    }

    // Check power level configuration (for unknown devices)
    if (checkPowerLevelConfigured?.call() == false) {
      return PingValidation.powerLevelRequired;
    }

    // Check GPS status
    if (_gpsService.status != GpsStatus.locked) {
      return PingValidation.noGpsLock;
    }

    // Check GPS position
    final position = _gpsService.lastPosition;
    if (position == null) {
      return PingValidation.noGpsLock;
    }

    // Airborne block: the provider ends the session, this only closes the
    // few-second window before the transport is gone.
    if (_gpsService.isAirborne) {
      return PingValidation.airborne;
    }

    // A stationary phone can have a quiet position stream. Let the mode
    // start and check the age after each send requests a new fix.

    // Check GPS accuracy (< 100m)
    if (!_gpsService.isAccuracyAcceptableForPing(position)) {
      return PingValidation.gpsInaccurate;
    }

    // Note: Zone validation is now handled server-side by the API

    // NOTE: Skip distance check (tooCloseToLastPing) intentionally
    // Auto mode handles this by setting skipReason='too close' and scheduling next ping

    // Check cooldown (5 seconds between pings)
    final lastTx = _lastTxTime;
    if (lastTx != null) {
      final elapsed = clock.now().difference(lastTx);
      if (elapsed < _autoPingCooldown) {
        return PingValidation.cooldownActive;
      }
    }

    return PingValidation.valid;
  }

  /// Check if currently in cooldown period
  /// Reference: isInCooldown() in wardrive.js
  bool isInCooldown() {
    final lastTx = _lastTxTime;
    if (lastTx == null) return false;
    final elapsed = clock.now().difference(lastTx);
    return elapsed < _autoPingCooldown;
  }

  /// Get remaining cooldown seconds
  int getRemainingCooldownSeconds() {
    final lastTx = _lastTxTime;
    if (lastTx == null) return 0;
    final elapsed = clock.now().difference(lastTx);
    final remaining = _autoPingCooldown - elapsed;
    return remaining.inSeconds.clamp(0, _autoPingCooldown.inSeconds);
  }

  /// Clear the auto-ping cooldown (used during zone transfer to avoid blocking restart).
  void clearCooldown() {
    _lastTxTime = null;
  }

  /// Check if currently in manual ping cooldown period
  bool isInManualCooldown() {
    return wardrivingMinimumSeconds == null
        ? _manualPingCooldownTimer.remainingMs > 0
        : _schedule.cooldownMs > 0;
  }

  /// Get remaining manual cooldown seconds
  int getRemainingManualCooldownSeconds() {
    return wardrivingMinimumSeconds == null
        ? _manualPingCooldownTimer.remainingSec
        : (_schedule.cooldownMs / 1000).ceil();
  }

  /// Set when a deadline gate refused a transmission.
  ///
  /// Lets a caller tell "the radio never keyed up because I had already given
  /// up" apart from the ordinary reasons a send is skipped: cooldown, failed
  /// validation, no GPS. Only the former abandons a start or earns a spoken
  /// "took too long"; the rest keep their own reasons. Reset on entry to every
  /// gated path, so it always describes the send just attempted.
  bool _transmitAbortedByDeadline = false;

  bool get transmitAbortedByDeadline => _transmitAbortedByDeadline;

  /// Whether the surface waiting on this transmission has already given up.
  ///
  /// Call at the last suspension point before an RF send. Every send path here
  /// awaits a fresh GPS fix first, and that fix can outlive the deadline an
  /// external surface is holding a person on.
  bool _deadlinePassed(bool Function()? shouldAbortBeforeTransmit) {
    if (!(shouldAbortBeforeTransmit?.call() ?? false)) return false;
    _transmitAbortedByDeadline = true;
    debugLog('[PING] Deadline passed before transmit, not sending');
    return true;
  }

  /// Send a TX ping
  /// @param manual - Whether this is a manual ping (true) or auto ping (false)
  /// @param shouldAbortBeforeTransmit - Deadline gate for an external caller
  /// Returns true if ping was sent successfully
  /// Reference: sendPing() in wardrive.js
  Future<bool> sendTxPing({
    bool manual = true,
    bool Function()? shouldAbortBeforeTransmit,
  }) async {
    if (wardrivingMinimumSeconds != null) {
      if (!manual || !wardrivingManualReady) return false;
      final attempt = _schedule.manual();
      if (attempt == null) return false;
      return _runWardrivingAttempt(attempt, abort: shouldAbortBeforeTransmit);
    }
    return _sendTxPing(
        manual: manual, shouldAbortBeforeTransmit: shouldAbortBeforeTransmit);
  }

  Future<bool> _sendTxPing({
    required bool manual,
    bool Function()? shouldAbortBeforeTransmit,
    WardrivingAttempt? attempt,
  }) async {
    debugLog('[PING] sendTxPing called (manual=$manual)');
    _transmitAbortedByDeadline = false;

    // Guard: don't send pings if connection is not in connected state
    // Handles race where timer callback fires after reconnect started
    if (_connection.currentStep != ConnectionStep.connected) {
      debugLog(
          '[PING] Ignoring TX ping — not connected (step: ${_connection.currentStep})');
      return false;
    }

    if (_sessionRecoveryInProgress) {
      debugLog(
          '[SESSION] Ignoring TX ping while session recovery is installing');
      // The interval timer that fired this attempt is one-shot, and the
      // provider only releases the gate in a finally, so a tick that lands
      // during recovery would end the lane for the rest of the session with
      // the mode flags still reading enabled. Manual pings arm nothing.
      if (!manual) {
        _txHeldByRecovery = true;
        _rescheduleAutoLane();
      }
      return false;
    }

    // Early guard: prevent concurrent ping execution (critical for preventing BLE GATT errors)
    // Reference: state.pingInProgress check in wardrive.js
    if (_pingInProgress || _dispatch != null) {
      debugLog('[PING] Ping already in progress, ignoring duplicate call');
      return false;
    }
    _pingInProgress = true;
    _txWindowCompletion = Completer<void>();
    final epoch = _sendEpoch;
    final dispatch = _TxDispatch();
    final permit = _permit(
            manual ? RadioAction.manualFlood : RadioAction.autoFlood,
            epoch,
            shouldAbortBeforeTransmit)
        .requiring(() => !dispatch.cancelled);
    IssuedTag? reserved;
    final sessionId = getSessionId?.call();

    try {
      // Keep a manual tap available while stationary. Refresh an old fix
      // here, then check again before sending since a timeout returns cache.
      final cached = _gpsService.lastPosition;
      if (!manual || cached == null || !_isCurrentFix(cached)) {
        await _gpsService.getFreshPosition();

        // A force disable landed during the fetch. The flag is not ours any
        // more (see _sendEpoch), so it is left alone, and the mode flags are
        // not consulted: they may already say on again for a session that is
        // not this one.
        if (epoch != _sendEpoch) {
          debugLog('[PING] Session ended during the fresh fix, not sending');
          return false;
        }
        if (_sessionRecoveryInProgress) {
          debugLog(
              '[SESSION] Session recovery started during fresh fix, not sending');
          // Unlock before scheduling, as the validation skip path below does:
          // onAutoPingScheduled fires synchronously and a disable arriving
          // while this is still true latches as pending with no window to
          // drain it. A manual tap never schedules a retry.
          _pingInProgress = false;
          if (!manual) {
            _txHeldByRecovery = true;
            _rescheduleAutoLane();
          }
          return false;
        }

        // Same re-check the discovery and trace lanes make: canPing() below
        // re-reads the connection step and the airborne latch after this
        // suspension, but never whether auto mode is still on, and
        // forceDisableAutoPing turns it off without consulting anything in
        // flight. A manual ping can run outside an auto session.
        if (!manual && !_autoPingEnabled) {
          debugLog('[PING] Auto mode ended during the fresh fix, not sending');
          _pingInProgress = false;
          return false;
        }
      }

      // The transport parks a non-sign write behind an in-progress sign, and
      // that wait is unbounded. It would happen inside the send call below,
      // after the TxPing record exists and past everything checkable here. Take
      // it now, while abandoning still costs nothing.
      if (shouldAbortBeforeTransmit != null) {
        await _connection.awaitWritableState();
      }

      // Avoid a reservation if the caller already gave up. The radio permit
      // checks the deadline again after the durable reservation and gates.
      if (_deadlinePassed(shouldAbortBeforeTransmit)) {
        _pingInProgress = false;
        return false;
      }

      // Use different validation and cooldown for manual vs auto pings
      if (manual) {
        // Manual ping: 15-second cooldown, no distance check
        if (isInManualCooldown()) {
          final remainingSec = getRemainingManualCooldownSeconds();
          debugLog(
              '[PING] Manual ping blocked by cooldown (${remainingSec}s remaining)');
          _pingInProgress = false;
          return false;
        }

        final fix = _gpsService.lastPosition;
        final validation = fix != null && !_isCurrentFix(fix)
            ? PingValidation.gpsDataStale
            : canPingManual();
        if (validation != PingValidation.valid) {
          debugLog('[PING] Manual ping blocked by validation: $validation');
          _pingInProgress = false;
          return false;
        }
      } else {
        // Auto ping: 5-second cooldown, 25m distance check
        // This fixes a race condition where disabling Active Mode during cooldown
        // could still trigger an auto-ping from a late RX window timer callback
        if (isInCooldown()) {
          final remainingSec = getRemainingCooldownSeconds();
          debugLog(
              '[PING] Auto ping blocked by cooldown (${remainingSec}s remaining)');
          _pingInProgress = false;
          return false;
        }

        final validation = canPing();
        if (validation != PingValidation.valid) {
          // Unlock BEFORE scheduling. onAutoPingScheduled fires synchronously
          // and the idle auto-stop hangs off it, so a disable arriving while
          // this is still true latches as pending and never drains (a skipped
          // ping arms no RX window). Matches _sendDiscoveryRequest's ordering.
          _pingInProgress = false;
          // Logged here rather than inside canPing(), which the UI calls on
          // every notify. Once per real attempt, matching the manual path.
          debugLog('[PING] Auto ping blocked by validation: $validation');
          // For auto mode, schedule next attempt if distance check failed
          if (_autoPingEnabled && (!_passiveModeEnabled || attempt != null)) {
            if (validation == PingValidation.tooCloseToLastPing) {
              _skipReason = 'too close';
            } else if (validation == PingValidation.recentlyCovered) {
              _skipReason = skipReasonRecentlyCovered;
              // Hold the ping rather than drop it. Released by
              // maybeSendBankedPing() on the first fix in a fresh square.
              if (attempt != null) _schedule.hold(attempt);
              _bankedPing = BankedPingType.tx;
              debugLog('[PING] TX ping deferred, banked for a clear square');
              final held = _gpsService.lastPosition;
              if (held != null) {
                _recordSkip();
                onPingDeferred?.call(
                    held.latitude, held.longitude, BankedPingType.tx);
              }
            } else {
              // Anything else clears it, so a stale "recently covered" from
              // the previous attempt cannot ride into the countdown and the
              // Live Activity.
              _skipReason = null;
            }
            if (attempt != null) {
              _armWardrivingTimer();
            } else if (_hybridModeEnabled) {
              _scheduleNextHybridPing();
            } else {
              _scheduleNextAutoPing();
            }
          }
          return false;
        }
      }

      // Clear skip reason on successful validation
      _skipReason = null;
      _bankedPing = null;

      final position = _gpsService.lastPosition;
      if (position == null) {
        debugError('[PING] No GPS position available');
        _pingInProgress = false;
        return false;
      }
      if (!manual) {
        debugLog('[PING] Auto TX passed validation, smart ping: '
            '${_smartPingVerdict(position, BankedPingType.tx)}');
      }
      final reported = getPowerLevel?.call();
      final txPowerDbm = reported == null
          ? (_connection.deviceModel?.powerDbm ?? 22)
          : outputDbm(reported);

      // Capture the privacy choice and applied route before reserving a
      // counter. A parked write must still match this exact drive and fix.
      final codec = _connection.mappingCodec;
      final width = _hopBytes;
      if (codec == null || width < 1 || width > 3) {
        throw const TransmissionPaused();
      }
      final broadcastCoords =
          attempt == null && (getBroadcastCoords?.call() ?? false);
      if (sessionId == null || sessionId.isEmpty || !permit.allowed()) {
        throw const TransmissionPaused();
      }
      if ((getPingCounter?.call() ?? 0) >= 2047) {
        _pingInProgress = false;
        onSessionLimitReached?.call();
        return false;
      }
      final noiseFloor = _connection.lastNoiseFloor;
      final timestamp = clock.now().millisecondsSinceEpoch ~/ 1000;
      final altitude = _gpsService.fixAltitudeOf(position);
      _dispatch = dispatch;
      reserved = await reserveTag?.call(
          sessionId,
          (issued) => ApiQueueItem.fromTx(
                latitude: position.latitude,
                longitude: position.longitude,
                heardRepeats: 'None',
                timestamp: timestamp,
                externalAntenna: getExternalAntenna?.call() ?? false,
                noiseFloor: noiseFloor,
                power: reported,
                pingCounter: issued.counter,
                wireTag: issued.bare,
                altitude: altitude.meters,
                altitudeRef: altitude.wireReference,
                altitudeAccuracy: altitude.accuracy,
                autoMode: _apiQueue.autoModeGetter?.call(),
                radioFreq: _apiQueue.radioConfigGetter?.call(),
              ));
      if (reserved == null || sessionId != getSessionId?.call()) {
        throw const TransmissionPaused();
      }
      final txPingCounter = reserved.counter;
      if (txPingCounter == 2047) _exhaustedSession = sessionId;
      final txWireTag = reserved.bare;
      final packet = codec.encode(
          broadcastCoords
              ? '$txWireTag:${position.latitude.toStringAsFixed(5)},${position.longitude.toStringAsFixed(5)}'
              : txWireTag,
          timestamp);

      // Everything below runs in [goingOut], which the connection calls once
      // the frame is past every write gate (a sign, a scope lease) and just
      // before the transport write. A TX parked behind a lease for up to 4 s
      // therefore neither spends its echo window waiting nor records a send
      // time from before it went out, and tracking is still armed before the
      // radio can hear an echo.
      void goingOut() {
        // A cancelled preflight must not re-arm a shared tracker.
        if (epoch != _sendEpoch) return;

        // Create TX ping record FIRST so it's available for echo callbacks
        final txPing = TxPing(
          latitude: position.latitude,
          longitude: position.longitude,
          power: txPowerDbm,
          timestamp: clock.now(),
          deviceId: _deviceId,
          heardRepeaters: [], // Will be populated dynamically as echoes arrive
        );

        // Store reference for updating with heard repeaters
        _lastTxPing = txPing;
        debugLog('[PING] Created TxPing, ready for echo tracking');

        // Notify immediately so TxLogEntry exists BEFORE echoes arrive
        // This fixes timing issue where echoes arrived before onTxPing was called
        onTxPing?.call(txPing);

        if (_txTracker != null) {
          debugLog('[PING] Starting TX echo tracking');

          // Wire up real-time echo callback before starting tracking
          final txTracker = _txTracker;
          txTracker.onEchoReceived = (repeaterId, snr, rssi, isNew) {
            debugLog(
                '[PING] onEchoReceived callback fired: $repeaterId, SNR=$snr, RSSI=$rssi, isNew=$isNew');
            final txPing = _lastTxPing;
            if (txPing != null) {
              final repeater = HeardRepeater(
                repeaterId: repeaterId,
                snr: snr,
                rssi: rssi,
                seenCount: txTracker.repeaters[repeaterId]?.seenCount ?? 1,
              );

              if (isNew) {
                // Add new repeater to the list
                txPing.heardRepeaters.add(repeater);
                debugLog(
                    '[PING] Real-time: Added new repeater $repeaterId (SNR: $snr) - total: ${txPing.heardRepeaters.length}');
              } else {
                // Update existing repeater's SNR if better
                final idx = txPing.heardRepeaters
                    .indexWhere((r) => r.repeaterId == repeaterId);
                if (idx >= 0) {
                  txPing.heardRepeaters[idx] = repeater;
                  debugLog(
                      '[PING] Real-time: Updated repeater $repeaterId (SNR: $snr)');
                }
              }

              // Notify for real-time UI updates
              debugLog(
                  '[PING] Calling onEchoReceived callback (callback=${onEchoReceived != null ? "SET" : "NULL"})');
              onEchoReceived?.call(txPing, repeater, isNew);
              debugLog('[PING] onEchoReceived callback completed');
            } else {
              debugWarn('[PING] onEchoReceived: _lastTxPing is null!');
            }
          };

          txTracker.onMultiHopEchoReceived =
              (repeaterId, snr, rssi, pathHops, isNew) {
            debugLog(
                '[PING] Multi-hop echo: $repeaterId, SNR=$snr, hops=${pathHops.length}, isNew=$isNew');
            final txPing = _lastTxPing;
            if (txPing != null) {
              final repeater = HeardRepeater(
                repeaterId: repeaterId,
                snr: snr,
                rssi: rssi,
                seenCount:
                    txTracker.multiHopRepeaters[repeaterId]?.seenCount ?? 1,
                pathHops: pathHops,
              );

              if (isNew) {
                txPing.heardRepeaters.add(repeater);
              } else {
                final idx = txPing.heardRepeaters.indexWhere(
                    (r) => r.repeaterId == repeaterId && r.pathHops != null);
                if (idx >= 0) {
                  txPing.heardRepeaters[idx] = repeater;
                }
              }

              onMultiHopEchoReceived?.call(
                  txPing, repeaterId, snr, rssi, pathHops, isNew);
            }
          };

          txTracker.startTracking(
            payload: packet.group,
            windowDuration: _rxListeningWindow,
          );
        } else {
          debugWarn('[PING] TX tracking not available');
        }

        // Play transmit sound immediately before sending
        _audioService?.playTransmitSound();
      }

      var confirmed = false;
      int? submittedAt;
      final guarded = permit
          .requiring(() =>
              getSessionId?.call() == sessionId &&
              checkTxAllowed?.call() != false &&
              (attempt == null
                  ? (getBroadcastCoords?.call() ?? false) == broadcastCoords
                  : (dispatch.submitted || _schedule.canDispatch(attempt)) &&
                      !isDiscoveryListening &&
                      (manual ? canPingManual() : canPing()) ==
                          PingValidation.valid) &&
              _hopBytes == width &&
              _isCurrentFix(position) &&
              identical(codec, _connection.mappingCodec))
          .trackingSubmission(() {
        if (attempt != null) {
          if (!_schedule.beginDispatch(attempt)) {
            throw const TransmissionPaused();
          }
          submittedAt = wardrivingClock();
        }
        goingOut();
        dispatch.submitted = true;
      });
      try {
        await dispatch.wait(guarded
            .dispatch(() => _connection.sendPing(packet, hopBytes: width)));
        confirmed = true;
      } on TransmissionPaused {
        rethrow;
      } catch (_) {
        if (!dispatch.submitted || dispatch.cancelled || epoch != _sendEpoch) {
          rethrow;
        }
        // The transport may have delivered the packet. Keep its echo
        // window, position and cooldown, then settle the same counter once.
        debugWarn('[PING] Delivery uncertain after submission');
      }

      if (attempt != null) {
        _schedule.sent(attempt, submittedAtMs: submittedAt);
        if (!_disposed) _manualPingCooldownTimer.start(_schedule.cooldownMs);
      }

      // A force teardown can land while BLE is awaiting its sent confirmation.
      // The radio may have accepted the packet, but this stale send must not
      // create a listening window or enqueue its old wire tag afterwards.
      // Only stop a tracker that still names this exact payload: a newer epoch
      // may have started tracking its own packet on the shared tracker.
      if (dispatch.cancelled || epoch != _sendEpoch) {
        if (identical(_txTracker?.sentPayload, packet.group)) {
          _txTracker?.stopTracking();
        }
        await _settleInterrupted(sessionId, txPingCounter, _heardSoFar());
        debugLog('[PING] Session ended during BLE send, not arming TX window');
        return false;
      }

      // Mark ping time and position
      if (attempt == null) _lastTxTime = clock.now();
      _gpsService.markPingPosition(position);

      // Scoped sends have already started the shared cooldown at submission.
      if (attempt == null) {
        if (manual) {
          _manualPingCooldownTimer.start(_manualPingCooldown.inMilliseconds);
        } else {
          _cooldownTimer.start(_autoPingCooldown.inMilliseconds);
        }
      }

      // Store TX context for queueing after RX window ends
      // TX entry is queued AFTER RX window so heard_repeats can be populated
      _pendingSession = sessionId;
      _pendingTxTimestamp = timestamp;
      _pendingTxNoiseFloor = noiseFloor;
      _pendingTxPingCounter = txPingCounter;
      _pendingTxWireTag = txWireTag;

      // Start RX listening window (TX will be queued when window ends)
      _startRxListeningWindow(position);

      // Note: TX entry is queued after 6-second RX window in _endRxListeningWindow()
      // The 15-second batch timer in ApiQueueService handles regular uploads

      // Update stats
      _stats = _stats.copyWith(txCount: _stats.txCount + 1,
          scopedSends: _stats.scopedSends + (ServerConfig.isAlpha && confirmed && attempt != null ? 1 : 0));
      onStatsUpdated?.call(_stats);

      debugLog('[PING] Ping sent successfully');
      return true;
    } catch (e) {
      if (reserved != null && sessionId != null && finishTag != null) {
        // A pre-dispatch refusal consumes the counter without recording a
        // fictitious transmission. A transport failure is ambiguous.
        final possible = dispatch.submitted && e is! TransmissionPaused;
        if (dispatch.submitted && epoch == _sendEpoch) {
          _txTracker?.stopTracking();
        }
        await _settleInterrupted(
            sessionId, reserved.counter, possible ? _heardSoFar() : null);
      }
      if (epoch != _sendEpoch) return false;
      if (!manual && !_pendingDisable) _rescheduleAutoLane();
      debugLog('[PING] Ping operation failed: ${e.runtimeType}');
      _pingInProgress = false;
      return false;
    } finally {
      if (identical(_dispatch, dispatch)) _dispatch = null;
      dispatch.finish();
      // A ping that ended without arming an RX window (validation skip, no
      // GPS, failed send, any early return above) is the end of the lifecycle
      // a queued disable was waiting on. Drain it here rather than leaving it
      // for the timeout backstop, which locked the controls for the whole
      // 12s wait (#496). A successful send leaves _pingInProgress true until
      // _endRxListeningWindow, which does its own drain.
      if (!_pingInProgress && _pendingDisable) {
        await _executePendingDisable('ping ended without RX window');
      }
      if (!_pingInProgress) _completeTxWindowGate();
    }
  }

  /// Start the 5-second RX listening window after TX
  /// Note: TxTracker handles the actual echo tracking, we just manage the countdown UI
  void _startRxListeningWindow(Position txPosition) {
    // Cancel previous timer
    _rxWindowTimer?.cancel();

    // Start RX window countdown display (5 seconds)
    _rxWindowCountdown.start(_rxListeningWindow.inMilliseconds);

    // Set timer for window end
    _rxWindowTimer = Timer(_rxListeningWindow, () {
      _endRxListeningWindow(txPosition);
    });
  }

  /// End RX listening window and finalize results from TxTracker
  /// Reference: setTimeout callback at RX_LOG_LISTEN_WINDOW_MS in wardrive.js
  Future<void> _endRxListeningWindow(Position txPosition) async {
    debugLog('[PING] RX listening window ended');
    _rxWindowCountdown.stop();

    // Format heard_repeats string from TxTracker results
    // Format: "4e(12.25),77(12.25)" or "None" if no echoes
    String heardRepeats = 'None';

    final txTracker = _txTracker;
    final txSuccess = txTracker != null && txTracker.repeaters.isNotEmpty;
    if (txSuccess) {
      debugLog(
          '[PING] TxTracker collected ${txTracker.repeaters.length} repeater echoes');

      // Format heard_repeats: "repeaterId(snr),repeaterId(snr)"
      // Reference: buildHeardRepeatsString() in wardrive.js
      final repeaterStrings = <String>[];
      for (final entry in txTracker.repeaters.entries) {
        final repeaterId = entry.key;
        final echo = entry.value;
        // Format SNR with 2 decimal places, or "null" for CARpeater pass-through
        repeaterStrings.add(echo.snr != null
            ? '$repeaterId(${echo.snr!.toStringAsFixed(2)})'
            : '$repeaterId(null)');
        debugLog('[PING] Heard repeater: $repeaterId, SNR=${echo.snr}');
      }
      heardRepeats = repeaterStrings.join(',');

      // Update RX count stat for the echoes heard
      _stats =
          _stats.copyWith(rxCount: _stats.rxCount + txTracker.repeaters.length);
      onStatsUpdated?.call(_stats);
    } else {
      debugLog('[PING] No repeater echoes detected during listening window');
    }

    // Collect multi-hop echo data for the onTxWindowComplete callback
    final multiHopEchoes = <({
      String repeaterId,
      double? snr,
      int? rssi,
      List<String> pathHops
    })>[];
    if (txTracker != null && txTracker.multiHopRepeaters.isNotEmpty) {
      for (final entry in txTracker.multiHopRepeaters.entries) {
        final echo = entry.value;
        multiHopEchoes.add((
          repeaterId: echo.repeaterId,
          snr: echo.snr,
          rssi: echo.rssi,
          pathHops: echo.pathHops,
        ));
      }
    }

    // Notify about TX window completion for noise floor graph
    onTxWindowComplete?.call(txSuccess, multiHopEchoes);

    // Queue TX entry with heard_repeats AFTER RX window ends
    final txTimestamp = _pendingTxTimestamp;
    final lastTag = _pendingTxPingCounter == 2047;
    if (txTimestamp != null) {
      final fixAltitude = _gpsService.fixAltitudeOf(txPosition);
      _txWindowFinalizing = true;
      try {
        try {
          if (finishTag != null) {
            await finishTag!(
                _pendingSession!, _pendingTxPingCounter!, heardRepeats);
          } else {
            await _apiQueue.enqueueTx(
              latitude: txPosition.latitude,
              longitude: txPosition.longitude,
              heardRepeats: heardRepeats,
              timestamp: txTimestamp,
              externalAntenna: getExternalAntenna?.call() ?? false,
              noiseFloor: _pendingTxNoiseFloor,
              power: getPowerLevel?.call(),
              pingCounter: _pendingTxPingCounter,
              wireTag: _pendingTxWireTag,
              altitude: fixAltitude.meters,
              altitudeRef: fixAltitude.wireReference,
              altitudeAccuracy: fixAltitude.accuracy,
            );
          }
          debugLog('[PING] Queued TX entry with heard_repeats: $heardRepeats');
        } catch (e) {
          // ApiQueueService normally handles Hive recovery itself. This final
          // guard still releases a recovery waiter if a replacement queue throws.
          debugError('[PING] Failed to queue TX after RX window: $e');
        }

        // Queue multi-hop echoes as individual RX API entries
        if (multiHopEchoes.isNotEmpty) {
          for (final echo in multiHopEchoes) {
            final rxHeardRepeats = echo.snr != null
                ? '${echo.repeaterId}(${echo.snr!.toStringAsFixed(2)})'
                : '${echo.repeaterId}(null)';
            _apiQueue.enqueueRx(
              latitude: txPosition.latitude,
              longitude: txPosition.longitude,
              heardRepeats: rxHeardRepeats,
              timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              repeaterId: echo.repeaterId,
              externalAntenna: getExternalAntenna?.call() ?? false,
              noiseFloor: _pendingTxNoiseFloor,
              power: getPowerLevel?.call(),
              altitude: fixAltitude.meters,
              altitudeRef: fixAltitude.wireReference,
              altitudeAccuracy: fixAltitude.accuracy,
            );
          }
          debugLog(
              '[PING] Queued ${multiHopEchoes.length} multi-hop echoes as RX');
        }
      } finally {
        _pendingTxTimestamp = null;
        _pendingTxNoiseFloor = null;
        _pendingTxPingCounter = null;
        _pendingTxWireTag = null;
        _txWindowFinalizing = false;
        _completeTxWindowGate();
      }
    }

    // Unlock ping controls immediately (don't wait for API)
    // Reference: unlockPingControls("after RX listening window completion") in wardrive.js
    _pingInProgress = false;

    if (lastTag && !_disposed && getSessionId?.call() == _pendingSession) {
      await onSessionLimitReached?.call();
      return;
    }
    // After RX window ends, check if disable was requested during the window
    if (_pendingDisable) {
      await _executePendingDisable('after RX window');
      return; // Don't schedule next auto ping
    }

    // Only a completed flood listen can release this sweep's scope checks.
    // The runner still enforces its absolute stop at the next Discovery.
    final afterFlood = _scopeAfterFlood;
    _scopeAfterFlood = null;
    afterFlood?.complete();

    // Schedule next ping based on mode
    // The cooldown check prevents scheduling when user disabled auto mode during RX window
    // (the cooldown timer started when auto mode was disabled)
    // Reference: scheduleNextAutoPing() called after RX window in wardrive.js
    if (_autoPingEnabled && !isInCooldown()) {
      if (_hybridModeEnabled) {
        debugLog(
            '[HYBRID] Scheduling next hybrid ping after RX window completion');
        _scheduleNextHybridPing();
      } else if (!_passiveModeEnabled) {
        debugLog(
            '[ACTIVE MODE] Scheduling next auto ping after RX window completion');
        _scheduleNextAutoPing();
      }
    } else if (isInCooldown()) {
      debugLog('[PING] Skipping auto-ping scheduling - cooldown active');
    }

    // TxTracker automatically stops after window duration
  }

  /// Re-arm the TX auto lane after an attempt that bowed out without
  /// scheduling anything itself.
  ///
  /// Every interval timer here is one-shot, so an auto attempt that returns
  /// early with nothing armed ends the lane for the rest of the session while
  /// the mode flags still read enabled. Hybrid or Active is chosen exactly as
  /// the validation skip path chooses it.
  ///
  /// [delayMs] replaces the interval (the held-TX re-arm). [heldTxLeg] names
  /// the leg: in Hybrid the TX leg that bowed out is the one that runs, so
  /// the alternation is unchanged. The flag is forced because the two
  /// bow-out sites disagree on it: at the gate before the send it still
  /// reads TX, while after the fresh fix the timer callback has already
  /// flipped it to discovery when it dispatched the TX.
  void _rescheduleAutoLane({int? delayMs, bool heldTxLeg = false}) {
    if (!_autoPingEnabled || _passiveModeEnabled) return;
    if (_hybridModeEnabled) {
      if (heldTxLeg) _nextPingIsDiscovery = false;
      _scheduleNextHybridPing(delayMs: delayMs);
    } else {
      _scheduleNextAutoPing(delayMs: delayMs);
    }
  }

  /// Why Smart Pinging let a send through, for the send log: 'inactive'
  /// (off, or no zone), 'unknown' (no tile loaded here, fails open), 'clear'
  /// or 'no lookup' (not wired).
  String _smartPingVerdict(Position position, BankedPingType kind) {
    final check = checkRecentCoverage;
    if (check == null) return 'no lookup';
    if (isRecentCoverageActive?.call() == false) return 'inactive';
    return check(position.latitude, position.longitude, kind).name;
  }

  /// Schedule next auto ping after interval
  /// Reference: scheduleNextAutoPing() in wardrive.js
  void _scheduleNextAutoPing({int? delayMs}) {
    if (_disposed || !_autoPingEnabled || _passiveModeEnabled) {
      debugLog(
          '[ACTIVE MODE] Not scheduling next auto ping - auto mode not running or Discovery Mode');
      return;
    }

    // Clear any existing timer to prevent accumulation (CRITICAL: prevents duplicate timers)
    // Reference: clearTimeout(state.autoTimerId) in wardrive.js
    _autoTimer?.cancel();
    _autoTimer = null;

    final waitMs = delayMs ?? _autoPingIntervalMs;
    debugLog('[ACTIVE MODE] Scheduling next auto ping in ${waitMs}ms');

    // Start countdown display (with skip reason if applicable)
    // The AutoPingTimer in countdown_timer_service.dart handles the display
    onAutoPingScheduled?.call(waitMs, _skipReason);

    // That callback runs synchronously and can stop auto mode (the idle
    // auto-stop hangs off it), which cancels _autoTimer. Re-check so we don't
    // re-arm a timer the stop just cleared.
    if (!_autoPingEnabled || _passiveModeEnabled) {
      debugLog(
          '[ACTIVE MODE] Auto mode stopped while scheduling, not arming timer');
      return;
    }

    // Schedule the next ping
    _autoTimer = Timer(Duration(milliseconds: waitMs), () {
      if (_disposed) return;
      debugLog('[ACTIVE MODE] Auto ping timer fired');

      // Guard: connection may have dropped since timer was scheduled
      if (_connection.currentStep != ConnectionStep.connected) {
        debugLog('[ACTIVE MODE] Not connected, ignoring timer');
        return;
      }
      // Double-check guards before sending ping
      if (!_autoPingEnabled || _passiveModeEnabled) {
        debugLog('[ACTIVE MODE] Auto mode no longer running, ignoring timer');
        return;
      }
      if (_pingInProgress) {
        debugLog('[ACTIVE MODE] Ping already in progress, ignoring timer');
        return;
      }

      // Clear skip reason before next attempt
      _skipReason = null;
      debugLog('[ACTIVE MODE] Sending auto ping');
      _sendAutoPing();
    });

    debugLog('[ACTIVE MODE] New timer scheduled');
  }

  /// Callback for auto ping scheduling (for UI countdown display)
  void Function(int intervalMs, String? skipReason)? onAutoPingScheduled;

  /// The other half of [onAutoPingScheduled]: a pending schedule was dropped
  /// and no replacement was armed. Fired only from [maybeSendBankedPing]; every
  /// other teardown already stops the mirrored countdown on the provider side.
  void Function()? onAutoPingCancelled;

  /// Helper to send auto ping with error handling (avoids catchError type issues)
  Future<void> _sendAutoPing() async {
    try {
      await sendTxPing(manual: false);
    } catch (e) {
      debugLog('[ACTIVE MODE] Auto ping error: $e');
    }
  }

  /// Helper to send initial auto ping with error handling
  Future<void> _sendInitialAutoPing({
    bool Function()? shouldAbortBeforeTransmit,
  }) async {
    try {
      await sendTxPing(
        manual: false,
        shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
      );
    } catch (e) {
      debugLog('[ACTIVE MODE] Initial auto ping error: $e');
      // Even on error, schedule next ping
      _scheduleNextAutoPing();
    }
  }

  /// Enable Active Mode (timer-based auto ping), Discovery Mode (direct requests),
  /// Hybrid Mode, or Targeted Mode (zero-hop trace)
  /// Reference: startAutoPing() in wardrive.js
  /// @param passiveMode - If true, schedule direct discovery requests without flooding.
  /// @param hybridMode - If true, alternates discovery + TX pings each interval
  /// @param targetedMode - If true, sends trace path to specific repeater
  /// @param targetRepeaterId - Repeater ID hex string (required when targetedMode=true)
  /// @param shouldAbortBeforeTransmit - Deadline gate for an external caller
  ///
  /// The gate lets an external surface holding a person on a deadline (Siri)
  /// abandon the start if that deadline passes before the session's first
  /// transmission. A session must never come up after the surface has already
  /// reported that it did not.
  Future<bool> enableAutoPing({
    bool restore = false,
    bool passiveMode = false,
    bool hybridMode = false,
    bool targetedMode = false,
    String? targetRepeaterId,
    bool Function()? shouldAbortBeforeTransmit,
  }) async {
    debugLog(
        '[AUTO] enableAutoPing called (passiveMode=$passiveMode, hybridMode=$hybridMode, targetedMode=$targetedMode)');

    if (_autoPingEnabled) {
      debugLog('[AUTO] Auto mode already enabled');
      return false;
    }

    if (wardrivingMinimumSeconds != null &&
        !targetedMode &&
        (!passiveMode || hybridMode)) {
      return false;
    }

    // Targeted mode requires a repeater ID
    if (targetedMode &&
        (targetRepeaterId == null || targetRepeaterId.isEmpty)) {
      debugLog('[AUTO] Targeted mode requires a repeater ID');
      return false;
    }

    // Check if we're in cooldown (can't start during cooldown)
    // The provider checks the shared cooldown for all modes. This service
    // also checks its own TX cooldown for Active, Hybrid and Trace.
    // Reference: isInCooldown() check in startAutoPing() in wardrive.js
    if (!passiveMode && isInCooldown()) {
      final remainingSec = getRemainingCooldownSeconds();
      debugLog('[AUTO] Start blocked by cooldown (${remainingSec}s remaining)');
      return false;
    }

    // Clean up any existing auto-ping timer
    _autoTimer?.cancel();
    _autoTimer = null;

    // Clear any previous skip reason
    _skipReason = null;
    _bankedPing = null;
    _transmitAbortedByDeadline = false;

    if (ServerConfig.isAlpha && !restore) {
      _driveResponders.clear();
      _stats = _stats.copyWith(discovery: const DiscoveryTotals(), scopedSends: 0, skipped: 0);
      onStatsUpdated?.call(_stats);
    }
    _autoPingEnabled = true;
    _passiveModeEnabled = passiveMode;
    _hybridModeEnabled = hybridMode;
    _txHeldByRecovery = false;
    _targetedModeEnabled = targetedMode;
    _nextPingIsDiscovery = true; // Always start hybrid with discovery

    if (targetedMode) {
      _targetRepeaterId = targetRepeaterId;
    }

    // Enable wake lock to keep screen on during auto mode
    // Reference: acquireWakeLock() in wardrive.js
    debugLog('[AUTO] Acquiring wake lock for auto mode');
    await _wakelockService.enable();

    if (targetedMode) {
      // Targeted Mode: send trace path to specific repeater
      debugLog(
          '[TARGETED] Targeted Mode started - tracing repeater $targetRepeaterId');
      await _startTargetedMode(shouldAbortBeforeTransmit, restore: restore);
    } else if (hybridMode) {
      // Hybrid Mode: set up discovery infrastructure, then start with discovery
      debugLog(
          '[HYBRID] Hybrid Mode started - alternating discovery + TX pings');
      await _startDiscoveryMode(
        shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
      );
      // First ping was discovery, so next should be TX
      _nextPingIsDiscovery = false;
    } else if (passiveMode) {
      // Discovery Mode: send discovery requests instead of TX pings
      debugLog('[DISCOVERY MODE] Started zero-hop discovery');
      await _startDiscoveryMode(
        restore: restore,
        shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
      );
    } else {
      // Active Mode: send first ping immediately, then schedule timer
      // Reference: sendPing(false) called immediately in startAutoPing() in wardrive.js
      debugLog('[ACTIVE MODE] Sending initial auto ping');
      if (shouldAbortBeforeTransmit == null) {
        _sendInitialAutoPing();
      } else {
        // Awaited only on the deadline-carrying path, so the ordinary start
        // keeps returning as soon as the first ping is on its way.
        await _sendInitialAutoPing(
          shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
        );
      }
    }

    if (_transmitAbortedByDeadline) {
      await _abandonAutoPingStart();
      return false;
    }

    return true;
  }

  /// Unwind a start whose deadline passed before the first transmission.
  ///
  /// Mirrors the teardown in [disableAutoPing] without its cooldown and
  /// pending-disable handling: nothing was transmitted, so there is no RX
  /// window to let finish and no cooldown to earn.
  Future<void> _abandonAutoPingStart() async {
    debugLog('[AUTO] Abandoning start: caller gave up before first transmit');
    _autoTimer?.cancel();
    _autoTimer = null;
    _skipReason = null;
    _bankedPing = null;

    if (_passiveModeEnabled || _hybridModeEnabled) {
      // Nothing was transmitted, so this unwind leaves the lane as it found
      // it. Clearing the anchor here would hand the next start a free
      // discovery on ground the previous session already covered.
      _stopDiscoveryMode(keepDistanceAnchor: true);
    }
    if (_targetedModeEnabled) {
      _stopTargetedMode();
    }

    _autoPingEnabled = false;
    _passiveModeEnabled = false;
    _hybridModeEnabled = false;
    _targetedModeEnabled = false;
    _nextPingIsDiscovery = true;

    await _wakelockService.disable();
  }

  /// Disable auto-ping mode
  /// Reference: stopAutoPing() and stopRxAuto() in wardrive.js
  Future<bool> disableAutoPing() async {
    debugLog('[PING] disableAutoPing called');

    if (!_autoPingEnabled) {
      debugLog('[PING] Auto mode not enabled');
      return true;
    }

    // A disable is already parked. Say yes and change nothing: the stop the
    // caller wants is under way, and the window that will drain it is already
    // counting.
    //
    // Falling through here was destructive rather than merely redundant. The
    // branch below only parks a disable while a ping is IN FLIGHT, and a
    // discovery clears that flag the moment it arms its listening window, so a
    // second call landed in the immediate teardown, which disposes the tracker
    // without firing its window completion, the one thing that drains
    // `_pendingDisable`. Auto mode was then off inside this service and still
    // on in the provider, with no cooldown, no RX-logger stop and the
    // foreground service still running, until the 12 second backstop fired.
    // The external Stop lane and the idle auto-stop are the callers that can
    // still arrive here (every in-app button is gated on the flag); guarding
    // it here rather than only at those keeps any future caller safe.
    // `forceDisableAutoPing` remains the way to override a parked disable.
    if (_pendingDisable) {
      debugLog('[PING] Disable already pending, letting it drain');
      return true;
    }

    // If ping is in progress (sending or listening), queue the disable
    // Let the RX window complete naturally, then disable + start cooldown
    if (_pingInProgress || (_wardriving && isDiscoveryListening)) {
      debugLog('[PING] Ping in progress, queuing disable for after RX window');
      _automaticEpoch++;
      _pendingDisable = true;
      _armPendingDisableTimeout();
      // The stop is accepted now, even though the ping drains later: the
      // scope runner stops with it, before this returns.
      cancelScopeRunner('stop');
      return true; // Return true to indicate disable was accepted (pending)
    }

    // Check cooldown before stopping (unless forced)
    // Reference: isInCooldown() check in stopAutoPing() in wardrive.js
    if (!_passiveModeEnabled && isInCooldown()) {
      final remainingSec = getRemainingCooldownSeconds();
      debugLog(
          '[ACTIVE MODE] Stop blocked by cooldown (${remainingSec}s remaining)');
      return false;
    }

    _automaticEpoch++;
    cancelScopeRunner('stop');

    // Clear auto timer
    _autoTimer?.cancel();
    _autoTimer = null;

    // Clear skip reason
    _skipReason = null;
    _bankedPing = null;

    // Clean up discovery infrastructure if passive or hybrid was enabled. The
    // user asked for this stop, so the 25 m anchor is kept: a restart on the
    // same spot waits for the distance rule rather than transmitting at once.
    if (_passiveModeEnabled || _hybridModeEnabled) {
      _stopDiscoveryMode(keepDistanceAnchor: true);
    }

    // Clean up targeted mode infrastructure
    if (_targetedModeEnabled) {
      _stopTargetedMode();
    }

    _autoPingEnabled = false;
    _passiveModeEnabled = false;
    _hybridModeEnabled = false;
    _targetedModeEnabled = false;
    _nextPingIsDiscovery = true;

    // Disable wake lock when auto mode stops
    // Reference: releaseWakeLock() in wardrive.js
    await _wakelockService.disable();

    debugLog('[PING] Auto-ping disabled');
    return true;
  }

  /// Run the disable that [disableAutoPing] parked while a ping was in flight:
  /// clear auto mode, cancel the auto timer, start the cooldown, then hand back
  /// to AppStateProvider for its half of the teardown.
  ///
  /// Safe to call from either the RX window completion or the timeout backstop:
  /// it clears [_pendingDisable] and the timeout first, and both callers gate on
  /// [_pendingDisable] still being set, so it can never run twice.
  Future<void> _executePendingDisable(String trigger) async {
    debugLog('[PING] Executing pending disable ($trigger)');
    _pendingDisable = false;
    _pendingDisableTimeout?.cancel();
    _pendingDisableTimeout = null;
    final wasPassive = _passiveModeEnabled;
    final wasHybrid = _hybridModeEnabled;
    final wasTargeted = _targetedModeEnabled;
    _autoPingEnabled = false;
    _passiveModeEnabled = false;
    _hybridModeEnabled = false;
    _targetedModeEnabled = false;
    _nextPingIsDiscovery = true;
    _autoTimer?.cancel();
    _autoTimer = null;
    _bankedPing = null;
    // Clean up discovery infrastructure if passive or hybrid was enabled. Same
    // user-initiated stop as disableAutoPing, so the 25 m anchor is kept.
    if (wasPassive || wasHybrid) {
      _stopDiscoveryMode(keepDistanceAnchor: true);
    }
    // Clean up targeted infrastructure if targeted was enabled
    if (wasTargeted) {
      _stopTargetedMode();
    }
    // Start cooldown immediately
    if (wardrivingMinimumSeconds == null || wasTargeted) {
      _cooldownTimer.start(_autoPingCooldown.inMilliseconds);
    }
    debugLog('[PING] Pending disable complete');
    // Notify AppStateProvider to update its state and cleanup. Several callers
    // run from void tracker callbacks or timer-driven send paths where nothing
    // awaits this method, so an escaping error here would go unhandled. The
    // local teardown above is already done by this point.
    //
    // Nothing may await between the `_pendingDisable = false` at the top and
    // this call: the provider raises its stopping latch on the first line of
    // the callback, and until then the session reads as running rather than
    // stopping, so a Stop from Siri or the watch landing in a gap here would be
    // admitted and re-run the teardown. Keeping the span synchronous leaves no
    // gap for it to land in.
    try {
      await onPendingDisableComplete?.call();
    } catch (e) {
      debugError('[PING] Pending disable provider cleanup failed: $e');
    }
    // The other three teardowns release this; this one never did, so a stop
    // taken during an echo window (which is every stop of Active or Hybrid,
    // since sendTxPing holds the in-flight flag for the whole window) left the
    // screen awake until the next start or a disconnect. It sits after the
    // provider callback for the reason above.
    await _wakelockService.disable();
  }

  /// Guarantee a parked disable is drained even when the RX window that was
  /// supposed to drain it never arrives.
  ///
  /// The window is only armed once a ping actually goes out. A ping rejected by
  /// validation, or one that fails to send, clears [_pingInProgress] and returns
  /// without arming anything, so the queued disable had no completion to wait
  /// for and auto mode kept running (#476: hybrid kept scheduling pings for four
  /// minutes after the user stopped it).
  void _armPendingDisableTimeout() {
    _pendingDisableTimeout?.cancel();
    _pendingDisableTimeout = Timer(_pendingDisableTimeoutDelay, () async {
      if (!_pendingDisable) return; // the window drained it, nothing to do
      debugWarn('[PING] Pending disable never drained after '
          '${_pendingDisableTimeoutDelay.inSeconds}s (no RX window arrived) - forcing it');
      // The ping this was waiting on is gone. Leaving this set would keep the
      // ping controls locked out until a restart.
      _pingInProgress = false;
      try {
        await _executePendingDisable('timeout backstop');
      } catch (e) {
        // Nothing is awaiting a timer callback, so an escaping error here would
        // go unhandled. The flags are already cleared by this point.
        debugError('[PING] Forced pending disable failed: $e');
      }
    });
  }

  /// Force disable auto-ping (ignores cooldown, used for disconnect)
  Future<void> forceDisableAutoPing({bool crossingBorder = false}) async {
    debugLog('[PING] Force disabling auto-ping');
    // Nothing is meaningfully in flight once this returns: the modes are gone
    // and the trackers are disposed. A send suspended on its fresh fix sees the
    // epoch move when it resumes and bows out without transmitting, leaving
    // the flag to whoever holds it by then.
    _sendEpoch++;
    cancelScopeRunner('force disable');
    _pingInProgress = false;
    _txHeldByRecovery = false;
    if (!_txWindowFinalizing) {
      _cancelPendingTxWindow();
      _completeTxWindowGate();
    }
    _pendingDisable = false; // Clear any pending disable
    _pendingDisableTimeout?.cancel();
    _pendingDisableTimeout = null;
    _autoTimer?.cancel();
    _autoTimer = null;
    _skipReason = null;
    _bankedPing = null;
    _autoPingEnabled = false;
    _passiveModeEnabled = false;
    _hybridModeEnabled = false;
    _targetedModeEnabled = false;
    _nextPingIsDiscovery = true;
    _stopDiscoveryMode(keepDistanceAnchor: crossingBorder);
    _stopTargetedMode(keepDistanceAnchor: crossingBorder);
    await _wakelockService.disable();
    await _settling;
  }

  /// Count one scope request a repeater answered. The scope runner lives on
  /// the provider, but the count sits with the other session stats so it
  /// resets with them.
  void recordScopeAnswer() {
    _stats = _stats.copyWith(scopeCount: _stats.scopeCount + 1);
    onStatsUpdated?.call(_stats);
  }

  void _recordSkip() {
    if (!ServerConfig.isAlpha) return;
    _stats = _stats.copyWith(skipped: _stats.skipped + 1);
    onStatsUpdated?.call(_stats);
  }

  /// Reset statistics
  void resetStats() {
    _driveResponders.clear();
    _stats = const PingStats();
    onStatsUpdated?.call(_stats);
  }

  // ============================================
  // Discovery Mode
  // ============================================

  /// Start discovery mode - subscribes to control data and sends discovery requests
  Future<void> _startDiscoveryMode({
    bool restore = false,
    bool Function()? shouldAbortBeforeTransmit,
  }) async {
    debugLog('[DISC] Starting discovery mode');

    // Create and configure discovery tracker
    final tracker = DiscTracker(
      shouldIgnoreRepeater: shouldIgnoreRepeater,
      isRegionalCarpeaterKey: isRegionalCarpeaterKey,
      disableRssiFilter: disableRssiFilter,
      hopBytes: _hopBytes,
    );
    _discTracker = tracker;
    tracker.onCarpeaterDrop = onDiscCarpeaterDrop;
    tracker.onNodeDiscovered = (node, isNew) {
      debugLog(
          '[DISC] Node discovered: ${node.repeaterId} (${node.nodeTypeName}), isNew=$isNew');
      final discPing = _lastDiscPing;
      if (discPing != null) {
        final nodeEntry = DiscoveredNodeEntry(
          repeaterId: node.repeaterId,
          nodeType: node.nodeTypeName,
          localSnr: node.localSnr,
          localRssi: node.localRssi,
          remoteSnr: node.remoteSnr,
          pubkeyHex: node.pubkeyFull,
        );
        if (isNew) {
          discPing.discoveredNodes.add(nodeEntry);
        } else {
          final idx = discPing.discoveredNodes.indexWhere((n) =>
              ServerConfig.isAlpha
                  ? n.pubkeyHex == node.pubkeyFull
                  : n.repeaterId == node.repeaterId);
          if (idx >= 0) discPing.discoveredNodes[idx] = nodeEntry;
        }
        onDiscNodeDiscovered?.call(discPing, nodeEntry, isNew);
      }
    };
    tracker.onWindowComplete = (nodes) {
      debugLog('[DISC] Window complete: ${nodes.length} nodes discovered');
      _handleDiscoveryWindowComplete(nodes);
    };

    // Subscribe to control data stream for discovery responses
    _controlDataSubscription = _connection.controlDataStream.listen((data) {
      final dt = _discTracker;
      if (dt != null && dt.isListening) {
        dt.handlePacket(data.raw, data.snr, data.rssi);
      }
    });

    if (_wardriving) {
      _effectiveSeconds = wardrivingMinimumSeconds!();
      _schedule.start(
        minimumFloodSeconds: _effectiveSeconds,
        restore: restore,
        member: wardrivingMember?.call(),
      );
      // A replacement transport has no UI countdown yet. Reuse the radio's
      // remaining time, never a new 15 seconds after a reconnect.
      if (_schedule.cooldownMs > 0 && !_manualPingCooldownTimer.isRunning) {
        _manualPingCooldownTimer.start(_schedule.cooldownMs);
      }
      await _wardrivingTick(abort: shouldAbortBeforeTransmit);
      return;
    }
    // Send first discovery request immediately
    await _sendDiscoveryRequest(
      shouldAbortBeforeTransmit: shouldAbortBeforeTransmit,
    );
  }

  /// Tear the discovery lane down.
  ///
  /// [keepDistanceAnchor] preserves [_lastDiscoveryPosition], the 25 m skip
  /// anchor, across the stop. Three callers pass true: the two user-initiated
  /// stops (`disableAutoPing` and `_executePendingDisable`), so that restarting
  /// Discovery on the same spot is held by the distance rule instead of
  /// transmitting immediately, which is how the TX side has always behaved
  /// (its anchor lives on GpsService and no stop clears it); and
  /// `_abandonAutoPingStart`, which unwinds a start that never transmitted and
  /// so has no reason to hand the next start a free discovery. Without that,
  /// the stop cooldown alone still let a parked user toggle out one discovery
  /// every few seconds.
  ///
  /// A teardown (force disable, disconnect, dispose) still clears it, so a
  /// reconnect always opens with a discovery. The Offline Mode hot switch goes
  /// through `disableAutoPing`, so it keeps the anchor: it mints a new session
  /// but the phone has not moved, and a second discovery from the same square
  /// is exactly what the 25 m rule is there to refuse.
  void _stopDiscoveryMode({bool keepDistanceAnchor = false}) {
    debugLog('[DISC] Stopping discovery mode');
    if (wardrivingMinimumSeconds != null) {
      _schedule.stop();
      _effectiveSeconds = null;
    }

    // The countdown is normally stopped by _handleDiscoveryWindowComplete,
    // which a teardown never reaches: DiscTracker.dispose() below goes through
    // stopTracking(), which cancels the window timer without firing
    // onWindowComplete. Without this the display keeps counting against a
    // window nobody is listening to, for up to the full 7 seconds, on every
    // path that tears the lane down. TraceTracker needs no equivalent: its
    // dispose() calls _endWindow() while listening, which does fire.
    _discoveryWindowCountdown.stop();

    cancelScopeRunner('discovery stopped');
    _earliestNextDiscoveryAt = null;

    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _controlDataSubscription?.cancel();
    _controlDataSubscription = null;
    _discTracker?.dispose();
    _discTracker = null;
    final interrupted = _lastDiscPing;
    _lastDiscPing = null;
    if (ServerConfig.isAlpha &&
        interrupted != null &&
        interrupted.discoveredNodes.isEmpty) {
      onDiscPingAborted?.call(interrupted);
    }
    _discoveryStartPosition = null;
    if (!keepDistanceAnchor) {
      _lastDiscoveryPosition = null;
    }
  }

  /// Send a discovery request and start listening window
  ///
  /// [shouldAbortBeforeTransmit] is supplied only for the session's first
  /// discovery. Later requests come from timers and belong to the session
  /// itself, so no external deadline applies to them.
  Future<void> _sendDiscoveryRequest({
    WardrivingAttempt? attempt,
    bool Function()? shouldAbortBeforeTransmit,
  }) async {
    // Guard: don't send discovery during reconnect (race with timer queue)
    if (_connection.currentStep != ConnectionStep.connected) {
      debugLog(
          '[DISC] Ignoring discovery request — not connected (step: ${_connection.currentStep})');
      return;
    }

    if (!_autoPingEnabled || (!_passiveModeEnabled && !_hybridModeEnabled)) {
      debugLog(
          '[DISC] Not in Discovery/Hybrid Mode, skipping discovery request');
      return;
    }

    // A ping already in flight owns _pingInProgress. sendTxPing returns early on
    // it; mirror that so a discovery cannot go out on top of a manual ping still
    // listening, nor clear the shared flag out from under it. Reschedule like the
    // skip paths below: the RX window that ends the in-flight ping does not re-arm
    // the Discovery lane, so a bare return would strand it. Leave the flag alone, it
    // belongs to the in-flight ping.
    if (_pingInProgress) {
      debugLog('[DISC] Ping already in progress, skipping discovery request');
      _scheduleNextDiscovery();
      return;
    }

    // Latch before the first await, not after the checks below it. The fresh
    // fix can take up to the GPS timeout, and maybeSendBankedPing() runs on
    // every fix: it would read an idle service and dispatch a TX on top of
    // this discovery. Every return past this point clears the flag again.
    _pingInProgress = true;

    // Whether this attempt got as far as arming a listening window. Unlike
    // sendTxPing, the success path below clears _pingInProgress as soon as the
    // window is running, so the flag alone cannot tell an armed window from an
    // attempt that bowed out. The finally needs that distinction.
    var armedWindow = false;
    // Set when a held TX ping takes this leg instead (Hybrid).
    var handToTx = false;
    final epoch = _sendEpoch;
    final permit = _permit(
        _hybridModeEnabled ? RadioAction.autoFlood : RadioAction.direct,
        epoch,
        shouldAbortBeforeTransmit);

    try {
      // Request fresh GPS position before discovery (same rationale as TX auto-ping)
      final position = await _gpsService.getFreshPosition();

      // A force disable landed during the fetch: the flag is not ours any more
      // (see _sendEpoch), and the mode flags may already say on again for a
      // session that is not this one. Out, without touching either.
      if (epoch != _sendEpoch) {
        debugLog('[DISC] Session ended during the fresh fix, not sending');
        return;
      }

      // The latch above turns a graceful stop into a parked disable, which is
      // what lets this send finish. It does NOT cover forceDisableAutoPing,
      // which consults nothing: it clears the mode flags and disposes the
      // DiscTracker whatever is in flight. That is the stop behind a
      // disconnect, the airborne block, a session error, a zone grace or
      // transfer, and a mode switch, so without this the send resumed into a
      // torn-down lane and put a discovery on the air anyway, then rewrote the
      // 25 m anchor the teardown had just cleared. The airborne case is the one
      // that matters: that block exists to stop transmitting from an aircraft.
      //
      // No reschedule and no drain: the lane is gone, and forceDisableAutoPing
      // has already cleared any parked disable.
      if (!_autoPingEnabled || (!_passiveModeEnabled && !_hybridModeEnabled)) {
        debugLog('[DISC] Mode ended during the fresh fix, not sending');
        _pingInProgress = false;
        return;
      }

      // The fix above is the sample that sets the airborne latch on iOS in the
      // background, where the position stream is quiet. A TX is covered by
      // canPing(), which re-reads the latch after its own suspension; this lane
      // has no such re-read, so the request went on the air from an aircraft
      // anyway. No reschedule: the provider's airborne handler ends the
      // session. The finally still drains a parked disable.
      if (_gpsService.isAirborne) {
        debugLog('[DISC] Airborne during the fresh fix, not sending');
        _pingInProgress = false;
        return;
      }

      // As in sendTxPing: the transport parks a non-sign write behind an
      // in-progress sign, so take that wait here rather than inside the send.
      if (shouldAbortBeforeTransmit != null) {
        await _connection.awaitWritableState();
      }

      // Ahead of every early return below, not just of the send: those returns
      // schedule a retry, so a caller that has already given up would otherwise
      // get a session that transmits on the next tick anyway.
      if (_deadlinePassed(shouldAbortBeforeTransmit)) {
        _pingInProgress = false;
        return;
      }

      if (position == null || !_isCurrentFix(position)) {
        debugLog('[DISC] No current GPS fix, skipping discovery request');
        _skipReason = null;
        _pingInProgress = false;
        _scheduleNextDiscovery();
        return;
      }

      // Check minimum distance from last discovery (25m)
      final lastDiscPos = _lastDiscoveryPosition;
      if (lastDiscPos != null) {
        final distance = Geolocator.distanceBetween(
          lastDiscPos.latitude,
          lastDiscPos.longitude,
          position.latitude,
          position.longitude,
        );
        if (distance < _gpsService.configuredMinDistance) {
          debugLog(
              '[DISC] Too close to last discovery (${distance.toStringAsFixed(1)}m < ${_gpsService.configuredMinDistance.toInt()}m), skipping');
          _skipReason = 'too close';
          _pingInProgress = false;
          _scheduleNextDiscovery();
          return;
        }
      }

      // Smart Pinging: a covered square gets no discovery request either.
      if (checkRecentCoverage?.call(position.latitude, position.longitude,
              BankedPingType.discovery) ==
          RecentCoverage.covered) {
        _skipReason = skipReasonRecentlyCovered;
        // A held TX ping keeps the slot (Hybrid): the first ping into a fresh
        // square should be the one that can come back two-way.
        if (_bankedPing == BankedPingType.tx) {
          debugLog('[DISC] Square recently covered, discovery deferred, '
              'banked TX ping kept');
        } else {
          if (attempt != null) _schedule.hold(attempt);
          _bankedPing = BankedPingType.discovery;
          debugLog(
              '[DISC] Square recently covered, discovery deferred and banked');
        }
        _pingInProgress = false;
        // Names what is actually held, so a square first entered on this leg
        // while a TX is held reports the TX.
        _recordSkip();
        onPingDeferred?.call(position.latitude, position.longitude,
            _bankedPing ?? BankedPingType.discovery);
        _scheduleNextDiscovery();
        return;
      }

      // A square can be clear for discovery while still covered for TX, so
      // ask about TX separately before deciding what the bank does.
      final txCovered = checkRecentCoverage?.call(
              position.latitude, position.longitude, BankedPingType.tx) ==
          RecentCoverage.covered;

      // A held TX ping is never replaced by a discovery (Hybrid). The release
      // check could not see this fix: the in-progress latch above refuses it,
      // getFreshPosition() bypasses the stream, and it only releases on a
      // definite 'clear' while this lane also proceeds on 'unknown'. So this
      // leg goes to the TX instead, unless the square is still covered for
      // TX. The send itself is dispatched from the finally, once the latch is
      // cleared, since sendTxPing takes it again.
      if (_hybridModeEnabled &&
          _bankedPing == BankedPingType.tx &&
          !txCovered &&
          _gpsService.canPingAtPosition(position)) {
        debugLog('[DISC] Banked TX ping takes this leg, discovery not sent');
        _bankedPing = null;
        _skipReason = null;
        _pingInProgress = false;
        handToTx = true;
        return;
      }

      // The permit may have expired while awaiting GPS. Skip the log entry
      // and transmit sound too. Dispatch still checks again at the radio.
      if (!permit.allowed()) {
        _scheduleNextDiscovery();
        return;
      }

      debugLog('[DISC] Discovery passed checks, smart ping: '
          '${_smartPingVerdict(position, BankedPingType.discovery)}');

      // Clear skip reason since we're proceeding
      _skipReason = null;
      // A held TX in a square still covered for TX keeps waiting for a clear
      // one: this discovery does not stand in for it.
      if (_bankedPing == BankedPingType.tx && txCovered) {
        debugLog(
            '[DISC] Square covered for TX only, discovery sent, banked TX kept');
      } else {
        _bankedPing = null;
      }

      // Signal "Sending..." to UI (the flag itself was latched above)
      onPingProgressChanged?.call();

      // Note: Zone validation is now handled server-side by the API

      // Store position at discovery start
      _discoveryStartPosition = position;

      // Capture noise floor
      final noiseFloor = _connection.lastNoiseFloor;
      _pendingTxNoiseFloor = noiseFloor;

      // Create disc ping entry IMMEDIATELY (mirrors TX flow)
      final discPing = DiscLogEntry(
        timestamp: DateTime.now(),
        latitude: position.latitude,
        longitude: position.longitude,
        noiseFloor: noiseFloor,
        discoveredNodes: [],
      );
      _lastDiscPing = discPing;
      debugLog('[DISC] Created DiscLogEntry, ready for node tracking');
      onDiscPing?.call(discPing);

      debugLog(
          '[DISC] Sending discovery request at ${position.latitude.toStringAsFixed(5)}, ${position.longitude.toStringAsFixed(5)}');

      try {
        // Play transmit sound immediately before sending
        _audioService?.playTransmitSound();

        // The previous sweep's scope runner never overlaps this one's
        // request: it stops right before the write.
        cancelScopeRunner('next discovery');
        _sweepCanAsk = true;

        // Send discovery request and get tag
        var submitted = false;
        final guarded = attempt == null
            ? permit
            : permit
                .requiring(() =>
                    (submitted || _schedule.canDispatch(attempt)) &&
                    _isCurrentFix(position) &&
                    _gpsService.isAccuracyAcceptableForPing(position) &&
                    _bankedDistanceSatisfied(
                        BankedPingType.discovery, position) &&
                    checkRecentCoverage?.call(position.latitude,
                            position.longitude, BankedPingType.discovery) !=
                        RecentCoverage.covered)
                .trackingSubmission(() {
                if (submitted) return;
                if (!_schedule.beginDispatch(attempt)) {
                  throw const TransmissionPaused();
                }
                submitted = true;
              });
        final sent =
            await guarded.dispatch(() => _connection.sendDiscoveryRequest());
        if (attempt != null) _schedule.sent(attempt);
        if (_disposed || epoch != _sendEpoch) return;

        if (ServerConfig.isAlpha) {
          _stats = _stats.copyWith(discovery: _stats.discovery.transmitted());
          onStatsUpdated?.call(_stats);
        }

        // Start tracking with the tag, timing own replies from the send
        _discTracker?.startTracking(
          tag: sent.tag,
          sentAt: sent.sentAt,
          windowDuration: _discoveryListeningWindow,
        );

        // Start discovery window countdown display (5 seconds)
        _discoveryWindowCountdown
            .start(_discoveryListeningWindow.inMilliseconds);

        // Clear pingInProgress now that discovery window is active
        armedWindow = true;
        _pingInProgress = false;

        // Update last discovery position for 25m check
        _lastDiscoveryPosition = position;

        // Follow with the display anchor so the map's distance readout tracks
        // discovery pings too, not just TX (#501)
        _gpsService.markActivityPosition(position);
      } catch (e) {
        debugError('[DISC] Failed to send discovery request: $e');
        final current = identical(_lastDiscPing, discPing);
        if (current) _lastDiscPing = null;
        if (current || !ServerConfig.isAlpha) onDiscPingAborted?.call(discPing);
        // Torn down while the write was in flight (a force disable or a
        // dispose on a radio drop): the lane is gone, so no retry, and the
        // flag is left alone as on the fresh-fix bow-out (see _sendEpoch).
        if (_disposed || epoch != _sendEpoch) return;
        _pingInProgress = false;
        if (_pendingDisable) {
          await _executePendingDisable('discovery send failed');
          return;
        }
        _scheduleNextDiscovery();
      }
    } finally {
      // #496 on the discovery side: an attempt that bowed out without arming
      // a window (the deadline, no GPS, the 25 m rule, a Smart Ping deferral)
      // is the end of the lifecycle a queued disable was waiting on. The
      // latch above now covers the fresh fix wait too, so a Stop pressed in
      // that gap parks a disable that would otherwise sit out the 12s
      // backstop while the re-armed leg went on the air.
      //
      // [armedWindow] is what keeps this off the success path, which is NOT
      // ours to drain: _handleDiscoveryWindowComplete owns it once the window
      // is running. Draining here instead would run _stopDiscoveryMode() on a
      // live window and dispose the DiscTracker, which cancels its timer
      // without firing onWindowComplete, so every answer to a request already
      // on the air would be thrown away.
      //
      // The send-failure catch drains on its own, and _executePendingDisable
      // clears _pendingDisable first, so at most one drain runs on any path.
      //
      // The reset comes first, as it does in the trace lane. A throw anywhere
      // in the latched region would otherwise leave the flag set for the life
      // of the service, and every discovery, trace, auto and manual ping reads
      // it; it also made the drain below unreachable on exactly that path. A
      // no-op on every path that already clears it. Skipped when the epoch
      // moved: the flag was cleared by that force disable and may since have
      // been taken by the next session's first send, which this attempt must
      // not unlatch.
      if (!armedWindow && epoch == _sendEpoch) _pingInProgress = false;
      if (!armedWindow && _pendingDisable) {
        await _executePendingDisable('discovery ended without window');
      } else if (handToTx && epoch == _sendEpoch) {
        // The timer callback flipped the alternation past this leg when it
        // dispatched it. The TX runs in its place, so the next leg is a
        // discovery, as in maybeSendBankedPing(). The TX re-arms the lane
        // from its own window or skip path.
        _nextPingIsDiscovery = true;
        debugLog('[PING] Releasing banked TX ping in place of a discovery');
        unawaited(_sendAutoPing());
      }
    }
  }

  /// Handle discovery window completion
  Future<void> _handleDiscoveryWindowComplete(
      List<DiscoveredNode> nodes) async {
    _discoveryWindowCountdown.stop();
    final position = _discoveryStartPosition;
    if (position == null) {
      debugLog('[DISC] No position recorded for discovery, skipping');
      // A missing position cannot supply a completed no-reply result.
      final incomplete = _lastDiscPing;
      _lastDiscPing = null;
      if (!ServerConfig.isAlpha) {
        onDiscoveryWindowComplete?.call(false);
      } else if (incomplete != null) {
        onDiscPingAborted?.call(incomplete);
      }
      if (_pendingDisable) {
        await _executePendingDisable('after discovery window');
        return;
      }
      _scheduleNextDiscovery();
      return;
    }

    // The tracker's filtered results are authoritative, independent of the
    // live log and whether the user has hidden markers.
    final discoverySuccess = ServerConfig.isAlpha
        ? nodes.isNotEmpty
        : (_lastDiscPing?.discoveredNodes.isNotEmpty ?? false);
    // The sweep's DISC writes. Nothing waits on them unless a scope runner
    // starts, which must not ask before they are safely queued.
    final completedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final requestId =
        ServerConfig.isAlpha ? const Uuid().v4().replaceAll('-', '') : null;
    if (requestId != null) {
      // DiscTracker times only replies to our own tag. Other replies
      // remain coverage observations even if none answered this sweep.
      final keys = nodes
          .where((n) => n.nodeTypeName == 'REPEATER' && n.discoveryReplyAfter != null)
          .map((n) => n.pubkeyFull);
      _stats = _stats.copyWith(
          discovery: _stats.discovery.finish(keys, _driveResponders));
      if (!discoverySuccess) onStatsUpdated?.call(_stats);
    }
    final discWrites = <Future<void>>[];
    final fixAltitude = _gpsService.fixAltitudeOf(position);

    if (discoverySuccess) {
      debugLog('[DISC] Processing ${nodes.length} discovered nodes');

      // Queue API payloads for each discovered node (uses nodes for pubkeyFull)
      for (final node in nodes) {
        discWrites.add(_apiQueue.enqueueDisc(
          discoveryRequestId: requestId,
          discoveryMatched:
              requestId == null ? null : node.discoveryReplyAfter != null,
          latitude: position.latitude,
          longitude: position.longitude,
          repeaterId: node.repeaterId,
          nodeType: node.nodeTypeName,
          localSnr: node.localSnr,
          localRssi: node.localRssi,
          remoteSnr: node.remoteSnr,
          pubkeyFull: node.pubkeyFull,
          timestamp: completedAt,
          externalAntenna: getExternalAntenna?.call() ?? false,
          noiseFloor: _pendingTxNoiseFloor,
          power: getPowerLevel?.call(),
          altitude: fixAltitude.meters,
          altitudeRef: fixAltitude.wireReference,
          altitudeAccuracy: fixAltitude.accuracy,
        ));
      }

      // Update stats
      _stats = _stats.copyWith(discCount: _stats.discCount + 1);
      onStatsUpdated?.call(_stats);
    } else {
      debugLog('[DISC] No nodes discovered');

      // Queue failed discovery to API if disc drop is enabled
      if (getDiscDropEnabled?.call() == true) {
        _apiQueue.enqueueDiscDrop(
          discoveryRequestId: requestId,
          latitude: position.latitude,
          longitude: position.longitude,
          timestamp: completedAt,
          externalAntenna: getExternalAntenna?.call() ?? false,
          noiseFloor: _pendingTxNoiseFloor,
          power: getPowerLevel?.call(),
          altitude: fixAltitude.meters,
          altitudeRef: fixAltitude.wireReference,
          altitudeAccuracy: fixAltitude.accuracy,
        );
        debugLog('[DISC] Discovery drop queued (no response)');
      }
    }

    // Entry already added to log via onDiscPing - no need to fire onDiscoveryComplete

    // Clear pending state before the provider publishes a no-reply marker.
    _lastDiscPing = null;
    onDiscoveryWindowComplete?.call(discoverySuccess);

    debugLog(
        '[DISC] Discovery window complete: ${nodes.length} nodes${discoverySuccess ? ', queued ${nodes.length} API payloads' : ''}');

    if (_pendingDisable) {
      await _executePendingDisable('after discovery window');
      return;
    }
    _scheduleNextDiscovery();
    if (discoverySuccess && (!_wardriving || _sweepCanAsk)) {
      _maybeStartScopeRunner(nodes, position, discWrites);
    }
  }

  /// Starts this sweep's scope runner alongside the schedule just armed,
  /// never ahead of it: nothing about the next ping waits on the runner.
  void _maybeStartScopeRunner(List<DiscoveredNode> nodes, Position position,
      List<Future<void>> discWrites) {
    final factory = scopeRunnerFactory;
    if (factory == null) return;
    // A Discovery window opened before recovery may finish during it.
    if (wardrivingMinimumSeconds != null && _sessionRecoveryInProgress) return;
    if (_pendingDisable ||
        !_autoPingEnabled ||
        (!_passiveModeEnabled && !_hybridModeEnabled)) {
      return;
    }
    final earliest = _earliestNextDiscoveryAt;
    if (earliest == null) return;
    // Repeaters only: a room server is never asked.
    final candidates = <ScopeCandidate>[
      for (final node in nodes)
        if (node.nodeType == DiscoveryConstants.nodeTypeRepeater)
          (
            keyHex: node.pubkeyFull.toUpperCase(),
            repeaterId: node.repeaterId,
            lat: position.latitude,
            lon: position.longitude,
            localRssi: node.localRssi,
            localSnr: node.localSnr,
            discoveryReplyAfter: node.discoveryReplyAfter,
          ),
    ];
    if (candidates.isEmpty) return;

    cancelScopeRunner('superseded');
    final now = clock.now();
    final cap = now.add(ScopeRunner.maxRunnerLifetime);
    final nextSweep = _wardriving ? _schedule.nextDiscoveryMs : null;
    final waitForFlood = nextSweep != null && nextSweep != _schedule.nextDueMs;
    final deadline = waitForFlood
        ? now.add(Duration(milliseconds: nextSweep - wardrivingClock()))
        : earliest;
    final hardStop = deadline.isBefore(cap) ? deadline : cap;
    final ScopeRunner? runner;
    try {
      runner = factory(hardStop: hardStop, cancel: ScopeCancelToken());
    } catch (e) {
      debugError('[SCOPES] Could not build the scope runner: $e');
      return;
    }
    if (runner == null) return;
    runner.isCurrent = () => identical(_currentScopeRunner, runner);
    _currentScopeRunner = runner;
    final discPersisted = Future.wait(discWrites).then((_) {});
    if (waitForFlood) _scopeAfterFlood = Completer<void>();
    unawaited(runner.run(candidates,
        discPersisted: discPersisted,
        afterFlood: _scopeAfterFlood?.future).whenComplete(() {
      if (identical(_currentScopeRunner, runner)) {
        _scopeAfterFlood = null;
        _currentScopeRunner = null;
      }
    }));
  }

  /// Schedule next discovery request
  /// Uses fixed 30-second interval (repeaters only respond 4 times per 2 minutes)
  void _scheduleNextDiscovery() {
    if (_disposed) return;
    if (_wardriving) {
      _armWardrivingTimer();
      return;
    }
    // In hybrid mode, route to hybrid scheduler instead
    if (_hybridModeEnabled) {
      _scheduleNextHybridPing();
      return;
    }

    if (!_autoPingEnabled || !_passiveModeEnabled) {
      debugLog('[DISC] Not in Discovery Mode, not scheduling next discovery');
      return;
    }

    _discoveryTimer?.cancel();
    _discoveryTimer = Timer(_discoveryInterval, () {
      debugLog('[DISC] Discovery timer fired');
      if (!_disposed && _autoPingEnabled && _passiveModeEnabled) {
        _sendDiscoveryRequest();
      }
    });
    _earliestNextDiscoveryAt = clock.now().add(_discoveryInterval);

    // Notify callback for countdown display (30 seconds hardcoded for discovery)
    onAutoPingScheduled?.call(_discoveryInterval.inMilliseconds, _skipReason);

    debugLog(
        '[DISC] Next discovery scheduled in ${_discoveryInterval.inSeconds}s');
  }

  /// Schedule next hybrid ping (alternates discovery ↔ TX)
  /// Uses user-configured interval for both ping types
  void _scheduleNextHybridPing({int? delayMs}) {
    if (_disposed || !_autoPingEnabled || !_hybridModeEnabled) return;

    _autoTimer?.cancel();
    _autoTimer = null;

    // Subtract listening window so interval is measured start-to-start
    // TX uses 5s RX window, discovery uses 7s window
    final listenMs = _nextPingIsDiscovery
        ? _discoveryListeningWindow.inMilliseconds
        : _rxListeningWindow.inMilliseconds;
    final waitMs = delayMs ??
        (_autoPingIntervalMs - listenMs).clamp(1000, _autoPingIntervalMs);

    final isNextDisc = _nextPingIsDiscovery;
    debugLog(
        '[HYBRID] Scheduling next ${isNextDisc ? "discovery" : "TX"} ping in ${waitMs}ms');

    onAutoPingScheduled?.call(waitMs, _skipReason);

    // See _scheduleNextAutoPing: the callback can stop auto mode synchronously.
    if (!_autoPingEnabled || !_hybridModeEnabled) {
      debugLog('[HYBRID] Auto mode stopped while scheduling, not arming timer');
      return;
    }

    // The earliest the next discovery leg can go out: this wait when it is
    // the discovery leg, else this wait plus the wait the scheduler arms
    // before a discovery leg (a skipped TX arms it with no RX window).
    final discoveryLegWaitMs =
        (_autoPingIntervalMs - _discoveryListeningWindow.inMilliseconds)
            .clamp(1000, _autoPingIntervalMs);
    _earliestNextDiscoveryAt = clock.now().add(Duration(
        milliseconds: isNextDisc ? waitMs : waitMs + discoveryLegWaitMs));

    _autoTimer = Timer(Duration(milliseconds: waitMs), () {
      if (_disposed || !_autoPingEnabled || !_hybridModeEnabled) return;
      if (_connection.currentStep != ConnectionStep.connected) {
        debugLog('[HYBRID] Not connected, ignoring timer');
        return;
      }
      if (_pingInProgress) {
        debugLog('[HYBRID] Ping already in progress, skipping');
        return;
      }
      _skipReason = null;

      if (_nextPingIsDiscovery) {
        debugLog('[HYBRID] Sending discovery ping');
        _sendDiscoveryRequest();
      } else {
        debugLog('[HYBRID] Sending TX ping');
        _sendAutoPing();
      }
      _nextPingIsDiscovery = !_nextPingIsDiscovery;
    });
  }

  // ============================================
  // Targeted Mode (Zero-Hop Trace)
  // ============================================

  /// Only the next scheduled attempt reads this value. Keep the current
  /// window, distance anchor and deadline intact across a target change.
  bool switchTraceTarget(String id) {
    if (!_autoPingEnabled || !_targetedModeEnabled || _pendingDisable ||
        _disposed || id.length != _traceHopBytes * 2 ||
        !RegExp(r'^[0-9A-F]+$').hasMatch(id)) {
      return false;
    }
    _targetRepeaterId = id;
    return true;
  }

  /// Start targeted mode - subscribes to trace data and sends first trace
  Future<void> _startTargetedMode(bool Function()? abort,
      {required bool restore}) async {
    debugLog('[TRACE] Starting targeted mode for repeater $_targetRepeaterId');

    // Create trace tracker
    final tracker = TraceTracker();
    _traceTracker = tracker;
    tracker.onTraceReceived = (result) {
      debugLog(
          '[TRACE] Trace response received: localSnr=${result.localSnr}, remoteSnr=${result.remoteSnr}');
    };
    tracker.onWindowComplete = (result) {
      debugLog(
          '[TRACE] Trace window complete: ${result != null ? 'success' : 'no response'}');
      _handleTraceWindowComplete(result);
    };

    // Wire trace tracker into UnifiedRxHandler so 0x88 BLE metadata
    // gets stored for the 0x89 handler
    unifiedRxHandler?.traceTracker = tracker;

    // Subscribe to 0x89 TraceData stream for actual trace payloads
    _traceDataSubscription = _connection.traceDataStream.listen((raw) {
      final tt = _traceTracker;
      if (tt != null && tt.isListening) {
        tt.handlePacket(raw, tt.pendingBleSnr, tt.pendingBleRssi);
      }
    });

    // A border crossing keeps the same target and remaining wait. A missed
    // Trace slot did not open a listening window, so advance by its interval.
    final due = _nextTraceMs;
    if (restore && due != null) {
      final remaining = due - wardrivingClock();
      _scheduleNextTargetedPing(delayMs: remaining > 0
          ? remaining
          : _autoPingIntervalMs - (-remaining % _autoPingIntervalMs));
      return;
    }
    _nextTraceMs = null;
    await _sendTargetedPing(abort);
  }

  /// Stop targeted mode - cleans up tracker and subscription
  void _stopTargetedMode({bool keepDistanceAnchor = false}) {
    debugLog('[TRACE] Stopping targeted mode');
    _targetedTimer?.cancel();
    _targetedTimer = null;
    _traceDataSubscription?.cancel();
    _traceDataSubscription = null;
    unifiedRxHandler?.traceTracker = null;
    _traceTracker?.dispose();
    _traceTracker = null;
    if (!keepDistanceAnchor) {
      _lastTargetedPosition = null;
      _nextTraceMs = null;
    }
  }

  /// Send a targeted ping (trace path) and start listening window
  Future<void> _sendTargetedPing(
      [bool Function()? shouldAbortBeforeTransmit]) async {
    if (!_autoPingEnabled || !_targetedModeEnabled) {
      debugLog('[TRACE] Not in targeted mode, skipping trace');
      return;
    }

    final targetId = _targetRepeaterId;
    if (targetId == null || targetId.isEmpty) {
      debugLog('[TRACE] No target repeater ID, skipping trace');
      _scheduleNextTargetedPing();
      return;
    }

    // A ping already in flight owns _pingInProgress, exactly as the discovery
    // lane reads it. Reschedule rather than bare-return: the window that ends
    // the in-flight ping does not re-arm the trace lane, so a bare return would
    // strand it. Leave the flag alone, it belongs to that ping.
    if (_pingInProgress) {
      debugLog('[TRACE] Ping already in progress, skipping trace');
      _scheduleNextTargetedPing();
      return;
    }

    // Latch BEFORE the first await, which is what TX and discovery both do and
    // this lane did not. The fresh fix can take up to the GPS timeout, and a
    // Stop landing in that gap read an idle service: disableAutoPing took its
    // immediate branch, disposed the TraceTracker and nulled the distance
    // anchor, and this method then resumed with nothing to stop it. It put a
    // trace on the air for a session the user had already stopped, started a
    // listening window against a disposed tracker (so the countdown ran to a
    // completion that could never fire), and left a stale anchor that could
    // skip the next session's first trace as "too close".
    //
    // With the latch the stop parks instead, so the trace already in flight
    // finishes and the stop follows it. That is the contract the other two
    // lanes keep, and it is what "let the window complete, then disable" means.
    _pingInProgress = true;

    // Whether this attempt got as far as arming a listening window. As in
    // discovery, the success path clears _pingInProgress as soon as the window
    // is running, so the flag alone cannot tell an armed window from an attempt
    // that bowed out. The finally needs that distinction.
    var armedWindow = false;
    final epoch = _sendEpoch;
    final permit =
        _permit(RadioAction.direct, epoch, shouldAbortBeforeTransmit);

    try {
      // Request a fresh GPS position before the trace (same rationale as TX
      // auto-ping and discovery). On iOS in the background the position stream
      // is quiet, so this is also the only fix that feeds the airborne latch.
      final position = await _gpsService.getFreshPosition();

      // A force disable landed during the fetch: the flag is not ours any more
      // (see _sendEpoch), and the mode flags may already say on again for a
      // session that is not this one. Out, without touching either; the
      // finally below makes the same exception.
      if (epoch != _sendEpoch) {
        debugLog('[TRACE] Session ended during the fresh fix, not sending');
        return;
      }

      // The latch above turns a graceful stop into a parked disable, which is
      // what lets this send finish. It does NOT cover forceDisableAutoPing,
      // which consults nothing: it clears the mode flags and disposes the
      // TraceTracker whatever is in flight. That is the stop behind a
      // disconnect, the airborne block, a session error, a zone grace or
      // transfer, and a mode switch, so without this re-check the send resumed
      // into a torn-down lane and put a trace on the air anyway. The airborne
      // case is the one that matters: that block exists to stop transmitting
      // from an aircraft, and it was letting one more trace out.
      //
      // No reschedule and no drain: the lane is gone, and forceDisableAutoPing
      // has already cleared any parked disable.
      if (!_autoPingEnabled || !_targetedModeEnabled) {
        debugLog(
            '[TRACE] Targeted mode ended during the fresh fix, not sending');
        _pingInProgress = false;
        return;
      }

      // The re-check above only catches a teardown the provider has already
      // run. The fix just taken is the sample that sets the airborne latch on
      // iOS in the background, and the provider has not seen it yet, so read
      // the latch here as well: canPing() does the same for a TX after its own
      // suspension, and this lane has no equivalent. No reschedule, the
      // provider's airborne handler ends the session; the finally below still
      // drains a parked disable.
      if (_gpsService.isAirborne) {
        debugLog('[TRACE] Airborne during the fresh fix, not sending');
        _pingInProgress = false;
        return;
      }

      if (position == null || !_isCurrentFix(position)) {
        debugLog('[TRACE] No current GPS fix, skipping trace');
        _skipReason = null;
        _pingInProgress = false;
        _scheduleNextTargetedPing();
        return;
      }

      // Check minimum distance from last trace (25m)
      final lastPos = _lastTargetedPosition;
      if (lastPos != null) {
        final distance = Geolocator.distanceBetween(
          lastPos.latitude,
          lastPos.longitude,
          position.latitude,
          position.longitude,
        );
        if (distance < _gpsService.configuredMinDistance) {
          debugLog(
              '[TRACE] Too close to last trace (${distance.toStringAsFixed(1)}m < ${_gpsService.configuredMinDistance.toInt()}m), skipping');
          _skipReason = 'too close';
          _pingInProgress = false;
          _scheduleNextTargetedPing();
          return;
        }
      }

      // Clear skip reason since we're proceeding
      _skipReason = null;

      // Signal "Sending..." to UI (the flag itself was latched above)
      onPingProgressChanged?.call();

      // Capture noise floor
      final noiseFloor = _connection.lastNoiseFloor;
      _pendingTxNoiseFloor = noiseFloor;

      // Create trace log entry immediately
      final traceEntry = TraceLogEntry(
        timestamp: DateTime.now(),
        latitude: position.latitude,
        longitude: position.longitude,
        targetRepeaterId: targetId,
        noiseFloor: noiseFloor,
        success: false, // Will be updated after window completes
      );
      onTracePing?.call(traceEntry);

      debugLog(
          '[TRACE] Sending trace to $targetId at ${position.latitude.toStringAsFixed(5)}, ${position.longitude.toStringAsFixed(5)}');

      try {
        // Play transmit sound
        _audioService?.playTransmitSound();

        // Convert hex repeater ID to bytes (trace uses separate byte size: 1, 2, or 4)
        final traceBytes = _traceHopBytes;
        final repeaterIdBytes = Uint8List(traceBytes);
        for (int i = 0; i < traceBytes && i * 2 + 2 <= targetId.length; i++) {
          repeaterIdBytes[i] =
              int.parse(targetId.substring(i * 2, i * 2 + 2), radix: 16);
        }

        // Send trace path and get tag
        final tag = await permit.dispatch(() =>
            _connection.sendTracePath(repeaterIdBytes, hopBytes: traceBytes));

        if (_disposed || epoch != _sendEpoch) return;
        if (wardrivingMinimumSeconds != null) {
          _nextTraceMs = wardrivingClock() +
              _rxListeningWindow.inMilliseconds + _autoPingIntervalMs;
        }
        // Start tracking with the tag
        _traceTracker?.startTracking(
          tag: tag,
          targetRepeaterId: targetId,
          windowDuration: _rxListeningWindow,
        );

        // Start listening window countdown display
        _discoveryWindowCountdown.start(_rxListeningWindow.inMilliseconds);

        // Clear pingInProgress now that trace window is active
        armedWindow = true;
        _pingInProgress = false;

        // Update last targeted position for 25m check
        _lastTargetedPosition = position;

        // Follow with the display anchor so the map's distance readout tracks
        // traces too, not just TX (#501)
        _gpsService.markActivityPosition(position);
      } catch (e) {
        if (_disposed || epoch != _sendEpoch) return;
        _pingInProgress = false;
        debugError('[TRACE] Failed to send trace: $e');
        if (_pendingDisable) {
          await _executePendingDisable('trace send failed');
          return;
        }
        _scheduleNextTargetedPing();
      }
    } finally {
      // #496 on the trace side, and newly load-bearing: now that the latch sits
      // ahead of the fresh fix, a Stop pressed during it PARKS a disable, and
      // an attempt that then bows out (no GPS, the 25 m rule) is the end of the
      // lifecycle that disable was waiting on. Without this it would sit out
      // the 12 second backstop.
      //
      // [armedWindow] keeps it off the success path, which is not ours to
      // drain: _handleTraceWindowComplete owns it once the window is running,
      // and draining here would run _stopTargetedMode() on a live window.
      // A throw anywhere in the latched region would otherwise leave the flag
      // set for the life of the service, and every trace, discovery, auto and
      // manual ping reads it. sendTxPing has an outer catch for this; this lane
      // has only the finally, so it does the reset. A no-op on all four paths
      // that already clear it. Skipped when the epoch moved: the flag was
      // cleared by that force disable and may since have been taken by the
      // next session's first send, which this attempt must not unlatch.
      if (!armedWindow && epoch == _sendEpoch) _pingInProgress = false;
      if (!armedWindow && _pendingDisable) {
        await _executePendingDisable('trace ended without window');
      }
    }
  }

  /// Handle trace window completion
  Future<void> _handleTraceWindowComplete(TraceResult? result) async {
    _discoveryWindowCountdown.stop();
    final position = _lastTargetedPosition;
    // The user may already have chosen a different target for the next slot.

    if (result != null && result.success && position != null) {
      debugLog(
          '[TRACE] Trace successful: localSnr=${result.localSnr}, remoteSnr=${result.remoteSnr}');

      // Queue to API (only successful traces)
      final fixAltitude = _gpsService.fixAltitudeOf(position);
      _apiQueue.enqueueTrace(
        latitude: position.latitude,
        longitude: position.longitude,
        repeaterId: result.targetRepeaterId,
        localSnr: result.localSnr,
        localRssi: result.localRssi,
        remoteSnr: result.remoteSnr,
        timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        externalAntenna: getExternalAntenna?.call() ?? false,
        noiseFloor: _pendingTxNoiseFloor,
        power: getPowerLevel?.call(),
        altitude: fixAltitude.meters,
        altitudeRef: fixAltitude.wireReference,
        altitudeAccuracy: fixAltitude.accuracy,
      );

      // Update stats
      _stats = _stats.copyWith(traceCount: _stats.traceCount + 1);
      onStatsUpdated?.call(_stats);

      // Play receive sound for successful trace
      _audioService?.playReceiveSound();
    } else {
      debugLog('[TRACE] Trace failed: no response');
      // Failed traces are NOT posted to API (local visual only)
    }

    // Notify for noise floor graph and log updates
    onTraceWindowComplete?.call(result);

    if (_pendingDisable) {
      await _executePendingDisable('after trace window');
      return;
    }
    _scheduleNextTargetedPing();
  }

  /// Schedule next targeted ping after interval
  void _scheduleNextTargetedPing({int? delayMs}) {
    if (_disposed || !_autoPingEnabled || !_targetedModeEnabled) {
      debugLog('[TRACE] Not in targeted mode, not scheduling next trace');
      return;
    }

    _targetedTimer?.cancel();
    final wait = delayMs ?? _autoPingIntervalMs;
    if (wardrivingMinimumSeconds != null) {
      _nextTraceMs = wardrivingClock() + wait;
    }
    _targetedTimer = Timer(Duration(milliseconds: wait), () {
      debugLog('[TRACE] Targeted ping timer fired');
      if (_disposed) return;
      if (_connection.currentStep != ConnectionStep.connected) {
        debugLog('[TRACE] Not connected, ignoring timer');
        return;
      }
      if (_autoPingEnabled && _targetedModeEnabled) {
        if (_pingInProgress) {
          debugLog('[TRACE] Ping already in progress, skipping');
          return;
        }
        _skipReason = null;
        _sendTargetedPing();
      }
    });

    // Notify callback for countdown display
    onAutoPingScheduled?.call(wait, _skipReason);

    debugLog('[TRACE] Next targeted ping scheduled in ${wait}ms');
  }

  /// Stop any active TX echo tracking window
  /// Called when disabling auto mode to prevent late timer callbacks from
  /// triggering pings during cooldown (race condition fix)
  Future<void> stopEchoTracking() async {
    debugLog('[PING] Stopping TX echo tracking and RX window timer');
    if (!_txWindowFinalizing) {
      _cancelPendingTxWindow();
      _completeTxWindowGate();
    }
    // Unlock ping controls if the window was in progress
    _pingInProgress = false;
    if (_txWindowFinalizing) await waitForTxWindow();
    await _settling;
  }

  Future<void>? _settling;
  Future<void> _settleInterrupted(String id, int counter, String? heard) async {
    if (finishTag == null) return;
    try {
      await finishTag!(id, counter, heard);
    } catch (_) {
      debugError('[PING] Radio outcome retained for retry');
    }
    if (counter == 2047 && !_disposed && getSessionId?.call() == id) {
      await onSessionLimitReached?.call();
    }
  }

  String _heardSoFar() {
    final echoes = _txTracker?.repeaters.entries.map((entry) {
      final snr = entry.value.snr;
      return '${entry.key}(${snr?.toStringAsFixed(2) ?? 'null'})';
    }).join(',');
    return echoes == null || echoes.isEmpty ? 'None' : echoes;
  }

  void _cancelPendingTxWindow() {
    final dispatch = _dispatch;
    if (dispatch != null) {
      dispatch.cancel();
      _settling = dispatch.settled.future;
    }
    final counter = _pendingTxPingCounter;
    final id = _pendingSession;
    if (id != null && counter != null && finishTag != null) {
      _settling = _settleInterrupted(id, counter, _heardSoFar());
    }
    _rxWindowTimer?.cancel();
    _rxWindowTimer = null;
    _rxWindowCountdown.stop();
    _txTracker?.stopTracking();
    _pendingTxTimestamp = null;
    _pendingTxNoiseFloor = null;
    _pendingTxPingCounter = null;
    _pendingTxWireTag = null;
  }

  /// Dispose of resources
  void dispose() {
    // A send suspended on its fresh fix or BLE write resumes after this. The
    // epoch bump makes it bow out, and the cleared modes and [_disposed] stop
    // any skip or failure path from re-arming a timer (the provider disposes
    // on a radio drop without a force disable first).
    _disposed = true;
    _sendEpoch++;
    _autoPingEnabled = false;
    _passiveModeEnabled = false;
    _hybridModeEnabled = false;
    _targetedModeEnabled = false;
    _pendingDisable = false;
    if (!_txWindowFinalizing) {
      _cancelPendingTxWindow();
      _completeTxWindowGate();
    }
    _autoTimer?.cancel();
    _autoTimer = null;
    _pendingDisableTimeout?.cancel();
    _pendingDisableTimeout = null;
    _bankedPing = null;
    _cooldownTimer.stop();
    _manualPingCooldownTimer.stop();
    _stopDiscoveryMode();
    _stopTargetedMode();
    _wakelockService.dispose();
  }
}

/// Ping validation result
enum PingValidation {
  /// All conditions met, can ping
  valid,

  /// Not connected to device
  notConnected,

  /// External antenna not configured
  externalAntennaRequired,

  /// Power level not set (unknown device model)
  powerLevelRequired,

  /// No GPS lock
  noGpsLock,

  /// The position is too old to pair with the ping's send time.
  gpsDataStale,

  /// GPS accuracy too low (> 100 meters)
  gpsInaccurate,

  /// Outside service area (zone validation handled by API)
  /// Reserved for future use with dynamic zone boundaries
  outsideGeofence,

  /// Too close to last ping (< 25m)
  tooCloseToLastPing,

  /// Cooldown period active (< 5s since last ping)
  cooldownActive,

  /// Manual ping cooldown period active (< 15s since last manual ping)
  manualCooldownActive,

  /// TX not allowed by API (zone at capacity)
  txNotAllowed,

  /// GPS says the phone is in an aircraft (altitude or speed gate)
  airborne,

  /// Smart Pinging: the square already has a recent bidir or disc result
  recentlyCovered,
}

extension PingValidationExtension on PingValidation {
  String get message {
    switch (this) {
      case PingValidation.valid:
        return 'Ready to ping';
      case PingValidation.notConnected:
        return 'Not connected to device';
      case PingValidation.externalAntennaRequired:
        return 'Select antenna option before pinging';
      case PingValidation.powerLevelRequired:
        return 'Select power level (unknown device)';
      case PingValidation.noGpsLock:
        return 'Waiting for GPS lock';
      case PingValidation.gpsDataStale:
        return 'Waiting for a fresh GPS position';
      case PingValidation.gpsInaccurate:
        return 'GPS accuracy too low (> 100 meters)';
      case PingValidation.outsideGeofence:
        return 'Outside service area';
      case PingValidation.tooCloseToLastPing:
        return 'Move ${PingService.currentMinDistance}m before next ping';
      case PingValidation.cooldownActive:
        return 'Wait 5 seconds between pings';
      case PingValidation.manualCooldownActive:
        return 'Wait 15 seconds between manual pings';
      case PingValidation.txNotAllowed:
        return 'No flood slots available';
      case PingValidation.airborne:
        return 'Wardriving from an aircraft is not allowed';
      case PingValidation.recentlyCovered:
        return 'Square recently covered, deferred';
    }
  }
}

/// Which kind of auto ping is sitting in the Smart Pinging bank.
enum BankedPingType {
  /// A deferred TX ping (Active or Hybrid mode).
  tx,

  /// A deferred discovery request (Discovery or Hybrid mode).
  discovery,
}
