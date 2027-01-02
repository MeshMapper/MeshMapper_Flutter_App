import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/user_preferences.dart';
import '../utils/debug_logger_io.dart';
import 'api_queue_service.dart' show kAltitudeReferences, withoutAdvertItems;
import 'server_config.dart';

/// Service for forwarding wardrive ping payloads to a user-configured
/// third-party API endpoint. Fire-and-forget: never blocks MeshMapper uploads.
///
/// Payload sent to custom endpoint:
/// ```json
/// { "data": [ ...same ping objects as MeshMapper... ] }
/// ```
///
/// MeshMapper API key and session_id are NOT included.
/// Custom API key is sent as X-API-Key header.
class CustomApiService {
  final http.Client _client;
  final UserPreferences Function() _prefsGetter;

  /// Throttle map: error type → last time logged to user-facing error tab
  final Map<String, DateTime> _errorThrottle = {};
  static const Duration _throttleWindow = Duration(minutes: 1);
  static const Duration _requestTimeout = Duration(seconds: 10);

  /// Callback for user-facing error logging (wired to AppStateProvider.logError)
  void Function(String message)? onError;

  /// Returns the 8-char public key prefix of the connected device, or null
  String? Function()? contactGetter;

  /// Returns the current IATA zone code, or null if not in a zone
  String? Function()? iataGetter;

  /// Credentials, proofs and server side identifiers. None of them is ever
  /// forwarded, whatever a queue row or a saved recording happens to carry.
  static const privateFields = <String>{
    'key',
    'session_id',
    'batch_id',
    'op_id',
    'operation_id',
    'access_token',
    'token',
    'grant',
    'proof',
    'dpop',
    'signature',
    'jwk',
    'install_id',
    'transfer_id',
    'transfer',
    'key_alias',
    'alias',
    'upload_token',
    'recording_id',
    'drive_ref',
    'discovery_request_id',
    'discovery_matched',
    'manifest_hash',
    'binding',
    'receipt',
    'refill',
    'wire_key',
    'tags',
    'tag_format',
    'ping_transport',
    'grp_data_tx',
    'grp_data_app_id',
    'rx_only',
    'chunk',
    'scope_token',
  };

  /// Proof of a MeshMapper transmission: the tag the radio sent and its
  /// counter. Both matter only to MeshMapper, which checks them against the
  /// session, so no forwarded row carries either.
  static const transmissionFields = <String>{'wire_tag', 'ping_counter'};

  CustomApiService({
    required UserPreferences Function() prefsGetter,
    http.Client? client,
  })  : _prefsGetter = prefsGetter,
        _client = client ?? http.Client();

  /// Fire-and-forget: forward pings to the custom endpoint.
  /// Called after successful MeshMapper upload (online queue or offline session).
  /// Never throws.
  void forwardPings(
    List<Map<String, dynamic>> pings, {
    String? contactOverride,
    String? iataOverride,
    String source = 'online',
  }) {
    // Keep raw radio packets out of third-party requests on every path.
    pings = withoutAdvertItems(pings);
    if (pings.isEmpty) return;

    final prefs = _prefsGetter();
    if (!prefs.customApiEnabled) return;

    // On the dev server nothing is forwarded: test data must never
    // reach somebody's real endpoint.
    if (ServerConfig.isDev) {
      debugLog('[CUSTOM API] Forward skipped ($source): suspended on the '
          'dev server');
      return;
    }

    debugLog(
        '[CUSTOM API] Forward requested ($source): ${pings.length} item(s)');

    if (prefs.customApiUrl == null || prefs.customApiUrl!.isEmpty) {
      debugLog('[CUSTOM API] Forward skipped ($source): URL not configured');
      return;
    }
    if (prefs.customApiKey == null || prefs.customApiKey!.isEmpty) {
      debugLog(
          '[CUSTOM API] Forward skipped ($source): API key not configured');
      return;
    }

    // Enrich with contact and iata (custom API only — never sent to MeshMapper)
    final contact = prefs.customApiIncludeContact
        ? (contactOverride ?? contactGetter?.call())
        : null;
    final iata = iataOverride ?? iataGetter?.call();

    // Log the endpoint host only — the full URL may embed auth tokens, and
    // debug log files are uploaded verbatim with bug reports.
    var endpointHost = Uri.tryParse(prefs.customApiUrl!)?.host ?? '';
    if (endpointHost.isEmpty) endpointHost = 'custom endpoint';

    debugLog('[CUSTOM API] Forwarding ($source) → $endpointHost '
        '(contact=${contact ?? "off"}, iata=${iata ?? "none"})');

    final enriched = pings.map((ping) {
      final enrichedPing = Map<String, dynamic>.from(ping);
      // The auto mode stamp is MeshMapper analytics, never a third party's.
      enrichedPing.remove('auto_mode');
      enrichedPing.removeWhere((name, _) =>
          privateFields.contains(name) || transmissionFields.contains(name));
      // An altitude without a proved reference is never forwarded either; a
      // row from an older offline session can still carry one.
      final ref = enrichedPing['altitude_ref'];
      if (ref is! String || !kAltitudeReferences.contains(ref)) {
        enrichedPing
          ..remove('altitude')
          ..remove('altitude_ref')
          ..remove('altitude_acc');
      }
      if (contact != null) enrichedPing['contact'] = contact;
      if (iata != null) enrichedPing['iata'] = iata;
      return enrichedPing;
    }).toList();

    // Fire and forget — do not await
    _doForward(prefs.customApiUrl!, prefs.customApiKey!, enriched);
  }

