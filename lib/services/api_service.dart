import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;

import '../utils/connection_messages.dart'
    show radioRegistrationMessages, radioRegistrationFailed;
import '../utils/constants.dart' show AppConstants;
import '../utils/reporting_watts.dart';
import '../utils/zone_group.dart';
import '../models/carpeater_report.dart';
import '../models/drive_activity.dart';
import '../models/flood_scope.dart';
import '../models/device_catalog.dart';
import '../models/repeater.dart';
import '../utils/debug_logger_io.dart';
import '../utils/dynamic_coverage.dart';
import '../utils/mvt_cells.dart';
import 'app_auth/enrollment_client.dart';
import 'app_auth/drive_deadline.dart';
import 'app_auth/tag_reservations.dart';
import 'app_auth/mapping_authorization.dart';
import 'app_auth/models.dart' show AuthScope, AuthStatus;
import 'app_auth/signed_transport.dart';
import 'api_queue_service.dart' show altitudeLabelSummary;
import 'border_loader.dart' show BorderAnswer;
import 'meshcore/mapping_datagram.dart';
import 'meshcore/regional_carpeater_filter.dart';
import 'network_state_service.dart';
import 'server_config.dart';

/// Result of a batch upload attempt
///
/// [unreachable] is deliberately separate from [retryable]: the data is fine,
/// we simply never got an answer. The queue must not spend a retry on it, or a
/// drive through a dead zone burns the whole ladder and strands the pings
/// (#437).
///
/// [held] means the batch never left: the server's storm brake is running for
/// this session (a 429 `rate_limited` with `Retry-After`, see
/// [ApiService.wardriveBackoff]). Like [unreachable] it says nothing about the
/// data and must not spend a retry.
enum UploadResult {
  success,
  retryable,
  unreachable,
  held,
  sessionError,
  operationConflict,
  nonRetryable
}

/// What the server said about a batch sent again after its session ended.
enum EndedOutcome {
  /// The recorded result came back: the batch was committed.
  committed,

  /// The server refused in the way it does when it holds no result.
  absent,

  /// No answer that says anything about the batch. Ask again later.
  pending,
}

typedef EndedReplay = ({
  EndedOutcome outcome,
  int rejected,
  AuthStatus? status,
  Duration? retryAfter,
  int? generation,
  bool vouched,
});

/// Result of attempting to replace a server-expired session.
///
/// A superseded request belongs to an older connection lifecycle. It is not a
/// server or configuration failure, so callers must leave the current owner
/// untouched while they quietly stop, hold their upload, or await the next
/// heartbeat schedule.
enum SessionRecoveryResult { recovered, superseded, failed }

/// A report response that is safe to remove from the local outbox.
enum DeviceReportAcknowledgement { known, pending, dismissed }

/// The request never reached the server: no coverage, DNS failure, connection
/// reset, TLS handshake, or a timeout waiting for the first byte.
///
/// Distinct from the server answering with a rejection, which is a verdict on
/// the data itself.
class _RequestNeverReachedServer implements Exception {
  final Object cause;
  const _RequestNeverReachedServer(this.cause);

  @override
  String toString() => 'Request never reached the server: $cause';
}

/// Classify a thrown request error as "never got an answer" or not.
///
/// A FormatException is excluded on purpose: the server did answer, just with
/// something unparseable, which is a verdict-shaped failure and keeps its place
/// on the retry ladder. SocketException and HandshakeException live in dart:io,
/// which this file must not import because it is shared with the web build, so
/// they are matched by type name.
bool _requestNeverReachedServer(Object error) {
  if (error is FormatException) return false;
  if (error is TimeoutException) return true;
  if (error is http.ClientException) return true;
  final name = error.runtimeType.toString();
  return name.contains('SocketException') ||
      name.contains('HandshakeException');
}

/// True when the request died on a connection the server had already closed,
/// before a single byte of the response arrived.
///
/// The server closes an idle keep-alive connection after 5 seconds; Dart's
/// HttpClient holds one in its pool for 15 and only drops it when it notices
/// the close, which a backgrounded app cannot do while its event loop is
/// frozen. A request written into that gap goes out on a dead socket and never
/// reaches the server at all.
bool _connectionWasAlreadyClosed(Object error) =>
    connectionWasAlreadyClosed(error);

/// A failed repeater read, distinct from a successful empty list.
/// Contains no response body, request headers or credentials.
class RepeaterFetchException implements Exception {
  final int? statusCode;
  const RepeaterFetchException([this.statusCode]);

  bool get isAuthenticationFailure => statusCode == 401 || statusCode == 403;

  @override
  String toString() => isAuthenticationFailure
      ? 'Repeater authentication failed (HTTP $statusCode)'
      : 'Repeater request failed${statusCode == null ? '' : ' (HTTP $statusCode)'}';
}

/// MeshMapper API service
/// Handles communication with the MeshMapper backend
///
/// API Endpoints (matching wardrive.js):
/// - POST /wardrive-api.php/status - Check zone status (geo-auth)
/// - POST /wardrive-api.php/auth - Acquire/release session (geo-auth)
/// - POST /wardrive-api.php/wardrive - Submit wardrive data + heartbeat
class ApiService {
  DiscoveriesReceived? onDiscoveries;
  /// Base URL of the active server's main site. Read on every use: the
  /// server can change at runtime (see [ServerConfig]).
  static String get baseUrl => ServerConfig.siteUrl;

  /// Wardrive API endpoints
  static String get wardriveEndpoint => ServerConfig.wardriveApiUrl('wardrive');
  static String get geoAuthStatusUrl => ServerConfig.wardriveApiUrl('status');
  static String get geoAuthUrl => ServerConfig.wardriveApiUrl('auth');
  static String get borderUrl => ServerConfig.wardriveApiUrl('border');
  static String get deviceCatalogUrl => ServerConfig.wardriveApiUrl('devices');

  /// The app key for the active server: the build-time key on Live, the
  /// dev server's own key on the dev server. Never one for the other.
  static String get apiKey => ServerConfig.apiKey;

  /// Heartbeat buffer - schedule heartbeat 1 minute before session expiry
  static const Duration heartbeatBuffer = Duration(minutes: 1);

  /// Minimum spacing between heartbeat sends. expires_at is server-clock while
  /// the delay math runs on the device clock, so a device running further
  /// ahead of the server than TTL minus [heartbeatBuffer] sees every freshly
  /// extended expiry as already due. Without this floor the "expired, send
  /// immediately" path re-fired the next heartbeat straight from the success
  /// response, one POST per network round trip (361k requests in 64 minutes
  /// from a single device on 2026-08-29).
  static const Duration minHeartbeatSpacing = Duration(seconds: 30);

  /// Circuit breaker: hard cap on scheduled heartbeat sends per minute,
  /// independent of the spacing floor. Tripping it pauses the heartbeat lane
  /// for a minute instead of letting any future bug storm the server.
  static const int maxHeartbeatsPerMinute = 6;

  /// Fallback when a 429 from the wardrive door carries no usable
  /// `Retry-After`: the server's default penalty (60s) plus its 15s margin.
  static const Duration defaultWardriveRetryAfter = Duration(seconds: 75);

  /// Longest hold a `Retry-After` header can impose on the wardrive door.
  static const Duration maxWardriveRetryAfter = Duration(hours: 1);

  // Repeater reads have their own per-host hold, independent of wardriving.
  // A preset change must not bypass the host's Retry-After.
  final Map<String, ({DateTime until, RepeaterFetchException failure})>
      _repeaterReadHolds = {};

  final http.Client _client;
  final MappingAuthorization? installation;
  final NetworkStateSource _networkState;
  final Duration _deviceCatalogTimeout;
  final Duration _borderTimeout;
  final DateTime Function() _now;
  bool _heartbeatEnabled = false; // Track if heartbeat mode is active
  String? _sessionId;
  bool _txAllowed = false;
  final bool Function()? mappingCapable;
  bool get _mappingClient => installation != null || mappingCapable != null;
  bool get _radioEligible => mappingCapable?.call() == true;

  // A session belongs to the server that granted it, even after a switch back.
  int? _sessionRevision;
  bool get _sameServer =>
      _sessionRevision == null || _sessionRevision == ServerConfig.revision.value;
  // Keep the last known ID for passive reception on this site when a
  // driver goes offline. Only the session that obtained it may transmit.
  MappingCodec? _mappingCodec;
  int? _codecRevision;
  MappingCodec? get receiveCodec =>
      _codecRevision == ServerConfig.revision.value ? _mappingCodec : null;
  MappingCodec? get mappingCodec =>
      _sessionRevision != null && _sameServer ? receiveCodec : null;
  bool get mappingHeld =>
      _mappingClient && (!_radioEligible || mappingCodec == null);

  void _applyMappingId(Map data) {
    final id = data['grp_data_app_id'];
    if (id is int && id == receiveCodec?.appId) return;
    _codecRevision = _sessionRevision;
    _mappingCodec = MappingCodec.fromServer(id);
  }

  void Function()? onMappingWithdrawn;

  void withdrawMapping() {
    if (!_txAllowed) return;
    _permitEpoch++;
    _txAllowed = false;
    _capacityTimer?.cancel();
    _fallbackTimer?.cancel();
    onMappingWithdrawn?.call();
    onTransmitChanged?.call();
  }

  bool _rxAllowed = false;
  int? _sessionExpiresAt;
  int _pingCounter =
      0; // per-session TX counter; resets on fresh /auth, not on heartbeat
  Timer? _heartbeatTimer;
  Timer? _heartbeatRetryTimer;

  int _heartbeatRetryCount = 0;
  static const int _maxHeartbeatRetries = 5;
  bool _heartbeatInFlight = false;
  DateTime? _lastHeartbeatSentAt;
  DateTime? _heartbeatWindowStart;
  int _heartbeatWindowCount = 0;
  DateTime? _wardriveBlockedUntil;
  Future<SessionRecoveryResult>? _sessionRecoveryInFlight;
  Function? _onSessionExpiring;
  List<String> _channels = [];
  List<String> _scopes = [];
  bool _enforceHybrid = false;
  bool _enforceDiscDrop = false;
  bool _floodDisabled = false;
  int _minModeInterval = 15;
  bool _scopedAdmission = false;
  bool _wardrivingScopeKnown = false;
  String? _wardrivingScope;
  String? _floodScope;
  String? _floodReason;
  int _minFloodInterval = 120;
  int _apiHopBytes = 1;
  bool _enforceSmartPing = false;
  int _apiSmartPingDays = 14;
  bool _apiSmartPingFloodOnly = true;
  bool _scopeDiscoveryOffered = false;
  bool _enforceScopeDiscovery = false;
  int _apiScopeRefreshDays = 14;

  /// The user's own CARpeater key, sent as `carpeater` on connect and
  /// register auths, never on an offline-mode auth. Null while the CARpeater
  /// switch is off or no full key is set. Owned by AppStateProvider.
  String? carpeaterKey;
  List<String> carpeaterKeys = const [];
  List<CarpeaterReport> _myCarpeaterReports = const [];
  List<CarpeaterReport> get myCarpeaterReports =>
      driveCurrent && installation != null ? _myCarpeaterReports : const [];

  List<String> _regionalCarpeaters = const [];
  String? _lastCarpeaterError;

  /// Callback to get current GPS coordinates for heartbeat
  /// Returns (lat, lon) or null if GPS is not available
  ({double lat, double lon})? Function()? _gpsProvider;

  /// Regional channels from auth response (e.g., ['public', 'ottawa', 'testing'])
  List<String> get channels => List.unmodifiable(_channels);

  /// Regional scopes from auth response (e.g., ['ottawa'])
  List<String> get scopes => List.unmodifiable(_scopes);

  /// Whether hybrid mode is enforced by regional admin
  bool get enforceHybrid => _enforceHybrid;

  /// Whether discovery drop is enforced by regional admin
  bool get enforceDiscDrop => _enforceDiscDrop;

  /// Whether flood traffic (Active/Hybrid modes) is disabled by regional admin
  bool get floodDisabled => _floodDisabled;

  /// Minimum auto-ping interval enforced by regional admin (seconds)
  int get minModeInterval => _minModeInterval;

  /// A known null lets the mapper choose. A missing field is unknown.
  bool get wardrivingScopeKnown => _wardrivingScopeKnown;
  String? get wardrivingScope => _wardrivingScope;
  String? get floodScope => txAllowed && _sameServer ? _floodScope : null;
  String? get floodReason => _floodReason;
  int get minFloodInterval => _minFloodInterval;

  // A signed group transfer can keep the original session ID. Only the
  // member policy changes. Legacy admission still requires an exact match.
  bool _matchesMember(Map zone, String id, bool scoped) {
    final holder = id.split('-').first;
    final member = zone['code'];
    if (member == holder) return true;
    if (!scoped ||
        member is! String ||
        !RegExp(r'^[A-Z0-9]{2,8}$').hasMatch(member)) {
      return false;
    }
    final group = parseZoneGroup(zone);
    return group != null &&
        group.members.contains(holder) &&
        group.members.contains(member);
  }

  void _readFloodPolicy(Map data, Map member,
      {required bool requested, String? choice}) {
    final raw = member['wardriving_scope'];
    _wardrivingScope = raw is String ? normalizeFloodScope(raw) : null;
    _wardrivingScopeKnown = _wardrivingScope != null ||
        (raw == null && member.containsKey('wardriving_scope'));
    final minimum = data['min_flood_interval'];
    _minFloodInterval =
        minimum is int && const {30, 60, 120}.contains(minimum) ? minimum : 120;
    _floodReason = null;
    _floodScope = null;
    if (!_scopedAdmission) return;
    final name = data['flood_scope'];
    final grant = name is String ? normalizeFloodScope(name) : null;
    if (requested &&
        _radioEligible &&
        data['tx_allowed'] == true &&
        data['flood_disabled'] == false &&
        data['replayed'] != true &&
        _wardrivingScopeKnown &&
        grant != null &&
        grant == (_wardrivingScope ?? choice) &&
        (choice == null || grant == choice)) {
      _floodScope = grant;
    } else {
      _floodReason =
          data['reason'] is String ? data['reason'] : 'stale_admission';
    }
  }

  // Activity may revoke an existing permission, never replace its name or
  // grant a denied session. Refresh replies carry member fields at top level.
  void Function()? onPathPolicyChanged;

  void _refreshFloodPolicy(Map data, {bool currentWidth = true}) {
    if (!_scopedAdmission || data['replayed'] == true) return;
    _readFloodPolicy(data, data,
        requested: _floodScope != null, choice: _floodScope);
    _floodDisabled = data['flood_disabled'] == true;
    final width = data['hop_bytes'];
    if (width is int && width >= 1 && width <= 3 && width != _apiHopBytes &&
        (!ServerConfig.isAlpha || currentWidth)) {
      _apiHopBytes = width;
      if (ServerConfig.isAlpha) onPathPolicyChanged?.call();
    }
    if (_floodScope == null) withdrawMapping();
  }

  /// Path hop bytes enforced by regional admin (1, 2, or 3)
  int get apiHopBytes => _apiHopBytes;

  /// Whether hop bytes are enforced by regional admin (only 2 or 3 enforces)
  bool get enforceHopBytes => _apiHopBytes > 1;

  /// Whether Smart Pinging is forced on by the regional admin.
  bool get enforceSmartPing => _enforceSmartPing;

  /// The Smart Pinging window (days) the server sent; only binding when
  /// [enforceSmartPing] is true. 14 when the field is missing or invalid.
  int get apiSmartPingDays => _apiSmartPingDays;

  /// Whether Smart Pinging holds a flood (TX) ping back only for a green
  /// square and never holds a discovery request; only binding when
  /// [enforceSmartPing] is true. True when the field is
  /// missing or anything other than false / 0.
  bool get apiSmartPingFloodOnly => _apiSmartPingFloodOnly;

  /// Whether the last live auth carried the `scope_discovery` key at all.
  /// The key's PRESENCE is the gate: a server that predates the feature never
  /// sends it, and the app must never ask a repeater for its scopes without
  /// it, whatever the user's own switch says.
  bool get scopeDiscoveryOffered => _scopeDiscoveryOffered;

  /// Whether scope discovery is forced on by the regional admin.
  bool get enforceScopeDiscovery => _enforceScopeDiscovery;

  /// The scope discovery refresh window (days) the server sent; only binding
  /// when [enforceScopeDiscovery] is true. 14 when the field is missing or
  /// non-numeric, floored at 7.
  int get apiScopeRefreshDays => _apiScopeRefreshDays;

  /// Every CARpeater key the region shares, replaced in full on every auth.
  /// Upper-case 64 hex, sorted. Empty when the server sent none or predates
  /// the feature.
  List<String> get regionalCarpeaters => List.unmodifiable(_regionalCarpeaters);

