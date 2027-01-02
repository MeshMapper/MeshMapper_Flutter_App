import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:jose/jose.dart';
import 'package:json_canonicalizer/json_canonicalizer.dart';
import 'package:pointycastle/export.dart';

import '../../utils/constants.dart';
import '../server_config.dart';
import 'drive_deadline.dart' show serverDate;
import 'enrollment_client.dart';
import 'grant_coordinator.dart';
import 'models.dart';
import 'native_keys.dart';
import 'opening_client_stub.dart' if (dart.library.io) 'opening_client_io.dart';

/// D of an absent query and of an empty body.
const emptyBodyHash = '47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU';

const _uploadPath = '/debug/submitdebug.php/upload/';
const _uploadLimit = 6291456;

/// Every protected route and the permissions that may sign for it.
const _installationRoutes = <String, Set<AuthScope>>{
  '/wardrive-api.php/devices': {AuthScope.deviceReport},
  '/wardrive-api.php/auth': {AuthScope.mapping},
  '/wardrive-api.php/wardrive': {AuthScope.mapping},
  '/wardrive-api.php/repeater': {
    AuthScope.repeaterMine,
    AuthScope.repeaterNeighbours,
    AuthScope.repeaterClaim,
    AuthScope.repeaterUnclaim,
  },
  if (!ServerConfig.isAlpha)
    '/debug/submitdebug.php/support-ticket': {AuthScope.debugUpload},
  '/debug/submitdebug.php/request-upload': {AuthScope.debugUpload},
  _uploadPath: {AuthScope.debugUpload},
  '/debug/submitdebug.php/upload-complete': {AuthScope.debugUpload},
};

const _regionalRoutes = <String, String>{
  '/app_coverage.php': 'POST',
  '/get_repeaters.php': 'GET',
};

final _regionCode = RegExp(r'^[A-Z0-9]([A-Z0-9-]{0,30}[A-Z0-9])?$');
final _uploadQuery = RegExp(r'^session_id=[a-f0-9]{24}-[0-9]{10}$');
final _readQuery = RegExp(r'^[A-Za-z0-9_.~=&-]*$');
final _uploadToken = RegExp(r'^[a-f0-9]{64}$');

/// The server hangs up an idle keep-alive socket before the client pool
/// forgets it. A request written into that gap never reaches the server.
bool connectionWasAlreadyClosed(Object error) =>
    error is http.ClientException &&
    error.message.contains('Connection closed before full header was received');

/// No connection could be opened for a request, so none of it was written
/// to the network. Only the client that opens the connection can tell, so
/// only [openingClient] creates this error.
class ConnectionNotOpened extends http.ClientException {
  ConnectionNotOpened(super.message, [super.uri]);
}

/// The connection could not be opened at all, so nothing was written to the
/// network. A timeout or a connection lost later proves no such thing, and
/// neither does the same operating system text on a connection that was
/// already open: that request may have been delivered.
bool requestNeverLeft(Object error) {
  if (error is! ConnectionNotOpened) return false;
  final text = error.message;
  return text.contains('Failed host lookup') ||
      text.contains('Connection refused') ||
      text.contains('Network is unreachable') ||
      text.contains('No route to host');
}

/// The server accepts a proof whose time is within this many seconds of its
/// own clock, in either direction.
const proofWindowSeconds = 60;

/// Whether the reply to a request sent at [sentSeconds] on the phone's clock
/// shows that clock outside the proof window. The proof carries the phone's
/// time at sending and the Date header is the server's time at arrival, so
/// this is the comparison the server made. A missing or unreadable header
/// shows nothing.
bool clockOutsideProofWindow(String? dateHeader, int sentSeconds) {
  final server = serverDate(dateHeader);
  return server != null && (server - sentSeconds).abs() > proofWindowSeconds;
}

/// A report, device or repeater action can be refused for what it says, be
/// rate limited or meet an outage. None of that is a verdict on the
/// installation, so it stays with the request that met it and never reaches
/// the write grant the live drive shares.
bool refusalStaysWithRequest(AuthScope purpose, AuthStatus status) =>
    purpose != AuthScope.mapping &&
    purpose != AuthScope.regionRead &&
    refusalOfOneRequest(status);

/// The answers that can speak for a single request and nothing else.
bool refusalOfOneRequest(AuthStatus status) =>
    status == AuthStatus.proofInvalid ||
    status == AuthStatus.rateLimited ||
    status == AuthStatus.verificationUnavailable;

