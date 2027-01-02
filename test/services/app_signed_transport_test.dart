import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/app_auth/mapping_authorization.dart';
import 'package:mesh_mapper/services/debug_submit_service.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/signed_transport.dart';
import 'package:mesh_mapper/services/custom_api_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/dynamic_coverage.dart';
import 'package:pointycastle/export.dart';

import 'server_revision_fixture.dart';

/// A disposable P-256 key derived the way the shared protocol vectors are.
class _Key implements ReadKey {
  _Key(String name)
      : _scalar = BigInt.parse(
            sha256.convert(utf8.encode('mm-app-v1/test/key/$name')).toString(),
            radix: 16);

  static final _curve = ECDomainParameters('prime256v1');
  final BigInt _scalar;

  static Uint8List _raw(BigInt value) => Uint8List.fromList([
        for (var i = 31; i >= 0; i--)
          ((value >> (i * 8)) & BigInt.from(255)).toInt()
      ]);

  @override
  PublicJwk get jwk {
    final point = (_curve.G * _scalar)!;
    return PublicJwk.fromJson({
      'kty': 'EC',
      'crv': 'P-256',
      'x': authBase64Url(_raw(point.x!.toBigInteger()!)),
      'y': authBase64Url(_raw(point.y!.toBigInteger()!)),
    });
  }

  @override
  Uint8List sign(Uint8List input) {
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true,
          PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(_scalar, _curve)));
    final signature = signer.generateSignature(input) as ECSignature;
    return Uint8List.fromList([..._raw(signature.r), ..._raw(signature.s)]);
  }

  static bool valid(Map jwk, Uint8List bytes, String signature) {
    final point = _curve.curve.decodePoint(Uint8List.fromList([
      4,
      ...authDecodeBase64Url(jwk['x'] as String, length: 32),
      ...authDecodeBase64Url(jwk['y'] as String, length: 32)
    ]));
    final verifier = ECDSASigner(SHA256Digest())
      ..init(
          false, PublicKeyParameter<ECPublicKey>(ECPublicKey(point, _curve)));
    final raw = authDecodeBase64Url(signature, length: 64);
    BigInt integer(int at) => raw
        .sublist(at, at + 32)
        .fold<BigInt>(BigInt.zero, (n, b) => (n << 8) + BigInt.from(b));
    return verifier.verifySignature(
        bytes, ECSignature(integer(0), integer(32)));
  }
}

/// The write authority. It counts renewals and never serves a regional read.
class _Installation implements ProofAuthority {
  _Installation(this.audience, this.key);
  final String audience;
  final _Key key;
  int issued = 0;
  int refreshCount = 0;
  GrantFailure? grantFailure;
  bool _dropped = false;
  final refused = <(AuthStatus, Duration?)>[];
  final tokens = <String>[];

  @override
  Future<ProofCredential> credential(PreparedOperation operation) async {
    if (grantFailure case final failure?) throw failure;
    if (operation.purpose == AuthScope.regionRead) throw invalidProof;
    if (tokens.isEmpty || _dropped) {
      if (_dropped) refreshCount++;
      _dropped = false;
      tokens.add(authBase64Url(List.filled(32, ++issued)));
    }
    return ProofCredential(
        audience: audience,
        accessToken: tokens.last,
        jwk: key.jwk,
        sign: (input) async => key.sign(input));
  }

  @override
  Future<void> expired(ProofCredential credential) async {
    if (credential.accessToken == tokens.last) _dropped = true;
  }

  @override
  Future<void> refuse(ProofCredential credential, AuthStatus status,
      Duration? retryAfter) async {
    refused.add((status, retryAfter));
  }
}

class _Seen {
  _Seen(this.request, this.header, this.claims, this.signed);
  final http.Request request;
  final Map<String, Object?> header;
  final Map<String, Object?> claims;
  final bool signed;
  String get token => request.headers['authorization']!.substring(5);
  String get jti => claims['jti'] as String;
  String get op => claims['op_id'] as String;
}

/// A model of the server's request check. It accepts a request only when the
/// proof covers the exact bytes, query, target and token that arrived.
class _Peer {
  _Peer(this.clock);
  final int Function() clock;
  final seen = <_Seen>[];
  final _jti = <String>{};
  final receipts = <String, (String, http.Response)>{};

  static String canonical(Map<String, Object?> value) {
    final keys = value.keys.toList()..sort();
    return jsonEncode({for (final key in keys) key: value[key]});
  }

  /// The canonical manifest of a two part debug upload, or null when the
  /// body is not exactly that form.
  static String? manifest(http.Request request) {
    final type = request.headers['content-type'] ?? '';
    final match = RegExp(
            r"^multipart/form-data; boundary=([a-zA-Z0-9'()+_,./:=?-]{1,70})$")
        .firstMatch(type);
    if (match == null) return null;
    final marker = latin1.encode('--${match[1]}');
    final body = request.bodyBytes;
    int find(List<int> needle, int from) {
      outer:
      for (var i = from; i <= body.length - needle.length; i++) {
        for (var j = 0; j < needle.length; j++) {
          if (body[i + j] != needle[j]) continue outer;
        }
        return i;
      }
      return -1;
    }

    final parts = <String, Uint8List>{};
    var at = find(marker, 0);
    if (at != 0) return null;
    while (true) {
      final start = at + marker.length;
      if (body.length >= start + 2 &&
          body[start] == 0x2d &&
          body[start + 1] == 0x2d) {
        break;
      }
      if (body[start] != 13 || body[start + 1] != 10) return null;
      final headerEnd = find(const [13, 10, 13, 10], start);
      final next = find([13, 10, ...marker], headerEnd);
      if (headerEnd < 0 || next < 0) return null;
      final head = latin1.decode(body.sublist(start + 2, headerEnd));
      final name = RegExp(r'name="([a-z_]+)"').firstMatch(head)?[1];
      if (name == null || parts.containsKey(name)) return null;
      parts[name] = body.sublist(headerEnd + 4, next);
      at = next + 2;
    }
    if (parts.length != 2 ||
        !parts.containsKey('debug_file') ||
        !parts.containsKey('upload_token')) {
      return null;
    }
    final file = parts['debug_file']!;
    return canonical({
      'file_field': 'debug_file',
      'file_hash': authDigest(file),
      'file_size_bytes': file.length,
      'route': request.url.path,
      'session_id': request.url.query.substring('session_id='.length),
      'upload_token': ascii.decode(parts['upload_token']!),
    });
  }

