import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_probe.dart';

// A stand-in for a browser build key. A phone has none; the probe must not
// send one even when a test sets it.
const _liveKey = 'live-key-for-tests';

Future<String> _probe(
  MockClientHandler handler, {
  Duration timeout = const Duration(seconds: 10),
}) =>
    probeDevServer(
      client: MockClient(handler),
      lat: 45.4,
      lon: -75.7,
      accuracyMeters: 5,
      appVersion: '1.0.0',
      timeout: timeout,
    );

MockClientHandler _answer(Object body, [int status = 200]) => (request) async =>
    http.Response(body is String ? body : jsonEncode(body), status);

void main() {
  setUp(() {
    ServerConfig.resetForTest();
    ServerConfig.buildKeyForTest = _liveKey;
  });
  tearDown(ServerConfig.resetForTest);

  if (ServerConfig.isAlpha) {
    for (final host in ServerEnvironment.values) {
      test('Alpha ignores a switch to ${host.name} and never probes', () async {
        final before = ServerConfig.revision.value;
        ServerConfig.use(host);
        var calls = 0;
        final answer = await _probe((_) async {
          calls++;
          return http.Response('{}', 200);
        });
        expect(answer, 'This build has a fixed server.');
        expect(calls, 0);
        expect(ServerConfig.isDev, isTrue);
        expect(ServerConfig.revision.value, before);
      });
    }
    return;
  }

  test('asks the fixed Dev server without credentials or redirects', () async {
    late http.Request sent;
    await _probe((request) async {
      sent = request;
      return http.Response('{"success":true,"in_zone":false}', 200);
    });
    expect(ServerConfig.isDev, isFalse, reason: 'a test changes nothing');
    expect(sent.url.toString(),
        'https://dev.meshmapper.net/wardrive-api.php/status');
    final body = jsonDecode(sent.body) as Map<String, dynamic>;
    expect(body.containsKey('key'), isFalse);
    expect(sent.headers.keys, isNot(contains('authorization')));
    expect(sent.followRedirects, isFalse);
    expect(sent.body, isNot(contains(_liveKey)));
    expect(body.keys,
        containsAll(['lat', 'lng', 'accuracy_m', 'ver', 'timestamp']));
  });

  test('in a region', () async {
    expect(
      await _probe(_answer({
        'success': true,
        'in_zone': true,
        'zone': {'name': 'Ottawa', 'code': 'YOW'},
      })),
      'Working. dev.meshmapper.net places you in Ottawa '
      '(YOW).',
    );
  });

  test('outside every region', () async {
    expect(
      await _probe(_answer({
        'success': true,
        'in_zone': false,
        'nearest_zone': {'name': 'Montreal', 'distance_km': 12.34},
      })),
      'Working. dev.meshmapper.net reports that you are outside every '
      'region there. The nearest is Montreal, 12.3 km away.',
    );
  });

  test('reports a server without public status', () async {
    const words =
        'dev.meshmapper.net answered, but public status is unavailable there.';
    expect(
        await _probe(_answer({'success': false, 'reason': 'bad_key'})), words);
    expect(await _probe(_answer({'error': 'unauthorized'}, 401)), words);
  });

  test('maintenance', () async {
    expect(await _probe(_answer({'maintenance': true})),
        contains('maintenance mode'));
  });

  test('another refusal passes the server\'s own words on', () async {
    expect(
      await _probe(_answer({
        'success': false,
        'reason': 'gps_inaccurate',
        'message': 'GPS accuracy too low',
      })),
      'dev.meshmapper.net accepted the request but refused it: GPS accuracy too '
      'low',
    );
  });

  test('something that is not a MeshMapper server', () async {
    expect(await _probe(_answer('<html>hello</html>', 404)),
        'dev.meshmapper.net answered (HTTP 404), but not as a MeshMapper server.');
  });

  test('unreachable, a bad certificate, and no answer in time', () async {
    expect(await _probe((_) async => throw const SocketException('no route')),
        contains('Could not reach dev.meshmapper.net'));
    expect(
        await _probe(
            (_) async => throw const HandshakeException('bad certificate')),
        'The certificate of dev.meshmapper.net was not accepted.');
    expect(
        await _probe((_) => Completer<http.Response>().future,
            timeout: const Duration(milliseconds: 20)),
        contains('No answer from dev.meshmapper.net'));
  });

  test('no answer ever contains the key', () async {
    final answers = [
      await _probe(_answer({'success': false, 'reason': 'bad_key'})),
      await _probe(_answer({'success': true, 'in_zone': false})),
      await _probe((_) async => throw const SocketException('x')),
    ];
    for (final answer in answers) {
      expect(answer, isNot(contains(_liveKey)));
    }
  });

  test('reads a bounded answer', () async {
    final padding = 'x' * maxProbeBodyBytes;
    expect(
        await _probe(
            _answer({'success': true, 'in_zone': false, 'p': padding})),
        'dev.meshmapper.net answered (HTTP 200), but not as a MeshMapper '
        'server.');
    expect(await _probe(_answer({'success': true, 'in_zone': false})),
        startsWith('Working.'));
  });
}
