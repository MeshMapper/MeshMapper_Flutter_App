import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/buffer_utils.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';
import 'package:mesh_mapper/services/meshcore/scope_lease.dart';
import 'package:mesh_mapper/services/repeater_admin/manage_target.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_models.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_module.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_session.dart';

import '../meshcore/fake_companion_transport.dart';

/// The repeater under management: key 0x5A * 32, so its 6-byte login prefix
/// is 0x5A * 6 and the harness can reuse [repeaterKey] for the reply.
final Uint8List repeaterKey = Uint8List.fromList(List<int>.filled(32, 0x5A));
final Uint8List otherKey = Uint8List.fromList(List<int>.filled(32, 0x11));

/// A RESP_CODE_CONTACT payload (147 bytes after the code byte), the same
/// layout repeater_admin_frames_test.dart round-trips.
List<int> contactPayload(Uint8List pubkey,
    {int outPathLen = 0xFF,
    List<int> outPath = const [],
    String name = 'Hilltop'}) {
  final w = BufferWriter();
  w.writeBytes(pubkey);
  w.writeByte(2); // ADV_TYPE_REPEATER
  w.writeByte(0);
  w.writeByte(outPathLen);
  final path = Uint8List(64)..setRange(0, outPath.length, outPath);
  w.writeBytes(path);
  w.writeCString(name, 32);
  w.writeUInt32LE(1700000000);
  w.writeUInt32LE(45269740);
  w.writeUInt32LE((-75777460).toUnsigned(32));
  w.writeUInt32LE(1700000100);
  return w.toBytes();
}

/// RESP_CODE_SENT [flood:1][tag:4][est_timeout_ms:u32].
List<int> sent(List<int> tag, {int est = 0}) => [
      ResponseCodes.sent,
      1,
      ...tag,
      est & 0xFF,
      (est >> 8) & 0xFF,
      (est >> 16) & 0xFF,
      (est >> 24) & 0xFF,
    ];

/// LOGIN_SUCCESS (14 bytes on the wire): [0x85][is_admin][prefix:6][tag:4][acl_perms][fw_level].
List<int> loginSuccess(
        {required bool admin, int aclPerms = 3, int fwLevel = 2}) =>
    [
      PushCodes.loginSuccess,
      admin ? 1 : 0,
      ...repeaterKey.sublist(0, 6),
      1,
      2,
      3,
      4,
      aclPerms,
      fwLevel,
    ];