enum _Body { json, multipart, none }

/// One logical operation. The method, target, raw query, body bytes,
/// permission and operation ID are fixed here, before any attempt. A retry
/// reuses all of them and only the request proof is new.
class PreparedOperation {
  PreparedOperation._(
      this.method,
      this.audience,
      this.path,
      this.rawQuery,
      this.purpose,
      this.operationId,
      Uint8List body,
      this.contentType,
      this.bodyHash,
      this._kind,
      {this.region,
      this.timeout = const Duration(seconds: 30)})
      : bodyBytes = Uint8List.fromList(body).asUnmodifiableView(),
        _wire = authDigest(body),
        revision = ServerConfig.revision.value;

  /// Serializes [fields] exactly once.
  factory PreparedOperation.json(
          {required String audience,
          required String path,
          required AuthScope purpose,
          required String operationId,
          required Map<String, dynamic> fields}) =>
      PreparedOperation.text(
          audience: audience,
          path: path,
          purpose: purpose,
          operationId: operationId,
          body: jsonEncode(fields));

  /// Sends saved logical JSON exactly as it was first written.
  factory PreparedOperation.text(
      {required String audience,
      required String path,
      required AuthScope purpose,
      required String operationId,
      required String body}) {
    final bytes = Uint8List.fromList(utf8.encode(body));
    if (authJsonObject(body).containsKey('key')) throw unavailable;
    return PreparedOperation._('POST', audience, path, '', purpose, operationId,
        bytes, 'application/json', authDigest(bytes), _Body.json);
  }

  /// A regional read. [fields] selects the coverage POST, their absence the
  /// repeater list GET with an already encoded [rawQuery].
  factory PreparedOperation.read(
      {required String region,
      required String path,
      required String operationId,
      Map<String, dynamic>? fields,
      String rawQuery = ''}) {
    final code = region.toUpperCase();
    if (!_regionCode.hasMatch(code)) throw unavailable;
    final audience = ServerConfig.regionUrl(code);
    if (fields == null) {
      return PreparedOperation._(
          'GET',
          audience,
          path,
          rawQuery,
          AuthScope.regionRead,
          operationId,
          Uint8List(0),
          null,
          emptyBodyHash,
          _Body.none,
          region: code);
    }
    if (fields.containsKey('key')) throw unavailable;
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(fields)));
    return PreparedOperation._(
        'POST',
        audience,
        path,
        rawQuery,
        AuthScope.regionRead,
        operationId,
        bytes,
        'application/json',
        authDigest(bytes),
        _Body.json,
        region: code);
  }

  /// The two part debug upload. The file is copied and frozen here, and it
  /// must still have the digest that was declared for the upload session.
  factory PreparedOperation.upload(
      {required String audience,
      required String sessionId,
      required String uploadToken,
      required Uint8List file,
      required String fileHash,
      required String operationId,
      Random? random}) {
    final query = 'session_id=$sessionId';
    if (!_uploadQuery.hasMatch(query) ||
        !_uploadToken.hasMatch(uploadToken) ||
        file.isEmpty ||
        file.length > _uploadLimit ||
        sha256.convert(file).toString() != fileHash.toLowerCase()) {
      throw invalidProof;
    }
    final source = random ?? Random.secure();
    late String boundary;
    do {
      boundary =
          'mm-${authBase64Url(List.generate(18, (_) => source.nextInt(256)))}';
    } while (_contains(file, ascii.encode('\r\n--$boundary')) ||
        _contains(file, ascii.encode('--$boundary')));
    final body = BytesBuilder(copy: false)
      ..add(ascii.encode('--$boundary\r\n'
          'Content-Disposition: form-data; name="upload_token"\r\n\r\n'
          '$uploadToken\r\n'
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="debug_file"; '
          'filename="debug_log.txt"\r\n'
          'Content-Type: text/plain\r\n\r\n'))
      ..add(file)
      ..add(ascii.encode('\r\n--$boundary--\r\n'));
    final manifest = canonicalizeUtf8({
      'route': _uploadPath,
      'session_id': sessionId,
      'upload_token': uploadToken,
      'file_field': 'debug_file',
      'file_size_bytes': file.length,
      'file_hash': authDigest(file),
    });
    return PreparedOperation._(
        'POST',
        audience,
        _uploadPath,
        query,
        AuthScope.debugUpload,
        operationId,
        body.takeBytes(),
        'multipart/form-data; boundary=$boundary',
        authDigest(manifest),
        _Body.multipart,
        timeout: const Duration(seconds: 120));
  }

  static bool _contains(Uint8List bytes, List<int> needle) {
    outer:
    for (var i = 0; i <= bytes.length - needle.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (bytes[i + j] != needle[j]) continue outer;
      }
      return true;
    }
    return false;
  }

  final String method;
  final String audience;
  final String path;
  final String rawQuery;
  final AuthScope purpose;
  final String operationId;
  final Uint8List bodyBytes;
  final String? contentType;

  /// D of the exact JSON bytes, of no bytes, or of the upload manifest.
  final String bodyHash;
  final String? region;
  final Duration timeout;

  /// The server selection this operation was prepared for.
  final int revision;
  final String _wire;
  final _Body _kind;

  Uri get uri =>
      Uri.parse('$audience$path${rawQuery.isEmpty ? '' : '?$rawQuery'}');

  /// Throws unless this operation may be signed for [credential] now.
  void _admit(ProofCredential credential) {
    final target = uri;
    final regional = purpose == AuthScope.regionRead;
    final upload = path == _uploadPath;
    authDecodeBase64Url(operationId, length: 16);
    final allowed = regional
        ? region != null &&
            _regionCode.hasMatch(region!) &&
            audience == ServerConfig.regionUrl(region!) &&
            _regionalRoutes[path] == method &&
            (method == 'GET'
                ? _kind == _Body.none && _readQuery.hasMatch(rawQuery)
                : _kind == _Body.json && rawQuery.isEmpty)
        : audience == ServerConfig.siteUrl &&
            method == 'POST' &&
            _installationRoutes[path]?.contains(purpose) == true &&
            (upload
                ? _kind == _Body.multipart && _uploadQuery.hasMatch(rawQuery)
                : _kind == _Body.json && rawQuery.isEmpty);
    if (!allowed ||
        revision != ServerConfig.revision.value ||
        credential.audience != audience ||
        target.scheme != 'https' ||
        target.origin != audience ||
        target.path != path ||
        target.query != rawQuery ||
        target.hasFragment ||
        target.userInfo.isNotEmpty ||
        authDigest(bodyBytes) != _wire) {
      throw unavailable;
    }
  }

  @override
  String toString() => 'PreparedOperation($method $path, ${purpose.wire})';
}

