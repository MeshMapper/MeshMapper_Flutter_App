import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mesh_mapper/services/app_auth/opening_client_io.dart';
import 'package:mesh_mapper/services/app_auth/signed_transport.dart';

/// A request counts as "never left the phone" only when no connection could
/// be opened for it. These tests use the real platform client against
/// loopback sockets, so they must not start the widgets test binding, which
/// replaces that client.
void main() {
  late http.Client client;
  ServerSocket? server;

  setUp(() => client = openingClient());
  tearDown(() async {
    client.close();
    await server?.close();
    server = null;
  });

  Future<Object> failure(Uri url) async {
    try {
      await client.post(url, body: 'row');
    } catch (error) {
      return error;
    }
    fail('the request was answered');
  }

  test('a refused connection never left', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    final error = await failure(Uri.parse('http://127.0.0.1:$port/in'));
    expect(error, isA<ConnectionNotOpened>());
    expect((error as ConnectionNotOpened).message, contains('refused'));
    expect(requestNeverLeft(error), true);
  });

  test('a connection lost after the request was written is possibly sent',
      () async {
    final received = Completer<int>();
    final listening =
        server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listening.listen((socket) {
      socket.listen((bytes) {
        if (!received.isCompleted) received.complete(bytes.length);
        socket.destroy();
      }, onError: (_) {});
    });
    final error =
        await failure(Uri.parse('http://127.0.0.1:${listening.port}/in'));
    expect(await received.future, greaterThan(0));
    expect(error, isNot(isA<ConnectionNotOpened>()));
    expect(requestNeverLeft(error), false);
  });

  test('a failure on a reused connection is possibly sent', () async {
    var connections = 0;
    var requests = 0;
    final listening =
        server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listening.listen((socket) {
      connections++;
      socket.listen((bytes) {
        if (!utf8.decode(bytes, allowMalformed: true).contains('row')) return;
        if (++requests > 1) {
          socket.destroy();
          return;
        }
        socket.write('HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            'Connection: keep-alive\r\n'
            'X-Probe: kept\r\n\r\nok');
      }, onError: (_) {});
    });
    final url = Uri.parse('http://127.0.0.1:${listening.port}/in');
    final first = await client.post(url, body: 'row');
    expect(first.statusCode, 200);
    expect(first.body, 'ok');
    expect(first.headers['x-probe'], 'kept');
    final error = await failure(url);
    expect(connections, 1, reason: 'the second request opened nothing');
    expect(requests, 2);
    expect(error, isNot(isA<ConnectionNotOpened>()));
    expect(requestNeverLeft(error), false);
  });

  test('only an error from opening the connection can mean never left', () {
    for (final text in [
      "SocketException: Failed host lookup: 'example.invalid'",
      'SocketException: Connection refused (OS Error: Connection refused)',
      'SocketException: Network is unreachable',
      'SocketException: No route to host',
    ]) {
      expect(requestNeverLeft(ConnectionNotOpened(text)), true, reason: text);
      // The same text raised anywhere else may follow a delivered request.
      expect(requestNeverLeft(SocketException(text)), false, reason: text);
      expect(requestNeverLeft(http.ClientException(text)), false,
          reason: text);
    }
    for (final text in [
      'SocketException: Connection timed out',
      'SocketException: Connection reset by peer',
      'SocketException: Broken pipe',
    ]) {
      expect(requestNeverLeft(ConnectionNotOpened(text)), false, reason: text);
    }
    expect(requestNeverLeft(TimeoutException('no answer')), false);
  });
}