  /// `carpeater_error` from the last connect/register answer (`max_reached`
  /// or `invalid`), or null when the key was accepted or none was sent.
  String? get lastCarpeaterError => _lastCarpeaterError;

  /// Fired after every connect/register success with the region's list and
  /// the refusal code, if any. The provider replaces its cache from this.
  void Function(List<String> keys, String? error)? onRegionalCarpeaters;

  ApiService({
    this.installation,
    this.mappingCapable,
    TagReservations? reservations,
    int Function()? elapsed,
    http.Client? client,
    NetworkStateSource? networkState,
    Duration deviceCatalogTimeout = const Duration(seconds: 10),
    Duration borderTimeout = const Duration(seconds: 60),
    DateTime Function()? now,
  })  : reservations = reservations ?? TagReservations.hive(),
        _elapsed = elapsed ?? elapsedMilliseconds,
        _client = client ?? http.Client(),
        _networkState = networkState ?? NetworkStateService.instance,
        _deviceCatalogTimeout = deviceCatalogTimeout,
        _borderTimeout = borderTimeout,
        _now = now ?? DateTime.now;

  /// Fetches the public model catalog without affecting session callbacks.
  Future<DeviceCatalog?> fetchDeviceCatalog() async {
    final stopwatch = Stopwatch()..start();
    final payload = <String, dynamic>{
      if (installation == null) 'key': apiKey,
      'action': 'list'
    };
    final deadline = _now().add(_deviceCatalogTimeout);
    try {
      final response = await _send(
        'POST /wardrive-api.php/devices list',
        () => _client.post(
          Uri.parse(deviceCatalogUrl),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode(payload),
        ),
        deadline: deadline,
      );
      stopwatch.stop();
      if (response.statusCode != 200 ||
          response.bodyBytes.length > DeviceCatalog.maxEncodedBytes) {
        debugWarn('[API] Device catalog request was rejected');
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        debugWarn('[API] Device catalog response was not an object');
        return null;
      }
      final catalog = DeviceCatalog.fromJson(
        decoded,
        encodedLength: response.bodyBytes.length,
      );
      _logApiCall(
        endpoint: '/wardrive-api.php/devices',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: payload,
        response: {
          'revision': catalog.revision,
          'device_count': catalog.devices.length
        },
      );
      return catalog;
    } catch (error) {
      stopwatch.stop();
      debugWarn('[API] Device catalog refresh failed: $error');
      return null;
    }
  }

  /// Reports an unmatched firmware identity without using a session.
  Future<DeviceReportAcknowledgement?> reportUnknownDevice({
    required String manufacturer,
    required String appVersion,
    String? firmwareVersion,
    String? operationId,
  }) async {
    final payload = <String, dynamic>{
      if (installation == null) 'key': apiKey,
      'action': 'report_unknown',
      'manufacturer': manufacturer,
      'app_version': appVersion,
      'firmware_version': firmwareVersion ?? '',
    };
    final deadline = _now().add(_deviceCatalogTimeout);
    try {
      final http.Response response;
      if (installation != null) {
        // The saved report keeps one operation ID across every retry, so a
        // lost acknowledgement is answered from the recorded result.
        final transport = installation!.transport;
        if (transport == null || operationId == null) return null;
        response = (await transport
                .send(PreparedOperation.json(
                    audience: ServerConfig.siteUrl,
                    path: '/wardrive-api.php/devices',
                    purpose: AuthScope.deviceReport,
                    operationId: operationId,
                    fields: payload))
                .timeout(_deviceCatalogTimeout))
            .toHttp();
      } else {
        response = await _send(
          'POST /wardrive-api.php/devices report_unknown',
          () => _client.post(
            Uri.parse(deviceCatalogUrl),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          ),
          deadline: deadline,
        );
      }
      if (response.statusCode != 200 ||
          response.bodyBytes.length > DeviceCatalog.maxEncodedBytes) {
        return null;
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic> ||
          decoded.length != 2 ||
          decoded['success'] != true) {
        return null;
      }
      return switch (decoded['status']) {
        'known' => DeviceReportAcknowledgement.known,
        'pending' => DeviceReportAcknowledgement.pending,
        'dismissed' => DeviceReportAcknowledgement.dismissed,
        _ => null,
      };
    } catch (error) {
      debugWarn('[API] Unknown device report failed: ${error.runtimeType}');
      return null;
    }
  }

  /// Send [request], replaying it once when the first attempt was written onto
  /// a keep-alive socket the server had already closed.
  ///
  /// The server closes an idle connection after 5 seconds while Dart's
  /// HttpClient keeps one in its pool for 15, so a request made in that gap
  /// goes out on a socket that is already gone and comes back as
  /// [_connectionWasAlreadyClosed]. Such a request never reaches the server
  /// (it leaves no access-log entry there), so replaying it is safe and
  /// changes nothing about what the server did. One replay only: a second
  /// failure is a real network problem and belongs to the caller.
  ///
  /// The per-attempt timeout lives at the call site, so the replay gets its
  /// own full allowance rather than the remains of the first one's.
  ///
  /// [prepareReplay], when given, is asked for the replay at the moment it is
  /// about to go out, so a caller whose body depends on state that may have
  /// changed while the first attempt was failing can rebuild it. Returning
  /// null skips the replay and rethrows the first attempt's error.
  Future<http.Response> _send(
    String label,
    Future<http.Response> Function() request, {
    DateTime? deadline,
    Future<http.Response> Function()? Function()? prepareReplay,
  }) async {
    // The closure can capture a body or URL while looking up the other
    // half at send time. A transport retry belongs to this revision only.
    final revision = ServerConfig.revision.value;
    void checkServer() {
      if (revision != ServerConfig.revision.value) {
        throw http.ClientException('Server changed during request');
      }
    }

    Future<http.Response> sendAttempt(Future<http.Response> Function() send) {
      checkServer();
      if (deadline == null) return send();
      final remaining = deadline.difference(_now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('$label deadline expired');
      }
      return send().timeout(remaining);
    }

    Future<http.Response> completeWithinDeadline(
        Future<http.Response> Function() send) async {
      final response = await sendAttempt(send);
      checkServer();
      if (deadline != null && !_now().isBefore(deadline)) {
        throw TimeoutException('$label deadline expired');
      }
      return response;
    }

    try {
      return await completeWithinDeadline(request);
    } catch (e) {
      if (!_connectionWasAlreadyClosed(e)) rethrow;
      checkServer();
      if (deadline != null && !_now().isBefore(deadline)) {
        throw TimeoutException('$label deadline expired');
      }
      final replay = prepareReplay == null ? request : prepareReplay();
      if (replay == null) {
        debugWarn('[API] $label found the connection already closed by the '
            'server, nothing left to send again');
        rethrow;
      }
      debugWarn('[API] $label found the connection already closed by the '
          'server, sending it again');
      return completeWithinDeadline(replay);
    }
  }

  /// Sanitize payload by removing sensitive fields for logging
  Map<String, dynamic> _sanitizePayload(Map<String, dynamic> payload) {
    final sanitized = Map<String, dynamic>.from(payload);
    sanitized.remove('key');
    sanitized.remove('wire_key');
    sanitized.remove('flood_scope');
    sanitized.remove('tags');
    sanitized.remove('wire_tag');
    sanitized.remove('session_id');
    sanitized.remove('public_key');
    sanitized.remove('contact_uri');
    // The user's own CARpeater key (request) and the region's whole list
    // (response) are public keys, and a log file ships with bug reports. The
    // auth lane logs its own count instead.
    sanitized.remove('carpeater');
    sanitized.remove('carpeaters');
    sanitized.remove('carpeater_change');
    sanitized.remove('my_carpeater_reports');
    return sanitized;
  }

  /// Longest raw (non-JSON) response body any log line may carry.
  static const int _maxLoggedBodyChars = 200;

  /// Longest a single nested value may encode to before a log summary
  /// replaces it with a count.
  static const int _maxLoggedValueChars = 200;

  /// Collapse bulk collections inside a payload so a log line stays readable.
  ///
  /// Every scalar field survives untouched, because those are the ones worth
  /// reading. Only a nested list or map that encodes to more than
  /// [_maxLoggedValueChars] is replaced by a count, which is what keeps a
  /// zone border answer (thousands of polygon coordinates) from landing as a
  /// single 15 KB log line. The coordinates themselves are never read back
  /// out of a log, so the count carries the whole diagnostic value: that the
  /// field was present, and how big it was.
  dynamic _summarizeForLog(dynamic value) {
    if (value is Map) {
      return value.map((k, v) => MapEntry(k, _summarizeForLog(v)));
    }
    if (value is List) {
      // Summarize the elements first, so a list of small records keeps the
      // records (a border answer still shows each polygon's zone code) and
      // only the bulk inside them collapses.
      final summarized = value.map(_summarizeForLog).toList();
      final encoded = json.encode(summarized);
      if (encoded.length <= _maxLoggedValueChars) return summarized;
      return '[${value.length} items, ${encoded.length} chars]';
    }
    return value;
  }

  /// Redact a raw `/auth` body before it reaches a log line.
  ///
  /// An auth answer carries the region's whole `carpeaters` key list, and a
  /// debug log file ships with bug reports, so the body may never be logged
  /// verbatim. A body that parses as a JSON object goes through
  /// [_sanitizePayload], the same redaction the request/response summaries
  /// get; anything else (an HTML error page, a truncated stream) is cut to
  /// [_maxLoggedBodyChars] so a stray key list cannot ride out in full.
  String _redactBodyForLog(String body) {
    if (body.isEmpty) return '(empty)';
    try {
      final decoded = json.decode(body);
      if (decoded is Map<String, dynamic>) {
        return json.encode(_sanitizePayload(decoded));
      }
    } catch (_) {
      // Not JSON at all: fall through to the truncation below.
    }
    return body.length > _maxLoggedBodyChars
        ? '${body.substring(0, _maxLoggedBodyChars)}... '
            '(${body.length} chars, truncated)'
        : body;
  }

  /// Check if response indicates maintenance mode, trigger callback if so
  bool _checkMaintenanceMode(Map<String, dynamic> response) {
    if (response['maintenance'] == true) {
      final message = response['maintenance_message'] as String? ??
          'Service is under maintenance';
      final url = response['maintenance_url'] as String?;
      debugLog('[MAINTENANCE] Maintenance mode detected: $message');
      onMaintenanceMode?.call(message, url);
      return true;
    }
    return false;
  }

