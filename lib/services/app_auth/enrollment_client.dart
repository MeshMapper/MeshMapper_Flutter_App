import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../../utils/constants.dart';
import '../server_config.dart';
import 'models.dart';

/// A redacted error suitable for routing to a driver action.
class GrantFailure implements Exception {
  const GrantFailure(this.status, {this.retryAfter, this.requestId});

  final AuthStatus status;
  final Duration? retryAfter;
  final String? requestId;

  @override
  String toString() => 'GrantFailure(${status.name})';
}

const unavailable = GrantFailure(AuthStatus.verificationUnavailable);
const invalidProof = GrantFailure(AuthStatus.proofInvalid);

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
      {String? appleDistribution}) async {
    final route = switch (purpose) {
      AuthPurpose.collect ||
      AuthPurpose.recover ||
      AuthPurpose.renew =>
        'grant',
      AuthPurpose.firstBinding => throw invalidProof,
      _ => 'enroll',
    };
    return AuthGrant.fromJson(
        await _post(route, envelope, appleDistribution: appleDistribution));
  }

  Future<Map<String, Object?>> _post(String route, String body,
      {String? appleDistribution}) async {
    if (_revision != ServerConfig.revision.value ||
        server != ServerConfig.environment) {
      throw unavailable;
    }
    final request =
        http.Request('POST', Uri.parse('${server.audience}/app-auth/$route'))
          ..followRedirects = false
          ..headers.addAll({
            'Content-Type': 'application/json',
            'User-Agent': AppConstants.userAgent,
            if (appleDistribution != null)
              'X-MM-IOS-Distribution': appleDistribution,
          })
          ..bodyBytes = utf8.encode(body);
    if (request.bodyBytes.length > 131072) throw invalidProof;
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 15));
    final status = response.statusCode;
    if (status == 429 || status == 503) {
      throw GrantFailure(
          status == 429
              ? AuthStatus.rateLimited
              : AuthStatus.verificationUnavailable,
          retryAfter:
              verificationBackoff(status, response.headers['retry-after']));
    }
    final bytes = response.bodyBytes;
    if (bytes.length > 16384 || bytes.isEmpty || bytes.first == 0xef) {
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
    throw GrantFailure(reply.status, requestId: reply.requestId);
  }

  void close() => _client.close();
}
