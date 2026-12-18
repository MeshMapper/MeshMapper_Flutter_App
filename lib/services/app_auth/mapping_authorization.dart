import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'enrollment_client.dart';
import 'grant_coordinator.dart';
import 'models.dart';
import 'signed_transport.dart';
import 'tag_reservations.dart';

/// A stand-in for the signed transport in tests of the layers above it.
typedef SignedMappingPost = Future<http.Response> Function(
    Grant grant, String route, Map<String, dynamic> body, String operationId);

typedef _Owner = (GrantCoordinator, String, AuthProvider, String?, int);

/// The authorization boundary for both live and isolated upload sessions.
/// The body is serialized once. The transport signs it anew for each HTTP
/// attempt and never puts the grant, proof or receipts in a forwarding body.
/// Mobile requests stay local while a signed transport is unavailable.
class MappingAuthorization {
  MappingAuthorization(this._current,
      {this.transport, SignedMappingPost? send})
      : _send = send;

  final GrantCoordinator? Function() _current;
  final SignedTransport? transport;
  final SignedMappingPost? _send;
  final _sessions = <String, _Owner>{};

  final _admitted = <String, Grant>{};

  String? ownerFor(String id, String radio) {
    final auth = _current();
    final owner = _sessions[id];
    final grant = _admitted[id];
    if (auth == null ||
        owner == null ||
        grant == null ||
        auth != owner.$1 ||
        auth.authorityEpoch != owner.$5 ||
        !auth.sameOwner(grant)) {
      return null;
    }
    return sha256
        .convert(utf8.encode(jsonEncode([
          grant.audience,
          grant.installId,
          grant.provider.wire,
          grant.credentials.approvalId,
          radio.toLowerCase()
        ])))
        .toString();
  }

  void reset() {
    _sessions.clear();
    _admitted.clear();
  }

  Future<http.Response> post(String route, Map<String, dynamic> body,
      {bool Function()? stillCurrent,
      String? operationId,
      bool Function(Map<String, Object?>)? acceptSession,
      AuthScope scope = AuthScope.mapping,
      String? text}) async {
    try {
      return await _post(
          route, body, stillCurrent, operationId, acceptSession, scope, text);
    } on GrantFailure {
      rethrow;
    } catch (_) {
      // Never forward transport exceptions, responses or credentials to logs.
      throw unavailable;
    }
  }

  Future<http.Response> _post(String route, Map<String, dynamic> body,
      bool Function()? stillCurrent, String? operationId,
      bool Function(Map<String, Object?>)? acceptSession, AuthScope scope,
      String? text) async {
    final auth = _current();
    final send = _send;
    final signed = transport;
    if (auth == null ||
        send == null && signed == null ||
        body.containsKey('key')) {
      throw unavailable;
    }
    if (text != null && jsonEncode(authJsonObject(text)) != jsonEncode(body)) {
      throw unavailable;
    }
    final epoch = auth.authorityEpoch;
    final op = operationId ?? mappingOperationId();
    // Saved text is sent as written. Anything else is serialized once, here,
    // and every later attempt reuses these bytes and this operation ID.
    final operation = send != null
        ? null
        : PreparedOperation.text(
            audience: auth.store.server.audience,
            path: '/wardrive-api.php/$route',
            purpose: scope,
            operationId: op,
            body: text ?? jsonEncode(body));
    final session = body['session_id'] as String?;
    bool current() =>
        auth.current &&
        identical(_current(), auth) &&
        epoch == auth.authorityEpoch &&
        stillCurrent?.call() != false;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!current()) throw unavailable;
      final grant = await auth.requireGrant(scope);
      final owner = (
        auth,
        grant.installId,
        grant.provider,
        grant.credentials.approvalId,
        epoch
      );
      if (!current() ||
          !auth.usable(grant) ||
          session != null && _sessions[session] != owner) {
        throw unavailable;
      }
      final response = send != null
          ? await send(grant, route, body, op)
          : (await signed!.sendWith(grant, operation!)).toHttp();
      if (!current() || !auth.sameOwner(grant)) throw unavailable;
      final result = response.statusCode == 429 || response.statusCode == 503
          ? const <String, Object?>{}
          : authJsonObject(utf8.decode(response.bodyBytes));
      if (response.statusCode == 200) {
        if (result.containsKey('wire_key')) throw invalidProof;
        if (route == 'auth' && result['success'] == true) {
          if (session != null) {
            _sessions.remove(session);
            _admitted.remove(session);
          } else if (result['session_id'] case final String issued) {
            if (acceptSession?.call(result) == false) return response;
            _sessions[issued] = owner;
            _admitted[issued] = grant;
          }
        }
        return response;
      }
      final status = switch (response.statusCode) {
        429 => AuthStatus.rateLimited,
        503 => AuthStatus.verificationUnavailable,
        _ => AuthStatusReply.fromJson(response.statusCode, result).status
      };
      if (status == AuthStatus.radioRevoked) {
        _sessions.remove(session);
        _admitted.remove(session);
      }
      if (status == AuthStatus.sessionExpired ||
          status == AuthStatus.sessionRevoked) {
        return response;
      }
      if (status == AuthStatus.grantExpired && attempt == 0) {
        await auth.handleStatus(status, forGrant: grant);
        continue;
      }
      if (status == AuthStatus.unknown) return response;
      final delay = status == AuthStatus.rateLimited ||
              status == AuthStatus.verificationUnavailable
          ? verificationBackoff(
              response.statusCode, response.headers['retry-after'])
          : null;
      await auth.handleStatus(status,
          forGrant: grant, retryAfter: delay, sessionId: session);
      throw GrantFailure(status, retryAfter: delay);
    }
    throw unavailable;
  }
}
