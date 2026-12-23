import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../utils/constants.dart';
import '../../utils/debug_logger_io.dart';
import '../server_config.dart';
import 'models.dart';

/// Display only. An unknown or missing hint leaves the original verdict intact.
enum VerificationDetail {
  bootloader('bootloader_unlocked'),
  operatingSystem('os_unrecognized'),
  bootState('boot_unsupported'),
  appSigner('app_signer_unrecognized');

  const VerificationDetail(this.code);
  final String code;
  static VerificationDetail? parse(String? code) {
    for (final detail in values) {
      if (code == detail.code) return detail;
    }
    return null;
  }
}

/// A redacted error suitable for routing to a driver action.
class GrantFailure implements Exception {
  const GrantFailure(this.status,
      {this.retryAfter, this.requestId, this.detail, this.androidKeyRetry});

  final AuthStatus status;
  final VerificationDetail? detail;
  final AndroidKeyRetry? androidKeyRetry;
  final Duration? retryAfter;
  final String? requestId;

  @override
  String toString() => 'GrantFailure(${status.name})';
}

const unavailable = GrantFailure(AuthStatus.verificationUnavailable);
const invalidProof = GrantFailure(AuthStatus.proofInvalid);

/// Apply one deadline to the request and response, including a stalled body.
Future<http.Response> sendGrantRequest(
    http.Client client, Uri url, List<int> body, int limit,
    {String? appleDistribution, String? portalFallback, bool explain = false}) {
  final abort = Completer<void>();
  final request = http.AbortableRequest('POST', url, abortTrigger: abort.future)
    ..followRedirects = false
    ..headers.addAll({
      'Content-Type': 'application/json',
      'User-Agent': AppConstants.userAgent,
      if (appleDistribution != null) 'X-MM-IOS-Distribution': appleDistribution,
      if (portalFallback != null) 'X-MM-Portal-Fallback': portalFallback,
      if (explain) 'X-MM-Explain-Verification': '1',
    })
    ..bodyBytes = body;
  return _readGrantResponse(client, request, limit).timeout(
    const Duration(seconds: 15),
    onTimeout: () {
      abort.complete();
      throw TimeoutException('Grant request timed out');
    },
  );
}

/// Backoff depends only on status and Retry-After. Bound chunked replies too.
Future<http.Response> _readGrantResponse(
    http.Client client, http.Request request, int limit) async {
  final reply = await client.send(request);
  final bytes = BytesBuilder(copy: false);
  if (reply.statusCode == 429 || reply.statusCode == 503) {
    await reply.stream.listen(null).cancel();
  } else {
    await for (final chunk in reply.stream) {
      if (chunk.length > limit - bytes.length) throw unavailable;
      bytes.add(chunk);
    }
  }
  return http.Response.bytes(bytes.takeBytes(), reply.statusCode,
      headers: reply.headers);
}

Duration verificationBackoff(int status, String? header) {
  final seconds = int.tryParse(header ?? '');
  final delay = seconds != null && seconds > 0 && seconds <= 31536000
      ? seconds
      : status == 429
          ? 60
          : 5;
  return Duration(seconds: delay, milliseconds: Random.secure().nextInt(1000));
}

/// Only the main origin can issue a challenge or grant. This transport
/// never sends portal credentials or follows a redirect.
class EnrollmentClient {
  EnrollmentClient(this.server, {http.Client? client})
      : _client = client ?? http.Client();

  final ServerEnvironment server;
  final http.Client _client;
  final _revision = ServerConfig.revision.value;

  static final scopes = AuthScope.values
      .where((scope) => scope != AuthScope.regionRead)
      .map((scope) => scope.wire)
      .join(' ');

  Map<String, Object> fields(
          AuthOperation op, AuthProvider provider, String? id) =>
      {
        'protocol': appAuthProtocol,
        'audience': server.audience,
        'provider': provider.wire,
        'purpose': op.purpose.wire,
        'requested_scope': op.purpose == AuthPurpose.firstBinding
            ? AuthScope.mapping.wire
            : scopes,
        'operation': op.toJson(),
        'install_id_or_empty': id ?? '',
      };