  /// Log API request/response with timing
  void _logApiCall({
    required String endpoint,
    required String method,
    required Stopwatch stopwatch,
    required int statusCode,
    Map<String, dynamic>? request,
    dynamic response,
  }) {
    if (installation != null) {
      debugLog('[API] $method $endpoint HTTP $statusCode');
      return;
    }
    final durationSec =
        (stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(2);

    String reqSummary;
    if (request != null) {
      reqSummary = json.encode(_sanitizePayload(request));
    } else {
      reqSummary = 'none';
    }

    String resSummary;
    if (response is Map<String, dynamic>) {
      resSummary = json.encode(_summarizeForLog(_sanitizePayload(response)));
    } else if (response is List) {
      resSummary = '[${response.length} items]';
    } else if (response != null) {
      resSummary = response.toString();
    } else {
      resSummary = 'none';
    }

    debugLog('[API] $method $endpoint');
    debugLog('[API]   Request: $reqSummary');
    debugLog('[API]   Response ($statusCode) in ${durationSec}s: $resSummary');
  }

  /// Check if we have a valid session
  bool get hasSession => _sessionId != null;

  /// Whether this session holds a flood slot.
  bool get txAllowed =>
      _txAllowed && !mappingHeld && (!_scopedAdmission || _floodScope != null);

  /// Check if RX is allowed
  bool get rxAllowed => _rxAllowed;

  /// Get session ID
  String? get sessionId => _sessionId;

  int get pingCounter =>
      installation == null ? _pingCounter : reservations.consumed;

  final TagReservations reservations;
  final int Function() _elapsed;
  final DriveDeadline _deadline = DriveDeadline();
  Timer? _driveTimer, _fallbackTimer, _capacityTimer;
  bool _tagsOffered = false;
  String? _fallbackOp;
  DateTime get _paceNow => installation == null
      ? clock.now()
      : DateTime.fromMillisecondsSinceEpoch(_elapsed(), isUtc: true);
  int? _lastCapacityCheck;
  int _driveEpoch = 0;
  int get driveGeneration => _driveEpoch;
  bool _configurationPending = false;
  bool _terminal = false;
  String? get sessionOrigin =>
      installation == null ? null : _sessionId?.split('-').first;
  Future<void> Function(String owner, String id)? onStationary;
  Future<void> Function()? retryTagTransfer;

  bool confirmConfiguration(int generation) {
    if (installation == null) return true;
    if (generation != _driveEpoch ||
        !driveCurrent ||
        _terminal ||
        !_configurationPending ||
        _admitting) {
      return false;
    }
    _configurationPending = false;
    if (!listeningOnly && _tagsOffered && reservations.low) _armFallback();
    onTransmitChanged?.call();
    return true;
  }

  int _permitEpoch = 0;
  int _request = 0;
  int _applied = 0;
  bool _refilling = false;
  bool _admitting = false;
  String? _radio;
  String? _owner;
  String? get driveOwner => _owner;
  String? get driveRadio => _radio;

  /// Applies to the live owner, including force upload and batch recovery.
  bool Function()? privacyHold;

  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? freezeBatch;

  /// The journal's saved text for the batch [freezeBatch] just returned. It
  /// goes on the wire as written, never re-encoded.
  String? Function()? frozenBatchText;

  /// The frozen batch is about to be handed to the network, signed under
  /// this key generation for this installation identity. It completes
  /// before the request can leave.
  Future<void> Function(int generation, String identity)? batchLeaving;

  /// That request could not open a connection: nothing left the phone.
  Future<void> Function()? batchStayed;

  /// The server answered the frozen batch by refusing its session, so it
  /// holds nothing for it. Called before the session error is reported.
  Future<void> Function()? batchRefused;

  /// A batch POST, first attempt or replay, that has no answer yet.
  Completer<void>? _batchOnWire;
  int _sessionCalls = 0;

  /// An admission or a release of this app's own is on the wire. A refusal
  /// that crosses one says nothing reliable about an earlier batch.
  bool get sessionChanging => _sessionCalls > 0 || _admitting;

  /// The server must never see a release or a new admission for this radio
  /// while a batch is still unanswered. Every batch request ends within its
  /// own timeout, so this wait is bounded.
  Future<void> _batchAnswered() async {
    final wire = _batchOnWire;
    if (wire == null) return;
    await wire.future.timeout(const Duration(seconds: 40),
        onTimeout: () => throw unavailable);
  }

  /// After a batch conflict this drive's batches carry observations only.
  /// Its tag supply is renewed by the standalone refill.
  void omitEmbeddedRefill() => _plainBatches = _sessionId;
  String? _plainBatches;
  Future<void> Function(String owner, String id, bool Function() current,
      Map<String, dynamic> metadata)? bindDrive;
  void Function()? onTransmitChanged;
  void Function()? onDriveStorageError;

  bool get driveCurrent =>
      installation == null ||
      (_sessionId != null &&
          _radio != null &&
          installation!.ownerFor(_sessionId!, _radio!) == _owner &&
          _owner != null);
  // A running flood mode waits for capacity and retains its Stop button.
  bool get _floodModeRunning {
    final mode = currentAutoMode?.call();
    return mode == 'active' || mode == 'hybrid';
  }

  bool get _driveBlocked =>
      _admitting ||
      _configurationPending ||
      _terminal ||
      !driveCurrent ||
      !_deadline.canTransmit(_elapsed(), _sessionId!);

  // At a group boundary the old mode may still be Hybrid or Active. Its
  // missing slot must hold that mode without blocking the switch to Discovery.
  bool get canResumeDiscovery =>
      installation != null && _rxAllowed && !_driveBlocked;

  bool get listeningOnly =>
      installation != null &&
      (_driveBlocked || (!txAllowed && (!_rxAllowed || _floodModeRunning)));

  bool get tagsAvailable =>
      txAllowed &&
      _tagsOffered &&
      reservations.session == _sessionId &&
      reservations.available;

  /// Native sleep can suspend all Dart timers. Refresh the view and start a
  /// paced capacity check without ever relying on that timer for permission.
  void onWake() {
    if (installation == null || !hasSession) return;
    onTransmitChanged?.call();
    if (listeningOnly) _scheduleCapacityCheck(immediate: true);
  }

  void _scheduleCapacityCheck({bool immediate = false}) {
    if (installation == null ||
        mappingHeld ||
        !_heartbeatEnabled ||
        !driveCurrent ||
        !listeningOnly ||
        isSessionIdle?.call() == true) {
      return;
    }
    if (!immediate && _capacityTimer?.isActive == true) return;
    final last = _lastCapacityCheck;
    final delay = max(
        wardriveBackoff?.inMilliseconds ?? 0,
        max(immediate ? 0 : 60000,
            last == null ? 0 : last + 30000 - _elapsed()));
    _capacityTimer?.cancel();
    _capacityTimer = Timer(Duration(milliseconds: delay), () async {
      if (!_heartbeatEnabled ||
          mappingHeld ||
          !driveCurrent ||
          !listeningOnly ||
          isSessionIdle?.call() == true) {
        return;
      }
      if (!_heartbeatInFlight && wardriveBackoff == null) {
        _lastCapacityCheck = _elapsed();
        await _recoverExpiredSession();
      }
      _scheduleCapacityCheck();
    });
  }

  RadioPermit permit(String? radio,
      {RadioAction action = RadioAction.autoFlood}) {
    final epoch = _driveEpoch;
    final permitEpoch = _permitEpoch;
    final codec = mappingCodec;
    final until = _deadline.until;
    if (listeningOnly) return RadioPermit(() => false);
    return RadioPermit(
        () =>
            _sameServer &&
            (action == RadioAction.direct || identical(codec, mappingCodec)) &&
            epoch == _driveEpoch &&
            permitEpoch == _permitEpoch &&
            !listeningOnly &&
            (!_scopedAdmission || action == RadioAction.direct || txAllowed) &&
            (installation == null ||
                (switch (action) {
                      RadioAction.direct => _rxAllowed,
                      RadioAction.manualFlood ||
                      RadioAction.autoFlood =>
                        txAllowed && !floodDisabled,
                    }) &&
                    radio?.toLowerCase() == _radio &&
                    until != null &&
                    _elapsed() < until),
        until: until);
  }

  void pauseTransmissions() {
    if (installation == null) return;
    _permitEpoch++;
    _deadline.invalidate();
    _driveTimer?.cancel();
    _fallbackTimer?.cancel();
    _txAllowed = false;
  }

  void _publishActivity(Map data, http.Response response, int sent,
      {bool admission = false}) {
    final id = _sessionId!;
    final expiry = data['expires_at'];
    if (data['replayed'] == true) {
      if (admission || data['tx_allowed'] != true) {
        pauseTransmissions();
        onTransmitChanged?.call();
      }
      return;
    }
    if (expiry is! int || data['tx_allowed'] is! bool) {
      pauseTransmissions();
      _scheduleCapacityCheck();
      onTransmitChanged?.call();
      return;
    }
    final accepted = _deadline.confirm(id,
        sentMs: sent,
        nowMs: _elapsed(),
        serverSeconds: serverDate(response.headers['date']),
        expiresAt: expiry);
    // A same-second confirmation may use the remaining deadline but never extend it.
    final sameDeadline =
        _sessionExpiresAt == expiry && _deadline.canTransmit(_elapsed(), id);
    if (!admission &&
        (accepted || sameDeadline) &&
        data.containsKey('grp_data_app_id')) {
      _applyMappingId(data);
    }
    // Activity can renew an existing slot. Only admission can acquire one.
    final allowed =
        data['tx_allowed'] == true && !mappingHeld && (admission || _txAllowed);
    if (accepted || sameDeadline && _rxAllowed && (admission || !allowed)) {
      if (!allowed && _txAllowed) _permitEpoch++;
      _txAllowed = allowed;
      _sessionExpiresAt = expiry;
      _driveTimer?.cancel();
      _driveTimer = Timer(
          Duration(milliseconds: max(0, _deadline.until! - _elapsed())), () {
        onTransmitChanged?.call();
        _scheduleCapacityCheck(immediate: true);
      });
    } else if (allowed == false || admission && _sessionExpiresAt != expiry) {
      pauseTransmissions();
    }
    if (!admission && _sessionExpiresAt != null) {
      scheduleHeartbeat(_sessionExpiresAt!);
    }
    if (listeningOnly) {
      _scheduleCapacityCheck();
    } else {
      _capacityTimer?.cancel();
      if (_tagsOffered && reservations.low) _armFallback();
    }
    onTransmitChanged?.call();
  }

  Future<IssuedTag?> reserveTag(String id, CaptureTx capture) async {
    if (id != _sessionId ||
        listeningOnly ||
        !txAllowed ||
        !_tagsOffered ||
        installation == null) {
      return null;
    }
    try {
      if (reservations.pending != null) await retryTagTransfer?.call();
      if (id != _sessionId || listeningOnly || !txAllowed) return null;
      final result = await reservations.consume(id, ping: capture);
      if (reservations.low && id == _sessionId) _armFallback();
      return result;
    } catch (_) {
      onDriveStorageError?.call();
      rethrow;
    }
  }

  void _armFallback() {
    if (_fallbackTimer?.isActive == true ||
        _refilling ||
        listeningOnly ||
        !txAllowed) {
      return;
    }
    _fallbackTimer = Timer(const Duration(seconds: 10), fallbackRefill);
  }

  Future<void> fallbackRefill() async {
    final id = _sessionId;
    if (id == null ||
        !txAllowed ||
        !_tagsOffered ||
        !reservations.low ||
        listeningOnly ||
        _refilling ||
        wardriveBackoff != null) {
      return;
    }
    _refilling = true;
    try {
      await _signedWardrive({'session_id': id, 'action': 'refill'});
    } catch (_) {
      // The same durable operation travels with the next ordinary request.
    } finally {
      _refilling = false;
    }
  }

  bool _freshAdmissionUsed = false;
  Future<bool>? _freshAdmission;

  /// An invalid proof on drive [id] can mean only that the server no longer
  /// binds that drive to the current key. One fresh admission, signed by the
  /// same key and grant, tells that apart from a verdict on the installation:
  /// it either opens a new drive or is refused itself. It is tried once. A
  /// proof refused again before the server accepted any request of the new
  /// drive gets no second admission.
  Future<bool> _admittedAfresh(String id) {
    final running = _freshAdmission;
    if (running != null) return running;
    if (_freshAdmissionUsed || id != _sessionId) return Future.value(false);
    _freshAdmissionUsed = true;
    debugWarn('[SESSION] Proof refused on the open drive, trying one fresh '
        'admission');
    late final Future<bool> attempt;
    attempt = _recoverExpiredSession()
        .then((result) =>
            result == SessionRecoveryResult.recovered ||
            _sessionId != null && _sessionId != id)
        .catchError((Object _) => false)
        .whenComplete(() {
      if (identical(_freshAdmission, attempt)) _freshAdmission = null;
    });
    return _freshAdmission = attempt;
  }

  Future<http.Response> _signedWardrive(Map<String, dynamic> payload) async {
    final id = _sessionId!;
    final epoch = _driveEpoch;
    final seq = ++_request;
    if (!_sameServer) throw unavailable;
    final standalone = payload['action'] == 'refill';
    bool current() =>
        (payload['data'] == null || privacyHold?.call() != true) &&
        epoch == _driveEpoch &&
        !_admitting &&
        !_terminal &&
        id == _sessionId &&
        driveCurrent;
    if (!current()) throw unavailable;
    if (_deadline.hasRecoveryAnchor && !_deadline.recoverable(_elapsed(), id)) {
      // Do not attach this batch to a replacement. Re-read the owner queue
      // once admission has removed observations tied to the old session.
      final last = _lastCapacityCheck;
      if (!standalone &&
          isSessionIdle?.call() != true &&
          (last == null || _elapsed() - last >= 30000)) {
        _lastCapacityCheck = _elapsed();
        await _recoverExpiredSession();
      }
      throw unavailable;
    }
    var refill = txAllowed &&
            _tagsOffered &&
            !listeningOnly &&
            reservations.low &&
            (standalone || _plainBatches != id)
        ? await reservations.refill(id)
        : null;
    String? operation;
    String? frozen;
    final leaves = batchLeaving;
    final stays = batchStayed;
    if (standalone) {
      if (refill == null) throw unavailable;
      operation = refill['op_id'];
      if (_fallbackOp == operation) throw unavailable;
      _fallbackOp = operation;
      payload['previous'] = refill['previous'];
      if (refill.containsKey('tag_format')) {
        payload['tag_format'] = refill['tag_format'];
      }
    } else {
      if (payload['heartbeat'] == true) {
        payload['action'] = 'heartbeat';
      } else {
        payload['action'] = 'batch';
        operation = mappingOperationId();
        payload['batch_id'] = operation;
      }
      if (refill != null) payload['refill'] = refill;
      if (payload['action'] == 'batch' && freezeBatch != null) {
        payload = await freezeBatch!(payload);
        if (!current()) throw unavailable;
        operation = payload['batch_id'];
        refill = payload['refill'];
        frozen = frozenBatchText?.call();
      }
    }
    final sent = _elapsed();
    http.Response? answer;
    DriveProofRefused? refused;
    final wire = payload['action'] == 'batch' ? Completer<void>() : null;
    if (wire != null) _batchOnWire = wire;
    try {
      answer = await installation!.post('wardrive', payload,
          operationId: operation,
          stillCurrent: current,
          text: frozen,
          leaving: frozen == null || leaves == null
              ? null
              : (grant) =>
                  leaves(grant.generation, installation!.identityOf(grant)),
          stayed: frozen == null ? null : stays,
          openDrive: true);
    } on DriveProofRefused catch (refusal) {
      refused = refusal;
    } on GrantFailure catch (failure) {
      if (current() && failure.status == AuthStatus.rateLimited) {
        _wardriveBlockedUntil =
            _paceNow.add(failure.retryAfter ?? defaultWardriveRetryAfter);
      }
      rethrow;
    } finally {
      wire?.complete();
      if (identical(_batchOnWire, wire)) _batchOnWire = null;
    }
    if (refused != null) {
      // The request is answered, so an admission may follow it now.
      if (!await _admittedAfresh(id)) await refused.hold();
      throw refused;
    }
    final response = answer!;
    if (!current()) throw unavailable;
    final data = jsonDecode(response.body) as Map;
    if (response.statusCode != 200 || data['success'] != true) {
      // A request can reach the server after one dispatched later. A
      // terminal refusal still governs this exact session and owner.
      final terminal = const {
        'session_revoked',
        'session_invalid',
        'bad_session',
        'zone_disabled'
      }.contains(data['reason']);
      if (!terminal && seq < _applied) throw unavailable;
      if (terminal) _terminal = true;
      if (data['reason'] == 'session_revoked' &&
          data['sub_reason'] == 'stationary' &&
          onStationary != null) {
        pauseTransmissions();
        try {
          await onStationary!(_owner!, id);
        } catch (_) {
          onDriveStorageError?.call();
        }
        if (epoch != _driveEpoch || id != _sessionId) throw unavailable;
      }
      if (const {
        'session_expired',
        'session_revoked',
        'session_invalid',
        'bad_session',
        'zone_disabled'
      }.contains(data['reason'])) {
        _applied = seq;
        pauseTransmissions();
        onTransmitChanged?.call();
        if (standalone && data['reason'] != 'session_expired') {
          _clearSession();
          await onSessionError?.call(data['reason'], data['message'],
              subReason: data['sub_reason']);
        } else if (standalone) {
          _scheduleCapacityCheck(immediate: true);
        }
      }
      return response;
    }
    // The server accepted a request of this drive: its binding is good.
    _freshAdmissionUsed = false;
    // Dispatch order need not match the server's decision order. A late
    // refill can release the slot after an overtaking batch was approved.
    // current() has fenced out older admissions and other drive owners.
    if (seq >= _applied || data['tx_allowed'] != true) {
      _refreshFloodPolicy(data, currentWidth: seq >= _applied);
    }
    if (data['tx_allowed'] != true) {
      _applied = max(_applied, seq);
      withdrawMapping();
    }
    if (refill != null &&
        seq >= _applied &&
        txAllowed &&
        data['tx_allowed'] == true &&
        data['tags'] != null) {
      await reservations.accept(id, refill, data);
      if (!current()) throw unavailable;
    }
    if (seq >= _applied) {
      if (!standalone) {
        _applied = seq;
        _publishActivity(data, response, sent);
      } else if (data['tx_allowed'] != true) {
        if (!_rxAllowed) pauseTransmissions();
        _scheduleCapacityCheck();
      }
    }
    return response;
  }

  /// Get session expiry timestamp
  int? get sessionExpiresAt => _sessionExpiresAt;

  /// Set callback for session expiring notification
  set onSessionExpiring(Function callback) {
    _onSessionExpiring = callback;
  }

  /// Check zone status via geo-auth API
  /// Matches checkZoneStatus() in wardrive.js
  Future<Map<String, dynamic>?> checkZoneStatus({
    required double lat,
    required double lon,
    required double accuracyMeters,
    required String appVersion,
    String? radioFreq,
  }) async {
    final stopwatch = Stopwatch()..start();
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final payload = {
        'lat': lat,
        'lng': lon, // API expects lng, not lon
        'accuracy_m': accuracyMeters,
        'ver': appVersion,
        'timestamp': timestamp,
        if (installation == null) 'key': apiKey,
        // The radio preset picks which of the zone's preset rows answers
        // slots_max and flood_disabled. Without it the server uses the `*` row.
        if (radioFreq != null) 'radio_freq': radioFreq,
      };

      final response = await _send(
        'POST /wardrive-api.php/status',
        () => _client
            .post(
              Uri.parse(geoAuthStatusUrl),
              headers: {'Content-Type': 'application/json'},
              body: json.encode(payload),
            )
            .timeout(const Duration(seconds: 10)),
      );

      stopwatch.stop();

      if (installation == null && response.statusCode != 200) {
        debugError(
            '[API] /wardrive-api.php/status returned HTTP ${response.statusCode}');
        debugError(
            '[API]   Response body: ${response.body.isEmpty ? '(empty)' : response.body}');
        debugError('[API]   Response headers: ${response.headers}');
      }

      Map<String, dynamic>? data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        // CDN/proxy can return HTML error pages with HTTP 200
        debugError(
            '[API] Non-JSON response from /status (HTTP ${response.statusCode}): '
            '${response.body.length > 200 ? response.body.substring(0, 200) : response.body}');
      }

      _logApiCall(
        endpoint: '/wardrive-api.php/status',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: payload,
        response: data,
      );

      return data;
    } catch (e) {
      stopwatch.stop();
      debugError('[API] POST /wardrive-api.php/status failed: $e');
      return null;
    }
  }

  /// Fetch regional boundary polygons from the MeshMapper API.
  ///
  /// Returns the `{code, polygon}` maps (`polygon` is a list of `[lat, lon]`
  /// pairs as sent by the server) with the body's `border_hash`, which the
  /// server sends only on a complete answer. Returns `null` on failure, on
  /// maintenance mode and on the HTTP 503 `border_unavailable` answer (a
  /// polygon the server could not read; see docs/APP_API.md in
  /// MeshMapper_Server).
  ///
  /// A group's answer can be megabytes, so each attempt gets a long
  /// allowance and is aborted when it runs out. A plain Future timeout would
  /// leave the body downloading in the background, and the next zone check
  /// would start another one on top of it. The returned future only
  /// completes once the request has really ended. An abort is never sent
  /// again; the one replay [_send] makes (the server closed a reused
  /// connection before any header) gets its own allowance, so the call can
  /// take up to twice [_borderTimeout].
  Future<BorderAnswer?> fetchBorderPolygons({
    required double lat,
    required double lon,
    required String appVersion,
  }) async {
    final stopwatch = Stopwatch()..start();
    try {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final payload = {
        'lat': lat,
        'lng': lon,
        'ver': appVersion,
        'timestamp': timestamp,
        if (installation == null) 'key': apiKey,
      };

      Future<http.Response> post() async {
        final abort = Completer<void>();
        final abortTimer = Timer(_borderTimeout, () {
          if (!abort.isCompleted) abort.complete();
        });
        try {
          final request = http.AbortableRequest('POST', Uri.parse(borderUrl),
              abortTrigger: abort.future)
            ..headers['Content-Type'] = 'application/json'
            ..body = json.encode(payload);
          final streamed = await _client.send(request);
          return await http.Response.fromStream(streamed);
        } finally {
          abortTimer.cancel();
        }
      }

      // The abort ends an attempt at _borderTimeout. The outer timeout is
      // only a backstop for a client that ignores the abort trigger, so the
      // caller's in-flight guard can never stay set forever.
      final response = await _send(
        'POST /wardrive-api.php/border',
        () => post().timeout(_borderTimeout + const Duration(seconds: 15)),
      );

      stopwatch.stop();

      if (response.statusCode != 200) {
        debugError(
            '[BORDER] /wardrive-api.php/border returned HTTP ${response.statusCode}');
        debugError(
            '[BORDER]   Response body: ${response.body.isEmpty ? '(empty)' : response.body}');
      }

      Map<String, dynamic>? data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        debugError(
            '[BORDER] Non-JSON response from /border (HTTP ${response.statusCode}): '
            '${response.body.length > 200 ? response.body.substring(0, 200) : response.body}');
      }

      _logApiCall(
        endpoint: '/wardrive-api.php/border',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: payload,
        response: data,
      );

      if (data == null) return null;
      if (_checkMaintenanceMode(data)) return null;
      if (response.statusCode != 200 || data['success'] == false) {
        // 503 border_unavailable among them: never shown, never saved.
        return null;
      }

      final polygons = data['polygons'];
      if (polygons is! List) return null;
      final hash = data['border_hash'];

      return BorderAnswer(
        polygons
            .whereType<Map>()
            .map((p) => Map<String, dynamic>.from(p))
            .toList(),
        borderHash: hash is String && hash.isNotEmpty ? hash : null,
      );
    } catch (e) {
      stopwatch.stop();
      if (e is http.RequestAbortedException) {
        debugError('[BORDER] POST /wardrive-api.php/border aborted after '
            '${_borderTimeout.inSeconds}s');
      } else {
        debugError('[BORDER] POST /wardrive-api.php/border failed: $e');
      }
      return null;
    }
  }

  /// Request authentication with MeshMapper geo-auth API
  /// Matches requestAuth() in wardrive.js
  ///
  /// @param reason Either "connect" (acquire session), "register" (new device), or "disconnect" (release session)
  /// @param publicKey Device public key (for existing auth flow)
  /// @param contactUri Signed contact URI (for registration flow)
  /// @param offlineMode Set to true when uploading offline session data
  /// @param skipSessionStore When true, does not write to shared _sessionId/_txAllowed/etc. Caller manages session locally.
  /// @param sessionId Explicit session ID for disconnect. When provided, disconnect uses this instead of _sessionId and skips _clearSession().
  /// Omit requestFlood for legacy admission. Include a personal floodScope
  /// only with the member's iataCode. A move during admission cancels that choice.
  /// @param keepPolicy On a disconnect release that a connect for the same radio follows at once (a group handoff): clear the session itself but keep the zone policy the UI reads, see [_clearSession].
  /// @returns Map with success, session_id, tx_allowed, rx_allowed, expires_at, reason, message
  Future<Map<String, dynamic>?> requestAuth({
    required String reason,
    String? publicKey, // Now optional - either publicKey or contactUri required
    String? contactUri, // NEW: for registration flow
    String? who,
    String? appVersion,
    double? power,
    String? iataCode,
    String? model,
    String? radioFreq,
    double? lat,
    double? lon,
    double? accuracyMeters,
    bool offlineMode = false,
    bool skipSessionStore = false,
    bool Function()? shouldStoreSession,
    String? sessionId,
    Map<String, dynamic>? extras,
    bool keepPolicy = false,
    bool configureBeforeTransmit = false,
    CarpeaterReport? changeCarpeaterReport,
    bool? requestFlood,
    String? floodScope,
  }) async {
    final live = installation != null &&
        !skipSessionStore &&
        !offlineMode &&
        sessionId == null;
    final revision = ServerConfig.revision.value;
    final admitting = live && reason != 'disconnect';
    if (changeCarpeaterReport != null &&
        (!ServerConfig.isAlpha || !admitting || reason != 'connect' ||
            !myCarpeaterReports.contains(changeCarpeaterReport))) {
      throw unavailable;
    }
    final epoch = live ? ++_driveEpoch : _driveEpoch;
    if (admitting) _admitting = true;
    bool current() =>
        revision == ServerConfig.revision.value &&
        (!live || epoch == _driveEpoch) &&
        shouldStoreSession?.call() != false;
    final radio = publicKey?.toLowerCase();
    final stopwatch = Stopwatch()..start();
    if (live) _sessionCalls++;
    try {
      final payload = <String, dynamic>{
        if (installation == null) 'key': apiKey,
        'reason': reason,
      };

      // Prefer contact_uri (signed) over public_key (unsigned)
      if (contactUri != null) {
        payload['contact_uri'] = contactUri;
      } else if (publicKey != null) {
        payload['public_key'] = publicKey;
      } else if (reason != 'disconnect') {
        throw Exception('Either contactUri or publicKey must be provided');
      }

      // Add offline_mode flag for offline session uploads
      if (offlineMode) {
        payload['offline_mode'] = true;
      }

      // Caller-supplied telemetry (the airborne block's release call). The
      // server keys off `reason` alone and ignores keys it does not know.
      if (extras != null) {
        payload.addAll(extras);
        payload.remove('request_flood');
        payload.remove('flood_scope');
        payload.remove('carpeater_change');
        payload.remove('carpeaters');
      }

      // For connect/register: add device metadata and GPS coords
      if (reason == 'connect' || reason == 'register') {
        // A missing region would fail the signed request schema before the
        // server could distinguish the radio from the installation.
        if (live &&
            reason == 'register' &&
            (iataCode == null || iataCode.trim().isEmpty)) {
          return {
            'success': false,
            'reason': 'registration_failed',
            'message': radioRegistrationMessages['region_mismatch'],
          };
        }
        if (lat == null || lon == null) {
          throw Exception('GPS coordinates required for $reason');
        }

        if ((_mappingClient || requestFlood != null) &&
            !offlineMode &&
            !skipSessionStore) {
          payload['ping_transport'] = 'grp_data_v1';
          if (requestFlood != null) {
            final choice = floodScope == null || iataCode == null ||
                    iataCode.trim().isEmpty
                ? null
                : normalizeFloodScope(floodScope);
            payload['request_flood'] =
                requestFlood && (floodScope == null || choice != null);
            if (requestFlood && choice != null) payload['flood_scope'] = choice;
          }
          if (!_radioEligible) payload['rx_only'] = true;
          if (installation != null) payload['tag_format'] = 'compact';
        }
        if (who != null) payload['who'] = who;
        payload['ver'] = appVersion ?? 'UNKNOWN';
        // Offline ver belongs to the saved drive. Only the running build
        // determines whether this connect or registration may upload it.
        if (offlineMode) payload['uploader_ver'] = AppConstants.appVersion;
        if (power != null) {
          payload['power_dbm'] = outputDbm(power);
          payload['power'] = wirePower(power);
        }
        if (iataCode != null) payload['iata'] = iataCode;
        if (model != null) payload['model'] = model;
        if (radioFreq != null) payload['radio_freq'] = radioFreq;
        // The user's own CARpeater, shared with the region. Never on an
        // offline-mode auth: that one bypasses the zone gate and would file
        // the key under the upload zone, not the zone the car drives in.
        if (changeCarpeaterReport != null) {
          payload['carpeater_change'] = changeCarpeaterReport.change;
        } else if (ServerConfig.isAlpha && !offlineMode && !skipSessionStore &&
            carpeaterKey == null) {
          payload['carpeaters'] = RegionalCarpeaterFilter.sanitize(carpeaterKeys);
        } else if (carpeaterKey != null && !offlineMode) {
          payload['carpeater'] = carpeaterKey;
        }
        payload['coords'] = {
          'lat': lat,
          'lng': lon, // Convert lon → lng for API
          'accuracy_m': accuracyMeters ?? 999,
          'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        };
      } else {
        // For disconnect: use explicit sessionId if provided, otherwise shared _sessionId
        payload['session_id'] = sessionId ?? _sessionId;

        // The mode running at release. Connect and register have no session
        // yet, an offline-mode auth is not a live session, and a release that
        // names an explicit session id is the offline upload closing its own
        // isolated session, which has no mode of its own.
        if (reason == 'disconnect' && sessionId == null) {
          final releaseMode = currentAutoMode?.call();
          if (releaseMode != null) payload['auto_mode'] = releaseMode;
        }
      }

      // Give auth attempts more room on a constrained link so a
      // high-latency response can arrive before the request times out.
      final authTimeout = _networkState.current.isConstrained
          ? const Duration(seconds: 30)
          : const Duration(seconds: 10);
      if (live &&
          (_owner != null && (radio != _radio || !driveCurrent) ||
              radio == null ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(radio))) {
        throw unavailable;
      }
      if (live) await _batchAnswered();
      final sent = live ? _elapsed() : -1;
      final response = installation != null
          ? await installation!.post('auth', payload, stillCurrent: current)
          : await _send(
              'POST /wardrive-api.php/auth',
              () => _client
                  .post(
                    Uri.parse(geoAuthUrl),
                    headers: {'Content-Type': 'application/json'},
                    body: json.encode(payload),
                  )
                  .timeout(authTimeout),
            );

      stopwatch.stop();

      if (installation == null && response.statusCode != 200) {
        debugError(
            '[API] /wardrive-api.php/auth returned HTTP ${response.statusCode}');
        debugError(
            '[API]   Response body: ${_redactBodyForLog(response.body)}');
      }

      Map<String, dynamic> data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        debugError(
            '[API] Non-JSON response from /auth (HTTP ${response.statusCode}): '
            '${_redactBodyForLog(response.body)}');
        rethrow;
      }

      _logApiCall(
        endpoint: '/wardrive-api.php/auth',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: payload,
        response: data,
      );

      if (reason == 'register' &&
          data['success'] == false &&
          (data['reason'] == 'registration_failed' ||
              data['reason'] == 'unknown_device')) {
        final detail = data['sub_reason'];
        final message = radioRegistrationMessages[detail];
        debugWarn('[API] Radio registration declined: ${data['reason']} '
            '(${message == null ? 'unspecified' : detail})');
        // The old App-key response has a timestamp message used to query
        // the radio clock. Keep that path for legacy clients.
        if (installation != null || message != null) {
          data['reason'] = 'registration_failed';
          data['message'] = message ?? radioRegistrationFailed;
        }
      }

      // Store session info on successful connect or register
      // Note: 'register' now returns full auth response directly (no retry needed)
      if ((reason == 'connect' || reason == 'register') &&
          data['success'] == true) {
        if (!skipSessionStore) {
          if (shouldStoreSession?.call() == false) {
            debugWarn('[SESSION] Auth succeeded after its owner became stale');
            return data;
          }
          // Only the session that issued the tag can receive its observation.
          // A replacement keeps eligible untagged rows under the same owner.
          final previousSessionId = _sessionId;
          final newSessionId = data['session_id'] as String?;
          if (admitting) {
            if (!current() ||
                response.statusCode != 200 ||
                newSessionId == null ||
                !RegExp(r'^[A-Z]{3}-[0-9]{8}-[0-9]{4,5}$')
                    .hasMatch(newSessionId) ||
                data['expires_at'] is! int ||
                data['tx_allowed'] is! bool ||
                data['rx_allowed'] is! bool ||
                data['zone'] is! Map ||
                !_matchesMember(
                    data['zone'], newSessionId, requestFlood != null)) {
              throw invalidProof;
            }
            final owner = installation!.ownerFor(newSessionId, radio!);
            if (owner == null || (_owner != null && _owner != owner)) {
              throw unavailable;
            }
            bool valid() =>
                current() &&
                installation!.ownerFor(newSessionId, radio) == owner;
            try {
              await reservations.admit(owner, newSessionId, data,
                  current: valid);
              if (!valid()) throw unavailable;
              await bindDrive?.call(owner, newSessionId, valid, {
                'devicePublicKey': radio,
                'deviceName': who,
                'deviceModel': model,
                'powerLevel': power,
                'contactUri': contactUri,
                'appVersion': appVersion ?? AppConstants.appVersion,
                'radioConfig': radioFreq,
              });
              if (!valid()) throw unavailable;
            } on GrantFailure {
              rethrow;
            } catch (_) {
              onDriveStorageError?.call();
              throw unavailable;
            }
            _tagsOffered =
                data['tx_allowed'] == true && data['issued_through'] is int;
            _owner = owner;
            _radio = radio;
          }
          // A withdrawal of scope discovery takes effect before anything is
          // awaited: a lookup already out could otherwise complete and send
          // its scope request while the queue cleanup below runs.
          _applyScopeDiscovery(data, withdrawOnly: true);
          if (previousSessionId != null &&
              newSessionId != null &&
              previousSessionId != newSessionId) {
            debugLog(
                '[SESSION] New session id issued (was $previousSessionId, now $newSessionId). '
                'Queued wire tags are stale');
            await onSessionIdChanged?.call(previousSessionId, newSessionId);
            if (shouldStoreSession?.call() == false) {
              debugWarn(
                  '[SESSION] Auth owner became stale during queue cleanup');
              return data;
            }
          }
          if (!current()) throw unavailable;
          _sessionId = newSessionId;
          _sessionRevision = revision;
          if (_mappingClient && data['replayed'] != true) _applyMappingId(data);
          if (previousSessionId != _sessionId) _wardriveBlockedUntil = null;
          _rxAllowed = data['rx_allowed'] == true;
          final scoped = payload.containsKey('request_flood');
          if (_scopedAdmission || scoped) _permitEpoch++;
          _scopedAdmission = scoped;
          final member = data['zone'] is Map ? data['zone'] as Map : const {};
          final choice = payload['flood_scope'];
          final matches = choice == null ||
              member['code'] == iataCode?.trim().toUpperCase();
          _readFloodPolicy(data, member,
              requested: matches && payload['request_flood'] == true,
              choice: choice);
          _floodDisabled = data['flood_disabled'] == true;
          if (admitting) {
            _configurationPending = configureBeforeTransmit;
            _terminal = false;
            _admitting = false;
            _publishActivity(data, response, sent, admission: true);
          } else {
            _txAllowed = data['tx_allowed'] == true && !mappingHeld;
            _sessionExpiresAt = data['expires_at'] as int?;
            _pingCounter = data['resume_counter'] as int? ?? 0;
          }

          // Parse channels array from auth response
          final channelsData = data['channels'];
          if (channelsData is List) {
            _channels = channelsData.cast<String>().toList();
            debugLog('[API] Regional channels: $_channels');
          } else {
            _channels = [];
          }

          // Parse scopes array from auth response
          final scopesData = data['scopes'];
          if (scopesData is List && scopesData.isNotEmpty) {
            _scopes = scopesData.cast<String>().toList();
            debugLog('[API] Regional scopes: $_scopes');
          } else {
            _scopes = [];
          }

          // Parse enforce_hybrid flag from auth response
          _enforceHybrid = data['enforce_hybrid'] == true;
          if (_enforceHybrid) {
            debugLog('[API] Regional admin enforces hybrid mode');
          }

          // Parse disc_drop flag from auth response
          _enforceDiscDrop = data['disc_drop'] == true;
          if (_enforceDiscDrop) {
            debugLog('[API] Regional admin enforces discovery drop');
          }

          if (_floodDisabled) {
            debugLog('[API] Regional admin has disabled flood traffic');
          }

          // Parse min_mode_interval from auth response
          final minInterval = data['min_mode_interval'];
          if (minInterval is int && minInterval > 0) {
            _minModeInterval = minInterval;
            debugLog('[API] Regional admin min interval: ${_minModeInterval}s');
          } else {
            _minModeInterval = 15;
          }

          // Parse hop_bytes from auth response
          final hopBytes = data['hop_bytes'];
          if (hopBytes is int && hopBytes >= 1 && hopBytes <= 3) {
            _apiHopBytes = hopBytes;
            if (_apiHopBytes > 1) {
              debugLog(
                  '[API] Regional admin enforces $_apiHopBytes-byte paths');
            }
          } else {
            _apiHopBytes = 1;
          }

          // Parse smart_ping / smart_ping_days from auth response. Absent on a
          // server that predates the feature: not enforced, 14 days.
          _enforceSmartPing = data['smart_ping'] == true;
          final smartDays = data['smart_ping_days'];
          _apiSmartPingDays =
              (smartDays is int && smartDays >= 1 && smartDays <= 365)
                  ? smartDays
                  : 14;
          final floodOnly = data['smart_ping_flood_only'];
          _apiSmartPingFloodOnly = !(floodOnly == false || floodOnly == 0);
          if (_enforceSmartPing) {
            debugLog(
                '[API] Regional admin enforces smart pinging: $_apiSmartPingDays day window, '
                '${_apiSmartPingFloodOnly ? 'flood only' : 'all pings'}');
          }

          // Scope discovery (APP_API.md). The key's PRESENCE is the gate: a
          // server that predates the feature would store a SCOPES item as a
          // TX row.
          _applyScopeDiscovery(data);
          final sdDays = data['scope_refresh_days'];
          _apiScopeRefreshDays = sdDays is num && sdDays.isFinite
              ? (sdDays.toInt() < 7 ? 7 : sdDays.toInt())
              : 14;
          if (_enforceScopeDiscovery) {
            debugLog(
                '[SCOPES] Regional admin enforces scope discovery: $_apiScopeRefreshDays day window');
          }

          // Note: Heartbeat is enabled by AppStateProvider when auto mode starts
          // (not on initial auth, since heartbeat is only for auto mode)
        }

        // Regional CARpeater list: a full replace on every LIVE connect or
        // register auth, so an entry an admin deleted (or retention aged out)
        // leaves this phone at the next auth. A missing field on a live
        // answer means an empty list (the server contract).
        //
        // An offline-mode or skipSessionStore auth is not a live auth: the
        // offline upload authenticates only to close out its own isolated
        // session, it never sends the user's own `carpeater`, and a server
        // that answers it without the field would wipe the very cache
        // Offline Mode exists to keep.
        if (!offlineMode && !skipSessionStore) {
          _myCarpeaterReports = ServerConfig.isAlpha && live
              ? CarpeaterReport.parse(data['my_carpeater_reports'])
              : const [];
          _regionalCarpeaters =
              RegionalCarpeaterFilter.sanitize(data['carpeaters']);
          final carpeaterError = data['carpeater_error'];
          _lastCarpeaterError =
              carpeaterError is String && carpeaterError.isNotEmpty
                  ? carpeaterError
                  : null;
          debugLog(
              '[AUTH] regional carpeaters: ${_regionalCarpeaters.length} keys'
              '${_lastCarpeaterError != null ? ', carpeater refused: $_lastCarpeaterError' : ''}');
          // Nothing on this lane may fail a connection: a throw from the
          // listener would otherwise land in the outer catch and read as a
          // network failure.
          try {
            onRegionalCarpeaters?.call(
                _regionalCarpeaters, _lastCarpeaterError);
          } catch (e) {
            debugError('[AUTH] regional carpeaters listener threw: $e');
          }
        }
      } else if (reason == 'disconnect') {
        // Only clear shared session when no explicit sessionId was provided
        // (explicit sessionId means caller manages its own session lifecycle)
        // A release only forgets the session it released. A new session
        // stored while this POST was out (a reconnect's connect auth landing
        // inside a handoff's release) must not be nulled by the old one's
        // answer.
        if (sessionId == null) {
          if (_sessionId == null || _sessionId == payload['session_id']) {
            _clearSession(keepPolicy: keepPolicy);
          } else {
            debugLog('[API] Release answered for a session already replaced, '
                'keeping the new one');
          }
        }
      }

      return data;
    } catch (e) {
      stopwatch.stop();
      if (e is GrantFailure && (reason == 'connect' || reason == 'register')) {
        rethrow;
      }
      // Never interpolate a FormatException here. Its toString quotes a
      // window of the source around the parse offset, which is the tail of
      // the very body this lane redacts above, and that tail can hold a full
      // public key. The type and the offset say what went wrong without
      // carrying any of the body.
      final detail = e is FormatException
          ? '${e.runtimeType}${e.offset != null ? ' at offset ${e.offset}' : ''}'
          : '${e.runtimeType}: $e';
      debugError('[API] POST /wardrive-api.php/auth failed: $detail');
      return null;
    } finally {
      if (live) _sessionCalls--;
      if (live && epoch == _driveEpoch) {
        if (admitting) {
          if (_admitting && hasSession) {
            pauseTransmissions();
            _scheduleCapacityCheck();
          }
          _admitting = false;
        } else if (reason == 'disconnect') {
          _clearSession(keepPolicy: keepPolicy);
        }
      }
    }
  }

  /// Time left on the server's storm brake for this session's wardrive door,
  /// or null when nothing is held.
  ///
  /// A 429 `rate_limited` from `/wardrive` (data batch or heartbeat) parks
  /// every sender on that door until the server's `Retry-After` has run: the
  /// batch upload, the keepalive and the per-ping session check alike. The
  /// brake re-arms its penalty on every blocked hit, so one lane knocking
  /// through the penalty would keep all of them locked out. The session
  /// itself stays valid under a brake (APP_API.md, Appendix C item 9).
  ///
  /// Deadline math uses `clock.now()` so the fake-async tests can run the
  /// hold down; in production that is `DateTime.now()`.
  Duration? get wardriveBackoff {
    final until = _wardriveBlockedUntil;
    if (until == null) return null;
    final left = until.difference(_paceNow);
    if (left <= Duration.zero) {
      _wardriveBlockedUntil = null;
      return null;
    }
    return left;
  }

  /// Parse a `Retry-After` header as delta-seconds.
  ///
  /// Missing, non-numeric or non-positive values fall back to
  /// [defaultWardriveRetryAfter] rather than to no backoff at all; anything
  /// longer than [maxWardriveRetryAfter] is clamped to it. HTTP-date values
  /// are not used by the wardrive API and take the default.
  static Duration parseRetryAfter(String? raw) {
    final seconds = int.tryParse(raw?.trim() ?? '');
    if (seconds == null || seconds <= 0) return defaultWardriveRetryAfter;
    final wait = Duration(seconds: seconds);
    return wait > maxWardriveRetryAfter ? maxWardriveRetryAfter : wait;
  }

  /// Record a 429 from the wardrive door as a hold on every sender.
  void _noteWardriveRateLimit(http.Response response, String lane) {
    final wait = parseRetryAfter(response.headers['retry-after']);
    _wardriveBlockedUntil = _paceNow.add(wait);
    debugWarn(
        '[API] /wardrive-api.php/wardrive ($lane) rate limited by the server: '
        'holding every wardrive send for ${wait.inSeconds}s');
  }

  int _lastUploadDroppedScopes = 0;
  int _lastUploadRejected = 0;
  int get lastUploadRejected => _lastUploadRejected;

  /// How many SCOPES items the last [submitWardriveData] call left out of
  /// its replay because scope discovery was withdrawn while the first
  /// attempt was failing. Zero when nothing was left out. The queue reads it
  /// after a success so it counts only what the server actually received.
  int get lastUploadDroppedScopes => _lastUploadDroppedScopes;

  /// Submit wardrive data batch to API
  /// Matches submitWardriveData() in wardrive.js
  ///
  /// @param entries List of wardrive entries (TX/RX)
  /// @returns Map with success, expires_at, reason, message, or null when the
  /// server answered with something unusable
  /// @throws when the request never reached the server, so the caller can tell
  /// that apart from a rejection and hold the data without spending a retry
  Future<Map<String, dynamic>?> submitWardriveData(
      List<Map<String, dynamic>> entries) async {
    _lastUploadDroppedScopes = 0;
    if (privacyHold?.call() == true) return {'reason':'upload_paused'};
    if (_sessionId == null) {
      throw Exception('Cannot submit: no session_id');
    }

    final permitEpoch = _permitEpoch;
    final stopwatch = Stopwatch()..start();
    try {
      final autoMode = currentAutoMode?.call();
      final payload = {
        if (installation == null) 'key': apiKey,
        'session_id': _sessionId,
        'data': entries,
        if (autoMode != null) 'auto_mode': autoMode,
      };

      Future<http.Response> post(Map<String, dynamic> body) => _client
          .post(
            Uri.parse(wardriveEndpoint),
            headers: {'Content-Type': 'application/json'},
            body: json.encode(body),
          )
          .timeout(const Duration(seconds: 30));

      final response = installation != null
          ? await _signedWardrive(payload)
          : await _send(
              'POST /wardrive-api.php/wardrive',
              () => post(payload),
              // Auth may change while a stale socket is failing. Keep adverts
              // bound to the original session and recheck scope discovery.
              prepareReplay: () {
                if (privacyHold?.call() == true) return null;
                final kept = entries.where((row) {
                  if (row['type'] == 'SCOPES' && !_scopeDiscoveryOffered) {
                    _lastUploadDroppedScopes++;
                    return false;
                  }
                  if (row['type'] == 'ADVERT') {
                    return _sessionId == payload['session_id'];
                  }
                  return true;
                }).toList();
                if (kept.length == entries.length) return () => post(payload);
                if (kept.isEmpty) return null;
                return () => post({...payload, 'data': kept});
              },
            );

      stopwatch.stop();

      if (installation == null && response.statusCode != 200) {
        debugError(
            '[API] /wardrive-api.php/wardrive returned HTTP ${response.statusCode}');
        debugError(
            '[API]   Response body: ${response.body.isEmpty ? '(empty)' : response.body}');
      }
      if (response.statusCode == 429) {
        _noteWardriveRateLimit(response, 'data');
      }

      Map<String, dynamic> data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        debugError(
            '[API] Non-JSON response from /wardrive (HTTP ${response.statusCode}): '
            '${response.body.length > 500 ? response.body.substring(0, 500) : response.body}');
        rethrow;
      }

      // Log with data summary including external_antenna values
      final antennaSummary = entries
          .map((e) => e['type'] == 'DEFER'
              ? 'DEFER'
              : '${e['type']}:external_antenna=${e['external_antenna']}')
          .join(', ');
      _logApiCall(
        endpoint: '/wardrive-api.php/wardrive',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: {
          'data': '${entries.length} items',
          'items': antennaSummary,
          'altitude': altitudeLabelSummary(entries),
          if (autoMode != null) 'auto_mode': autoMode,
        },
        response: data,
      );

      if (installation == null &&
          data['success'] == true &&
          permitEpoch == _permitEpoch &&
          payload['session_id'] == _sessionId) {
        _refreshFloodPolicy(data);
      }

      // Update expires_at and schedule heartbeat if provided
      if (installation == null &&
          data['success'] == true &&
          data['expires_at'] != null) {
        _sessionExpiresAt = data['expires_at'] as int;
        scheduleHeartbeat(_sessionExpiresAt!);
      }

      return data;
    } on GrantFailure catch (failure) {
      if (failure.status == AuthStatus.operationConflict) {
        return {'success': false, 'reason': 'operation_conflict'};
      }
      return {'success': false, 'reason': 'upload_paused'};
    } catch (e) {
      stopwatch.stop();
      debugError('[API] POST /wardrive-api.php/wardrive failed: $e');
      // Let uploadBatch tell the two failures apart. Returning null for both
      // is what let a dead socket spend a retry (#437).
      if (_requestNeverReachedServer(e)) throw _RequestNeverReachedServer(e);
      return null;
    }
  }

  /// Send heartbeat to keep session alive
  /// Matches sendHeartbeat() in wardrive.js
  Future<Map<String, dynamic>?> sendHeartbeat({
    double? lat,
    double? lon,
  }) async {
    if (_sessionId == null) {
      debugLog('[HEARTBEAT] Cannot send heartbeat: no session_id');
      return null;
    }

    final permitEpoch = _permitEpoch;
    final stopwatch = Stopwatch()..start();
    try {
      final autoMode = currentAutoMode?.call();
      final payload = <String, dynamic>{
        if (installation == null) 'key': apiKey,
        'session_id': _sessionId,
        'heartbeat': true,
        if (autoMode != null) 'auto_mode': autoMode,
      };

      if (installation != null && (lat == null || lon == null)) return null;
      if (lat != null && lon != null) {
        payload['coords'] = {
          'lat': lat,
          'lon': lon,
          'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        };
      }

      final response = installation != null
          ? await _signedWardrive(payload)
          : await _send(
              'POST /wardrive-api.php/wardrive (heartbeat)',
              () => _client
                  .post(
                    Uri.parse(wardriveEndpoint),
                    headers: {'Content-Type': 'application/json'},
                    body: json.encode(payload),
                  )
                  .timeout(const Duration(seconds: 30)),
            );

      stopwatch.stop();

      if (installation == null && response.statusCode != 200) {
        debugError(
            '[API] /wardrive-api.php/wardrive (heartbeat) returned HTTP ${response.statusCode}');
        debugError(
            '[API]   Response body: ${response.body.isEmpty ? '(empty)' : response.body}');
      }
      if (response.statusCode == 429) {
        _noteWardriveRateLimit(response, 'heartbeat');
      }

      Map<String, dynamic> data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        debugError(
            '[API] Non-JSON response from /wardrive heartbeat (HTTP ${response.statusCode}): '
            '${response.body.length > 500 ? response.body.substring(0, 500) : response.body}');
        rethrow;
      }

      // Log heartbeat with coords info but not sensitive data
      final hasCoords = lat != null && lon != null;
      _logApiCall(
        endpoint: '/wardrive-api.php/wardrive',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: {
          'heartbeat': true,
          'has_coords': hasCoords,
          if (autoMode != null) 'auto_mode': autoMode,
        },
        response: data,
      );

      // Check for maintenance mode
      if (_checkMaintenanceMode(data)) {
        return data;
      }

      if (installation == null &&
          data['success'] == true &&
          permitEpoch == _permitEpoch &&
          payload['session_id'] == _sessionId) {
        _refreshFloodPolicy(data);
      }

      // Update expires_at and schedule next heartbeat if provided
      if (installation == null &&
          data['success'] == true &&
          data['expires_at'] != null) {
        _sessionExpiresAt = data['expires_at'] as int;
        scheduleHeartbeat(_sessionExpiresAt!);
      }

      return data;
    } catch (e) {
      stopwatch.stop();
      debugError(
          '[API] POST /wardrive-api.php/wardrive (heartbeat) failed: $e');
      return null;
    }
  }

  /// Check if session is still valid by sending a heartbeat
  /// Use this before starting any wardrive action (Send Ping, Active Mode, Discovery Mode)
  /// Returns (isValid, errorReason, errorMessage)
  Future<({bool isValid, String? reason, String? message})> checkSessionValid({
    double? lat,
    double? lon,
  }) async {
    if (_sessionId == null) {
      debugWarn('[SESSION] No session to validate');
      return (
        isValid: false,
        reason: 'no_session',
        message: 'No active session'
      );
    }

    // Server backoff (see wardriveBackoff): the brake keeps the session
    // valid, and the check itself is a wardrive post that would re-arm the
    // penalty. Let the action proceed on the last known verdict.
    final hold = wardriveBackoff;
    if (hold != null) {
      debugWarn(
          '[SESSION] Server backoff has ${hold.inSeconds}s left, skipping the '
          'check; session assumed still valid');
      return (isValid: true, reason: null, message: null);
    }

    debugLog('[SESSION] Checking session validity via heartbeat...');
    final result = await sendHeartbeat(lat: lat, lon: lon);

    if (result == null) {
      if (installation != null && !listeningOnly) {
        return (isValid: true, reason: null, message: null);
      }
      debugWarn('[SESSION] Session check failed: no response');
      return (
        isValid: false,
        reason: 'no_response',
        message: 'Server did not respond'
      );
    }

    if (result['success'] == true) {
      debugLog(
          '[SESSION] Session is valid (expires_at: ${result['expires_at']})');
      return (isValid: true, reason: null, message: null);
    }

    // Session is invalid - check reason
    final reason = result['reason'] as String?;
    final message = result['message'] as String?;
    debugWarn('[SESSION] Session invalid: $reason - $message');

    final recovery =
        reason == 'session_expired' ? await _recoverExpiredSession() : null;
    if (recovery == SessionRecoveryResult.recovered) {
      return (isValid: true, reason: null, message: null);
    }
    if (recovery == SessionRecoveryResult.superseded) {
      debugLog('[SESSION] Ignoring stale expired-session preflight');
      return (isValid: false, reason: reason, message: message);
    }

    // Trigger session error callback for critical errors
    const criticalErrors = {
      'session_expired',
      'session_invalid',
      'session_revoked',
      'bad_session',
      'invalid_key',
      'unauthorized',
      'bad_key',
      'zone_full',
      'zone_disabled',
    };
    if (criticalErrors.contains(reason)) {
      _clearSession();
      await onSessionError?.call(reason, message);
    }

    // outside_zone: notify listener but preserve session (backend auto-transfers on zone re-entry)
    if (reason == 'outside_zone') {
      await onSessionError?.call(reason, message);
    }

    return (isValid: false, reason: reason, message: message);
  }

  /// Run at most one replacement auth for a server-expired live session.
  ///
  /// The provider owns the connection-specific request data and rejects this
  /// callback while disconnecting, transferring zones, or offline. Keeping
  /// that policy outside this service lets every wardrive door share one
  /// recovery without coupling ApiService to BLE state.
  Future<SessionRecoveryResult> _recoverExpiredSession() {
    final inFlight = _sessionRecoveryInFlight;
    if (inFlight != null) return inFlight;

    late final Future<SessionRecoveryResult> recovery;
    recovery = _recoverExpiredSessionImpl().then((result) {
      if (installation != null &&
          result == SessionRecoveryResult.failed &&
          hasSession) {
        // Temporary admission or GPS failure. Keep reception and the queue
        // instead of taking the fatal browser-session path.
        pauseTransmissions();
        _scheduleCapacityCheck();
        return SessionRecoveryResult.superseded;
      }
      return result;
    }).whenComplete(() {
      if (identical(_sessionRecoveryInFlight, recovery)) {
        _sessionRecoveryInFlight = null;
      }
    });
    _sessionRecoveryInFlight = recovery;
    return recovery;
  }

  Future<SessionRecoveryResult> _recoverExpiredSessionImpl() async {
    final recover = onSessionExpiredRecovery;
    if (recover == null) {
      debugWarn('[SESSION] Session expired with no live recovery handler');
      return SessionRecoveryResult.failed;
    }

    try {
      debugWarn('[SESSION] Session expired, refreshing live auth');
      final outcome = await recover();
      if (outcome == SessionRecoveryResult.superseded) {
        debugLog('[SESSION] Live session refresh was superseded');
        return outcome;
      }
      if (outcome != SessionRecoveryResult.recovered || _sessionId == null) {
        debugWarn('[SESSION] Live session refresh did not complete');
        return SessionRecoveryResult.failed;
      }

      // A recovery auth replaces expires_at but deliberately does not call
      // enableHeartbeat(), because that would reset a lane the connection
      // already owns. It does own the next schedule, so the expired chain
      // cannot stack a retry behind the replacement session.
      final expiresAt = _sessionExpiresAt;
      if (_heartbeatEnabled && expiresAt != null) {
        scheduleHeartbeat(expiresAt);
      }
      debugLog('[SESSION] Live session refresh complete');
      return SessionRecoveryResult.recovered;
    } catch (e) {
      debugError('[SESSION] Live session refresh failed: $e');
      return SessionRecoveryResult.failed;
    }
  }

  /// Enable heartbeat mode (called when auto mode starts)
  /// Heartbeat is scheduled based on expires_at from API responses
  /// @param gpsProvider Callback to get current GPS coordinates for heartbeat
  void enableHeartbeat({({double lat, double lon})? Function()? gpsProvider}) {
    _heartbeatEnabled = true;
    _scheduleCapacityCheck();
    _gpsProvider = gpsProvider;
    // Schedule initial heartbeat if we have an expiry time
    if (_sessionExpiresAt != null) {
      scheduleHeartbeat(_sessionExpiresAt!);
    }
    debugLog('[HEARTBEAT] Heartbeat mode enabled');
  }

  /// Disable heartbeat mode (called when auto mode stops)
  void disableHeartbeat() {
    _heartbeatEnabled = false;
    _capacityTimer?.cancel();
    _gpsProvider = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatRetryTimer?.cancel();
    _heartbeatRetryTimer = null;
    _heartbeatRetryCount = 0;
    debugLog('[HEARTBEAT] Heartbeat mode disabled');
  }

  /// Schedule heartbeat to fire before session expires
  /// Matches scheduleHeartbeat() in wardrive.js
  /// @param expiresAt Unix timestamp when session expires
  void scheduleHeartbeat(int expiresAt) {
    // Cancel any existing heartbeat timer and reset retry state
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatRetryTimer?.cancel();
    _heartbeatRetryTimer = null;
    _heartbeatRetryCount = 0;

    if (!_heartbeatEnabled) return;

    // Calculate when to send heartbeat (1 minute before expiry). The lane's
    // clock reads go through clock.now() (DateTime.now() in production) so
    // the fake-async regression tests see the same timeline the device does.
    final now = clock.now().millisecondsSinceEpoch ~/ 1000;
    final secondsUntilExpiry = installation == null
        ? expiresAt - now
        : (_deadline.until == null
            ? 90
            : (_deadline.until! - _elapsed()) ~/ 1000);
    final secondsUntilHeartbeat =
        secondsUntilExpiry - heartbeatBuffer.inSeconds;

    // Pacing floor (see minHeartbeatSpacing): a heartbeat may go out at most
    // once per floor interval, no matter how expired the expiry reads. This
    // is what stops a fast device clock from turning every success response
    // into the trigger for the next send.
    final lastSent = _lastHeartbeatSentAt;
    final floorSeconds = lastSent == null
        ? 0
        : minHeartbeatSpacing.inSeconds -
            _paceNow.difference(lastSent).inSeconds;
    // Server backoff (see wardriveBackoff): while the storm brake's
    // Retry-After runs, the keepalive waits it out like every other sender on
    // the wardrive door. Rounded up so the send lands after the hold clears.
    final hold = wardriveBackoff;
    final holdSeconds = hold == null ? 0 : (hold.inMilliseconds + 999) ~/ 1000;
    final delaySeconds =
        max(secondsUntilHeartbeat, max(max(floorSeconds, holdSeconds), 0));

    if (delaySeconds <= 0) {
      // Session is about to expire or already expired - send heartbeat immediately
      debugWarn(
          '[HEARTBEAT] Session expires in ${secondsUntilExpiry}s, sending immediately');
      _sendScheduledHeartbeat();
      return;
    }

    if (holdSeconds > 0 && holdSeconds >= secondsUntilHeartbeat) {
      debugWarn('[HEARTBEAT] Server asked us to back off, next keepalive in '
          '${delaySeconds}s (session expires in ${secondsUntilExpiry}s)');
    } else if (secondsUntilHeartbeat <= 0) {
      debugWarn(
          '[HEARTBEAT] Session expires in ${secondsUntilExpiry}s but a heartbeat '
          'just went out, next in ${delaySeconds}s');
    } else {
      debugLog(
          '[HEARTBEAT] Scheduling in ${secondsUntilHeartbeat}s (session expires in ${secondsUntilExpiry}s)');
    }
    _heartbeatTimer = Timer(Duration(seconds: delaySeconds), () {
      debugLog('[HEARTBEAT] Timer fired, sending keepalive');
      _sendScheduledHeartbeat();
    });
  }

  /// Send scheduled heartbeat with GPS coordinates
  Future<void> _sendScheduledHeartbeat() async {
    // One send in flight at a time. scheduleHeartbeat() cancels pending
    // timers but cannot cancel an already-awaiting send, so without this
    // guard every re-entrant caller (upload success, per-ping session check)
    // stacked another concurrent send chain that never died. Skipping is
    // safe: the in-flight send's own response schedules the next heartbeat.
    if (_heartbeatInFlight) {
      debugLog('[HEARTBEAT] Send already in flight, skipping duplicate');
      return;
    }

    // Server backoff (see wardriveBackoff): a timer armed before the 429
    // landed must not knock on the closed door, since every blocked hit
    // re-arms the penalty. Come back once the hold has run.
    final hold = wardriveBackoff;
    if (hold != null) {
      debugWarn(
          '[HEARTBEAT] Server backoff has ${hold.inSeconds}s left, deferring keepalive');
      _heartbeatRetryTimer?.cancel();
      _heartbeatRetryTimer =
          Timer(hold + const Duration(seconds: 1), _sendScheduledHeartbeat);
      return;
    }

    // Circuit breaker (see maxHeartbeatsPerMinute): if the lane somehow still
    // runs hot, pause it for a minute rather than storm the server.
    final now = _paceNow;
    final windowStart = _heartbeatWindowStart;
    if (windowStart == null ||
        now.difference(windowStart) >= const Duration(minutes: 1)) {
      _heartbeatWindowStart = now;
      _heartbeatWindowCount = 0;
    }
    if (_heartbeatWindowCount >= maxHeartbeatsPerMinute) {
      debugError(
          '[HEARTBEAT] Circuit breaker tripped: $maxHeartbeatsPerMinute sends '
          'inside a minute, pausing heartbeats for 60s');
      _heartbeatRetryTimer?.cancel();
      _heartbeatRetryTimer =
          Timer(const Duration(seconds: 60), _sendScheduledHeartbeat);
      return;
    }
    _heartbeatWindowCount++;
    _heartbeatInFlight = true;
    _lastHeartbeatSentAt = now;

    // The session this keepalive speaks for. A manual action can recover to a
    // replacement session while this send is still in flight, and the late
    // answer about the old one must not cancel or retry the new one's lane.
    final sentSessionId = _sessionId;
    final epoch = _driveEpoch;
    Map<String, dynamic>? result;
    try {
      // Get GPS coordinates from provider (matching wardrive.js behavior)
      final coords = _gpsProvider?.call();
      result = await sendHeartbeat(lat: coords?.lat, lon: coords?.lon);
    } finally {
      _heartbeatInFlight = false;
    }

    if (installation != null && (!_heartbeatEnabled || epoch != _driveEpoch)) {
      return;
    }
    if (result?['success'] != true && _sessionId != sentSessionId) {
      debugLog('[HEARTBEAT] Ignoring a failed keepalive for a session that '
          'has since been replaced');
      return;
    }

    if (result?['success'] == true) {
      debugLog('[HEARTBEAT] Heartbeat successful');
      // Reset retry state on success
      _heartbeatRetryCount = 0;
      _heartbeatRetryTimer?.cancel();
      _heartbeatRetryTimer = null;
      // Next heartbeat will be scheduled when we get new expires_at
    } else if (result == null) {
      // Network error — schedule retry with exponential backoff
      if (_heartbeatRetryCount < _maxHeartbeatRetries) {
        final delay = min(30 * pow(2, _heartbeatRetryCount).toInt(), 120);
        _heartbeatRetryCount++;
        debugWarn(
            '[HEARTBEAT] Network error, scheduling retry $_heartbeatRetryCount/$_maxHeartbeatRetries in ${delay}s');
        _heartbeatRetryTimer?.cancel();
        _heartbeatRetryTimer =
            Timer(Duration(seconds: delay), _sendScheduledHeartbeat);
      } else {
        debugError(
            '[HEARTBEAT] Network error, all $_maxHeartbeatRetries retries exhausted');
      }
      _onSessionExpiring?.call();
    } else {
      // Server returned an error — check if critical
      final reason = result['reason'] as String?;
      final message = result['message'] as String?;
      debugWarn('[HEARTBEAT] Heartbeat failed: $reason - $message');

      const criticalErrors = {
        'session_expired',
        'session_invalid',
        'session_revoked',
        'bad_session',
        'invalid_key',
        'unauthorized',
        'bad_key',
        'zone_full',
        'zone_disabled',
      };

      // An idle app (no mode running or stopping, no ping in flight, nothing
      // queued) has no use for a fresh session. This is the Android case
      // where a stopped mode lets the process freeze in the background, the
      // keepalive never fires, and the overdue one comes back expired on
      // resume: recovering here minted a session that never saw a ping. Stop
      // the keepalive instead and leave the session lapsed. The next Start or
      // manual ping runs checkSessionValid, which posts its own heartbeat,
      // gets the same session_expired and recovers there. The enabled flag is
      // kept so that recovery reschedules the keepalive for the new session.
      if (reason == 'session_expired' && (isSessionIdle?.call() ?? false)) {
        debugLog('[HEARTBEAT] Session lapsed while idle, stopping the '
            'keepalive; the next ping or mode start will refresh it');
        _heartbeatTimer?.cancel();
        _heartbeatTimer = null;
        _heartbeatRetryTimer?.cancel();
        _heartbeatRetryTimer = null;
        _heartbeatRetryCount = 0;
        return;
      }

      final recovery =
          reason == 'session_expired' ? await _recoverExpiredSession() : null;
      if (recovery == SessionRecoveryResult.recovered) {
        _heartbeatRetryCount = 0;
        _heartbeatRetryTimer?.cancel();
        _heartbeatRetryTimer = null;
        return;
      }
      if (recovery == SessionRecoveryResult.superseded) {
        debugLog('[HEARTBEAT] Stale expired-session heartbeat ended quietly');
        return;
      }

      if (criticalErrors.contains(reason)) {
        _clearSession();
        await onSessionError?.call(reason, message,
            subReason: result['sub_reason']);
      } else if (reason == 'outside_zone') {
        // Preserve session — backend auto-transfers on zone re-entry
        await onSessionError?.call(reason, message);
      } else if (reason == 'rate_limited') {
        // The storm brake keeps the session valid and names its own wait
        // (APP_API.md, Appendix C item 9). Going quiet here instead is what
        // let a braked session lapse while the car was stopped: nothing
        // restarted the lane, the next post got a 401, and the app minted a
        // fresh session id, which is exactly what the brake must not cause.
        final expiresAt = _sessionExpiresAt;
        if (expiresAt != null) scheduleHeartbeat(expiresAt);
      } else {
        _onSessionExpiring?.call();
      }
    }
  }

  /// Clear session data and cancel all timers
  /// Forgets the session. With [keepPolicy] only the session itself goes
  /// (id, wire key, counter, expiry, storm-brake hold, keepalive timers) and
  /// the zone policy stays: `txAllowed`, `rxAllowed`, the channels and
  /// scopes, the enforce flags, the minimum interval, the hop width, the
  /// Smart Pinging and scope discovery terms. A group handoff releases with
  /// that and mints again at once; the connect branch overwrites every one of
  /// those fields on success, so nothing stale can outlive the mint, and the
  /// UI (the ping buttons, the status bar, the Smart Pinging lookup) does not
  /// read the release-to-mint gap as "Flood unavailable" with no session.
  void _clearSession({bool keepPolicy = false}) {
    _myCarpeaterReports = const [];
    _sessionId = null;
    _sessionRevision = null;
    _configurationPending = false;
    _terminal = false;
    _driveEpoch++;
    _tagsOffered = false;
    _lastCapacityCheck = null;
    _capacityTimer?.cancel();
    _admitting = false;
    _owner = null;
    _radio = null;
    _deadline.invalidate();
    _driveTimer?.cancel();
    _fallbackTimer?.cancel();
    _pingCounter = 0;
    _sessionExpiresAt = null;
    if (_scopedAdmission) {
      _permitEpoch++;
      _txAllowed = false;
      _scopedAdmission = false;
    }
    _floodScope = null;
    _floodReason = null;
    if (!keepPolicy) {
      _wardrivingScopeKnown = false;
      _wardrivingScope = null;
      _minFloodInterval = 120;
      _txAllowed = false;
      _rxAllowed = false;
      _channels = [];
      _scopes = [];
      _enforceHybrid = false;
      _enforceDiscDrop = false;
      _floodDisabled = false;
      _minModeInterval = 15;
      _apiHopBytes = 1;
      _enforceSmartPing = false;
      _apiSmartPingDays = 14;
      _apiSmartPingFloodOnly = true;
      final scopeWasOffered = _scopeDiscoveryOffered;
      final scopeWasEnforced = _enforceScopeDiscovery;
      _scopeDiscoveryOffered = false;
      _enforceScopeDiscovery = false;
      _apiScopeRefreshDays = 14;
      if (scopeWasOffered || scopeWasEnforced) onScopeDiscoveryChanged?.call();
    }
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatRetryTimer?.cancel();
    _heartbeatRetryTimer = null;
    _heartbeatRetryCount = 0;
    _wardriveBlockedUntil = null;
    debugLog(keepPolicy
        ? '[API] Session cleared, zone policy kept for the mint'
        : '[API] Session cleared');
  }

  /// The active server changed (see [ServerConfig]). Nothing learned from
  /// the previous server may be used on the new one: the session, its zone
  /// policy, the per-host read holds and the region's CARpeater list all go.
  void resetForServerChange() {
    installation?.reset();
    _clearSession();
    _codecRevision = null;
    _mappingCodec = null;
    _repeaterReadHolds.clear();
    _regionalCarpeaters = const [];
    _lastCarpeaterError = null;
  }

  /// Forgets the session and its zone policy in full. For a caller that
  /// released with `keepPolicy` and then could not mint: with no session to
  /// follow, the kept policy would otherwise outlive the session it came
  /// with.
  void clearSession() => _clearSession();

  /// Legacy: Check if we have a slot (compatibility with old code)
  bool get hasSlot => hasSession;

  /// Re-authenticate a still-live companion after the server reports the
  /// one recoverable session error. The provider owns the auth payload and
  /// decides whether its connection state still permits recovery.
  Future<SessionRecoveryResult> Function()? onSessionExpiredRecovery;

  /// True when nothing would use a refreshed session right now: no auto mode
  /// running or stopping, no ping in flight, nothing queued for upload. Read
  /// only by the scheduled keepalive, which then lets an expired session lapse
  /// instead of re-minting one (see [_sendScheduledHeartbeat]). Every action
  /// path still recovers through [checkSessionValid] or the upload door.
  bool Function()? isSessionIdle;

  /// Callback for session errors (session_expired, bad_session, outside_zone)
  /// Set by AppStateProvider to handle auto-disconnect
  ///
  /// [subReason] carries the server's `sub_reason` where it narrows the reason
  /// enough to change what the app does. Only the upload path passes it today:
  /// a stationary revoke can only be raised by an upload, never a heartbeat.
  Future<void> Function(String? reason, String? message, {String? subReason})?
      onSessionError;

  /// Callback for maintenance mode detection (while connected)
  void Function(String message, String? url)? onMaintenanceMode;

  /// Reads `scope_discovery` from a live auth answer and fires
  /// [onScopeDiscoveryChanged] when either flag changes. With [withdrawOnly]
  /// only a withdrawal is applied (offered or enforced going false), never a
  /// grant: it runs before the answer's session is known to be stored, so a
  /// stale answer can only ever switch scope work off.
  void _applyScopeDiscovery(Map<String, dynamic> data,
      {bool withdrawOnly = false}) {
    final offered = data.containsKey('scope_discovery');
    final sd = data['scope_discovery'];
    final enforced = sd == true || sd == 1;
    final wasOffered = _scopeDiscoveryOffered;
    final wasEnforced = _enforceScopeDiscovery;
    _scopeDiscoveryOffered = withdrawOnly ? wasOffered && offered : offered;
    _enforceScopeDiscovery = withdrawOnly ? wasEnforced && enforced : enforced;
    if (wasOffered != _scopeDiscoveryOffered ||
        wasEnforced != _enforceScopeDiscovery) {
      onScopeDiscoveryChanged?.call();
    }
  }

  /// Fired synchronously whenever [scopeDiscoveryOffered] or
  /// [enforceScopeDiscovery] changes (a live `/auth` answer, or the session
  /// being cleared), so scope work the server just withdrew stops before its
  /// next write to the radio.
  void Function()? onScopeDiscoveryChanged;

  /// Fired when /auth returns a session id different from the one we held.
  /// Wired to ApiQueueService.dropStaleTaggedItems(). See that method for why.
  Future<void> Function(String previousSessionId, String newSessionId)?
      onSessionIdChanged;

  /// The auto mode running right now, as the server's enum (`active`,
  /// `hybrid`, `discovery`, `trace`, `none`). Wired by the provider to
  /// `wireAutoMode`. Read at the moment of each batch post, heartbeat and
  /// release so the server can credit the seconds since the previous call to
  /// the mode that call reported. Null means the field is not sent (older
  /// behaviour). Never consulted by the offline upload: the server ignores
  /// mode time on offline sessions by design.
  ///
  /// Not sent on a release that names an explicit session id either (the
  /// offline upload closing its own session).
  String Function()? currentAutoMode;

  /// The radio preset filter for every region read (`f_freq`, `f_bw`,
  /// `f_sf`; see `lib/utils/radio_filter.dart`), or null for none. Wired by
  /// the provider: the live radio while connected, the last-seen config
  /// while disconnected, so the map keeps painting the right preset between
  /// sessions. Read at the moment of each request.
  Map<String, String>? Function()? radioFilterGetter;

  /// The filter as query parameters, empty when there is none.
  Map<String, String> _radioFilterParams() =>
      radioFilterGetter?.call() ?? const <String, String>{};

  /// The filter as a `&k=v` suffix for string-built URLs, empty when none.
  /// Values are digits and dots only, so no encoding is needed.
  String _radioFilterSuffix() =>
      _radioFilterParams().entries.map((e) => '&${e.key}=${e.value}').join();

  /// The radio preset filter as it was last logged, so a change is announced
  /// once rather than repeated on every tile URL. A five hour session fetches
  /// thousands of tiles and the suffix is identical on all of them until the
  /// radio's preset changes, which is the only moment worth a line.
  String? _loggedRadioFilter;

  /// Log the radio preset filter when it differs from the last one logged.
  /// Called by the tile lanes, whose per-tile lines no longer carry it.
  void _logRadioFilterIfChanged() {
    final filter = _radioFilterSuffix();
    if (filter == _loggedRadioFilter) return;
    _loggedRadioFilter = filter;
    debugLog('[API] Radio preset tile filter now '
        '${filter.isEmpty ? '(none)' : filter}');
  }

  /// Force-rebuild one vector coverage tile on the region server
  /// (`vector_tile.php?...&fresh=1`, see VECTOR_TILES.md). Used by the
  /// post-wardrive live refresh: it keeps the server cache hot AND hands the
  /// fresh tile bytes back so the caller can patch the user's own cells onto
  /// the map without touching the rest of the overlay.
  ///
  /// The upload sweep requests only z14, unconditionally, even when the
  /// previous cached copy was already up to date. Explicit z11-13 callers
  /// retain the verdict-only If-None-Match: * behaviour.
  ///
  /// `changed`: true/false from the X-Tile-Changed header; null on network
  /// failure, an unexpected status, or an absent header. A requested z11-13
  /// 304 retains this verdict; it does not mean the render was unchanged.
  /// `body`: the uncompressed MVT bytes on a 200, null otherwise (204 = tile
  /// is empty; package:http has already gunzipped the response).
  /// `noVerdictReason`: why `changed` is null (`header absent`, `HTTP <code>`
  /// or `request failed`); null whenever a verdict came back. An absent
  /// header is the normal answer for an on-demand render, not a failure.
  Future<({bool? changed, Uint8List? body, String? noVerdictReason})>
      freshenVectorTile({
    required String zone,
    required int z,
    required int x,
    required int y,
    int gsize = 300,
    int? recentDays,
  }) async {
    final filter = '${_radioFilterSuffix()}'
        '${recentDays == null ? '' : '&f_days=$recentDays'}';
    final url = Uri.parse('${ServerConfig.regionUrl(zone)}/vector_tile.php'
        '?z=$z&x=$x&y=$y&gsize=$gsize&cf=$kCoverageTileFormat&fresh=1$filter'
        '${ServerConfig.dynamicCoverage ? coverageGraphSuffix(overlayGraph, zone) : ''}');
    final verdictOnly = z >= 11 && z <= 13;
    final sw = Stopwatch()..start();
    // No GET line here: the response and failure lines below both name the
    // tile, the zone and the outcome, so announcing the request first only
    // repeated z/x/y. The preset filter, the one part they do not carry, is
    // logged when it changes.
    _logRadioFilterIfChanged();
    try {
      final response = await _send(
        'GET /vector_tile.php?z=$z&x=$x&y=$y (fresh)',
        () => _client
            .get(url, headers: verdictOnly ? {'If-None-Match': '*'} : null)
            .timeout(const Duration(seconds: 8)),
      );
      final changed = response.headers['x-tile-changed'];
      debugLog(
          '[API]   Tile $z/$x/$y (zone ${zone.toLowerCase()}) response (${response.statusCode}) in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: '
          '${response.bodyBytes.length}B, X-Tile-Changed=${changed ?? 'absent'}');
      if (response.statusCode != 200 &&
          response.statusCode != 204 &&
          !(verdictOnly && response.statusCode == 304)) {
        return (
          changed: null,
          body: null,
          noVerdictReason: 'HTTP ${response.statusCode}',
        );
      }
      final body = response.statusCode == 200 ? response.bodyBytes : null;
      return (
        changed: changed == null ? null : changed == '1',
        body: body,
        noVerdictReason: changed == null ? 'header absent' : null,
      );
    } catch (e) {
      debugWarn(
          '[API]   Tile $z/$x/$y (zone ${zone.toLowerCase()}) fresh fetch failed in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: $e');
      return (changed: null, body: null, noVerdictReason: 'request failed');
    }
  }

  /// Fetch one z13 coverage tile filtered to the cells that have a green
  /// (bidir / TX heard) or cyan (disc / trace) result inside the last [days]
  /// days. Smart Pinging decodes it into "recently covered" grid cells
  /// (`lib/services/recent_coverage_service.dart`). Contract:
  /// MeshMapper_Server/docs/VECTOR_TILES.md, "Coverage filters".
  ///
  /// Returns the uncompressed MVT bytes on 200, an EMPTY list on 204 (the
  /// server has nothing covered in this tile: a real answer), and null when
  /// the request could not be answered (network, timeout, non-2xx).
  Future<Uint8List?> fetchRecentCoverageTile({
    required String zone,
    required int x,
    required int y,
    required int gsize,
    required int days,
  }) async {
    const z = 13;
    final graph = overlayGraph;
    final excludeSightings = ServerConfig.dynamicCoverage &&
        graph != null && graph.supportsSightings &&
        graph.host.toLowerCase() == zone.toLowerCase();
    final filter = _radioFilterParams();
    final url = Uri.https(ServerConfig.regionHost(zone), '/vector_tile.php', {
      'z': '$z',
      'x': '$x',
      'y': '$y',
      'gsize': '$gsize',
      'cf': '$kCoverageTileFormat',
      'f_days': '$days',
      'f_types': 'green,cyan',
      // Match the map's exclusion of sightings without a site. The filter
      // still selects recorded results, so an inferred echo cannot skip a ping.
      if (excludeSightings) 'dc': '1',
      ...filter,
    });
    final sw = Stopwatch()..start();
    debugLog(
        '[COVERAGE] GET /vector_tile.php?z=$z&x=$x&y=$y&gsize=$gsize&cf=$kCoverageTileFormat&f_days=$days&f_types=green,cyan${excludeSightings ? '&dc=1' : ''}${_radioFilterSuffix()} (zone ${zone.toLowerCase()})');
    try {
      final response = await _send(
        'GET /vector_tile.php?z=$z&x=$x&y=$y (recent coverage)',
        () => _client.get(url).timeout(const Duration(seconds: 8)),
      );
      final secs = (sw.elapsedMilliseconds / 1000).toStringAsFixed(2);
      if (response.statusCode == 204) {
        debugLog(
            '[COVERAGE]   Recent tile $z/$x/$y: nothing covered (204) in ${secs}s');
        return Uint8List(0);
      }
      if (response.statusCode != 200) {
        debugWarn(
            '[COVERAGE]   Recent tile $z/$x/$y HTTP ${response.statusCode} in ${secs}s');
        return null;
      }
      debugLog(
          '[COVERAGE]   Recent tile $z/$x/$y: ${response.bodyBytes.length}B in ${secs}s');
      return response.bodyBytes;
    } catch (e) {
      debugWarn(
          '[COVERAGE]   Recent tile $z/$x/$y fetch failed in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: $e');
      return null;
    }
  }

  /// A successful HTTP response alone cannot acknowledge a batch of adverts.
  bool _retryAdverts(Map<String, dynamic> result, List rows) {
    final count = rows.where((row) => row['type'] == 'ADVERT').length;
    return count > 0 && !validAdvertSummary(result['advert_summary'], count);
  }

  /// Upload batch of wardrive data
  /// Returns UploadResult indicating success, retryable failure, or non-retryable failure
  /// Triggers onSessionError callback for session-related errors
  Future<UploadResult> uploadBatch(List<Map<String, dynamic>> pings) async {
    _lastUploadRejected = 0;
    if (pings.isEmpty) return UploadResult.success;

    // Server backoff (see wardriveBackoff): do not knock while the storm
    // brake's Retry-After runs. Not a verdict on the data, so not a retry.
    final hold = wardriveBackoff;
    if (hold != null) {
      debugLog(
          '[API] Upload batch held: server backoff has ${hold.inSeconds}s left');
      return UploadResult.held;
    }

    try {
      // The session this batch is sent under (submitWardriveData reads the
      // same field before its first await).
      final sentSessionId = _sessionId;
      final result = await submitWardriveData(pings);
      if (installation != null && result?['reason'] == 'operation_conflict') {
        return UploadResult.operationConflict;
      }
      if (result?['reason'] == 'upload_paused') return UploadResult.held;

      if (result == null) {
        debugError('[API] Upload batch failed: no response');
        return UploadResult.retryable;
      }

      // Check for maintenance mode first
      if (_checkMaintenanceMode(result)) {
        return UploadResult.retryable;
      }

      if (result['success'] == true) {
        if (_retryAdverts(result, pings)) return UploadResult.retryable;
        if (installation != null) {
          if (freezeBatch != null &&
              (result['expires_at'] is! int ||
                  result['tx_allowed'] is! bool ||
                  result['rejected'] is! int)) {
            return UploadResult.held;
          }
          final rejected = result['rejected'] ?? 0;
          final tagged = pings.where((p) => p['wire_tag'] != null).length;
          if (rejected is! int ||
              rejected < 0 ||
              rejected > tagged ||
              rejected > 0 &&
                  result['rejected_reason'] != 'wire_tag_mismatch') {
            return UploadResult.held;
          }
          _lastUploadRejected = rejected;
        }
        await deliverDiscoveries(result, pings, onDiscoveries);
        debugLog('[API] Accepted ${pings.length - _lastUploadRejected} items, '
            'skipped $_lastUploadRejected');
        return UploadResult.success;
      }

      // Check for session errors that require disconnect
      final reason = result['reason'] as String?;

      // A refusal for a session this service no longer holds (released by a
      // Disconnect, or replaced by a reconnect or recovery while the POST was
      // out) says nothing about the current one. Acting on it cleared a fresh
      // session and tore down the new connection. Same rule as the release
      // answer: only the session it was about is forgotten.
      if (_sessionId != sentSessionId) {
        debugLog('[API] Upload batch refused ($reason) for a session already '
            'released or replaced, ignoring');
        return UploadResult.held;
      }

      // All errors that require session invalidation and disconnect
      const criticalErrors = {
        // Session errors
        'session_expired', 'session_invalid', 'session_revoked', 'bad_session',
        // Auth errors
        'invalid_key', 'unauthorized', 'bad_key',
        // Zone errors
        'zone_full', 'zone_disabled',
      };

      final recovery =
          reason == 'session_expired' ? await _recoverExpiredSession() : null;
      if (recovery == SessionRecoveryResult.recovered) {
        debugLog(
            '[API] Upload batch held after live session refresh: ${pings.length} items');
        return UploadResult.held;
      }
      if (recovery == SessionRecoveryResult.superseded) {
        debugLog('[API] Upload batch held by a superseded session request');
        return UploadResult.held;
      }

      if (criticalErrors.contains(reason)) {
        final subReason = result['sub_reason'] as String?;
        debugError('[API] Upload batch session error: $reason'
            '${subReason != null ? ' ($subReason)' : ''}');
        final message = result['message'] as String?;
        // The server answered this batch itself: it holds nothing for it.
        await batchRefused?.call();
        // Clear session locally since it's invalid on server
        _clearSession();
        // Notify listener for auto-disconnect. MUST be awaited: the handler
        // snapshots the queue to offline storage, and returning nonRetryable
        // makes the caller DISCARD that same batch. Fired bare, the snapshot's
        // first real suspension (a non-empty RX buffer flushing to Hive) let
        // the discard land first, so the preserved pings came back short.
        await onSessionError?.call(reason, message, subReason: subReason);
        return UploadResult.nonRetryable;
      }

      // outside_zone: preserve session (backend auto-transfers on zone re-entry),
      // but discard this batch (gap-GPS coords would be rejected again)
      if (reason == 'outside_zone') {
        debugWarn(
            '[API] Upload batch outside_zone — discarding batch, preserving session');
        final message = result['message'] as String?;
        await onSessionError?.call(reason, message);
        return UploadResult.nonRetryable;
      }

      // Errors where the batch data itself is invalid — retrying won't help
      const nonRetryableErrors = {
        'gps_inaccurate',
        'gps_stale',
        'invalid_request',
        'zone_disabled',
        'outofdate',
      };
      if (nonRetryableErrors.contains(reason)) {
        debugWarn(
            '[API] Upload batch non-retryable error: $reason - discarding batch');
        return UploadResult.nonRetryable;
      }

      return UploadResult.retryable;
    } on _RequestNeverReachedServer catch (e) {
      debugWarn('[API] Upload batch could not reach the server: ${e.cause}');
      return UploadResult.unreachable;
    } catch (e) {
      debugError('[API] Upload batch exception: $e');
      return UploadResult.retryable;
    }
  }

  /// Sends a batch again after its session has ended, exactly as it was
  /// first written and under its original operation ID, to read the result
  /// the server recorded for it. The reply describes that ended session
  /// only: nothing here touches the open session, its expiry, its transmit
  /// permission or the tag supply, even when the batch carried a refill.
  Future<EndedReplay> replayEndedBatch(String text, String operationId,
      {required bool Function() current}) async {
    final gateway = installation;
    const pending = (
      outcome: EndedOutcome.pending,
      rejected: 0,
      status: null,
      retryAfter: null,
      generation: null,
      vouched: false,
    );
    if (gateway == null || !current() || sessionChanging ||
        privacyHold?.call() == true) {
      return pending;
    }
    final wire = Completer<void>();
    _batchOnWire = wire;
    final EndedReply reply;
    try {
      reply = await gateway.replay(text,
          operationId: operationId, stillCurrent: current);
    } finally {
      wire.complete();
      if (identical(_batchOnWire, wire)) _batchOnWire = null;
    }
    if (!current()) return pending;
    final result = reply.result;
    if (result != null) {
      final rows = (jsonDecode(text) as Map)['data'] as List;
      final tagged =
          rows.where((row) => (row as Map)['wire_tag'] != null).length;
      final rejected = result['rejected'];
      if (result['success'] != true ||
          _retryAdverts(result, rows) ||
          rejected is! int ||
          rejected < 0 ||
          rejected > tagged ||
          rejected > 0 && result['rejected_reason'] != 'wire_tag_mismatch') {
        return pending;
      }
      await deliverDiscoveries(result, rows, onDiscoveries);
      return (
        outcome: EndedOutcome.committed,
        rejected: rejected,
        status: null,
        retryAfter: null,
        generation: reply.generation,
        vouched: reply.vouched,
      );
    }
    final status = reply.status;
    return (
      // The server names a session it has closed with the generic refusal
      // and one that only timed out with its own reason. Whether either is
      // a verdict on the batch is for the caller to establish.
      outcome: status == AuthStatus.proofInvalid ||
              status == AuthStatus.sessionExpired
          ? EndedOutcome.absent
          : EndedOutcome.pending,
      rejected: 0,
      status: status,
      retryAfter: reply.retryAfter,
      generation: reply.generation,
      vouched: reply.vouched,
    );
  }

  /// Fetch repeaters for a zone from the MeshMapper API
  /// Uses the build-time App key even before a session exists. Throws on
  /// failure so callers can preserve a still-valid list. Failed reads are
  /// held per host for a minute, or the server's Retry-After on a 429.
  Future<List<Repeater>> fetchRepeaters(String iata) async {
    final stopwatch = Stopwatch()..start();
    const endpoint = '/get_repeaters.php';
    final host = ServerConfig.regionHost(iata);
    final hold = _repeaterReadHolds[host];
    if (hold != null && _now().isBefore(hold.until)) throw hold.failure;
    _repeaterReadHolds.remove(host);
    try {
      final filter = _radioFilterParams();
      final url = Uri.https(host, endpoint, filter.isEmpty ? null : filter);

      final response = installation != null
          ? await _regionalRead(iata, endpoint,
              rawQuery:
                  filter.entries.map((e) => '${e.key}=${e.value}').join('&'))
          : await _send(
              'GET $endpoint',
              () => _client.get(url, headers: {'X-API-Key': apiKey}).timeout(
                  const Duration(seconds: 15)),
            );

      stopwatch.stop();

      if (response.statusCode != 200) {
        _logApiCall(
          endpoint: endpoint,
          method: 'GET',
          stopwatch: stopwatch,
          statusCode: response.statusCode,
          response: 'error',
        );
        final failure = RepeaterFetchException(response.statusCode);
        final until = _now().add(response.statusCode == 429
            ? parseRetryAfter(response.headers['retry-after'])
            : const Duration(minutes: 1));
        final existing = _repeaterReadHolds[host];
        if (existing == null || until.isAfter(existing.until)) {
          _repeaterReadHolds[host] = (until: until, failure: failure);
        }
        throw failure;
      }

      final List<dynamic> jsonList =
          json.decode(response.body) as List<dynamic>;
      final repeaters = <Repeater>[];

      for (final item in jsonList) {
        try {
          final repeater = Repeater.fromJson(item as Map<String, dynamic>);
          // Only include enabled repeaters
          if (repeater.isEnabled) {
            repeaters.add(repeater);
          }
        } catch (e) {
          debugError('[API] Failed to parse repeater: $e');
        }
      }

      _logApiCall(
        endpoint: endpoint,
        method: 'GET',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        response: '${repeaters.length} repeaters',
      );

      return repeaters;
    } catch (e) {
      stopwatch.stop();
      final failure =
          e is RepeaterFetchException ? e : const RepeaterFetchException();
      _repeaterReadHolds.putIfAbsent(
          host,
          () => (
                until: _now().add(const Duration(minutes: 1)),
                failure: failure,
              ));
      debugError('[API] GET $endpoint failed: $failure');
      throw failure;
    }
  }

  /// Fetch raw coverage points for a clicked map cell, for the tap-to-inspect
  /// GRID SUMMARY. Posts to the region's app-facing endpoint
  /// (`app_coverage.php` → `api.php` `map_data`); the app aggregates the points
  /// client-side (see `coverage_summary.dart`).
  ///
  /// The active preview must distinguish unavailable counts from a
  /// confirmed empty chart. Keep the original fallback for other callers.
  Future<List<Map<String, dynamic>>> fetchMapData({
    required String zone,
    required double lat,
    required double lon,
    required double radiusMeters,
    int? recentDays,
  }) async {
    final preview = ServerConfig.dynamicCoverage &&
        overlayGraph?.host.toLowerCase() == zone.toLowerCase();
    final points = await _fetchCoveragePoints(
      zone: zone,
      label: 'map_data',
      recentDays: recentDays,
      body: {
        'request': 'map_data',
        'lat': lat,
        'lon': lon,
        'radius': radiusMeters,
      },
    );
    if (points == null && preview) {
      throw StateError('Coverage observations unavailable');
    }
    return points ?? const <Map<String, dynamic>>[];
  }

  /// Fetch the coverage points referencing a repeater (a hex-prefix superset),
  /// for the repeater detail sheet's BIDIR/TX/RX/DISC/DEAD totals + max range.
  /// Posts to `app_coverage.php` → `api.php` `repeater_coverage`.
  ///
  /// Returns `null` when the request could not be answered, and `[]` when the
  /// zone genuinely has nothing for this prefix. The sheet renders those
  /// differently (MeshMapper_Server#109).
  Future<List<Map<String, dynamic>>?> fetchRepeaterCoverage({
    required String zone,
    required String prefix,
    int? recentDays,
  }) {
    return _fetchCoveragePoints(
      zone: zone,
      label: 'repeater_coverage',
      recentDays: recentDays,
      body: {
        'request': 'repeater_coverage',
        'prefix': prefix,
      },
    );
  }

  /// A regional read under the independent read grant. The write grant and
  /// the installation key never leave the main origin, and no key is sent.
  Future<http.Response> _regionalRead(String zone, String path,
      {Map<String, dynamic>? fields, String rawQuery = ''}) async {
    final transport = installation?.transport;
    if (transport == null) throw unavailable;
    final reply = await transport
        .send(PreparedOperation.read(
            region: zone,
            path: path,
            operationId: mappingOperationId(),
            fields: fields,
            rawQuery: rawQuery))
        .timeout(const Duration(seconds: 15));
    return reply.toHttp();
  }

  /// Explicit History comparison uses ordinary cached tiles. It must never
  /// force a tile rebuild or alter the active overlay or Auto Skip.
  Future<List<CoverageCell>?> readDriveTile(
      CoverageGraph graph, int grid, int x, int y, {int? recentDays}) async {
    if (!ServerConfig.dynamicCoverage || installation == null) return null;
    final host = graph.host;
    final url = Uri.parse('${ServerConfig.regionUrl(host)}/vector_tile.php'
        '?z=13&x=$x&y=$y&gsize=$grid&cf=$kCoverageTileFormat'
        '${recentDays == null ? '' : '&f_days=$recentDays'}'
        '${_radioFilterSuffix()}${coverageGraphSuffix(graph, host)}');
    try {
      final reply = await _send('GET /vector_tile.php (drive history)',
          () => _client.get(url).timeout(const Duration(seconds: 8)));
      if (reply.statusCode == 204) return const [];
      return reply.statusCode == 200 ? decodeCoverageCells(reply.bodyBytes) : null;
    } catch (_) {
      return null;
    }
  }

  // Only overlay and post-upload patch URLs opt in. Auto Skip reads raw tiles.
  CoverageGraph? overlayGraph;

  Future<CoverageJson?> readDynamicCoverage(
      String zone, CoverageJson fields) async {
    if (!ServerConfig.dynamicCoverage || installation == null) return null;
    try {
      final reply = await _regionalRead(zone.toLowerCase(), '/app_coverage.php',
          fields: {...fields, ..._radioFilterParams()});
      if (reply.statusCode != 200) return null;
      final payload = json.decode(utf8.decode(reply.bodyBytes));
      if (payload is CoverageJson && coverageGraph(zone, payload) != null) {
        return payload;
      }
    } catch (_) {
      // Keep legacy tiles and raw stats available on older or offline servers.
    }
    return null;
  }

  /// Shared POST to `app_coverage.php` on the zone's own host. A browser
  /// build sends its key in the JSON body, the mobile app a read grant.
  ///
  /// Returns the point maps on success, which may legitimately be an EMPTY list
  /// meaning the server has no coverage for this query, or `null` when the
  /// request could not be answered at all. Callers MUST keep those apart:
  /// collapsing them into `[]` was MeshMapper_Server#109, where a failed fetch
  /// rendered as a repeater that had heard nothing.
  Future<List<Map<String, dynamic>>?> _fetchCoveragePoints({
    required String zone,
    required String label,
    required Map<String, dynamic> body,
    int? recentDays,
  }) async {
    final z = zone.toLowerCase();
    final url = Uri.parse('${ServerConfig.regionUrl(z)}/app_coverage.php');
    final sw = Stopwatch()..start();
    final filter = _radioFilterSuffix();
    debugLog(
        '[COVERAGE] POST /app_coverage.php ($label, zone $z${filter.isEmpty ? '' : ', filter $filter'})');
    try {
      // Match the active overlay's eligibility and time window. Only the
      // signed preview may request filtered points for stats and lines.
      final graph = overlayGraph;
      final preview = ServerConfig.dynamicCoverage &&
          graph != null && graph.supportsSightings && graph.host.toLowerCase() == z;
      final response = installation != null
          ? await _regionalRead(z, '/app_coverage.php', fields: {
              ...body,
              ..._radioFilterParams(),
              if (preview) 'dc': '1',
              if (preview && recentDays != null) 'f_days': recentDays,
            })
          : await _send(
              'POST /app_coverage.php ($label)',
              () => _client
                  .post(
                    url,
                    headers: {'Content-Type': 'application/json'},
                    body: json.encode(
                        {'key': apiKey, ...body, ..._radioFilterParams()}),
                  )
                  .timeout(const Duration(seconds: 15)),
            );
      final secs = (sw.elapsedMilliseconds / 1000).toStringAsFixed(2);

      if (response.statusCode != 200) {
        final snippet = installation != null || response.body.isEmpty
            ? '(empty)'
            : (response.body.length > 200
                ? response.body.substring(0, 200)
                : response.body);
        debugWarn(
            '[COVERAGE]   $label HTTP ${response.statusCode} in ${secs}s: $snippet');
        return null;
      }

      final decoded = json.decode(response.body);
      if (decoded is! List) {
        debugWarn('[COVERAGE]   $label: unexpected response (not a JSON list)');
        return null;
      }
      final points = decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      debugLog('[COVERAGE]   $label OK in ${secs}s: ${points.length} points');
      return points;
    } catch (e) {
      debugWarn(
          '[COVERAGE]   $label POST failed in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(2)}s: $e');
      return null;
    }
  }

  /// Submit wardrive data using an explicit session ID (for offline uploads)
  /// Does NOT read/write shared _sessionId, _sessionExpiresAt, or heartbeat state
  Future<Map<String, dynamic>?> submitWardriveDataWithSessionId(
    List<Map<String, dynamic>> entries,
    String sessionId,
  ) async {
    final stopwatch = Stopwatch()..start();
    try {
      final payload = {
        if (installation == null) 'key': apiKey,
        'session_id': sessionId,
        'data': entries,
      };

      final response = installation != null
          ? await installation!.post('wardrive', payload)
          : await _send(
              'POST /wardrive-api.php/wardrive (offline)',
              () => _client
                  .post(
                    Uri.parse(wardriveEndpoint),
                    headers: {'Content-Type': 'application/json'},
                    body: json.encode(payload),
                  )
                  .timeout(const Duration(seconds: 30)),
            );

      stopwatch.stop();

      if (installation == null && response.statusCode != 200) {
        debugError(
            '[API] /wardrive-api.php/wardrive (offline) returned HTTP ${response.statusCode}');
        debugError(
            '[API]   Response body: ${response.body.isEmpty ? '(empty)' : response.body}');
      }

      Map<String, dynamic> data;
      try {
        data = json.decode(response.body) as Map<String, dynamic>;
      } on FormatException {
        debugError(
            '[API] Non-JSON response from /wardrive offline (HTTP ${response.statusCode}): '
            '${response.body.length > 500 ? response.body.substring(0, 500) : response.body}');
        rethrow;
      }

      final antennaSummary = entries
          .map((e) => '${e['type']}:external_antenna=${e['external_antenna']}')
          .join(', ');
      _logApiCall(
        endpoint: '/wardrive-api.php/wardrive (offline)',
        method: 'POST',
        stopwatch: stopwatch,
        statusCode: response.statusCode,
        request: {
          'data': '${entries.length} items',
          'items': antennaSummary,
          'altitude': altitudeLabelSummary(entries),
        },
        response: data,
      );

      // Do NOT update shared _sessionExpiresAt or schedule heartbeat
      return data;
    } on GrantFailure {
      return {'success': false, 'reason': 'upload_paused'};
    } catch (e) {
      stopwatch.stop();
      debugError('[API] POST /wardrive-api.php/wardrive (offline) failed: $e');
      return null;
    }
  }

  /// Upload batch using explicit session ID (for offline uploads)
  /// Returns UploadResult only — does NOT call _clearSession(), onSessionError, or onMaintenanceMode
  Future<UploadResult> uploadBatchWithSessionId(
    List<Map<String, dynamic>> pings,
    String sessionId, {
    void Function(Map<String, dynamic> response)? onResponse,
  }) async {
    if (pings.isEmpty) return UploadResult.success;

    try {
      final result = await submitWardriveDataWithSessionId(pings, sessionId);
      // The short offline retry loop would restart the rate limit window.
      // Preserve the remaining rows for the next explicit upload.
      if (result?['reason'] == 'upload_paused' ||
          result?['reason'] == 'rate_limited') {
        return UploadResult.held;
      }

      if (result == null) {
        debugError('[API] Offline upload batch failed: no response');
        return UploadResult.retryable;
      }

      if (result['success'] == true) {
        if (_retryAdverts(result, pings)) return UploadResult.retryable;
        // Surface the server's per-batch placement_counts / too_far_region
        // (offline routing) so the caller can accumulate an upload summary.
        await deliverDiscoveries(result, pings, onDiscoveries);
        onResponse?.call(result);
        debugLog('[API] Offline upload batch SUCCESS: ${pings.length} items');
        return UploadResult.success;
      }

      final reason = result['reason'] as String?;

      // Session timing errors: session not yet propagated or expired.
      // The pings are fine — retrying with a delay may succeed.
      const sessionTimingErrors = {
        'bad_session',
        'session_expired',
        'session_invalid',
        'session_revoked',
      };
      if (sessionTimingErrors.contains(reason)) {
        debugError('[API] Offline upload batch session timing error: $reason');
        return UploadResult.sessionError;
      }

      // Permanent auth/zone errors: session will never work, abort upload.
      const permanentSessionErrors = {
        'invalid_key',
        'unauthorized',
        'bad_key',
        'outside_zone',
        'zone_full',
        'zone_disabled',
      };
      if (permanentSessionErrors.contains(reason)) {
        debugError('[API] Offline upload batch permanent error: $reason');
        return UploadResult.nonRetryable;
      }

      const nonRetryableErrors = {
        'gps_inaccurate',
        'gps_stale',
        'invalid_request',
        'zone_disabled',
        'outofdate',
      };
      if (nonRetryableErrors.contains(reason)) {
        debugWarn(
            '[API] Offline upload batch non-retryable error: $reason - stopping upload, pings preserved');
        return UploadResult.nonRetryable;
      }

      return UploadResult.retryable;
    } catch (e) {
      debugError('[API] Offline upload batch exception: $e');
      return UploadResult.retryable;
    }
  }

  /// Dispose of resources
  void dispose() {
    _driveEpoch++;
    _heartbeatEnabled = false;
    _capacityTimer?.cancel();
    _driveTimer?.cancel();
    _fallbackTimer?.cancel();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatRetryTimer?.cancel();
    _heartbeatRetryTimer = null;
    _client.close();
  }
}

/// Invalid adverts are terminal. Storage errors and missing receipts need retry.
bool validAdvertSummary(Object? summary, int expected) {
  if (summary is! Map || summary.length != 5) return false;
  for (final key in [
    'received',
    'accepted',
    'duplicates',
    'rejected',
    'errors'
  ]) {
    final count = summary[key];
    if (count is! int || count < 0 || count > expected) return false;
  }
  return summary['errors'] == 0 &&
      summary['received'] == expected &&
      summary['accepted'] + summary['duplicates'] + summary['rejected'] ==
          expected;
}