/// What one attempt signs with. The private key never enters this object.
class ProofCredential {
  const ProofCredential(
      {required this.audience,
      required this.accessToken,
      required this.jwk,
      required this.sign,
      this.grant});

  final String audience;
  final String accessToken;
  final PublicJwk jwk;

  /// Returns the 64 byte signature over the ASCII signing input.
  final Future<Uint8List> Function(Uint8List signingInput) sign;
  final Grant? grant;

  @override
  String toString() => 'ProofCredential()';
}

/// Supplies a current credential for an operation and learns its fate.
abstract interface class ProofAuthority {
  Future<ProofCredential> credential(PreparedOperation operation);

  /// The server no longer accepts this credential's grant.
  Future<void> expired(ProofCredential credential);

  /// A typed denial or a backoff instruction for this credential.
  Future<void> refuse(
      ProofCredential credential, AuthStatus status, Duration? retryAfter);
}

/// The request proof of the app protocol: a compact ES256 signature over the
/// canonical header and claims, bound to the token, target, query and body.
abstract final class RequestProof {
  static Future<String> build(
      PreparedOperation operation, ProofCredential credential,
      {required int issuedAt, required String jti}) async {
    authDecodeBase64Url(jti, length: 16);
    final protected = authBase64Url(canonicalizeUtf8(
        {'alg': 'ES256', 'jwk': credential.jwk.toJson(), 'typ': 'dpop+jwt'}));
    final payload = authBase64Url(canonicalizeUtf8({
      'htm': operation.method,
      'htu': '${operation.audience}${operation.path}',
      'iat': issuedAt,
      'jti': jti,
      'ath': authDigest(ascii.encode(credential.accessToken)),
      'body_hash': operation.bodyHash,
      'query_hash': authDigest(utf8.encode(operation.rawQuery)),
      'op_id': operation.operationId,
    }));
    final input = Uint8List.fromList(ascii.encode('$protected.$payload'));
    final signature = await credential.sign(input);
    if (signature.length != 64) throw unavailable;
    final encoded = authBase64Url(signature);
    final compact = JsonWebSignature.fromJson(
            {'protected': protected, 'payload': payload, 'signature': encoded})
        .toCompactSerialization();
    // The library must not have re-encoded what was signed, and the
    // signature must verify under the one published key with ES256 only.
    final key = JsonWebKey.fromJson(
        credential.jwk.toJson().map((name, value) => MapEntry(name, value)));
    if (compact != '$protected.$payload.$encoded' ||
        !key.verify(input, signature, algorithm: 'ES256')) {
      throw unavailable;
    }
    return compact;
  }
}

