import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'enrollment_client.dart';
import 'grant_coordinator.dart';
import 'models.dart';
import 'signed_transport.dart';
import 'tag_reservations.dart';

/// A stand-in for the signed transport in tests of the layers above it.
/// Never set outside tests: release builds drop it in `AppStateProvider`.
typedef SignedMappingPost = Future<http.Response> Function(
    Grant grant, String route, Map<String, dynamic> body, String operationId);

typedef _Owner = (GrantCoordinator, String, AuthProvider, String?, int);

/// The answer to a batch sent again after its session ended. [result] is
/// the recorded result of a committed batch. Otherwise [status] is the
/// refusal, or unknown when no usable answer came.
typedef EndedReply = ({
  Map<String, Object?>? result,
  AuthStatus? status,
  Duration? retryAfter,
  int? generation,
  bool vouched,
});

/// The server refused the proof of a request under an open drive. It gives
/// the same answer for a drive it no longer binds to this key, which a key
/// rotation leaves behind when the session was timed out at that moment. So
/// this is not yet a verdict on the installation: the owner of the drive
/// tries one fresh admission and calls [hold] when that settles nothing.
class DriveProofRefused extends GrantFailure {
  DriveProofRefused(this.hold) : super(AuthStatus.proofInvalid);

  /// Treats the refusal as the verdict on the installation.
  final Future<void> Function() hold;
}

/// The authorization boundary for both live and isolated upload sessions.
/// The body is serialized once. The transport signs it anew for each HTTP
/// attempt and never puts the grant, proof or receipts in a forwarding body.
/// Mobile requests stay local while a signed transport is unavailable.
class MappingAuthorization {
  MappingAuthorization(this._current,
      {this.transport, SignedMappingPost? send, Duration Function()? uptime})
      : _send = send,
        _elapsed = uptime ?? _processUptime;

  static final _started = Stopwatch()..start();
  static Duration _processUptime() => _started.elapsed;
  final Duration Function() _elapsed;

  final GrantCoordinator? Function() _current;
  final SignedTransport? transport;
  final SignedMappingPost? _send;
  final _sessions = <String, _Owner>{};

  final _admitted = <String, Grant>{};

  (Grant, Duration)? _accepted;

  /// Whether the server accepted another signed request under this exact
  /// [grant] and its key within the last two minutes. A refusal that follows
  /// is then not explained by a wrong clock, a wrong key or a stale grant.
  bool acceptedRecently(Grant grant) {
    final last = _accepted;
    return last != null &&
        identical(last.$1, grant) &&
        _elapsed() - last.$2 <= const Duration(minutes: 2);
  }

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

  /// Who the server keeps a batch result for: one installation with its
  /// method and approval on one server. The radio is no part of it, since
  /// any radio can connect again under the same identity.
  static String _identity(String audience, String installId,
          AuthProvider provider, String? approvalId) =>
      sha256
          .convert(utf8.encode(
              jsonEncode([audience, installId, provider.wire, approvalId])))
          .toString();

  /// The identity a request under [grant] is sent for.
  String identityOf(Grant grant) => _identity(grant.audience, grant.installId,
      grant.provider, grant.credentials.approvalId);

  /// The identity and key generation this phone is enrolled with now. Null
  /// while they are not known, which is never the same as changed.
  ({String identity, int generation})? get enrolled {
    final now = _current()?.enrollment;
    if (now == null) return null;
    return (
      identity:
          _identity(now.audience, now.installId, now.provider, now.approvalId),
      generation: now.generation,
    );
  }

  void reset() {
    _sessions.clear();
    _admitted.clear();
  }

  /// [leaving] completes before a request is handed to the network and
  /// [stayed] reports that this request could not even open a connection.
  /// [ended] sends saved bytes under a session that is no longer open here:
  /// the reply is a read of the server's record and changes nothing.
  /// With [openDrive] an invalid proof on a request of an open drive is
  /// thrown as [DriveProofRefused] and left to the caller to settle.
  Future<http.Response> post(String route, Map<String, dynamic> body,
      {bool Function()? stillCurrent,
      String? operationId,
      bool Function(Map<String, Object?>)? acceptSession,
      AuthScope scope = AuthScope.mapping,
      String? text,
      Future<void> Function(Grant grant)? leaving,
      Future<void> Function()? stayed,
      bool ended = false,
      bool openDrive = false}) async {
    try {
      return await _post(route, body, stillCurrent, operationId, acceptSession,
          scope, text, leaving, stayed, ended, openDrive);
    } on GrantFailure {
      rethrow;
    } catch (_) {
      // Never forward transport exceptions, responses or credentials to logs.
      throw unavailable;
    }
  }