  /// Null when the request is acceptable, otherwise the reason it is not.
  String? check(http.Request request, {required String origin}) {
    final headers = request.headers;
    if (request.followRedirects) return 'redirects';
    if (headers.keys.any((name) => const {
          'x-api-key',
          'cookie',
          'x-mm-app-token'
        }.contains(name.toLowerCase()))) {
      return 'credential';
    }
    final authorization = headers['authorization'] ?? '';
    final proof = headers['dpop'] ?? '';
    if (!authorization.startsWith('DPoP ')) return 'authorization';
    final parts = proof.split('.');
    if (parts.length != 3) return 'proof';
    final headerText = utf8.decode(authDecodeBase64Url(parts[0]));
    final claimText = utf8.decode(authDecodeBase64Url(parts[1]));
    final header = authJsonObject(headerText);
    final claims = authJsonObject(claimText);
    final jwk = (header['jwk'] as Map).cast<String, Object?>();
    if (headerText !=
            canonical({...header, 'jwk': jsonDecode(canonical(jwk))}) ||
        header.length != 3 ||
        header['alg'] != 'ES256' ||
        header['typ'] != 'dpop+jwt') {
      return 'header';
    }
    if (claimText != canonical(claims) ||
        claims.keys.toSet().difference(const {
          'htm',
          'htu',
          'iat',
          'jti',
          'ath',
          'body_hash',
          'query_hash',
          'op_id'
        }).isNotEmpty ||
        claims.length != 8) {
      return 'claims';
    }
    final signed = _Key.valid(jwk,
        Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}')), parts[2]);
    seen.add(_Seen(request, header, claims, signed));
    if (!signed) return 'signature';
    final multipart = manifest(request);
    final body = request.method == 'GET'
        ? authDigest(const [])
        : multipart == null
            ? authDigest(request.bodyBytes)
            : authDigest(utf8.encode(multipart));
    if (request.method != 'GET' &&
        multipart == null &&
        (headers['content-type'] != 'application/json' ||
            request.body.contains('"key"'))) {
      return 'content';
    }
    final at = claims['iat'];
    if (claims['htm'] != request.method ||
        claims['htu'] != '$origin${request.url.path}' ||
        request.url.origin != origin ||
        at is! int ||
        (at - clock()).abs() > 60 ||
        claims['ath'] != authDigest(ascii.encode(authorization.substring(5))) ||
        claims['body_hash'] != body ||
        claims['query_hash'] != authDigest(utf8.encode(request.url.query))) {
      return 'binding';
    }
    authDecodeBase64Url(claims['jti'] as String, length: 16);
    authDecodeBase64Url(claims['op_id'] as String, length: 16);
    if (!_jti.add(claims['jti'] as String)) return 'replay';
    return null;
  }

  /// The recorded result for a repeated operation, a conflict for changed
  /// content under the same identifier.
  http.Response once(http.Request request, http.Response Function() effect) {
    final op = seen.last.op;
    final digest = authDigest(request.bodyBytes);
    final prior = receipts[op];
    if (prior == null) {
      final result = effect();
      receipts[op] = (digest, result);
      return result;
    }
    if (prior.$1 != digest) return denial(409, 'operation_conflict');
    return prior.$2;
  }

  static http.Response denial(int status, String reason,
          {Map<String, String> headers = const {}}) =>
      http.Response(jsonEncode({'success': false, 'reason': reason}), status,
          headers: headers);
}

const _stale = 'Connection closed before full header was received';