/// A reply to one signed operation. It never prints its contents.
class SignedResponse {
  SignedResponse._(
      this.statusCode, this.bodyBytes, this.headers, this.credential);

  final int statusCode;
  final Uint8List bodyBytes;
  final Map<String, String> headers;
  final ProofCredential credential;

  String get body => utf8.decode(bodyBytes, allowMalformed: true);

  /// The typed denial, when the reply is one.
  late final AuthStatus? status = _status();

  AuthStatus? _status() {
    if (statusCode == 200) return null;
    if (statusCode == 429) return AuthStatus.rateLimited;
    if (statusCode == 503) return AuthStatus.verificationUnavailable;
    try {
      final reply = AuthStatusReply.fromJson(
          statusCode, authJsonObject(utf8.decode(bodyBytes)));
      return reply.status == AuthStatus.unknown ? null : reply.status;
    } catch (_) {
      return null;
    }
  }

  /// How long the server asked the app to wait, with jitter.
  late final Duration? retryAfter = statusCode == 429 || statusCode == 503
      ? verificationBackoff(statusCode, headers['retry-after'])
      : null;

  http.Response toHttp() =>
      http.Response.bytes(bodyBytes, statusCode, headers: headers);

  @override
  String toString() => 'SignedResponse($statusCode)';
}

/// The one way a protected request leaves the app. Each HTTP attempt gets a
/// fresh proof over the same frozen operation. It follows no redirect, sends
/// nothing outside the approved routes and never falls back to a key.
class SignedTransport {
  SignedTransport(
      {required ProofAuthority installation,
      ProofAuthority? regional,
      http.Client? client,
      int Function()? now,
      Random? random})
      : _installation = installation,
        _regional = regional,
        _client = client ?? openingClient(),
        _now = now ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
        _random = random ?? Random.secure();

  final ProofAuthority _installation;
  final ProofAuthority? _regional;
  final http.Client _client;
  final int Function() _now;
  final Random _random;

  ProofAuthority get installation => _installation;

  /// Sends [operation], renewing an expired grant at most once. A backoff,
  /// conflict or denial is returned to the caller, which keeps its work.
  /// The authority hears of a denial only when it concerns the installation
  /// or the route is one the write grant exists for.
  Future<SignedResponse> send(PreparedOperation operation) async {
    try {
      final authority =
          operation.purpose == AuthScope.regionRead ? _regional : _installation;
      if (authority == null) throw unavailable;
      for (var round = 0;; round++) {
        final credential = await authority.credential(operation);
        final response = await deliver(credential, operation);
        final status = response.status;
        if (status == AuthStatus.grantExpired) {
          await authority.expired(credential);
          if (round == 0) continue;
        } else if (status != null &&
            status != AuthStatus.sessionExpired &&
            status != AuthStatus.sessionRevoked &&
            status != AuthStatus.operationConflict &&
            !refusalStaysWithRequest(operation.purpose, status)) {
          await authority.refuse(credential, status, response.retryAfter);
        }
        return response;
      }
    } on GrantFailure {
      rethrow;
    } catch (_) {
      // Library and socket errors can quote request bytes. Keep them local.
      throw unavailable;
    }
  }

  /// Sends under a grant the caller already holds and keeps checking.
  /// [leaving] completes before each request is handed to the network, so
  /// the caller can record first that the operation may reach the server.
  Future<SignedResponse> sendWith(Grant grant, PreparedOperation operation,
      {Future<void> Function()? leaving}) {
    final authority = _installation;
    if (authority is! InstallationAuthority) throw unavailable;
    return authority
        .forGrant(grant)
        .then((credential) => deliver(credential, operation, leaving: leaving));
  }

  /// One credential, at most two attempts: a request that found its socket
  /// already closed is sent once more with a new proof.
  Future<SignedResponse> deliver(
      ProofCredential credential, PreparedOperation operation,
      {Future<void> Function()? leaving}) async {
    try {
      return await attempt(credential, operation, leaving: leaving);
    } catch (error) {
      if (!connectionWasAlreadyClosed(error)) rethrow;
      return attempt(credential, operation, leaving: leaving);
    }
  }