  Future<void> _doForward(
    String url,
    String apiKey,
    List<Map<String, dynamic>> pings,
  ) async {
    final stopwatch = Stopwatch()..start();
    try {
      final payload = json.encode({'data': pings});

      final response = await _client
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'application/json',
              'X-API-Key': apiKey,
            },
            body: payload,
          )
          .timeout(_requestTimeout);

      stopwatch.stop();

      if (response.statusCode >= 200 && response.statusCode < 300) {
        debugLog(
            '[CUSTOM API] Forward SUCCESS: ${pings.length} items in ${stopwatch.elapsedMilliseconds}ms');
      } else {
        final errorType = 'http_${response.statusCode}';
        debugError(
            '[CUSTOM API] Forward failed: HTTP ${response.statusCode} (${stopwatch.elapsedMilliseconds}ms)');
        _throttledError(
            errorType, 'Custom API returned HTTP ${response.statusCode}');
      }
    } on TimeoutException {
      stopwatch.stop();
      debugError(
          '[CUSTOM API] Forward timed out after ${_requestTimeout.inSeconds}s');
      _throttledError('timeout', 'Custom API request timed out');
    } catch (e) {
      stopwatch.stop();
      // The raw error can quote the URL, which may embed a credential.
      debugError('[CUSTOM API] Forward exception: ${e.runtimeType}');
      // Extract a concise, user-friendly message from the exception chain
      final description = _describeError(e);
      _throttledError('network_error', 'Custom API: $description');
    }
  }

  /// Log error to user-facing error tab, throttled to one per error type per minute.
  /// Debug logs (debugError) are always emitted unthrottled.
  void _throttledError(String errorType, String message) {
    final now = DateTime.now();
    final lastLog = _errorThrottle[errorType];
    if (lastLog != null && now.difference(lastLog) < _throttleWindow) {
      return; // Suppressed — same error type logged within 1 minute
    }
    _errorThrottle[errorType] = now;
    onError?.call(message);
  }

  /// Extract a concise error description from an exception.
  /// The http package wraps SocketException inside ClientException —
  /// drill into the chain to surface the actionable detail (e.g. host lookup failure).
  String _describeError(Object e) {
    final full = e.toString();
    // Look for SocketException detail (e.g. "Failed host lookup: 'blah.blah'")
    final socketMatch =
        RegExp(r'SocketException: (.+?)(?:,|\()').firstMatch(full);
    if (socketMatch != null) return socketMatch.group(1)!.trim();
    // Look for OS-level message
    final osMatch = RegExp(r'OS Error: (.+?)(?:,|\))').firstMatch(full);
    if (osMatch != null) return osMatch.group(1)!.trim();
    // Fallback: use the exception type
    return e.runtimeType.toString();
  }

  void dispose() {
    _errorThrottle.clear();
  }
}