void main() {
  final fixture =
      jsonDecode(File('test/fixtures/app_auth/v1.json').readAsStringSync())
          as Map<String, dynamic>;
  final batch = fixture['requests']['batch'] as Map<String, dynamic>;
  final upload = fixture['requests']['upload'] as Map<String, dynamic>;
  final errors = fixture['errors'] as Map<String, dynamic>;
  final android = _Key('android');
  late int clock;
  late String main;
  late _Installation installation;
  late _Peer peer;
  final ok = jsonEncode({'success': true});

  setUp(() {
    ServerConfig.useDev();
    clock = fixture['clock'] as int;
    main = ServerConfig.siteUrl;
    installation = _Installation(main, android);
    peer = _Peer(() => clock);
  });
  tearDown(ServerConfig.useLive);

  String operationId(int seed) => authBase64Url(List.filled(16, seed));

  test('regional read backoff preserves the outage status', () async {
    var requests = 0;
    final reads = ReadGrants(
        platform: AuthPlatform.android,
        newKey: () => android,
        now: () => clock,
        client: MockClient((request) async {
          requests++;
          return http.Response('', 503, headers: {'retry-after': '10'});
        }));
    final read = PreparedOperation.read(
        region: 'YOW', path: '/get_repeaters.php', operationId: operationId(1));
    for (var i = 0; i < 2; i++) {
      await expectLater(
          reads.credential(read),
          throwsA(isA<GrantFailure>().having(
              (e) => e.status, 'status', AuthStatus.verificationUnavailable)));
    }
    expect(requests, 1);
  });

  test(
      'regional grant from a previous server selection cannot stall a fresh read',
      () async {
    final old = Completer<http.Response>();
    final started = Completer<void>();
    var requests = 0;
    final reads = ReadGrants(
        platform: AuthPlatform.android,
        newKey: () => android,
        now: () => clock,
        client: MockClient((request) async {
          if (++requests == 1) {
            started.complete();
            return old.future;
          }
          return http.Response(
              jsonEncode({
                'access_token': authBase64Url(List.filled(32, 5)),
                'expires_in': 300,
                'scopes': 'region.read',
                'audience': ServerConfig.regionUrl('YOW'),
              }),
              200);
        }));
    PreparedOperation read() => PreparedOperation.read(
        region: 'YOW', path: '/get_repeaters.php', operationId: operationId(1));
    final stale = reads.credential(read());
    await started.future;
    invalidateServerRevision();
    ServerConfig.useDev();
    final fresh = reads.credential(read());
    final rejected = expectLater(stale, throwsA(isA<GrantFailure>()));
    old.complete(http.Response('', 503, headers: {'retry-after': '120'}));
    expect((await fresh).audience, ServerConfig.regionUrl('YOW'));
    await rejected;
    expect(await reads.credential(read()), same(await fresh));
    expect(requests, 2);
  });

  for (final read in [false, true]) {
    test('grant timeout aborts stalled ${read ? "read" : "enrollment"} I/O',
        () {
      fakeAsync((async) {
        var aborted = false;
        Object? failure;
        final client = MockClient.streaming((request, body) async {
          await body.drain<void>();
          final pending = Completer<http.StreamedResponse>();
          if (request case http.Abortable(:final abortTrigger?)) {
            abortTrigger.then((_) {
              aborted = true;
              pending.completeError(http.RequestAbortedException(request.url));
            });
          }
          return pending.future;
        });
        final exchange = read
            ? ReadGrants(
                    platform: AuthPlatform.ios,
                    client: client,
                    newKey: () => android)
                .credential(PreparedOperation.read(
                    region: 'YOW',
                    path: '/get_repeaters.php',
                    operationId: operationId(9)))
            : EnrollmentClient(ServerConfig.environment, client: client)
                .exchange(AuthPurpose.renew, '{}');
        unawaited(exchange.then<void>((_) => fail('unexpected grant'),
            onError: (Object error) {
          failure = error;
        }));
        async.elapse(const Duration(seconds: 15));
        expect(failure, isA<TimeoutException>());
        expect(aborted, isTrue);
      });
    });

    test('grant limit cancels oversize ${read ? "read" : "enrollment"} stream',
        () async {
      var drained = false;
      Stream<List<int>> chunks() async* {
        yield List.filled(read ? 4096 : 16384, 32);
        yield [32];
        drained = true;
        yield [32];
      }

      final client = MockClient.streaming((_, body) async {
        await body.drain<void>();
        return http.StreamedResponse(chunks(), 200);
      });
      final exchange = read
          ? ReadGrants(
                  platform: AuthPlatform.ios,
                  client: client,
                  newKey: () => android)
              .credential(PreparedOperation.read(
                  region: 'YOW',
                  path: '/get_repeaters.php',
                  operationId: operationId(9)))
          : EnrollmentClient(ServerConfig.environment, client: client)
              .exchange(AuthPurpose.renew, '{}');
      await expectLater(exchange, throwsA(unavailable));
      expect(drained, isFalse);
    });
  }

  PreparedOperation wardrive([int seed = 3]) => PreparedOperation.json(
          audience: main,
          path: '/wardrive-api.php/wardrive',
          purpose: AuthScope.mapping,
          operationId: operationId(seed),
          fields: {
            'session_id': 'ZZ-20261214-0001',
            'action': 'batch',
            'batch_id': operationId(seed),
            'data': [
              {'type': 'RX', 'lat': 0.0, 'lon': 0.0, 'timestamp': clock - 10}
            ],
          });

  SignedTransport transport(MockClientHandler serve, {ReadGrants? reads}) =>
      SignedTransport(
          installation: installation,
          regional: reads,
          client: MockClient(serve),
          now: () => clock,
          random: Random(7));

  group('Server fixture bytes', () {
    ProofCredential credential(Map<String, dynamic> request, String origin) =>
        ProofCredential(
            audience: origin,
            accessToken: request['token'] as String,
            jwk: android.jwk,
            sign: (input) async => android.sign(input));

    test('the deterministic key is the fixture key', () {
      expect(android.jwk.toJson(), fixture['contexts']['android']['jwk']);
    });

    test('a batch proof is byte identical', () async {
      final claims = batch['claims'] as Map<String, dynamic>;
      final origin = (claims['htu'] as String).substring(0,
          (claims['htu'] as String).length - (batch['path'] as String).length);
      final operation = PreparedOperation.text(
          audience: origin,
          path: batch['path'] as String,
          purpose: AuthScope.mapping,
          operationId: batch['op_id'] as String,
          body: batch['body'] as String);
      expect(operation.bodyHash, claims['body_hash']);
      expect(utf8.decode(operation.bodyBytes), batch['body']);
      final proof = await RequestProof.build(
          operation, credential(batch, origin),
          issuedAt: claims['iat'] as int, jti: batch['jti'] as String);
      expect(proof, batch['proof']);
      expect(
          proof.substring(0, proof.lastIndexOf('.')), batch['signing_input']);
      final changed = PreparedOperation.text(
          audience: origin,
          path: batch['path'] as String,
          purpose: AuthScope.mapping,
          operationId: batch['op_id'] as String,
          body: batch['changed_body'] as String);
      expect(changed.bodyHash, batch['changed_hash']);
    });

    test('a debug upload manifest and proof are byte identical', () async {
      final claims = upload['claims'] as Map<String, dynamic>;
      final origin = (claims['htu'] as String).substring(0,
          (claims['htu'] as String).length - (upload['path'] as String).length);
      final file = Uint8List.fromList(
          utf8.encode(upload['fields']['debug_file'] as String));
      final operation = PreparedOperation.upload(
          audience: origin,
          sessionId:
              (upload['raw_query'] as String).substring('session_id='.length),
          uploadToken: upload['fields']['upload_token'] as String,
          file: file,
          fileHash: sha256.convert(file).toString(),
          operationId: upload['op_id'] as String,
          random: Random(1));
      expect(operation.path, upload['path']);
      expect(operation.rawQuery, upload['raw_query']);
      expect(operation.bodyHash, claims['body_hash']);
      expect(authDigest(utf8.encode(upload['manifest'] as String)),
          operation.bodyHash);
      final proof = await RequestProof.build(
          operation, credential(upload, origin),
          issuedAt: claims['iat'] as int, jti: upload['jti'] as String);
      expect(proof, upload['proof']);
      // The independent parser reads the same manifest from the wire bytes.
      final wire = http.Request(
          'POST', Uri.parse('$origin${operation.path}?${operation.rawQuery}'))
        ..headers['content-type'] = operation.contentType!
        ..bodyBytes = operation.bodyBytes;
      expect(_Peer.manifest(wire), upload['manifest']);
    });

    test('the empty hash is the documented constant', () {
      expect(authDigest(const []), emptyBodyHash);
    });
  });

  test('stale_socket_retry', () async {
    var calls = 0;
    final sent = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      if (calls++ == 0) throw http.ClientException(_stale, request.url);
      return http.Response(ok, 200);
    });
    final response = await sent.send(wardrive());
    expect(response.statusCode, 200);
    expect(peer.seen, hasLength(2));
    final [first, second] = peer.seen;
    final sameBody =
        listEquals(first.request.bodyBytes, second.request.bodyBytes) &&
            first.claims['body_hash'] == second.claims['body_hash'];
    final sameOp = first.op == second.op && first.op == operationId(3);
    final differentJti = first.jti != second.jti;
    expect(sameBody && sameOp && differentJti, isTrue);
    expect(
        first.request.headers['dpop'], isNot(second.request.headers['dpop']));

    // The replay happens once. A second dead socket surfaces to the caller.
    calls = 0;
    peer.seen.clear();
    final dead = transport((request) async {
      peer.check(request, origin: main);
      throw http.ClientException(_stale, request.url);
    });
    await expectLater(dead.send(wardrive(4)), throwsA(isA<GrantFailure>()));
    expect(peer.seen, hasLength(2));

    // Any other transport failure is never replayed.
    peer.seen.clear();
    final aborted = transport((request) async {
      peer.check(request, origin: main);
      throw http.ClientException('Software caused connection abort');
    });
    await expectLater(aborted.send(wardrive(5)), throwsA(isA<GrantFailure>()));
    expect(peer.seen, hasLength(1));
  });

  test('grant_401', () async {
    final expiredReply = errors['grant_expired'] as Map<String, dynamic>;
    http.Response expired() => http.Response(
        jsonEncode(expiredReply['body']), expiredReply['status'] as int);
    final sent = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      return expired();
    });
    final response = await sent.send(wardrive());
    expect(response.statusCode, 401);
    expect(installation.refreshCount == 1, isTrue);
    expect(peer.seen, hasLength(2));
    expect(peer.seen.first.token, isNot(peer.seen.last.token));
    expect(peer.seen.first.jti, isNot(peer.seen.last.jti));
    expect(peer.seen.first.op, peer.seen.last.op);
    expect(
        listEquals(peer.seen.first.request.bodyBytes,
            peer.seen.last.request.bodyBytes),
        isTrue);

    // One renewal is enough when the new grant is accepted.
    installation = _Installation(main, android);
    peer = _Peer(() => clock);
    final renewed = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      return peer.seen.length == 1 ? expired() : http.Response(ok, 200);
    });
    expect((await renewed.send(wardrive(6))).statusCode, 200);
    expect(installation.refreshCount, 1);
  });

  test('regional_read', () async {
    final region = ServerConfig.regionUrl('YOW');
    final ephemeral = <_Key>[];
    final grants = <Map<String, dynamic>>[];
    final requests = <http.Request>[];
    var readTokens = 0;
    var expireFirst = true;
    Future<http.Response> serve(http.Request request) async {
      requests.add(request);
      if (request.url.toString() == '$main/app-auth/read') {
        expect(request.followRedirects, isFalse);
        expect(request.headers.keys.map((name) => name.toLowerCase()),
            isNot(contains('authorization')));
        final input = jsonDecode(request.body) as Map<String, dynamic>;
        grants.add(input);
        return http.Response(
            jsonEncode({
              'access_token':
                  authBase64Url(List.filled(32, 100 + ++readTokens)),
              'expires_in': 300,
              'scopes': 'region.read',
              'audience': input['audience'],
            }),
            200);
      }
      expect(peer.check(request, origin: region), isNull);
      if (expireFirst && request.method == 'GET') {
        expireFirst = false;
        return _Peer.denial(401, 'grant_expired');
      }
      return http.Response(jsonEncode({'success': true, 'rows': []}), 200);
    }

    final reads = ReadGrants(
        platform: AuthPlatform.android,
        client: MockClient(serve),
        now: () => clock,
        random: Random(9),
        newKey: () {
          ephemeral.add(_Key('read-${ephemeral.length}'));
          return ephemeral.last;
        });
    final sent = transport(serve, reads: reads);
    final coverage = await sent.send(PreparedOperation.read(
        region: 'YOW',
        path: '/app_coverage.php',
        operationId: operationId(8),
        fields: {'request': 'map_data', 'lat': 0.0, 'lon': 0.0}));
    expect(coverage.statusCode, 200);
    final list = await sent.send(PreparedOperation.read(
        region: 'yow',
        path: '/get_repeaters.php',
        rawQuery: 'f_freq=910.525&f_bw=62.5&f_sf=7',
        operationId: operationId(9)));
    expect(list.statusCode, 200);

    // One grant per audience is reused until it is refused, then renewed once.
    expect(grants, hasLength(2));
    for (final input in grants) {
      expect(input.keys.toSet(), {
        'protocol',
        'purpose',
        'audience',
        'environment',
        'platform',
        'requested_scope',
        'region',
        'op_id',
        'jwk'
      });
      expect(input['protocol'], appAuthProtocol);
      expect(input['purpose'], 'read');
      expect(input['audience'], region);
      expect(input['environment'], ServerConfig.environment.name);
      expect(input['platform'], 'android');
      expect(input['requested_scope'], 'region.read');
      expect(input['region'], 'YOW');
      expect(input['jwk'], isNot(android.jwk.toJson()));
    }
    expect(grants.first['jwk'], ephemeral.first.jwk.toJson());
    expect(grants.last['jwk'], isNot(grants.first['jwk']));
    final regional =
        peer.seen.where((entry) => entry.request.url.origin == region).toList();
    expect(regional, hasLength(3));
    expect(
        regional.map((entry) => entry.request.method), ['POST', 'GET', 'GET']);
    expect(regional.last.claims['query_hash'],
        authDigest(utf8.encode('f_freq=910.525&f_bw=62.5&f_sf=7')));
    expect(regional.last.claims['body_hash'], emptyBodyHash);
    expect(regional.first.request.body, isNot(contains('"key"')));

    final write = installation.tokens;
    final writeGrantPresent = installation.issued > 0 ||
        requests.any((request) =>
            request.headers.values.any(write.contains) ||
            write.any(request.body.contains) ||
            request.headers.values
                .any((value) => value.contains(android.jwk.x)));
    expect(writeGrantPresent == false, isTrue);

    // A grant for another audience, or a write route, is never used here.
    await expectLater(
        sent.send(PreparedOperation.read(
            region: 'YOW',
            path: '/wardrive-api.php/wardrive',
            operationId: operationId(10),
            fields: {'request': 'map_data'})),
        throwsA(anything));
    expect(requests.where((request) => request.url.path.contains('wardrive')),
        isEmpty);
  });

  test('multipart_modified_after_signing', () async {
    final file = Uint8List.fromList(utf8.encode('line one\r\nline two\n'));
    final declared = sha256.convert(file).toString();
    const session = '3521ea3e1a6e72e1e42d1df2-1797206400';
    final token = 'ab' * 32;
    var tamper = false;
    final results = <String?>[];
    final sent = transport((request) async {
      var arrived = request;
      if (tamper) {
        final bytes = Uint8List.fromList(request.bodyBytes);
        final at = utf8.decode(bytes, allowMalformed: true).indexOf('line two');
        bytes[at] = 0x4c;
        arrived = http.Request(request.method, request.url)
          ..followRedirects = false
          ..headers.addAll(request.headers)
          ..bodyBytes = bytes;
      }
      final refusal = peer.check(arrived, origin: main);
      results.add(refusal);
      return refusal == null
          ? http.Response(ok, 200)
          : _Peer.denial(403, 'proof_invalid');
    });
    PreparedOperation prepared(Uint8List bytes) => PreparedOperation.upload(
        audience: main,
        sessionId: session,
        uploadToken: token,
        file: bytes,
        fileHash: declared,
        operationId: operationId(11));

    // Untouched bytes are accepted and carry no shared key.
    final source = Uint8List.fromList(file);
    final operation = prepared(source);
    expect((await sent.send(operation)).statusCode, 200);
    expect(results, [null]);
    expect(peer.seen.single.request.url.query, 'session_id=$session');
    expect(
        utf8.decode(peer.seen.single.request.bodyBytes, allowMalformed: true),
        isNot(contains('name="key"')));

    // The frozen copy ignores a later change to the caller's buffer.
    source[0] = 0x58;
    expect(() => operation.bodyBytes[0] = 0, throwsUnsupportedError);
    expect((await sent.send(operation)).statusCode, 200);

    // A file that no longer matches its declared digest is never sent.
    final before = peer.seen.length;
    var accepted = true;
    try {
      await sent.send(prepared(source));
    } catch (_) {
      accepted = false;
    }
    expect(accepted == false, isTrue);
    expect(peer.seen, hasLength(before));

    // Bytes changed between signing and arrival are refused by the peer.
    tamper = true;
    accepted = (await sent.send(prepared(file))).statusCode == 200;
    expect(accepted == false, isTrue);
    expect(results.last, 'binding');
  });

  test('custom_forward_or_log', () async {
    final lines = <String>[];
    final previous = debugPrint;
    debugPrint =
        (String? message, {int? wrapWidth}) => lines.add(message ?? '');
    addTearDown(() => debugPrint = previous);
    ServerConfig.useLive();
    final live = ServerConfig.siteUrl;
    installation = _Installation(live, android);
    final sent = transport((request) async {
      expect(peer.check(request, origin: live), isNull);
      return _Peer.denial(403, 'proof_invalid');
    });
    final operation = PreparedOperation.json(
        audience: live,
        path: '/wardrive-api.php/wardrive',
        purpose: AuthScope.mapping,
        operationId: operationId(12),
        fields: {
          'session_id': 'ZZ-20261214-0001',
          'action': 'batch',
          'batch_id': operationId(12),
          'data': const []
        });
    final refusal = await sent.send(operation);
    expect(refusal.statusCode, 403);
    final secrets = [
      installation.tokens.single,
      peer.seen.single.request.headers['dpop']!,
      peer.seen.single.jti,
      operationId(12),
      'ZZ-20261214-0001',
    ];
    expect('$operation $refusal', isNot(anyOf(secrets.map(contains).toList())));

    final forwarded = Completer<List<dynamic>>();
    final custom = CustomApiService(
        prefsGetter: () => const UserPreferences(
            customApiEnabled: true,
            customApiUrl: 'https://collector.example.invalid/in',
            customApiKey: 'own-forwarding-key'),
        client: MockClient((request) async {
          expect(request.headers.keys.map((name) => name.toLowerCase()),
              isNot(anyOf(contains('authorization'), contains('dpop'))));
          forwarded.complete(jsonDecode(request.body)['data'] as List);
          return http.Response('{}', 200);
        }));
    custom.forwardPings([
      {
        'type': 'RX',
        'lat': 0.0,
        'lon': 0.0,
        'timestamp': clock,
        'key': 'shared',
        'session_id': 'ZZ-20261214-0001',
        'batch_id': operationId(12),
        'op_id': operationId(12),
        'access_token': installation.tokens.single,
        'grant': {'access_token': installation.tokens.single},
        'proof': peer.seen.single.request.headers['dpop'],
        'signature': 'sig',
        'transfer_id': 'transfer-1',
        'key_alias': 'net.meshmapper.app.installation.v1.live.request.x',
        'upload_token': 'ab' * 32,
        'recording_id': operationId(13),
        'manifest_hash': 'hash',
        'install_id': operationId(14),
        'refill': {'op_id': operationId(15), 'previous': 0},
        'receipt': 'r',
        'scope_token': 'scope',
      }
    ]);
    await Future<void>.delayed(Duration.zero);
    final rows = ServerConfig.isAlpha
        ? const []
        : await forwarded.future.timeout(const Duration(seconds: 5));
    if (ServerConfig.isAlpha) {
      expect(ServerConfig.isDev, isTrue);
      expect(forwarded.isCompleted, isFalse);
    } else {
      expect(rows.single,
          {'type': 'RX', 'lat': 0.0, 'lon': 0.0, 'timestamp': clock});
    }
    final text = [jsonEncode(rows), ...lines].join('\n');
    final privateFields = [
      for (final row in rows)
        for (final name in CustomApiService.privateFields)
          if ((row as Map).containsKey(name)) name,
      for (final secret in [...secrets, 'own-forwarding-key', 'transfer-1'])
        if (text.contains(secret)) secret,
    ];
    expect(privateFields, []);

    // Dev never forwards. A locked Live build ignores the switch.
    ServerConfig.useDev();
    var devRequests = 0;
    CustomApiService(
        prefsGetter: () => const UserPreferences(
            customApiEnabled: true,
            customApiUrl: 'https://collector.example.invalid/in',
            customApiKey: 'own-forwarding-key'),
        client: MockClient((request) async {
          devRequests++;
          return http.Response('{}', 200);
        })).forwardPings([
      {'type': 'RX', 'lat': 0.0, 'lon': 0.0}
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(devRequests, ServerConfig.isDev ? 0 : 1);
  });

  test('a redirect is refused and never followed', () async {
    var calls = 0;
    final sent = transport((request) async {
      calls++;
      expect(request.followRedirects, isFalse);
      return http.Response('', 307,
          headers: {'location': 'https://elsewhere.example.invalid/x'});
    });
    await expectLater(sent.send(wardrive()), throwsA(isA<GrantFailure>()));
    expect(calls, 1);
  });

  test('only approved endpoints on the pinned server are signed', () async {
    var calls = 0;
    final sent = transport((request) async {
      calls++;
      return http.Response(ok, 200);
    });
    PreparedOperation at(String audience, String path, AuthScope purpose) =>
        PreparedOperation.json(
            audience: audience,
            path: path,
            purpose: purpose,
            operationId: operationId(16),
            fields: const {'action': 'list'});
    for (final build in [
      () => at('https://collector.example.invalid',
          '/wardrive-api.php/wardrive', AuthScope.mapping),
      () => at(main, '/wardrive-api.php/status', AuthScope.mapping),
      () => at(main, '/wardrive-api.php/border', AuthScope.mapping),
      () => at(main, '/wardrive-api.php/repeater', AuthScope.mapping),
      () => at(main, '/debug/submitdebug.php/support-ticket', AuthScope.mapping),
      if (ServerConfig.isAlpha)
        () => at(main, '/debug/submitdebug.php/support-ticket', AuthScope.debugUpload),
      () => at('https://yow.dev.meshmapper.net', '/app_coverage.php',
          AuthScope.mapping),
      () => at('http://dev.meshmapper.net', '/wardrive-api.php/wardrive',
          AuthScope.mapping),
      () => PreparedOperation.json(
          audience: main,
          path: '/wardrive-api.php/wardrive',
          purpose: AuthScope.mapping,
          operationId: operationId(16),
          fields: const {'key': '', 'action': 'batch'}),
      () => PreparedOperation.json(
          audience: main,
          path: '/wardrive-api.php/wardrive',
          purpose: AuthScope.mapping,
          operationId: 'short',
          fields: const {'action': 'batch'}),
    ]) {
      var refused = false;
      try {
        await sent.send(build());
      } catch (_) {
        refused = true;
      }
      expect(refused, isTrue);
    }
    // A server switch after preparation invalidates the operation.
    final stale = wardrive();
    invalidateServerRevision();
    await expectLater(sent.send(stale), throwsA(isA<GrantFailure>()));
    expect(calls, 0);
  });

  test('backoff, conflict and denial replies keep the work with the caller',
      () async {
    final replies = <http.Response>[
      _Peer.denial(429, 'rate_limited', headers: {'retry-after': '120'}),
      http.Response('', 503, headers: {'retry-after': '7'}),
      _Peer.denial(409, 'operation_conflict'),
      _Peer.denial(403, 'install_revoked'),
    ];
    final sent = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      return replies[peer.seen.length - 1];
    });
    final limited = await sent.send(wardrive(20));
    expect(limited.statusCode, 429);
    expect(limited.retryAfter!.inSeconds, 120);
    final down = await sent.send(wardrive(21));
    expect(down.statusCode, 503);
    expect(down.retryAfter!.inSeconds, 7);
    final conflict = await sent.send(wardrive(22));
    expect(conflict.statusCode, 409);
    final revoked = await sent.send(wardrive(23));
    expect(revoked.statusCode, 403);
    // One request each. Nothing is retried, renewed or sent with a key.
    expect(peer.seen, hasLength(4));
    expect(installation.refreshCount, 0);
    expect(installation.refused.map((entry) => entry.$1), [
      AuthStatus.rateLimited,
      AuthStatus.verificationUnavailable,
      AuthStatus.installRevoked,
    ]);
    expect(installation.refused.first.$2!.inSeconds, 120);
  });

  test('a refusal on a report, device or repeater route stays with its request',
      () async {
    const routes = [
      (ServerConfig.isAlpha
          ? '/debug/submitdebug.php/request-upload'
          : '/debug/submitdebug.php/support-ticket', AuthScope.debugUpload),
      ('/wardrive-api.php/devices', AuthScope.deviceReport),
      ('/wardrive-api.php/repeater', AuthScope.repeaterMine),
    ];
    var seed = 40;
    PreparedOperation action((String, AuthScope) route) =>
        PreparedOperation.json(
            audience: main,
            path: route.$1,
            purpose: route.$2,
            operationId: operationId(seed++),
            fields: const {'action': 'fixture'});
    late http.Response next;
    final sent = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      return next;
    });
    for (final route in routes) {
      // A content refusal, a rate limit and an outage say nothing about the
      // installation. The shared write grant never hears of them.
      next = _Peer.denial(403, 'proof_invalid');
      expect((await sent.send(action(route))).status, AuthStatus.proofInvalid);
      next = _Peer.denial(429, 'rate_limited', headers: {'retry-after': '120'});
      expect((await sent.send(action(route))).retryAfter!.inSeconds, 120);
      next = http.Response('', 503, headers: {'retry-after': '7'});
      expect((await sent.send(action(route))).statusCode, 503);
    }
    expect(installation.refused, isEmpty);
    // A verdict on the installation itself still reaches its owner.
    next = _Peer.denial(403, 'install_revoked');
    for (final route in routes) {
      expect((await sent.send(action(route))).statusCode, 403);
    }
    expect(installation.refused.map((entry) => entry.$1),
        List.filled(3, AuthStatus.installRevoked));
    // The same content refusal on a coverage batch is the grant's business.
    next = _Peer.denial(403, 'proof_invalid');
    await sent.send(wardrive(60));
    expect(installation.refused.last.$1, AuthStatus.proofInvalid);
  });

  test('a recorded result answers the exact replay, changed bytes conflict',
      () async {
    var effects = 0;
    var lose = true;
    final sent = transport((request) async {
      expect(peer.check(request, origin: main), isNull);
      final reply = peer.once(request, () {
        effects++;
        return http.Response(ok, 200);
      });
      if (lose) {
        lose = false;
        throw http.ClientException('Connection reset by peer');
      }
      return reply;
    });
    final operation = wardrive(30);
    await expectLater(sent.send(operation), throwsA(isA<GrantFailure>()));
    expect((await sent.send(operation)).statusCode, 200);
    expect(effects, 1);
    final changed = PreparedOperation.json(
        audience: main,
        path: '/wardrive-api.php/wardrive',
        purpose: AuthScope.mapping,
        operationId: operationId(30),
        fields: const {'session_id': 'ZZ-20261214-0001', 'action': 'batch'});
    expect((await sent.send(changed)).statusCode, 409);
    expect(effects, 1);
  });

  test('a signature that does not verify under the stored key is never sent',
      () async {
    var calls = 0;
    final other = _Key('rotation');
    final sent = SignedTransport(
        installation: _Wrong(main, android, other),
        client: MockClient((request) async {
          calls++;
          return http.Response(ok, 200);
        }),
        now: () => clock,
        random: Random(3));
    await expectLater(sent.send(wardrive()), throwsA(isA<GrantFailure>()));
    expect(calls, 0);
  });

  test('the default read key signs in memory and is not the installation key',
      () async {
    final region = ServerConfig.regionUrl('YOW');
    Map<String, dynamic>? granted;
    Future<http.Response> serve(http.Request request) async {
      if (request.url.toString() == '$main/app-auth/read') {
        granted = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
            jsonEncode({
              'access_token': authBase64Url(List.filled(32, 77)),
              'expires_in': 300,
              'scopes': 'region.read',
              'audience': region,
            }),
            200);
      }
      expect(peer.check(request, origin: region), isNull);
      return http.Response('[]', 200);
    }

    final sent = transport(serve,
        reads: ReadGrants(
            platform: AuthPlatform.ios,
            client: MockClient(serve),
            now: () => clock,
            random: Random(21)));
    final reply = await sent.send(PreparedOperation.read(
        region: 'YOW',
        path: '/get_repeaters.php',
        operationId: operationId(31)));
    expect(reply.statusCode, 200);
    // The peer verified the proof under the key the grant was issued to.
    expect(peer.seen.single.signed, isTrue);
    expect(peer.seen.single.header['jwk'], granted!['jwk']);
    expect(granted!['jwk'], isNot(android.jwk.toJson()));
    expect(granted!['platform'], 'ios');
    expect(installation.issued, 0);
  });

  test('repeater lists and coverage use a read grant and no key', () async {
    final region = ServerConfig.regionUrl('YOW');
    final requests = <http.Request>[];
    final coverage = jsonDecode(
        File('test/fixtures/dynamic_coverage.json').readAsStringSync());
    Future<http.Response> serve(http.Request request) async {
      requests.add(request);
      if (request.url.toString() == '$main/app-auth/read') {
        return http.Response(
            jsonEncode({
              'access_token': authBase64Url(List.filled(32, 78)),
              'expires_in': 300,
              'scopes': 'region.read',
              'audience': region,
            }),
            200);
      }
      expect(peer.check(request, origin: region), isNull);
      if (request.method == 'POST') {
        final fields = jsonDecode(request.body);
        final operation = fields['request'] as String;
        if (operation.startsWith('dynamic_')) {
          expect(fields['f_freq'], '910.525');
          expect(fields['f_bw'], '62.5');
          expect(fields['f_sf'], '7');
          return http.Response(
              jsonEncode(coverage[operation.substring(8)]), 200);
        }
      }
      return http.Response('[]', 200);
    }

    final sent = transport(serve,
        reads: ReadGrants(
            platform: AuthPlatform.android,
            client: MockClient(serve),
            now: () => clock,
            random: Random(22),
            newKey: () => _Key('read-list')));
    final api = ApiService(
        installation: MappingAuthorization(() => null, transport: sent),
        client: MockClient((request) async => fail('a keyed request')));
    addTearDown(api.dispose);
    expect(await api.fetchRepeaters('YOW'), isEmpty);
    expect(await api.fetchRepeaterCoverage(zone: 'YOW', prefix: 'ab'), isEmpty);
    expect(
        await api.fetchMapData(zone: 'YOW', lat: 0, lon: 0, radiusMeters: 50),
        isEmpty);
    expect(requests.map((request) => '${request.method} ${request.url.path}'), [
      'POST /app-auth/read',
      'GET /get_repeaters.php',
      'POST /app_coverage.php',
      'POST /app_coverage.php'
    ]);
    api.radioFilterGetter = () =>
        {'f_freq': '910.525', 'f_bw': '62.5', 'f_sf': '7'};
    for (final operation in ['status', 'square', 'repeater']) {
      final result = await api.readDynamicCoverage('YOW', {
        'request': 'dynamic_$operation',
        if (operation == 'square') ...{'i': 50000, 'j': -59021, 'gsize': 100},
        if (operation == 'repeater')
          'hex_id': coverage['square']['square']['responders'][0]['id'],
      });
      expect(result, ServerConfig.dynamicCoverage ? coverage[operation] : null);
    }
    expect(requests.length, ServerConfig.dynamicCoverage ? 7 : 4);
    // No overlay capability, even on Alpha. Keep both reads unchanged.
    for (final request in requests.skip(2).take(2)) {
      expect(jsonDecode(request.body), isNot(contains('dc')));
    }
    for (final (host, flag) in [
      ('YYZ', true),
      ('yow', null),
      ('yow', false),
      ('yow', '1'),
      ('yow', true),
    ]) {
      api.overlayGraph = coverageGraph(host, {
        'enabled': true,
        'revision': 'v2',
        if (flag != null) 'no_location_pings': flag,
      });
      await api.fetchMapData(
          zone: 'YOW', lat: 0, lon: 0, radiusMeters: 50, recentDays: 30);
      await api.fetchRepeaterCoverage(zone: 'YOW', prefix: 'ab', recentDays: 30);
      final enabled = ServerConfig.dynamicCoverage && host == 'yow' && flag == true;
      for (final request in requests.skip(requests.length - 2)) {
        final body = jsonDecode(request.body);
        expect(body['dc'], enabled ? '1' : null);
        expect(body['f_days'], enabled ? 30 : null);
        expect(body['f_freq'], '910.525');
      }
    }
    for (final request in requests) {
      expect(request.body, isNot(contains('"key"')));
      expect(request.headers.keys.map((name) => name.toLowerCase()),
          isNot(contains('x-api-key')));
    }
    expect(jsonDecode(requests[2].body)['request'], 'repeater_coverage');
    // No write grant was asked for, issued or presented.
    expect(installation.issued, 0);
  });

  group('debug report', () {
    const session = '3521ea3e1a6e72e1e42d1df2-1797206400';
    final token = 'cd' * 32;
    late Directory dir;
    late File log;
    late List<String> calls;
    late List<http.Request> wire;
    void Function(String route)? during;
    http.Response? Function(String route)? intercept;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('signed-debug-');
      log = File('${dir.path}/${ServerConfig.environment.name}-meshmapper-debug-1700000000.txt');
      await log.writeAsString('line one\nline two\n');
      calls = [];
      wire = [];
      during = null;
      intercept = null;
    });
    tearDown(() => dir.delete(recursive: true));

    DebugSubmitService service() => DebugSubmitService(
        retryDelayUnit: const Duration(milliseconds: 1),
        client: MockClient((request) async => fail('a keyed request')),
        transport: transport((request) async {
          final path = request.url.path;
          final route = path.contains('/upload/')
              ? 'upload'
              : path.substring(path.lastIndexOf('/') + 1);
          calls.add(route);
          wire.add(request);
          final refusal = peer.check(request, origin: main);
          if (refusal != null) return _Peer.denial(403, 'proof_invalid');
          during?.call(route);
          final forced = intercept?.call(route);
          if (forced != null) return forced;
          return http.Response(
              jsonEncode(switch (route) {
                'request-upload' => {
                    'upload_url':
                        '$main/debug/submitdebug.php/upload/?session_id=$session',
                    'session_id': session,
                    'expires_at': 0,
                    'upload_token': token,
                  },
                'support-ticket' => {
                    'success': true,
                    'ticket_number': 7,
                  },
                _ => {'success': true, 'hash_match': true},
              }),
              200);
        }));

    Future<bool> upload(DebugSubmitService debug) => debug.uploadDebugFileOnly(
        file: log,
        deviceId: 'dev',
        publicKey: 'AB' * 32,
        appVersion: '1.4.3',
        devicePlatform: 'ios',
        userNotes: 'notes');

    test('available debug actions are signed, carry no key and keep the token',
        () async {
      final result = await service().submitBugReport(
          title: 'Crash',
          body: 'It crashed',
          platform: 'app',
          ticketType: 'bug',
          deviceId: 'dev',
          publicKey: 'AB' * 32,
          appVersion: '1.4.3',
          devicePlatform: 'ios',
          debugFiles: [log]);
      if (ServerConfig.isAlpha) {
        expect(result.success, isFalse);
        expect(result.errorMessage, 'Use Discord for Alpha feedback.');
        expect(calls, isEmpty);
        expect(installation.issued, 0);
        expect(await upload(service()), isTrue);
      } else {
        expect(result.success, isTrue);
        expect(result.uploadedFileCount, 1);
      }
      expect(calls, [
        if (!ServerConfig.isAlpha) 'support-ticket',
        'request-upload', 'upload', 'upload-complete',
      ]);
      // The peer accepted every proof, and refuses a body with a key.
      expect(peer.seen.map((entry) => entry.signed), everyElement(isTrue));
      expect(peer.seen.map((entry) => entry.op).toSet().length, calls.length);
      final sent = utf8.decode(wire[wire.length - 2].bodyBytes, allowMalformed: true);
      expect(sent, contains('line one\nline two\n'));
      expect(sent, contains(token));
      expect(sent, isNot(contains('name="key"')));
      expect(wire[wire.length - 2].url.query, 'session_id=$session');
      final complete = jsonDecode(wire.last.body) as Map;
      if (!ServerConfig.isAlpha) {
        expect(jsonDecode(wire[1].body)['support_submission'],
            jsonDecode(wire.first.body)['submission']);
        expect(complete.containsKey('user_notes'), isFalse);
      } else {
        expect(complete['user_notes'], 'notes');
      }
      expect(complete['upload_token'], token);
      expect(complete['session_id'], session);
      for (final request in wire) {
        expect(request.url.toString(), isNot(contains(token)));
      }
      expect(installation.issued, 1);
    });

    if (!ServerConfig.isAlpha) {
      test('split log retries only the missing part of the same ticket', () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        const provider = MethodChannel('plugins.flutter.io/path_provider');
        final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(provider, (_) async => dir.path);
        addTearDown(() => messenger.setMockMethodCallHandler(provider, null));
        await log.writeAsString(('${'x' * 99}\n') * 60000);
        var requests = 0;
        intercept = (route) {
          if (route != 'request-upload') return null;
          if (++requests == 2) return http.Response('', 503);
          if (requests == 3) return http.Response('{"success":true,"already_uploaded":true}', 200);
          return null;
        };
        final result = await service().submitBugReport(
            title: 'Issue', body: 'A long report with a split log',
            platform: 'map', ticketType: 'bug', deviceId: 'dev', publicKey: 'AB' * 32,
            appVersion: '1.6', devicePlatform: 'ios', debugFiles: [log]);
        expect(result.failedFileCount, 1);
        final retry = await result.retry!();
        expect(retry.uploadedFileCount, 1);
        expect(retry.failedFileCount, 0);
        expect(calls.where((r) => r == 'support-ticket'), hasLength(1));
        expect(calls.where((r) => r == 'upload'), hasLength(2));
        expect(requests, 4);
        for (var i = 0; i < calls.length; i++) {
          if (calls[i] == 'request-upload') {
            expect(jsonDecode(wire[i].body)['support_submission'],
                jsonDecode(wire.first.body)['submission']);
          }
          if (calls[i] == 'upload-complete') {
            expect(jsonDecode(wire[i].body).containsKey('user_notes'), isFalse);
          }
        }
      });

      test('a Question isolates account proof, email and title from attachments',() async {
        final response=await service().submitBugReport(title:'hidden title',body:'Why?',
          platform:'mymeshmapper',ticketType:'question',deviceId:'dev',publicKey:'AB'*32,
          appVersion:'1.6',devicePlatform:'ios',accountEmail:true,attachAccount:false,
          accountId:12,accountProof:(id)=>id==12?'private-proof':null,email:'omitted@example.org',
          companion:'Guest radio',debugFiles:[log]);
        expect(response.success,isTrue);
        expect(response.issueNumber,7);
        final payload=jsonDecode(wire.first.body) as Map;
        expect(payload['submission'],matches(r'^[0-9a-f]{32}$'));
        expect(payload['title'],isNull);
        expect(payload['email'],isNull);
        expect(payload['account_email'],isTrue);
        expect(payload['attach_account'],isFalse);
        expect(payload['portal_token'],'private-proof');
        expect(payload['related'],'MyMeshMapper');
        expect(payload['category'],'Question');
        expect(payload['platform'],'iOS');
        expect(payload['body'],'Why?');
        expect(payload['companion'],'Guest radio');
        expect(jsonDecode(wire[1].body)['support_submission'],payload['submission']);
        for(final r in wire.skip(1)){
          expect(utf8.decode(r.bodyBytes,allowMalformed:true),isNot(contains('private-proof')));
          expect(r.url.toString(),isNot(contains('private-proof')));
        }
      });

      test('Feature drops logs and never sends an unrequested account',() async {
        final result=await service().submitBugReport(title:'Suggestion',body:'More map detail',
          platform:'other',ticketType:'feature',deviceId:'dev',publicKey:'AB'*32,
          appVersion:'1.6',devicePlatform:'android',accountId:2,accountProof:(_)=>fail('no proof'),
          email:'reply@example.org',debugFiles:[log]);
        expect(result.success,isTrue);
        expect(calls,['support-ticket']);
        final payload=jsonDecode(wire.single.body);
        expect(payload['category'],'Feature');
        expect(payload['portal_token'],isNull);
        expect(payload['account_id'],isNull);
        expect(payload['email'],'reply@example.org');
      });

      for(final mode in ['success','changed','missing','duplicate','denied']) {
        test('retry failed logs only, $mode',()async{
          final second=File('${dir.path}/${ServerConfig.environment.name}-meshmapper-debug-1700000001.txt');
          await second.writeAsString('file 2');
          var requests=0;
          intercept=(route) {
            if(route!='request-upload')return null;
            if(++requests==1)return null;
            if(mode=='denied')return _Peer.denial(403,'install_revoked');
            if(requests==2)return http.Response('',503);
            if(mode=='duplicate')return http.Response('{"success":true,"already_uploaded":true}',200);
            return null;
          };
          final result=await service().submitBugReport(title:'Issue',body:'Description',
            platform:'map',ticketType:'bug',deviceId:'dev',publicKey:'AB'*32,
            appVersion:'1.6',devicePlatform:'ios',debugFiles:[log,second]);
          expect(result.success,isTrue);
          expect(result.uploadedFileCount,1);
          expect(result.failedFileCount,1);
          if(mode=='denied') {
            expect(result.retry,isNull);
            return;
          }
          if(mode=='changed')await second.writeAsString('changed');
          if(mode=='missing')await second.delete();
          final next=await result.retry!();
          final skipped=mode=='changed'||mode=='missing';
          expect(next.uploadedFileCount,skipped?1:2);
          expect(next.failedFileCount,skipped?1:0);
          expect(next.retry,isNull);
          expect(requests,skipped?2:3);
          expect(calls.where((r)=>r=='support-ticket'),hasLength(1));
          expect(calls.where((r)=>r=='upload'),hasLength(mode=='success'?2:1));
        });
      }
    }

    test('a failed access check directs feedback to Installation Status',
        () async {
      for (final status in [
        AuthStatus.verificationUnavailable,
        AuthStatus.verificationUnsupported,
        AuthStatus.installRevoked,
      ]) {
        installation.grantFailure = GrantFailure(status);
        final result = await service().submitBugReport(
            title: 'Feedback',
            body: 'Test',
            platform: 'app',
            ticketType: 'bug',
            deviceId: 'dev',
            publicKey: 'AB' * 32,
            appVersion: '1.5.0',
            devicePlatform: 'android');
        expect(result.success, isFalse);
        if (ServerConfig.isAlpha) {
          expect(result.errorMessage, 'Use Discord for Alpha feedback.');
          expect(installation.issued, 0);
          expect(calls, isEmpty);
          continue;
        }
        expect(result.errorMessage, contains('Installation Status'));
        expect(result.errorMessage, isNot(contains('GrantFailure')));
        expect(result.errorMessage, isNot(contains('Network error')));
        expect(
            result.errorMessage,
            contains(switch (status) {
              AuthStatus.verificationUnavailable => 'try again later',
              AuthStatus.verificationUnsupported => 'request personal',
              _ => 'Check your upload access',
            }));
        expect(calls, isEmpty);
      }
    });

    test('a refused report is described without asking for verification',
        () async {
      final refusals = <String, http.Response>{};
      final debug = DebugSubmitService(
          retryDelayUnit: const Duration(milliseconds: 1),
          client: MockClient((request) async => fail('a keyed request')),
          transport: transport((request) async {
            final path = request.url.path;
            final route = path.substring(path.lastIndexOf('/') + 1);
            expect(peer.check(request, origin: main), isNull);
            return refusals[route] ??
                http.Response(jsonEncode({'success': true}), 200);
          }));
      Future<BugReportResult> report() => debug.submitBugReport(
          title: 'x' * 201,
          body: 'body',
          platform: 'app',
          ticketType: 'bug',
          deviceId: 'dev',
          publicKey: 'AB' * 32,
          appVersion: '1.4.3',
          devicePlatform: 'ios');
      // The server refuses content it will not take with the generic reason.
      refusals['support-ticket'] = _Peer.denial(403, 'proof_invalid');
      final content = await report();
      expect(content.success, false);
      expect(content.errorMessage, ServerConfig.isAlpha
          ? 'Use Discord for Alpha feedback.'
          : 'The server did not accept this request.');
      expect(installation.refused, isEmpty);
      // A refusal of the installation still asks for verification.
      refusals['support-ticket'] = _Peer.denial(403, 'install_revoked');
      final revoked = await report();
      if (ServerConfig.isAlpha) {
        expect(revoked.errorMessage, 'Use Discord for Alpha feedback.');
        expect(installation.issued, 0);
        expect(installation.refused, isEmpty);
      } else {
        expect(revoked.errorMessage, contains('App verification is needed'));
        expect(installation.refused.single.$1, AuthStatus.installRevoked);
      }
    });

    test('a file changed after its session opened is never sent', () async {
      during = (route) {
        if (route == 'request-upload') {
          log.writeAsStringSync('line one\nline 2\n');
        }
      };
      expect(await upload(service()), isFalse);
      expect(calls, ['request-upload']);
    });

    test('a server change stops the session before its token or file leaves',
        () async {
      during = (route) {
        if (route == 'request-upload') invalidateServerRevision();
      };
      expect(await upload(service()), isFalse);
      expect(calls, ['request-upload']);
      // The same server selected again is a new revision, not this session.
      ServerConfig.useDev();
      peer = _Peer(() => clock);
      final debug = service();
      during = (route) {
        if (route == 'upload') {
          invalidateServerRevision();
          ServerConfig.useDev();
        }
      };
      calls.clear();
      expect(await upload(debug), isFalse);
      expect(calls, ['request-upload', 'upload']);
    });

    test('an upload session opened on its own stays with its server revision',
        () async {
      final debug = service();
      final opened = await debug.requestUpload(
          deviceId: 'dev',
          publicKey: 'AB' * 32,
          fileSizeBytes: log.lengthSync(),
          fileHash: sha256.convert(log.readAsBytesSync()).toString(),
          appVersion: '1.4.3',
          platform: 'ios');
      expect(opened!.uploadToken, token);
      invalidateServerRevision();
      ServerConfig.useDev();
      expect(
          await debug.uploadFileAttempt(
              uploadUrl: opened.uploadUrl,
              file: log,
              uploadToken: opened.uploadToken,
              session: opened),
          isNot(UploadAttemptOutcome.success));
      expect(
          await debug.completeUpload(
              deviceId: 'dev',
              publicKey: 'AB' * 32,
              sessionId: opened.sessionId,
              uploadToken: opened.uploadToken,
              success: true),
          isFalse);
      expect(calls, ['request-upload']);
    });

    test('an upload session that names another address is refused', () async {
      final debug = DebugSubmitService(
          retryDelayUnit: const Duration(milliseconds: 1),
          transport: transport((request) async {
            calls.add(request.url.path);
            expect(peer.check(request, origin: main), isNull);
            return http.Response(
                jsonEncode({
                  'upload_url':
                      'https://collector.example.invalid/upload/?session_id=$session',
                  'session_id': session,
                  'expires_at': 0,
                  'upload_token': token,
                }),
                200);
          }));
      expect(await upload(debug), isFalse);
      expect(calls, hasLength(1));
    });
  });
}

/// Publishes one key while signing with another.
class _Wrong extends _Installation {
  _Wrong(super.audience, super.key, this.other);
  final _Key other;

  @override
  Future<ProofCredential> credential(PreparedOperation operation) async =>
      ProofCredential(
          audience: audience,
          accessToken: authBase64Url(List.filled(32, 1)),
          jwk: key.jwk,
          sign: (input) async => other.sign(input));
}