  /// Exactly one HTTP request with a proof made for it.
  Future<SignedResponse> attempt(
      ProofCredential credential, PreparedOperation operation,
      {Future<void> Function()? leaving}) async {
    operation._admit(credential);
    final proof = await RequestProof.build(operation, credential,
        issuedAt: _now(),
        jti: authBase64Url(List.generate(16, (_) => _random.nextInt(256))));
    operation._admit(credential);
    final request = http.Request(operation.method, operation.uri)
      ..followRedirects = false
      ..headers.addAll({
        'Authorization': 'DPoP ${credential.accessToken}',
        'DPoP': proof,
        'User-Agent': AppConstants.userAgent,
        if (operation.contentType != null)
          'Content-Type': operation.contentType!,
      });
    if (operation.method != 'GET') request.bodyBytes = operation.bodyBytes;
    await leaving?.call();
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(operation.timeout);
    if (operation.revision != ServerConfig.revision.value ||
        response.statusCode >= 300 && response.statusCode < 400) {
      throw unavailable;
    }
    return SignedResponse._(
        response.statusCode, response.bodyBytes, response.headers, credential);
  }
}

/// Signs with the installation's native request key under its write grant.
class InstallationAuthority implements ProofAuthority {
  InstallationAuthority(this._grants, {NativeKeys keys = const NativeKeys()})
      : _keys = keys;

  final GrantCoordinator? Function() _grants;
  final NativeKeys _keys;
  final _published = <String, PublicJwk>{};

  @override
  Future<ProofCredential> credential(PreparedOperation operation) async {
    final auth = _grants();
    if (auth == null || operation.purpose == AuthScope.regionRead) {
      throw unavailable;
    }
    return forGrant(await auth.requireGrant(operation.purpose));
  }

  /// The proof key of [grant]. Only the native peer holds its private half.
  Future<ProofCredential> forGrant(Grant grant) async {
    final alias = grant.keyAlias;
    final jwk = _published[alias] ??=
        (await _keys.readRequestKey(grant.audience, alias)).jwk;
    return ProofCredential(
        audience: grant.audience,
        accessToken: grant.accessToken,
        jwk: jwk,
        grant: grant,
        sign: (input) =>
            _keys.sign(alias, input, purpose: SignaturePurpose.requestProof));
  }

  @override
  Future<void> expired(ProofCredential credential) async {
    await _grants()
        ?.handleStatus(AuthStatus.grantExpired, forGrant: credential.grant);
  }

  @override
  Future<void> refuse(ProofCredential credential, AuthStatus status,
      Duration? retryAfter) async {
    await _grants()?.handleStatus(status,
        forGrant: credential.grant, retryAfter: retryAfter);
  }
}

/// A short lived key for one regional read grant. It proves possession of
/// that grant only and carries no installation authority.
abstract interface class ReadKey {
  PublicJwk get jwk;
  Uint8List sign(Uint8List input);
}

class _MemoryKey implements ReadKey {
  _MemoryKey(Random random) {
    do {
      _scalar = _integer(List.generate(32, (_) => random.nextInt(256)));
    } while (_scalar == BigInt.zero || _scalar >= _curve.n);
    final point = (_curve.G * _scalar)!;
    jwk = PublicJwk.fromJson({
      'kty': 'EC',
      'crv': 'P-256',
      'x': authBase64Url(_raw(point.x!.toBigInteger()!)),
      'y': authBase64Url(_raw(point.y!.toBigInteger()!)),
    });
  }

  static final _curve = ECDomainParameters('prime256v1');
  late final BigInt _scalar;
  @override
  late final PublicJwk jwk;

  static BigInt _integer(List<int> bytes) =>
      bytes.fold(BigInt.zero, (n, b) => (n << 8) + BigInt.from(b));

  static Uint8List _raw(BigInt value) => Uint8List.fromList([
        for (var i = 31; i >= 0; i--)
          ((value >> (i * 8)) & BigInt.from(255)).toInt()
      ]);

  @override
  Uint8List sign(Uint8List input) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true,
          PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(_scalar, _curve)));
    final signature = signer.generateSignature(input) as ECSignature;
    return Uint8List.fromList([..._raw(signature.r), ..._raw(signature.s)]);
  }
}

