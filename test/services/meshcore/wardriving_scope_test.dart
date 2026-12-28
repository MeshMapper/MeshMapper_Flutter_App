import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/crypto_service.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';

import 'scope_test_support.dart';

class _Radio extends PollingScopeRadio {
  bool stall = false;
  bool fail = false;

  @override
  Future<void> write(Uint8List data) async {
    if (data.first == CommandCodes.setFloodScope) {
      if (fail) throw StateError('transport failure');
      if (stall) return Completer<void>().future;
    }
    return super.write(data);
  }
}

void main() {
  const setScope = CommandCodes.setFloodScope;
  final ping = MappingCodec.fixture.encode('2YVNPAr5OIw', 1781179200);
  Uint8List key(int byte) => Uint8List.fromList(List.filled(16, byte));

  void connected(
      void Function(FakeAsync async, _Radio radio, MeshCoreConnection conn)
          body) {
    onScopeClock(_Radio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 1));
      expect(conn.repliesOwedCount, 0);
      body(async, radio, conn);
    });
  }

  test('releasing the lease keeps only the confirmed member on each crossing',
      () {
    connected((async, radio, conn) {
      for (final name in ['yow', 'ygk', 'yow']) {
        final before = radio.writes.length;
        final key = CryptoService.deriveScopeKey(name);
        final expected = CryptoService.deriveScopeKey('#$name');
        bool? applied;
        conn.applyWardrivingScope(key).then((v) => applied = v);
        async.flushMicrotasks();
        expect(radio.writes.last, [setScope, 0, ...expected]);
        expect(applied, isNull);
        radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
        expect(applied, isTrue);
        expect(conn.isScopeRadioBusy, isFalse);
        conn.sendPing(ping, hopBytes: 3);
        async.flushMicrotasks();
        expect(radio.writes.skip(before).toList(), [
          [setScope, 0, ...expected],
          ping.command(hopBytes: 3, scopeKey: expected),
        ], reason: 'no restore or fallback after $name');
        radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
      }
    });
  });

  test('repeated named scope writes wait for delayed TCP confirmations', () {
    connected((async, radio, conn) {
      final scope = CryptoService.deriveScopeKey('yow');
      // Observed grant-to-OK delays on an iPhone with a TCP companion.
      for (final delay in [2322, 5168, 4369, 1527]) {
        final before = radio.writes.length;
        bool? applied;
        conn.applyWardrivingScope(scope).then((v) => applied = v);
        async.flushMicrotasks();
        async.elapse(Duration(milliseconds: delay));
        expect(applied, isNull, reason: 'waiting for OK at ${delay}ms');
        expect(conn.isScopeRadioBusy, isTrue);
        expect(radio.writes.skip(before).toList(), [
          [setScope, 0, ...scope],
        ]);
        radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
        expect(applied, isTrue);
        expect(conn.isScopeRadioBusy, isFalse);
        expect(conn.repliesOwedCount, 0);
      }
      expect(radio.count(setScope), 4);
      expect(radio.count(CommandCodes.sendRawPacket), 0);
    });
  });

  test('an OK after the named scope deadline cannot approve a retry', () {
    connected((async, radio, conn) {
      bool? first;
      bool? retry;
      conn.applyWardrivingScope(key(1)).then((v) => first = v);
      async.elapse(const Duration(seconds: 6));
      expect(first, isFalse);
      expect(conn.repliesOwedCount, 1);
      conn.applyWardrivingScope(key(2)).then((v) => retry = v);
      async.flushMicrotasks();
      expect(radio.count(setScope), 1);
      radio.emit([ResponseCodes.ok]);
      async.elapse(const Duration(milliseconds: 25));
      expect(retry, isNull);
      expect(radio.writes.last, [setScope, 0, ...key(2)]);
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(retry, isTrue);
      expect(radio.count(setScope), 2);
      expect(radio.count(CommandCodes.sendRawPacket), 0);
    });
  });

  test('a late config OK cannot confirm the next scope', () {
    connected((async, radio, conn) {
      conn.setFloodScope(key(1));
      async.flushMicrotasks();
      final chosen = key(2);
      bool? ok;
      conn.applyWardrivingScope(chosen).then((v) => ok = v);
      chosen.fillRange(0, chosen.length, 9);
      async.flushMicrotasks();
      expect(radio.count(setScope), 1);
      radio.emit([ResponseCodes.ok]);
      async.elapse(const Duration(milliseconds: 25));
      expect(ok, isNull);
      expect(radio.writes.last, [setScope, 0, ...key(2)]);
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(ok, isTrue);
      expect(conn.isScopeRadioBusy, isFalse);
      conn.sendPing(ping, hopBytes: 3);
      async.flushMicrotasks();
      expect(radio.writes.last, ping.command(hopBytes: 3, scopeKey: key(2)));
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
    });
  });

  for (final kind in ['error', 'timeout', 'stall', 'failure', 'disconnect']) {
    test('$kind cannot enable a named flood or reuse a previous key', () {
      connected((async, radio, conn) {
        conn.setFloodScope(key(1));
        async.flushMicrotasks();
        radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
        radio.stall = kind == 'stall';
        radio.fail = kind == 'failure';
        bool? ok;
        conn.applyWardrivingScope(key(2)).then((v) => ok = v);
        async.flushMicrotasks();
        if (kind == 'error') radio.emit([ResponseCodes.err, 1]);
        if (kind == 'disconnect') conn.disconnect();
        async.elapse(const Duration(seconds: 6));
        expect(ok, isFalse);
        if (kind == 'timeout') radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
        Object? failure;
        conn.sendPing(ping, hopBytes: 2).then<void>((_) {},
            onError: (Object e) => failure = e);
        async.flushMicrotasks();
        expect(failure, isA<TransmissionPaused>());
        expect(radio.count(CommandCodes.getDefaultFloodScope), 0);
        expect(radio.count(CommandCodes.sendRawPacket), 0);
      });
    });
  }

  test('a superseded scope cannot complete a newer application', () {
    connected((async, radio, conn) {
      bool? first;
      bool? second;
      conn.applyWardrivingScope(key(1)).then((v) => first = v);
      async.flushMicrotasks();
      conn.applyWardrivingScope(key(2)).then((v) => second = v);
      async.flushMicrotasks();
      expect(radio.count(setScope), 1);
      radio.emit([ResponseCodes.ok]);
      async.elapse(const Duration(milliseconds: 25));
      expect(first, isFalse);
      expect(second, isNull);
      expect(radio.writes.last, [setScope, 0, ...key(2)]);
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(second, isTrue);
    });
  });

  test('invalid keys never clear the scope or trigger unscoped output', () {
    connected((async, radio, conn) {
      for (final invalid in [Uint8List(0), Uint8List(17), key(0)]) {
        bool? result;
        conn.applyWardrivingScope(invalid).then((v) => result = v);
        async.flushMicrotasks();
        expect(result, isFalse);
      }
      expect(radio.count(setScope), 0);
    });
  });
}