  Future<AuthChallenge> challenge(AuthOperation op, AuthProvider provider,
      String? id, int generation, DateTime Function() now) async {
    final body = fields(op, provider, id);
    final json = await _post('challenge', jsonEncode(body));
    final challenge = AuthChallenge.fromJson(json);
    final seconds = now().millisecondsSinceEpoch ~/ 1000;
    if (challenge.expiresAt <= seconds || challenge.expiresAt > seconds + 180) {
      throw unavailable;
    }
    if (op.environment != server.name ||
        challenge.generation < generation ||
        body.entries
            .any((f) => f.key != 'operation' && json[f.key] != f.value)) {
      throw invalidProof;
    }
    challenge.challengeBytes(op);
    return challenge;
  }

  Future<AuthGrant> exchange(AuthPurpose purpose, String envelope,
      {String? appleDistribution, String? portalFallback, bool explain = false}) async {
    final route = switch (purpose) {
      AuthPurpose.collect ||
      AuthPurpose.recover ||
      AuthPurpose.renew =>
        'grant',
      AuthPurpose.firstBinding => throw invalidProof,
      _ => 'enroll',
    };
    return AuthGrant.fromJson(await _post(route, envelope,
        explain: explain &&
            (purpose == AuthPurpose.enroll || purpose == AuthPurpose.rotate),
        appleDistribution: appleDistribution,
        portalFallback: purpose == AuthPurpose.portalConsent ? portalFallback : null));
  }

  Future<Map<String, Object?>> _post(String route, String body,
      {String? appleDistribution, String? portalFallback, bool explain = false}) async {
    if (_revision != ServerConfig.revision.value ||
        server != ServerConfig.environment) {
      throw unavailable;
    }
    final encoded = utf8.encode(body);
    if (encoded.length > 131072) throw invalidProof;
    // Only fixed route names and status codes. Even a client exception can
    // contain a URL, headers or part of the request.
    final label = '[AUTH] ${server.name} $route';
    final timer = Stopwatch()..start();
    debugLog('$label sending');
    final http.Response response;
    try {
      response = await sendGrantRequest(_client,
          Uri.parse('${server.audience}/app-auth/$route'), encoded, 16384,
          appleDistribution: appleDistribution, portalFallback: portalFallback,
          explain: explain);
    } catch (error) {
      final reason = switch (error) {
        TimeoutException() => 'timeout',
        GrantFailure() => 'response too large',
        _ => 'transport failure',
      };
      debugLog('$label $reason after ${timer.elapsedMilliseconds}ms');
      rethrow;
    }
    final status = response.statusCode;
    debugLog('$label HTTP $status in ${timer.elapsedMilliseconds}ms');
    if (status == 429 || status == 503) {
      final delay =
          verificationBackoff(status, response.headers['retry-after']);
      debugLog('$label retry after ${delay.inSeconds}s');
      throw GrantFailure(
          status == 429
              ? AuthStatus.rateLimited
              : AuthStatus.verificationUnavailable,
          retryAfter: delay);
    }
    final bytes = response.bodyBytes;
    if (bytes.isEmpty || bytes.first == 0xef) {
      throw unavailable;
    }
    final json = authJsonObject(utf8.decode(bytes));
    if (status == 200) return json;
    if (status != 202 && (json.length != 2 || json['success'] != false)) {
      throw unavailable;
    }
    final reply = AuthStatusReply.fromJson(status, json);
    if (reply.status == AuthStatus.unknown ||
        route == 'challenge' &&
            (reply.status == AuthStatus.verificationUnsupported ||
                reply.status == AuthStatus.approvalPending ||
                reply.status == AuthStatus.signInRequired)) {
      throw unavailable;
    }
    throw GrantFailure(reply.status, requestId: reply.requestId,
        detail: explain && reply.status == AuthStatus.verificationUnsupported
            ? VerificationDetail.parse(response.headers['x-mm-verification-detail'])
            : null);
  }

  void close() => _client.close();
}