class _ReadGrant {
  _ReadGrant(this.credential, this.expires, this.revision);
  final ProofCredential credential;
  final int expires;
  final int revision;
}

/// Issues and caches the independent `region.read` grants. The request to
/// the main origin carries no credential, and the grant it returns is bound
/// to one regional audience and to a key that exists only in memory.
class ReadGrants implements ProofAuthority {
  ReadGrants(
      {required this.platform,
      http.Client? client,
      int Function()? now,
      Random? random,
      ReadKey Function()? newKey})
      : _client = client ?? http.Client(),
        _now = now ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000),
        _random = random ?? Random.secure() {
    _newKey = newKey ?? () => _MemoryKey(_random);
  }

  final AuthPlatform platform;
  final http.Client _client;
  final int Function() _now;
  final Random _random;
  late final ReadKey Function() _newKey;
  final _held = <String, _ReadGrant>{};
  final _pending = <(String, int), Future<_ReadGrant>>{};
  final _wait = <String, ({int until, AuthStatus status})>{};

  @override
  Future<ProofCredential> credential(PreparedOperation operation) async {
    final region = operation.region;
    final audience = operation.audience;
    if (operation.purpose != AuthScope.regionRead ||
        region == null ||
        operation.revision != ServerConfig.revision.value ||
        audience != ServerConfig.regionUrl(region)) {
      throw invalidProof;
    }
    final wait = _wait[audience];
    final now = _now();
    if (wait != null && wait.until > now) {
      throw GrantFailure(wait.status,
          retryAfter: Duration(seconds: wait.until - now));
    }
    final held = _held[audience];
    if (held != null &&
        held.revision == ServerConfig.revision.value &&
        held.expires - 30 > _now()) {
      return held.credential;
    }
    _held.remove(audience);
    final selection = (audience, operation.revision);
    final grant = await (_pending[selection] ??=
        _issue(region, audience).whenComplete(() {
      _pending.remove(selection);
    }));
    return grant.credential;
  }

  Future<_ReadGrant> _issue(String region, String audience) async {
    final revision = ServerConfig.revision.value;
    final key = _newKey();
    final body = utf8.encode(jsonEncode({
      'protocol': appAuthProtocol,
      'purpose': 'read',
      'audience': audience,
      'environment': ServerConfig.environment.name,
      'platform': platform.name,
      'requested_scope': AuthScope.regionRead.wire,
      'region': region,
      'op_id': authBase64Url(List.generate(16, (_) => _random.nextInt(256))),
      'jwk': key.jwk.toJson(),
    }));
    final response = await sendGrantRequest(_client,
        Uri.parse('${ServerConfig.siteUrl}/app-auth/read'), body, 4096);
    if (revision != ServerConfig.revision.value) throw unavailable;
    final status = response.statusCode;
    if (status == 429 || status == 503) {
      final delay =
          verificationBackoff(status, response.headers['retry-after']);
      final failure = status == 429
          ? AuthStatus.rateLimited
          : AuthStatus.verificationUnavailable;
      _wait[audience] = (until: _now() + delay.inSeconds + 1, status: failure);
      throw GrantFailure(failure, retryAfter: delay);
    }
    final bytes = response.bodyBytes;
    if (status != 200 || bytes.isEmpty) {
      throw unavailable;
    }
    final json = authJsonObject(utf8.decode(bytes));
    final token = json['access_token'];
    final lifetime = json['expires_in'];
    if (json.length != 4 ||
        token is! String ||
        lifetime is! int ||
        lifetime < 1 ||
        lifetime > 300 ||
        json['scopes'] != AuthScope.regionRead.wire ||
        json['audience'] != audience) {
      throw unavailable;
    }
    authDecodeBase64Url(token, length: 32);
    final grant = _ReadGrant(
        ProofCredential(
            audience: audience,
            accessToken: token,
            jwk: key.jwk,
            sign: (input) async => key.sign(input)),
        _now() + lifetime,
        revision);
    _held[audience] = grant;
    return grant;
  }

  @override
  Future<void> expired(ProofCredential credential) async {
    if (identical(_held[credential.audience]?.credential, credential)) {
      _held.remove(credential.audience);
    }
  }

  @override
  Future<void> refuse(ProofCredential credential, AuthStatus status,
      Duration? retryAfter) async {
    if (retryAfter != null) {
      _wait[credential.audience] =
          (until: _now() + retryAfter.inSeconds + 1, status: status);
    } else {
      await expired(credential);
    }
  }
}