void main() {
  late FakeCompanionTransport transport;
  late MeshCoreConnection connection;
  late RepeaterAdminSession session;
  final target = RepeaterTarget(
      hexId: bytesToHex(repeaterKey),
      name: 'Hilltop',
      lat: 45.26974,
      lon: -75.77746);

  setUp(() {
    transport = FakeCompanionTransport();
    connection = MeshCoreConnection(transport: transport);
    session = RepeaterAdminSession(
      connection: connection,
      target: target,
      hopBytes: 1,
      hopNameFor: (h) => h == '4E' ? 'Hill' : null,
      timeoutMargin: const Duration(milliseconds: 40),
      minTimeout: const Duration(milliseconds: 40),
      maxTimeout: const Duration(milliseconds: 200),
    );
  });

  tearDown(() {
    session.close();
    connection.dispose();
    transport.dispose();
  });

  /// The command bytes written so far, oldest first.
  List<int> commands() => transport.writes.map((w) => w[0]).toList();

  /// Answer the pending CMD_GET_CONTACTS with [payloads] (each a 147-byte
  /// contact payload), then let the session continue.
  Future<void> answerContacts(List<List<int>> payloads) async {
    await transport.settle();
    expect(transport.writes.last[0], CommandCodes.getContacts,
        reason: 'the session should be reading the contact list');
    transport.emit([ResponseCodes.contactsStart, payloads.length, 0, 0, 0]);
    for (final p in payloads) {
      transport.emit([ResponseCodes.contact, ...p]);
    }
    transport.emit([ResponseCodes.endOfContacts, 0, 0, 0, 0]);
    await transport.settle();
  }

  /// Answer the pending CMD_SEND_LOGIN: SENT, then the [push] (or nothing,
  /// which is what a wrong password gets).
  Future<void> answerLogin(List<int>? push) async {
    await transport.settle();
    expect(transport.writes.last[0], CommandCodes.sendLogin);
    transport.emit(sent([0x5A, 0x5A, 0x5A, 0x5A]));
    await transport.settle();
    if (push != null) transport.emit(push);
    await transport.settle();
  }

  /// Answer the pending CMD_SEND_BINARY_REQ with SENT (tag 0xAA*4) and, when
  /// [data] is given, a BINARY_RESPONSE carrying it. Null is silence.
  Future<void> answerBinary(List<int>? data) async {
    await transport.settle();
    expect(transport.writes.last[0], CommandCodes.sendBinaryReq);
    transport.emit(sent([0xAA, 0xAA, 0xAA, 0xAA]));
    await transport.settle();
    if (data != null) {
      transport
          .emit([PushCodes.binaryResponse, 0, 0xAA, 0xAA, 0xAA, 0xAA, ...data]);
    }
    await transport.settle();
  }

  /// Contact present, admin login answered: the session ends in `admin`.
  Future<void> loginAsAdmin() async {
    final future = session.login('admin-pw');
    await answerContacts([contactPayload(repeaterKey)]);
    await answerLogin(loginSuccess(admin: true));
    expect(await future, isTrue);
    expect(session.state, RepeaterAdminState.admin);
  }

  group('login', () {
    test('contact present: no add, admin reply proves the flag', () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(repeaterKey)]);
      expect(session.state, RepeaterAdminState.loggingIn);
      await answerLogin(loginSuccess(admin: true));
      expect(await future, isTrue);
      expect(commands(), [CommandCodes.getContacts, CommandCodes.sendLogin]);
      expect(session.isAdmin, isTrue);
      expect(session.isLoggedIn, isTrue);
      expect(session.lastError, isNull);
      expect(session.busy, isFalse);
      expect(session.describeRoute(), 'Flood (no route learned yet)');
    });

    test('contact absent: added as a flood repeater, then login', () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(otherKey)]);
      expect(session.state, RepeaterAdminState.ensuringContact);
      final add = transport.writes.last;
      expect(add[0], CommandCodes.addUpdateContact);
      expect(add.length, 148);
      expect(add.sublist(1, 33), repeaterKey);
      expect(add[33], AdvTypes.repeater);
      expect(add[35], ProtocolConstants.outPathUnknown);
      transport.emit([ResponseCodes.ok]);
      await answerLogin(loginSuccess(admin: true));
      expect(await future, isTrue);
      expect(commands(), [
        CommandCodes.getContacts,
        CommandCodes.addUpdateContact,
        CommandCodes.sendLogin,
      ]);
    });

    test('contact table full stops before the login', () async {
      final future = session.login('admin-pw');
      await answerContacts([]);
      transport.emit([ResponseCodes.err, ErrorCodes.tableFull]);
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError, "Your radio's contact list is full.");
      expect(commands(),
          [CommandCodes.getContacts, CommandCodes.addUpdateContact]);
    });

    test('a guest reply is guest, not an error', () async {
      final future = session.login('guest-pw');
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin(loginSuccess(admin: false, aclPerms: 1));
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.guest);
      expect(session.isAdmin, isFalse);
      expect(session.isLoggedIn, isTrue);
      expect(session.lastError, isNull);
    });

    test('a wrong password is silence: the timeout names both causes',
        () async {
      final future = session.login('wrong');
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin(null);
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError,
          'No reply from the repeater. Check the password and try again.');
      expect(session.busy, isFalse);
    });

    test('a contact list that never finishes is not a password problem',
        () async {
      final future = session.login('admin-pw');
      await transport.settle();
      expect(commands(), [CommandCodes.getContacts]);
      transport.emit([ResponseCodes.contactsStart, 2, 0, 0, 0]);
      transport.emit([ResponseCodes.contact, ...contactPayload(otherKey)]);
      // The radio goes quiet before END_OF_CONTACTS: the silence window
      // (5 s by default) runs out and no login is ever sent.
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError, kContactListTimeoutSentence);
      expect(commands(), [CommandCodes.getContacts]);
      expect(session.busy, isFalse);
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('a zero-hop contact reads as a direct route', () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(repeaterKey, outPathLen: 0x80)]);
      expect(session.describeRoute(), 'Direct (no hops)');
      await answerLogin(loginSuccess(admin: true));
      expect(await future, isTrue);
    });

    test('silence on a learned route also names the route', () async {
      final future = session.login('admin-pw');
      await answerContacts([
        contactPayload(repeaterKey,
            outPathLen: 0x81, outPath: [0x4E, 0x31, 0x92]),
      ]);
      expect(session.describeRoute(), '4E3192');
      await answerLogin(null);
      expect(await future, isFalse);
      expect(session.lastError,
          'No reply from the repeater. Check the password, or reset the route and try again.');
    });

    test('the third unanswered login on a learned route resets the route',
        () async {
      final learned = contactPayload(repeaterKey,
          outPathLen: 0x81, outPath: [0x4E, 0x31, 0x92]);
      for (var attempt = 1; attempt <= 2; attempt++) {
        final future = session.login('admin-pw');
        await answerContacts([learned]);
        await answerLogin(null);
        expect(await future, isFalse);
        expect(session.lastError, contains('reset the route'));
        expect(commands().where((c) => c == CommandCodes.resetPath), isEmpty);
      }
      final future = session.login('admin-pw');
      await answerContacts([learned]);
      await answerLogin(null);
      // The login times out, then the session resets the route itself.
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(transport.writes.last, [CommandCodes.resetPath, ...repeaterKey]);
      transport.emit([ResponseCodes.ok]);
      expect(await future, isFalse);
      expect(session.lastError, kRouteAutoResetSentence);
      expect(session.route?.flood, isTrue);
      expect(session.busy, isFalse);
    });

    test('a login reply clears the unanswered count', () async {
      final learned = contactPayload(repeaterKey,
          outPathLen: 0x81, outPath: [0x4E, 0x31, 0x92]);
      for (var attempt = 1; attempt <= 2; attempt++) {
        final future = session.login('admin-pw');
        await answerContacts([learned]);
        await answerLogin(null);
        expect(await future, isFalse);
      }
      // A rejection is an answer: the streak is over.
      var future = session.login('admin-pw');
      await answerContacts([learned]);
      await answerLogin([PushCodes.loginFail, 0, ...repeaterKey.sublist(0, 6)]);
      expect(await future, isFalse);
      future = session.login('admin-pw');
      await answerContacts([learned]);
      await answerLogin(null);
      expect(await future, isFalse);
      expect(commands().where((c) => c == CommandCodes.resetPath), isEmpty);
    });

    test('LOGIN_FAIL is a rejection', () async {
      final future = session.login('x');
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin([PushCodes.loginFail, 0, ...repeaterKey.sublist(0, 6)]);
      expect(await future, isFalse);
      expect(session.lastError, 'The repeater rejected the login.');
    });

    test('firmware level 0 is a repeater older than v1.9.0', () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin(loginSuccess(admin: true, fwLevel: 0));
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError, kRepeaterFirmwareFloorSentence);
      expect(commands().length, 2, reason: 'nothing further is sent to it');
    });

    test('a short LOGIN_SUCCESS is the companion floor sentence', () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin(
          [PushCodes.loginSuccess, 1, ...repeaterKey.sublist(0, 6)]);
      expect(await future, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError, kCompanionFirmwareFloorSentence);
    });

    test('an existing route renders as named hops', () async {
      final future = session.login('admin-pw');
      await answerContacts([
        contactPayload(repeaterKey, outPathLen: 2, outPath: [0x4E, 0x7A]),
      ]);
      await answerLogin(loginSuccess(admin: true));
      await future;
      expect(session.route?.hops, ['4E', '7A']);
      expect(session.describeRoute(), 'Hill > 7A');
    });

    test('a command while busy is refused without a write', () async {
      final future = session.login('admin-pw');
      await transport.settle();
      expect(session.busy, isTrue);
      expect(await session.resetRoute(), isFalse);
      expect(commands(), [CommandCodes.getContacts]);
      await answerContacts([contactPayload(repeaterKey)]);
      await answerLogin(loginSuccess(admin: true));
      expect(await future, isTrue);
    });
  });

  group('proveAdmin', () {
    test('an ACL reply is the proof', () async {
      await loginAsAdmin();
      final future = session.proveAdmin();
      await answerBinary([
        1, 2, 3, 4, 5, 6, 3, // an admin entry
        7, 7, 7, 7, 7, 7, 1, // a guest entry
      ]);
      expect(await future, isTrue);
      final req = transport.writes.last;
      expect(req, [CommandCodes.sendBinaryReq, ...repeaterKey, 0x05, 0, 0]);
      final proof = session.proof!;
      expect(proof.isProven, isTrue);
      expect(proof.aclEntries, 2);
      expect(proof.aclPerms, 3);
      expect(proof.toWire(), {'login': 'admin', 'acl': true, 'fw_level': 2});
      expect(session.lastError, isNull);
      expect(session.state, RepeaterAdminState.admin);
    });

    test('silence refuses the claim and keeps the admin state', () async {
      await loginAsAdmin();
      final future = session.proveAdmin();
      await answerBinary(null);
      expect(await future, isFalse);
      expect(session.lastError, kAclUnansweredSentence);
      expect(session.proof?.isProven, isFalse);
      expect(session.state, RepeaterAdminState.admin);
      expect(session.busy, isFalse);
    });

    test('before an admin login it is refused without a write', () async {
      expect(await session.proveAdmin(), isFalse);
      expect(session.lastError, 'Log in with the admin password first.');
      expect(transport.writes, isEmpty);
    });
  });

  group('route', () {
    test('resetRoute floods the contact', () async {
      await loginAsAdmin();
      final future = session.resetRoute();
      await transport.settle();
      expect(transport.writes.last, [CommandCodes.resetPath, ...repeaterKey]);
      transport.emit([ResponseCodes.ok]);
      expect(await future, isTrue);
      expect(session.route?.flood, isTrue);
    });

    test('a retained reset reply refuses session retries without throwing',
        () async {
      final learned = contactPayload(repeaterKey,
          outPathLen: 0x81, outPath: [0x4E, 0x31, 0x92]);
      final login = session.login('wrong');
      await answerContacts([learned]);
      await answerLogin(null);
      expect(await login, isFalse);
      expect(session.route?.flood, isFalse);

      final firstReset = session.resetRoute();
      await transport.settle();
      expect(transport.writes.last, [CommandCodes.resetPath, ...repeaterKey]);
      expect(await firstReset, isFalse);
      expect(session.lastError, 'The radio did not confirm the reset.');
      expect(session.busy, isFalse);

      final writesWhileReplyPending = transport.writes.length;
      expect(await session.resetRoute(), isFalse);
      expect(
          session.lastError,
          'The radio is still finishing the previous request. '
          'Wait for its reply, or close Manage and try again.');
      expect(await session.login('admin-pw'), isFalse,
          reason: 'the shared session boundary also refuses other actions');
      expect(transport.writes.length, writesWhileReplyPending,
          reason: 'no retry reaches the occupied connection lane');

      transport.emit([ResponseCodes.ok]);
      await transport.settle();

      final retry = session.resetRoute();
      await transport.settle();
      expect(transport.writes.last, [CommandCodes.resetPath, ...repeaterKey]);
      transport.emit([ResponseCodes.ok]);
      expect(await retry, isTrue);
    });

    test('a scope lease, then its reply debt, refuse a command', () async {
      final lease = await connection.acquireScopeLease(
          admissionWait: const Duration(seconds: 1),
          cancel: ScopeCancelToken());
      expect(lease, isNotNull);
      final before = transport.writes.length;
      expect(await session.login('admin-pw'), isFalse);
      expect(session.lastError, kScopeRadioBusyHint);
      // A command the lease wrote, still owed its reply after the lease
      // ends.
      unawaited(lease!.restore(ContactRecord.parse(
          BufferReader(Uint8List.fromList(contactPayload(repeaterKey))))));
      await transport.settle();
      await lease.release();
      expect(connection.hasScopeReplyDebt, isTrue);
      final owed = transport.writes.length;
      expect(await session.login('admin-pw'), isFalse);
      expect(session.lastError, kScopeRadioBusyHint);
      expect(transport.writes.length, owed);
      expect(owed, before + 1);

      // Once that reply lands the radio is Manage's again.
      transport.emit([ResponseCodes.ok]);
      await transport.settle();
      expect(connection.isScopeRadioBusy, isFalse);
    });

    test('reply debt from ordinary traffic is not a scope request', () async {
      await connection.debugWriteRaw(
          Uint8List.fromList([CommandCodes.getContactByKey, ...repeaterKey]));
      expect(connection.repliesOwedCount, 1);
      expect(connection.hasScopeReplyDebt, isFalse);
      expect(connection.isScopeRadioBusy, isFalse);
    });

    test('PATH_UPDATED re-reads the contact', () async {
      await loginAsAdmin();
      final writes = transport.writes.length;
      transport.emit([PushCodes.pathUpdated, ...repeaterKey]);
      await answerContacts([
        contactPayload(repeaterKey, outPathLen: 1, outPath: [0x7A]),
      ]);
      expect(transport.writes.length, writes + 1);
      expect(session.describeRoute(), '7A');
    });

    test('a PATH_UPDATED during the login is read before the login completes',
        () async {
      final future = session.login('admin-pw');
      await answerContacts([contactPayload(repeaterKey)]);
      await transport.settle();
      // The route arrives while the login is still on the air.
      transport.emit([PushCodes.pathUpdated, ...repeaterKey]);
      await answerLogin(loginSuccess(admin: true));
      // Still logging in: the re-read is on the wire, the sheet has not
      // flipped, and nothing else can be tapped yet.
      expect(session.state, RepeaterAdminState.loggingIn);
      expect(session.busy, isTrue);
      await answerContacts([contactPayload(repeaterKey, outPathLen: 0x80)]);
      expect(await future, isTrue);
      expect(session.state, RepeaterAdminState.admin);
      expect(session.describeRoute(), 'Direct (no hops)');
      expect(session.busy, isFalse);
      expect(commands(), [
        CommandCodes.getContacts,
        CommandCodes.sendLogin,
        CommandCodes.getContacts,
      ]);
      // Nothing left stale: no third contact read follows.
      await transport.settle();
      expect(commands().length, 3);
    });

    test('PATH_UPDATED for another contact is ignored', () async {
      await loginAsAdmin();
      final writes = transport.writes.length;
      transport.emit([PushCodes.pathUpdated, ...otherKey]);
      await transport.settle();
      expect(transport.writes.length, writes);
    });
  });

  group('neighbours', () {
    List<int> page({required int total, required int returned, int fill = 1}) =>
        [
          total & 0xFF,
          total >> 8,
          returned & 0xFF,
          returned >> 8,
          for (var i = 0; i < returned; i++) ...[
            ...List<int>.filled(8, fill + i), 10, 0, 0, 0, 0xFC, // -1.0 dB
          ],
        ];

    int offsetOfLastRequest() {
      final req = transport.writes.last.sublist(33);
      return req[3] | (req[4] << 8);
    }

    test('delayed pages and retries preserve both original hearing times',
        () async {
      await loginAsAdmin();
      var now = 1700000000;
      await withClock(
          Clock(() => DateTime.fromMillisecondsSinceEpoch(now * 1000)),
          () async {
        final first = session.fetchNeighbours();
        await answerBinary(page(total: 2, returned: 1, fill: 0));
        expect(await first, isTrue);
        now += 75;
        final more = session.loadMoreNeighbours();
        await answerBinary(page(total: 2, returned: 1, fill: 2));
        expect(await more, isTrue);
        final module = NeighboursModule();
        final payload = await module.run(session);
        final stamp = payload['fetched_at'] as int;
        final entries = payload['entries'] as List;
        expect(entries.first['prefix'], '0000000000000000');
        expect(entries.last['snr'], -1.0);
        expect(stamp - (entries.first['heard_secs_ago'] as int), 1699999990);
        expect(stamp - (entries.last['heard_secs_ago'] as int), 1700000065);
        now += 45 * 86400;
        expect(await module.run(session), payload);
      });
    });

    test('fetch is one page, load more is the next', () async {
      await loginAsAdmin();
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 25, returned: 10));
      expect(await first, isTrue);
      expect(offsetOfLastRequest(), 0);
      expect(session.neighbours.length, 10);
      expect(session.neighboursTotal, 25);
      expect(session.neighbourPagesFetched, 1);
      expect(session.hasMoreNeighbours, isTrue);
      expect(session.neighbours.first.snrDb, -1.0);
      expect(session.neighboursFetchedAt, isNotNull);

      final second = session.loadMoreNeighbours();
      await answerBinary(page(total: 25, returned: 10, fill: 20));
      expect(await second, isTrue);
      expect(offsetOfLastRequest(), 10);
      expect(session.neighbours.length, 20);
      expect(session.hasMoreNeighbours, isTrue);

      final third = session.loadMoreNeighbours();
      await answerBinary(page(total: 25, returned: 5, fill: 40));
      expect(await third, isTrue);
      expect(offsetOfLastRequest(), 20);
      expect(session.neighbours.length, 25);
      expect(session.neighbourPagesFetched, 3);
      expect(session.hasMoreNeighbours, isFalse);
    });

    test('a zero page ends the list', () async {
      await loginAsAdmin();
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 30, returned: 10));
      await first;
      final more = session.loadMoreNeighbours();
      await answerBinary(page(total: 30, returned: 0));
      expect(await more, isTrue);
      expect(session.neighbours.length, 10);
      expect(session.hasMoreNeighbours, isFalse);
    });

    test('load more before a fetch, or with nothing more, is refused',
        () async {
      await loginAsAdmin();
      final writes = transport.writes.length;
      expect(await session.loadMoreNeighbours(), isFalse);
      expect(transport.writes.length, writes);
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 3, returned: 3));
      await first;
      expect(session.hasMoreNeighbours, isFalse);
      expect(await session.loadMoreNeighbours(), isFalse);
      expect(transport.writes.length, writes + 1);
    });

    test('fetch again starts over from offset 0', () async {
      await loginAsAdmin();
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 25, returned: 10));
      await first;
      final more = session.loadMoreNeighbours();
      await answerBinary(page(total: 25, returned: 10, fill: 20));
      await more;
      final again = session.fetchNeighbours();
      await answerBinary(page(total: 25, returned: 10));
      await again;
      expect(offsetOfLastRequest(), 0);
      expect(session.neighbours.length, 10);
      expect(session.neighbourPagesFetched, 1);
    });

    test('the 30-page brake', () async {
      await loginAsAdmin();
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 1000, returned: 10));
      await first;
      for (var i = 1; i < kNeighbourMaxPages; i++) {
        final more = session.loadMoreNeighbours();
        await answerBinary(page(total: 1000, returned: 10));
        expect(await more, isTrue);
      }
      expect(session.neighbourPagesFetched, kNeighbourMaxPages);
      expect(session.neighbours.length, 300);
      expect(session.hasMoreNeighbours, isFalse);
      final writes = transport.writes.length;
      expect(await session.loadMoreNeighbours(), isFalse);
      expect(transport.writes.length, writes);
    });

    test('silence is a timeout, not old firmware', () async {
      // v1.9.0 or newer is already proven at login, so an unanswered page
      // is the mesh, and the sentence invites a retry.
      await loginAsAdmin();
      final future = session.fetchNeighbours();
      await answerBinary(null);
      expect(await future, isFalse);
      expect(session.lastError, 'No reply from the repeater. Try again.');
      expect(session.hasMoreNeighbours, isFalse);
    });

    test('ERR 1 is a repeater that cannot report neighbours', () async {
      await loginAsAdmin();
      final future = session.fetchNeighbours();
      await transport.settle();
      transport.emit([ResponseCodes.err, 1]);
      expect(await future, isFalse);
      expect(session.lastError,
          "This repeater's firmware cannot report neighbours.");
    });

    test('a failed load more keeps the pages already fetched', () async {
      await loginAsAdmin();
      final first = session.fetchNeighbours();
      await answerBinary(page(total: 25, returned: 10));
      await first;
      final more = session.loadMoreNeighbours();
      await answerBinary(null);
      expect(await more, isFalse);
      expect(session.neighbours.length, 10);
      expect(session.hasMoreNeighbours, isTrue, reason: 'the user may retry');
    });

    test('names resolve through the lookup', () async {
      session.close();
      session = RepeaterAdminSession(
        connection: connection,
        target: target,
        hopBytes: 1,
        neighbourNameFor: (p) => p.startsWith('01') ? 'Valley' : null,
        timeoutMargin: const Duration(milliseconds: 40),
        minTimeout: const Duration(milliseconds: 40),
        maxTimeout: const Duration(milliseconds: 200),
      );
      await loginAsAdmin();
      final future = session.fetchNeighbours();
      await answerBinary(page(total: 1, returned: 1));
      await future;
      expect(session.neighbours.single.name, 'Valley');
    });
  });

  group('abort', () {
    test('dispose mid-login completes the login and clears busy', () async {
      final future = session.login('x');
      await answerContacts([contactPayload(repeaterKey)]);
      await transport.settle();
      transport.emit(sent([0x5A, 0x5A, 0x5A, 0x5A], est: 60000));
      await transport.settle();
      connection.dispose();
      expect(await future, isFalse);
      expect(session.busy, isFalse);
      expect(session.state, RepeaterAdminState.failed);
      expect(session.lastError, 'The radio disconnected.');
    });

    test('close mid-login releases busy and notifies the final state',
        () async {
      final notifications = <(bool, RepeaterAdminState)>[];
      session.addListener(() {
        notifications.add((session.busy, session.state));
      });
      final future = session.login('x');
      await answerContacts([contactPayload(repeaterKey)]);
      await transport.settle();
      transport.emit(sent([0x5A, 0x5A, 0x5A, 0x5A], est: 60000));
      await transport.settle();
      session.close();
      expect(await future, isFalse);
      expect(notifications.last, (false, RepeaterAdminState.failed));
      expect(session.lastError, 'The radio disconnected.');
    });

    test('dispose mid-login completes without touching the notifier', () async {
      final future = session.login('x');
      await answerContacts([contactPayload(repeaterKey)]);
      await transport.settle();
      transport.emit(sent([0x5A, 0x5A, 0x5A, 0x5A], est: 60000));
      await transport.settle();
      session.dispose();
      expect(await future, isFalse);
    });

    test('close after login is idempotent and stops listening', () async {
      await loginAsAdmin();
      session.close();
      session.close();
      expect(session.closed, isTrue);
      final writes = transport.writes.length;
      transport.emit([PushCodes.pathUpdated, ...repeaterKey]);
      await transport.settle();
      expect(transport.writes.length, writes);
    });

    test('timeouts are clamped', () {
      expect(session.timeoutFor(0), const Duration(milliseconds: 40));
      expect(session.timeoutFor(100), const Duration(milliseconds: 140));
      expect(session.timeoutFor(10000), const Duration(milliseconds: 200));
    });
  });
}