  /// Sends the saved [text] of a batch again under its original session and
  /// [operationId] after that session has ended, with a fresh proof under
  /// the current grant. Reports the reply together with the key generation
  /// that signed it and whether that grant was vouched for close in time.
  Future<EndedReply> replay(String text,
      {required String operationId, bool Function()? stillCurrent}) async {
    Grant? used;
    http.Response? response;
    AuthStatus? status;
    Duration? wait;
    try {
      response = await post(
          'wardrive', authJsonObject(text).cast<String, dynamic>(),
          operationId: operationId,
          stillCurrent: stillCurrent,
          text: text,
          ended: true,
          leaving: (grant) async => used = grant);
      if (response.statusCode != 200) {
        status = AuthStatusReply.fromJson(response.statusCode,
                authJsonObject(utf8.decode(response.bodyBytes)))
            .status;
      }
    } on GrantFailure catch (failure) {
      status = failure.status;
      wait = failure.retryAfter;
    } catch (_) {
      status = AuthStatus.unknown;
    }
    final grant = used;
    return (
      result: response?.statusCode == 200
          ? authJsonObject(utf8.decode(response!.bodyBytes))
          : null,
      status: status,
      retryAfter: wait,
      generation: grant?.generation,
      vouched: grant != null && acceptedRecently(grant),
    );
  }

  Future<http.Response> _post(
      String route,
      Map<String, dynamic> body,
      bool Function()? stillCurrent,
      String? operationId,
      bool Function(Map<String, Object?>)? acceptSession,
      AuthScope scope,
      String? text,
      Future<void> Function(Grant grant)? leaving,
      Future<void> Function()? stayed,
      bool ended,
      bool openDrive) async {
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
          session != null && !ended && _sessions[session] != owner) {
        throw unavailable;
      }
      final recovered = !ended && scope == AuthScope.mapping
          ? auth.onMappingRecovery(grant)
          : null;
      final http.Response response;
      // The phone's time as the proof of this attempt carries it.
      final sentAt = auth.nowSeconds;
      var left = false;
      Future<void> depart() async {
        left = true;
        await leaving?.call(grant);
      }

      try {
        if (send != null) {
          await depart();
          response = await send(grant, route, body, op);
        } else {
          response =
              (await signed!.sendWith(grant, operation!, leaving: depart))
                  .toHttp();
        }
      } catch (error) {
        if (left && requestNeverLeft(error)) await stayed?.call();
        rethrow;
      }
      if (!current() || !auth.sameOwner(grant)) throw unavailable;
      // A gateway timeout can have a valid JSON body. It is not a radio
      // registration failure. Keep the normal retry delay handling for 503.
      if ((route == 'auth' || body['action'] == 'offline_chunk') &&
          (response.statusCode == 408 ||
              response.statusCode >= 500 && response.statusCode != 503)) {
        throw unavailable;
      }
      final result = response.statusCode == 429 || response.statusCode == 503
          ? const <String, Object?>{}
          : authJsonObject(utf8.decode(response.bodyBytes));
      if (response.statusCode == 200) {
        if (result.containsKey('wire_key')) throw invalidProof;
        if (!ended) _accepted = (grant, _elapsed());
        if (result['success'] == true) recovered?.call();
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
      if (status == AuthStatus.radioRevoked && !ended) {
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
      // A repeater action refused for its content, rate limited or met by
      // an outage keeps that answer to itself. So does a read of an ended
      // session: its refusal speaks for that one batch.
      if (!(ended
          ? refusalOfOneRequest(status)
          : refusalStaysWithRequest(scope, status))) {
        // A reply dated outside the proof window explains an invalid proof
        // by the phone's clock, whatever else may be wrong.
        final clockOff = status == AuthStatus.proofInvalid &&
            clockOutsideProofWindow(response.headers['date'], sentAt);
        Future<void> hold() => auth.handleStatus(status,
            forGrant: grant,
            retryAfter: delay,
            sessionId: ended ? null : session,
            clockOff: clockOff);
        if (openDrive &&
            session != null &&
            status == AuthStatus.proofInvalid &&
            !clockOff) {
          throw DriveProofRefused(hold);
        }
        await hold();
      }
      throw GrantFailure(status, retryAfter: delay);
    }
    throw unavailable;
  }
}
