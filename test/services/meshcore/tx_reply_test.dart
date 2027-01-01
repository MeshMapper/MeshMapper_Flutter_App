import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/bluetooth/mobile_bluetooth.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';
import 'package:mesh_mapper/services/meshcore/tx_tracker.dart';
import 'package:mesh_mapper/services/meshcore/packet_validator.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/utils/debug_logger_io.dart';

import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';

import 'catalog_protocol_transport.dart';
import 'fake_companion_transport.dart';

/// Runs the real connect handshake, then answers a channel message the way
/// the firmware does: a bare OK, here 5 ms after the write.
class _OkAfterTxTransport extends CatalogProtocolTransport {
  _OkAfterTxTransport() : super(version: 13);
  @override
  Future<void> write(Uint8List data) async {
    if (data.isNotEmpty && data.first == CommandCodes.sendRawPacket) {
      RadioPermit.current!.submitting();
      writes.add(Uint8List.fromList(data));
      Timer(const Duration(milliseconds: 5), () => emit([ResponseCodes.ok]));
      return;
    }
    await super.write(data);
  }
}

class _RawRadio extends CatalogProtocolTransport {
  _RawRadio() : super(version: 13);
  List<int>? scope = [ResponseCodes.defaultFloodScope];
  @override
  Future<void> write(Uint8List data) async {
    if (data.first == CommandCodes.getDefaultFloodScope) {
      writes.add(data);
      if (scope != null) emit(scope!);
      return;
    }
    if (data.first == CommandCodes.sendRawPacket ||
        data.first == CommandCodes.setFloodScope) {
      RadioPermit.current?.submitting();
      writes.add(data);
      return;
    }
    await super.write(data);
  }
}

class _BusyRadio extends _RawRadio {
  _BusyRadio(this.refusals);
  final int refusals;
  final gate = Completer<void>();
  int attempts = 0;

  @override
  Future<void> write(Uint8List data) async {
    if (data.first == CommandCodes.setChannel) {
      // Queued after the raw command, replies driven explicitly below.
      writes.add(data);
      return;
    }
    if (data.first != CommandCodes.sendRawPacket) return super.write(data);
    await gate.future;
    await writeRetryingGattBusy(() async {
      RadioPermit.current!.submitting();
      if (++attempts <= refusals) {
        throw Exception('ERROR_GATT_WRITE_REQUEST_BUSY');
      }
      writes.add(data);
    });
  }
}

