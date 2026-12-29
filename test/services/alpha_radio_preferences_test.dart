import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/log_entry.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/fix_altitude.dart';
import 'package:mesh_mapper/services/meshcore/disc_tracker.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/meshcore/packet_metadata.dart';
import 'package:mesh_mapper/services/meshcore/packet_validator.dart';
import 'package:mesh_mapper/services/meshcore/rx_logger.dart';
import 'package:mesh_mapper/services/meshcore/tx_tracker.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';
import 'package:mesh_mapper/services/meshcore/regional_carpeater_filter.dart';
import 'package:mesh_mapper/services/path_hash_mode_policy.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/permission_disclosure_service.dart';

import 'meshcore/scope_test_support.dart';

void main() {
  test('coordinate disclosure and upgrade match the mapping payload', () {
    final restored = UserPreferences.fromJson({'broadcastCoords': true});
    expect(restored.broadcastCoords, !ServerConfig.isAlpha);
    expect(restored.toJson().containsKey('broadcastCoords'),
        !ServerConfig.isAlpha);
    final details = PermissionDisclosureService.sharingPoints.join(' ');
    expect(details.contains('Broadcast My Coordinates'), !ServerConfig.isAlpha);
    expect(details.contains('Mapping pings omit your coordinates'),
        ServerConfig.isAlpha);
  });
  final car = '004E7A${'AB' * 29}';
  final truck = 'CD' * 32;
  test('one byte is an automatic fallback only, saved choices are independent',
      () {
    for (final raw in [null, 1, 5, '2']) {
      final prefs =
          UserPreferences.fromJson({'pathBytes': raw, 'traceBytes': raw});
      expect(prefs.pathBytes, 3);
      expect(prefs.traceBytes, 4);
    }
    final prefs = const UserPreferences().copyWith(pathBytes: 2, traceBytes: 4);
    expect(UserPreferences.fromJson(prefs.toJson()), prefs);
  });
  test(
      'device, enforcement, reconnect and restore never lose the initial width',
      () async {
    final session = PathWidthSession();
    final writes = <int>[];
    Future<bool> write(int value) async {
      writes.add(value);
      return true;
    }

    session.connect('one', 1);
    expect(await session.apply(3, write), isTrue);
    expect(await session.apply(3, write), isTrue);
    session.connect('one', 3, recovering: true);
    expect(await session.apply(2, write), isTrue);
    expect(await session.apply(3, write), isTrue);
    expect(await session.restore(write), isTrue);
    expect(writes, [3, 2, 3, 1]);
    session.connect('two', 2, recovering: true);
    expect(await session.apply(2, write), isTrue);
    expect(await session.apply(3, write), isTrue);
    expect(await session.restore((_) async => false), isFalse);
    expect(session.original, 2);
    expect(await session.restore(write), isTrue);
    expect(writes.last, 2);
  });
  test('failed writes stay unconfirmed, retry before restoring', () async {
    final session = PathWidthSession()..connect('one', 1);
    expect(await session.apply(3, (_) async => false), isFalse);
    expect(session.current, isNull);
    expect(await session.restore((width) async => width == 1), isTrue);
  });
  test('Path Bytes waits for the companion reply and sends only command 61',
      () {
    onScopeClock(ScopeRadio.new, (async, radio, conn) {
      bool? applied;
      conn.applyPathWidth(3, () => true).then((ok) => applied = ok);
      async.flushMicrotasks();
      expect(applied, isNull);
      expect(radio.writes.single, [CommandCodes.setPathHashMode, 0, 2]);
      radio.emit([ResponseCodes.ok]);
      async.flushMicrotasks();
      expect(applied, isTrue);
      conn.applyPathWidth(1, () => true).then((ok) => applied = ok);
      async.flushMicrotasks();
      expect(radio.writes.last, [CommandCodes.setPathHashMode, 0, 0]);
      radio.emit([ResponseCodes.err, 1]);
      async.flushMicrotasks();
      expect(applied, isFalse);
      expect(radio.writes, hasLength(2));
    });
  });
  for (final hop in [0, 0xcd]) {
    test(
        'personal hop $hop passes through TX and RX without crediting either car',
        () async {
      final group = MappingCodec.fixture.encode('AAAAAAAAAA', 100).group;
      PacketMetadata packet(int first, int last) =>
          PacketMetadata.fromRawPacket(
              raw: Uint8List.fromList([0x19, 2, first, last, ...group]),
              snr: 12,
              rssi: -20);
      final tx = TxTracker()
        ..carpeaterKeys = [car, truck]
        ..startTracking(payload: group);
      await tx.handlePacket(packet(hop, 0xbb));
      await tx.handlePacket(packet(hop, 0xcd));
      await tx.handlePacket(packet(hop, 0));
      expect(tx.repeaters.keys, ['BB']);
      expect(tx.repeaters.values.single.snr, isNull);
      tx.stopTracking();
      final validator = PacketValidator(
          allowedChannels: const {}, codec: MappingCodec.fixture);
      final heard = <RxObservation>[];
      final rx = RxLogger(
          onObservation: heard.add,
          onRxEntry: (_) async {},
          getGpsLocation: () =>
              (lat: 40, lon: -70, altitude: const FixAltitude.unknown()))
        ..carpeaterKeys = [car, truck]
        ..startWardriving();
      expect(await rx.handlePacket(packet(0xbb, hop), validator), isTrue);
      expect(await rx.handlePacket(packet(0xcd, hop), validator), isFalse);
      expect(await rx.handlePacket(packet(0, hop), validator), isFalse);
      expect(heard.single.repeaterId, 'BB');
      expect(heard.single.snr, isNull);
      await rx.stopWardriving();
    });
  }

  if (!ServerConfig.isAlpha) return;

  test(
      'upgrade restores only enabled full keys and never resurrects a forgotten key',
      () {
    for (final enabled in [true, false]) {
      final prefs = UserPreferences.fromJson({
        'ignoreCarpeater': enabled,
        'carpeaterPublicKey': car.toLowerCase(),
      });
      expect(prefs.savedCarpeaters, enabled ? {car: ''} : {});
      expect(prefs.dormantCarpeater, enabled ? null : car);
      final saved = prefs.copyWith(
          savedCarpeaters: {car: 'Car', truck: 'Truck'},
          clearCarpeaterPublicKey: true);
      expect(UserPreferences.fromJson(saved.toJson()), saved);
      final empty = saved.copyWith(savedCarpeaters: {});
      expect(UserPreferences.fromJson(empty.toJson()).savedCarpeaters, isEmpty);
    }
  });

  test('all personal keys are excluded from the shared drop list', () {
    final other = 'EF' * 32;
    final f = RegionalCarpeaterFilter(
        keys: [car, truck, other], ownKeys: [car, truck]);
    expect(f.dropSet, {other});
    expect(f.matchesHop('CD'), isFalse);
  });

  test('both parked keys go on every live sign-in and transfer only', () async {
    final sent = <Map<String, dynamic>>[];
    final api = ApiService(client: MockClient((request) async {
      sent.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response('{"success":false}', 200);
    }));
    api.carpeaterKeys = [car, truck, car.toLowerCase()];
    for (final zone in ['YOW', 'YOW', 'YYZ']) {
      await api.requestAuth(
          reason: 'connect',
          publicKey: 'DD' * 32,
          iataCode: zone,
          lat: 45,
          lon: -75);
      expect(sent.last['carpeaters'], [car, truck]);
      expect(sent.last.containsKey('carpeater'), isFalse);
    }
    await api.requestAuth(
        reason: 'register',
        publicKey: 'DD' * 32,
        lat: 45,
        lon: -75,
        offlineMode: true,
        skipSessionStore: true);
    expect(sent.last.containsKey('carpeaters'), isFalse);
  });

  for (final width in [1, 2, 3]) {
    test(
        'Discovery width $width preserves leading zeros and full-key collisions',
        () {
      final tracker = DiscTracker(
          hopBytes: width, shouldIgnoreRepeater: (key) => key == car);
      tracker.startTracking(tag: Uint8List(4));
      Uint8List packet(int tail) => Uint8List.fromList([
            0,
            DiscoveryConstants.discoverRespFlag |
                DiscoveryConstants.nodeTypeRepeater,
            20,
            0,
            0,
            0,
            0,
            0,
            0x4e,
            0x7a,
            ...List.filled(29, tail),
          ]);
      expect(tracker.handlePacket(packet(0xab), 7, -85), isFalse);
      expect(tracker.handlePacket(packet(1), 2, -85), isTrue);
      expect(tracker.handlePacket(packet(2), 5, -85), isTrue);
      expect(tracker.handlePacket(packet(1), 4, -85), isTrue);
      final nodes = tracker.stopTracking();
      expect(nodes.map((n) => n.repeaterId), ['004E7A', '004E7A']);
      expect(nodes.map((n) => n.localSnr), [4, 5]);
    });
  }

  test('offline Discovery keeps legacy ids only when the full key is missing',
      () {
    DiscoveredNodeEntry entry(String? key) => DiscoveredNodeEntry(
        repeaterId: '00',
        pubkeyHex: key,
        nodeType: 'REPEATER',
        localSnr: 0,
        localRssi: -80,
        remoteSnr: 0);
    expect(entry(car.toLowerCase()).repeaterId, '004E7A');
    expect(entry(null).repeaterId, '00');
  });
}