/// The companion firmware answers CMD_SEND_CHANNEL_TXT_MSG and
/// CMD_SEND_CONTROL_DATA (discovery) with a bare OK or ERR, never with
/// RESP_CODE_SENT (examples/companion_radio/MyMesh.cpp). A TX send therefore
/// has to wait for its own OK, and both sends have to claim their reply so it
/// cannot complete some other command's OK waiter.
void main() {
  final permit = RadioPermit(() => true);
  late FakeCompanionTransport transport;
  late MeshCoreConnection connection;

  setUp(() {
    transport = FakeCompanionTransport();
    connection = MeshCoreConnection(transport: transport);
  });

  tearDown(() {
    connection.dispose();
    transport.dispose();
  });

  Uint8List key(int fill) => Uint8List.fromList(List<int>.filled(32, fill));

  ContactRecord contact() => ContactRecord.newRepeater(
      publicKey: key(9), name: 'R', lat: 1, lon: 2, nowSecs: 5);

  Future<void> sendTx() =>
      permit.dispatch(() => connection.sendChannelTextMessage(0, 1, 0, 'MM:x'));

  /// Resolves true once [future] completes, false while it is still pending.
  Future<bool> isDone(Future<void> future) async {
    var done = false;
    unawaited(future.then((_) => done = true, onError: (_) => done = true));
    await transport.settle();
    await transport.settle();
    return done;
  }

  List<String> captureLog() {
    final lines = <String>[];
    final originalDebugPrint = debugPrint;
    final originalEnabled = DebugLogger.isEnabled;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) lines.add(message);
    };
    DebugLogger.setEnabled(true);
    addTearDown(() {
      debugPrint = originalDebugPrint;
      DebugLogger.setEnabled(originalEnabled);
    });
    return lines;
  }

  /// Runs [body] on a controlled clock with a connection built inside it, so
  /// every timer (the reply budget included) is fake and nothing is timed on
  /// the wall clock.
  void onFakeClock(
      FakeCompanionTransport Function() makeTransport,
      void Function(FakeAsync async, FakeCompanionTransport transport,
              MeshCoreConnection connection)
          body) {
    fakeAsync((async) {
      final fakeTransport = makeTransport();
      final fakeConnection = MeshCoreConnection(transport: fakeTransport);
      permit.dispatch(() => body(async, fakeTransport, fakeConnection));
      fakeConnection.dispose();
      fakeTransport.dispose();
      async.flushMicrotasks();
    });
  }

  test('a tag and its broadcast suffix stay out of TX diagnostics', () {
    final lines = captureLog();
    final message =
        MappingCodec.fixture.encode('2YVNPAr5OIw:0.00000,0.00000', 1);
    onFakeClock(_OkAfterTxTransport.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 5));
      final tracker = TxTracker();
      tracker.startTracking(payload: message.group);
      conn.sendPing(message, hopBytes: 1);
      async.elapse(const Duration(milliseconds: 50));
      tracker.stopTracking();
      expect(radio.writes.last.first, CommandCodes.sendRawPacket);
    });
    expect(lines.join(), isNot(contains('2YVNPAr5OIw')));
    expect(lines.join(), isNot(contains('0.00000,0.00000')));
  });

  test('raw group logs and scope replies redact data and key bytes', () async {
    final lines = captureLog();
    final packet =
        MappingCodec.fixture.encode('2YVNPAr5OIw:45.42000,-75.69000', 1);
    final raw = Uint8List.fromList([0x19, 1, 10, ...packet.group]);
    transport.emit([PushCodes.logRxData, 8, 180, ...raw]);
    transport.emit([
      ResponseCodes.defaultFloodScope,
      89,
      ...List.filled(30, 0),
      ...List.filled(16, 0xbe)
    ]);
    await transport.settle();
    final metadata = PacketMetadata.fromRawPacket(raw: raw, snr: 2, rssi: -76);
    final validator =
        PacketValidator(allowedChannels: {}, codec: MappingCodec.fixture);
    expect((await validator.validate(metadata)).valid, true);
    final log = lines.join().toLowerCase();
    expect(log, contains('grp_data redacted'));
    expect(log, contains('default_flood_scope redacted'));
    expect(log, isNot(contains('be be be be')));
    expect(
        log,
        isNot(contains(packet.group
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(' '))));
  });

  test('missing firmware and a disposed link refuse before submission',
      () async {
    await expectLater(
        permit.dispatch(() => connection.sendPing(
            MappingCodec.fixture.encode('2YVNPAr5OIw', 1),
            hopBytes: 1)),
        throwsA(isA<TransmissionPaused>()));
    connection.dispose();
    await expectLater(
        permit.dispatch(
            () => connection.sendChannelTextMessage(0, 1, 0, 'MM:fixture')),
        throwsA(isA<TransmissionPaused>()));
    expect(transport.writes, isEmpty);
  });

  test('mapping frames require a scoped transmit permit', () async {
    await expectLater(
        connection.sendDiscoveryRequest(), throwsA(isA<TransmissionPaused>()));
    await expectLater(connection.sendChannelTextMessage(0, 1, 0, 'MM:fixture'),
        throwsA(isA<TransmissionPaused>()));
    expect(transport.writes, isEmpty);
  });

  test('sendPing on a connected radio returns 5 ms after its OK is sent', () {
    final lines = captureLog();
    onFakeClock(_OkAfterTxTransport.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      var connected = false;
      conn.connect((_) async => null).then((_) => connected = true);
      // connect() lets the link settle for 500 ms before its first query.
      async.elapse(const Duration(seconds: 1));
      expect(connected, isTrue);
      expect(conn.mappingCodec, isNotNull);

      var done = false;
      conn
          .sendPing(MappingCodec.fixture.encode('2YVNPAr5OIw', 1), hopBytes: 1)
          .then((_) => done = true);
      async.flushMicrotasks();
      expect(radio.writes.last.first, CommandCodes.sendRawPacket);

      // The radio replies OK 5 ms after the write.
      async.elapse(const Duration(milliseconds: 4));
      expect(done, isFalse);
      async.elapse(const Duration(milliseconds: 6));
      expect(done, isTrue, reason: 'sendPing must finish within 10 ms');
    });
    expect(lines.any((l) => l.contains('TX send rejected')), isFalse);
  });

  test('command 65 cannot use the unguarded local path', () async {
    await expectLater(
        connection.debugWriteRaw(Uint8List.fromList([65, 1, 0x19, 0])),
        throwsA(isA<TransmissionPaused>()));
    expect(transport.writes, isEmpty);
    expect(connection.repliesOwedCount, 0);
  });

  final ping = MappingCodec.fixture.encode('2YVNPAr5OIw', 1781179200);
  test('the raw send owns only its own reply after a delayed config OK', () {
    onFakeClock(_RawRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 1));
      final scope = Uint8List.fromList(List.filled(16, 8));
      conn.setFloodScope(scope);
      async.flushMicrotasks();
      Object? result;
      conn.sendPing(ping, hopBytes: 3).then<void>((_) => result = true,
          onError: (Object error) {
        result = error;
      });
      async.flushMicrotasks();
      expect(radio.writes.last, ping.command(hopBytes: 3, scopeKey: scope));
      expect(conn.repliesOwedCount, 2);
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(result, isNull);
      radio.emit([ResponseCodes.err, ErrorCodes.unsupportedCmd]);
      async.flushMicrotasks();
      expect(result, isA<TransmissionPaused>());
      expect(conn.mappingCodec, isNull);
      expect(conn.repliesOwedCount, 0);
    });
  });

  for (final busy in [1, 4]) {
    test('raw queue order and one submission callback after $busy busy replies',
        () {
      onFakeClock(() => _BusyRadio(busy), (async, radio, conn) {
        final ble = radio as _BusyRadio;
        conn.fixtureCodec = MappingCodec.fixture;
        conn.connect((_) async => null);
        async.elapse(const Duration(seconds: 1));
        Object? result;
        var starts = 0;
        permit
            .trackingSubmission(() => starts++)
            .dispatch(() => conn.sendPing(ping, hopBytes: 1))
            .then<void>((_) => result = true, onError: (Object e) {
          result = e;
        });
        async.flushMicrotasks();
        expect(starts, 0);
        // An unsolicited ERR cannot be this command's reply.
        ble.emit([ResponseCodes.err, ErrorCodes.unsupportedCmd]);
        async.flushMicrotasks();
        expect(conn.repliesOwedCount, 1);
        Object? config;
        conn
            .setChannel(0, 'Local', Uint8List(16))
            .then<void>((_) => config = true, onError: (Object e) {
          config = e;
        });
        async.flushMicrotasks();
        expect(conn.repliesOwedCount, 2);
        ble.gate.complete();
        async.elapse(const Duration(milliseconds: 400));
        expect(starts, 1);
        if (busy == 4) {
          expect(result, isA<TransmissionPaused>());
          expect(ble.writes.where((w) => w.first == 65), isEmpty);
        } else {
          expect(result, isNull);
          expect(conn.repliesOwedCount, 2);
          ble.emit([ResponseCodes.ok]);
          async.flushMicrotasks();
          expect(result, true);
        }
        expect(config, isNull);
        expect(conn.repliesOwedCount, 1);
        ble.emit([ResponseCodes.err, ErrorCodes.unsupportedCmd]);
        async.flushMicrotasks();
        expect(config, isA<CommandErrorException>());
        expect(conn.repliesOwedCount, 0);
        expect(conn.mappingCodec, isNotNull);
      });
    });
  }

  test('a missing reply after raw submission never retries', () {
    onFakeClock(_RawRadio.new, (async, radio, conn) {
      conn.fixtureCodec = MappingCodec.fixture;
      conn.connect((_) async => null);
      async.elapse(const Duration(seconds: 1));
      var done = false;
      conn.sendPing(ping, hopBytes: 2).then((_) => done = true);
      async.elapse(const Duration(seconds: 3));
      expect(done, true);
      expect(radio.writes.where((w) => w.first == 65), hasLength(1));
      expect(radio.writes.last, ping.command(hopBytes: 2, scopeKey: null));
    });
  });

  for (final polled in [false, true]) {
    final kind = polled ? 'polled' : 'unsolicited';
    test('$kind battery data leaves the default scope request pending', () {
      onFakeClock(() => _RawRadio()..scope = null, (async, radio, conn) {
        conn.fixtureCodec = MappingCodec.fixture;
        conn.connect((_) async => null);
        async.elapse(const Duration(seconds: 1));

        var sent = false;
        conn.sendPing(ping, hopBytes: 2).then((_) => sent = true);
        async.flushMicrotasks();
        expect(radio.writes.last.first, CommandCodes.getDefaultFloodScope);
        if (polled) {
          conn.getBatteryVoltage();
        } else {
          radio.emit([ResponseCodes.batteryVoltage, 0xd3, 0x0f]);
        }
        async.flushMicrotasks();
        if (!polled) expect(conn.lastBatteryPercent, 88);

        radio.emit([ResponseCodes.defaultFloodScope]);
        async.flushMicrotasks();
        expect(radio.writes.last.first, CommandCodes.sendRawPacket);
        radio.emit([ResponseCodes.ok]);
        async.flushMicrotasks();
        expect(sent, isTrue);
        expect(conn.repliesOwedCount, 0);
      });
    });
  }

  test('the radio default uses the actual key and blocks invalid state', () {
    final key = Uint8List.fromList(List.filled(16, 3));
    final scopeFrame = [28, 89, ...List.filled(30, 0), ...key];
    for (final scope in [
      scopeFrame,
      [28, 89],
      [ResponseCodes.err, ErrorCodes.unsupportedCmd],
      [28, ...List.filled(47, 0)],
      null
    ]) {
      onFakeClock(() => _RawRadio()..scope = scope, (async, radio, conn) {
        conn.fixtureCodec = MappingCodec.fixture;
        conn.connect((_) async => null);
        async.elapse(const Duration(seconds: 1));
        Object? result;
        conn.sendPing(ping, hopBytes: 1).then<void>((_) => result = true,
            onError: (Object error) {
          result = error;
        });
        async.elapse(const Duration(seconds: 3));
        if (scope == scopeFrame) {
          expect(result, true);
          expect(radio.writes.last, ping.command(hopBytes: 1, scopeKey: key));
        } else {
          expect(result, isA<TransmissionPaused>());
          expect(radio.writes.where((w) => w.first == 65), isEmpty);
          if (scope?.first == ResponseCodes.err || scope == null) {
            expect(conn.mappingCodec, isNull);
          }
        }
      });
    }
  });

  test('a TX returns as soon as its own OK arrives, not after 3 s', () {
    onFakeClock(FakeCompanionTransport.new, (async, radio, conn) {
      var done = false;
      conn.sendChannelTextMessage(0, 1, 0, 'MM:x').then((_) => done = true);
      async.flushMicrotasks();
      expect(radio.commandAt(0), CommandCodes.sendChannelTxtMsg);
      Timer(const Duration(milliseconds: 5),
          () => radio.emit([ResponseCodes.ok]));
      async.elapse(const Duration(milliseconds: 10));
      expect(done, isTrue);
    });
  });

  test('a TX ERR returns at once and is logged as a warning', () {
    final lines = captureLog();
    onFakeClock(FakeCompanionTransport.new, (async, radio, conn) {
      var done = false;
      conn.sendChannelTextMessage(0, 1, 0, 'MM:x').then((_) => done = true);
      async.flushMicrotasks();
      radio.emit([ResponseCodes.err, ErrorCodes.notFound]);
      async.flushMicrotasks();
      expect(done, isTrue);
    });
    expect(
        lines.any((l) =>
            l.contains('[CONN]') &&
            l.contains('TX send rejected by radio') &&
            l.contains('error code ${ErrorCodes.notFound}')),
        isTrue);
  });

  test('a TX with no reply returns after 3 s and releases its claim', () {
    onFakeClock(FakeCompanionTransport.new, (async, radio, conn) {
      var done = false;
      conn.sendChannelTextMessage(0, 1, 0, 'MM:x').then((_) => done = true);
      async.elapse(const Duration(milliseconds: 2999));
      expect(done, isFalse);
      async.elapse(const Duration(milliseconds: 1));
      expect(done, isTrue);

      // The expired claim must not swallow the next command's OK.
      var added = false;
      conn.addContact(contact()).then((_) => added = true);
      async.flushMicrotasks();
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(added, isTrue);
    });
  });

  test('a TX OK goes to the TX and the admin OK to the admin', () async {
    final tx = sendTx();
    await transport.settle();
    final add = connection.addContact(contact());
    await transport.settle();
    expect(transport.commandAt(1), CommandCodes.addUpdateContact);

    transport.emit([ResponseCodes.ok]);
    expect(await isDone(tx), isTrue);
    expect(await isDone(add), isFalse);

    transport.emit([ResponseCodes.ok]);
    expect(await isDone(add), isTrue);
  });

  test('a discovery OK never completes an admin waiter', () async {
    await permit.dispatch(connection.sendDiscoveryRequest);
    final add = connection.addContact(contact());
    await transport.settle();

    transport.emit([ResponseCodes.ok]);
    expect(await isDone(add), isFalse);

    transport.emit([ResponseCodes.ok]);
    expect(await isDone(add), isTrue);
  });

  test('a discovery ERR never fails an admin waiter', () async {
    await permit.dispatch(connection.sendDiscoveryRequest);
    final add = connection.addContact(contact());
    await transport.settle();

    transport.emit([ResponseCodes.err, ErrorCodes.tableFull]);
    expect(await isDone(add), isFalse);

    transport.emit([ResponseCodes.ok]);
    await add;
  });

  test('a discovery OK never completes a sign chunk', () async {
    await permit.dispatch(connection.sendDiscoveryRequest);
    final sign = connection
        .sign(Uint8List.fromList(List<int>.generate(32, (i) => i + 1)));
    await transport.settle();

    // The radio answers in command order: the discovery OK first.
    transport.emit([ResponseCodes.ok]);
    transport.emit([ResponseCodes.signStart, 0, 128, 0, 0, 0]);
    await transport.settle();
    expect(transport.commandAt(2), CommandCodes.signData);

    // The chunk is still waiting for its own OK.
    await transport.settle();
    expect(transport.writes.length, 3);

    transport.emit([ResponseCodes.ok]);
    await transport.settle();
    expect(transport.commandAt(3), CommandCodes.signFinish);
    transport.emit([ResponseCodes.signature, ...List<int>.filled(64, 0xAB)]);
    expect((await sign).length, 64);
  });

  test('replies are claimed oldest first across TX and discovery', () async {
    final lines = captureLog();
    await permit.dispatch(connection.sendDiscoveryRequest);
    final tx = sendTx();
    await transport.settle();

    transport.emit([ResponseCodes.ok]);
    expect(await isDone(tx), isFalse);

    transport.emit([ResponseCodes.err, ErrorCodes.notFound]);
    expect(await isDone(tx), isTrue);
    expect(lines.any((l) => l.contains('TX send rejected by radio')), isTrue);
  });

  test('an unanswered discovery claim expires and stops claiming', () async {
    connection.ownReplyTimeout = const Duration(milliseconds: 20);
    await permit.dispatch(connection.sendDiscoveryRequest);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final add = connection.addContact(contact());
    await transport.settle();
    transport.emit([ResponseCodes.ok]);
    expect(await isDone(add), isTrue);
  });

  test('a failed TX write leaves no claim behind', () async {
    transport.failWrites = true;
    await expectLater(sendTx(), throwsA(isA<StateError>()));
    transport.failWrites = false;

    final add = connection.addContact(contact());
    await transport.settle();
    transport.emit([ResponseCodes.ok]);
    expect(await isDone(add), isTrue);
  });

  test('dispose releases a TX still waiting for its reply', () async {
    final tx = sendTx();
    await transport.settle();
    connection.dispose();
    expect(await isDone(tx), isTrue);
  });
}
