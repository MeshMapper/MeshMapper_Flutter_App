import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/services/custom_api_service.dart';
import 'package:mesh_mapper/services/server_config.dart';

/// The custom third-party endpoint gets the same items MeshMapper accepted,
/// enriched with contact and iata, minus the auto_mode stamp, which is
/// MeshMapper analytics. The radio configuration tag is a fact about the ping
/// and is kept. DEFER items pass through unchanged.

void main() {
  ({CustomApiService svc, Future<List<Map<String, dynamic>>> sent}) build([
    UserPreferences preferences = const UserPreferences(
      customApiEnabled: true,
      customApiUrl: 'https://example.test/wardrive',
      customApiKey: 'k',
      customApiIncludeContact: true,
    ),
  ]) {
    final sent = Completer<List<Map<String, dynamic>>>();
    final svc = CustomApiService(
      prefsGetter: () => preferences,
      client: MockClient((request) async {
        final body = json.decode(request.body) as Map<String, dynamic>;
        sent.complete((body['data'] as List).cast<Map<String, dynamic>>());
        return http.Response('{}', 200);
      }),
    )
      ..contactGetter = (() => 'D873B1F2')
      ..iataGetter = (() => 'YOW');
    addTearDown(svc.dispose);
    return (svc: svc, sent: sent.future);
  }

  for (final source in ['online', 'offline']) {
    test('a completed empty Discovery keeps its subtype ($source)', () async {
      final drop = ApiQueueItem.fromDiscDrop(
        latitude: 45,
        longitude: -75,
        timestamp: 1757400000,
        externalAntenna: false,
        autoMode: 'passive',
      );
      final row = source == 'offline' ? drop.recordingRow()! : drop.toApiJson();
      expect(row['type'], 'DISC');
      expect(row['repeater_id'], 'None');
      expect(row['timestamp'], 1757400000);
      expect(row, isNot(contains('public_key')));
      final endpoint = build();
      var sent = false;
      endpoint.sent.then((_) => sent = true);
      endpoint.svc.forwardPings([row], source: source);
      if (ServerConfig.isAlpha) {
        await Future<void>.delayed(Duration.zero);
        expect(sent, isFalse);
      } else {
        final items = await endpoint.sent.timeout(const Duration(seconds: 5));
        expect(items.single['type'], 'DISC');
        expect(items.single['repeater_id'], 'None');
        expect(items.single, isNot(contains('auto_mode')));
      }
    });
  }

  if (ServerConfig.isAlpha) {
    test('Alpha cannot forward a mixed drive even with Live preferences', () async {
      ServerConfig.useLive();
      expect(ServerConfig.isDev, isTrue);
      final endpoint = build();
      var sent = false;
      endpoint.sent.then((_) => sent = true);
      for (final source in ['online', 'offline']) {
        endpoint.svc.forwardPings([
          for (final type in ['TX', 'RX', 'DISC', 'SCOPES', 'DEFER', 'TRACE'])
            {'type': type, 'lat': 45, 'lon': -75},
        ], source: source);
      }
      await Future<void>.delayed(Duration.zero);
      expect(sent, isFalse);
    });
    // The remaining tests exercise the Live-only forwarding contract.
    return;
  }

  for (final (label, sharingPreference, sharesContact) in [
    ('missing', <String, Object?>{}, true),
    ('true', {'customApiIncludeContact': true}, true),
    ('false', {'customApiIncludeContact': false}, false),
    ('string false', {'customApiIncludeContact': 'false'}, false),
    ('integer zero', {'customApiIncludeContact': 0}, false),
    ('explicit null', {'customApiIncludeContact': null}, false),
  ]) {
    test('Live forwards and persists the contact choice for $label', () async {
      ServerConfig.useLive();
      addTearDown(ServerConfig.resetForTest);
      final preferences = UserPreferences.fromJson({
        'customApiEnabled': true,
        'customApiUrl': 'https://example.test/wardrive',
        'customApiKey': 'synthetic-forwarding-key',
        ...sharingPreference,
      });
      final forwarded = build(preferences);
      forwarded.svc.forwardPings([
        {'type': 'TX'}
      ]);
      final items = await forwarded.sent.timeout(const Duration(seconds: 5));
      expect(items.single, {
        'type': 'TX',
        'iata': 'YOW',
        if (sharesContact) 'contact': 'D873B1F2',
      });

      final saved =
          jsonDecode(jsonEncode(preferences.toJson())) as Map<String, dynamic>;
      expect(saved['customApiIncludeContact'], sharesContact);
      expect(saved['customApiEnabled'], isTrue);
      expect(saved['customApiUrl'], 'https://example.test/wardrive');
      expect(saved['customApiKey'], 'synthetic-forwarding-key');

      final restored = build(UserPreferences.fromJson(saved));
      restored.svc.forwardPings(
        [
          {'type': 'TX'}
        ],
        source: 'offline',
        contactOverride: 'AABBCCDD',
      );
      final restoredItems =
          await restored.sent.timeout(const Duration(seconds: 5));
      expect(restoredItems.single, {
        'type': 'TX',
        'iata': 'YOW',
        if (sharesContact) 'contact': 'AABBCCDD',
      });
    });
  }

  test('auto_mode is stripped from every forwarded item', () async {
    final t = build();
    t.svc.forwardPings([
      {'type': 'TX', 'lat': 45.0, 'lon': -75.0, 'auto_mode': 'active'},
      {'type': 'RX', 'lat': 45.0, 'lon': -75.0, 'auto_mode': 'passive'},
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent.length, 2);
    for (final item in sent) {
      expect(item.containsKey('auto_mode'), isFalse);
      expect(item['contact'], 'D873B1F2');
      expect(item['iata'], 'YOW');
    }
  });

  test('radio_freq is kept on every forwarded item', () async {
    final t = build();
    t.svc.forwardPings([
      {
        'type': 'TX',
        'lat': 45.0,
        'lon': -75.0,
        'radio_freq': '910.525,62.5,7,5',
        'auto_mode': 'active'
      },
      {
        'type': 'DEFER',
        'lat': 45.0,
        'lon': -75.0,
        'held': 'tx',
        'radio_freq': '910.525,62.5,7,5'
      },
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent.length, 2);
    for (final item in sent) {
      expect(item['radio_freq'], '910.525,62.5,7,5');
      expect(item.containsKey('auto_mode'), isFalse);
    }
  });

  test('a DEFER passes through with only contact and iata added', () async {
    final t = build();
    t.svc.forwardPings([
      {
        'type': 'DEFER',
        'lat': 45.26974,
        'lon': -75.77746,
        'timestamp': 1757400000,
        'held': 'tx',
      },
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent.single, {
      'type': 'DEFER',
      'lat': 45.26974,
      'lon': -75.77746,
      'timestamp': 1757400000,
      'held': 'tx',
      'contact': 'D873B1F2',
      'iata': 'YOW',
    });
  });

  test(
      'a SCOPES item forwards with the rest of the batch, contact and iata '
      'added, auto_mode absent, fields otherwise unchanged', () async {
    final t = build();
    t.svc.forwardPings([
      {
        'type': 'SCOPES',
        'public_key':
            'A3B2C1D4E5F6A7B8C9D0E1F2A3B4C5D6E7F8A9B0C1D2E3F4A5B6C7D8E9F0A1B2',
        'scopes': ['ROOM1', '*'],
        'timestamp': 1757400000,
        'lat': 45.26974,
        'lon': -75.77746,
      },
      {'type': 'DISC', 'lat': 45.0, 'lon': -75.0, 'auto_mode': 'passive'},
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent, hasLength(2));
    final scopesItem = sent.firstWhere((p) => p['type'] == 'SCOPES');
    expect(scopesItem, {
      'type': 'SCOPES',
      'public_key':
          'A3B2C1D4E5F6A7B8C9D0E1F2A3B4C5D6E7F8A9B0C1D2E3F4A5B6C7D8E9F0A1B2',
      'scopes': ['ROOM1', '*'],
      'timestamp': 1757400000,
      'lat': 45.26974,
      'lon': -75.77746,
      'contact': 'D873B1F2',
      'iata': 'YOW',
    });
  });

  test('the caller\'s list is not mutated', () async {
    final t = build();
    final original = [
      {'type': 'TX', 'lat': 45.0, 'lon': -75.0, 'auto_mode': 'active'},
    ];
    t.svc.forwardPings(original);
    await t.sent.timeout(const Duration(seconds: 5));
    expect(original.single['auto_mode'], 'active');
  });

  test('a bare altitude is stripped from a forwarded item, nothing else is',
      () async {
    final t = build();
    t.svc.forwardPings([
      {
        'type': 'TX',
        'lat': 45.0,
        'lon': -75.0,
        'altitude': 84,
        'altitude_acc': 5,
        'noisefloor': -103,
      },
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent.single.containsKey('altitude'), isFalse);
    expect(sent.single.containsKey('altitude_acc'), isFalse);
    expect(sent.single['noisefloor'], -103);
  });

  test('the altitude trio is kept on every forwarded item', () async {
    final t = build();
    t.svc.forwardPings([
      {
        'type': 'TX',
        'lat': 45.0,
        'lon': -75.0,
        'altitude': 84,
        'altitude_ref': 'msl',
        'altitude_acc': 6,
        'auto_mode': 'active',
      },
    ]);
    final sent = await t.sent.timeout(const Duration(seconds: 5));
    expect(sent.single['altitude'], 84);
    expect(sent.single['altitude_ref'], 'msl');
    expect(sent.single['altitude_acc'], 6);
  });

  for (final source in ['online', 'offline']) {
    test('the wire tag and ping counter are never forwarded ($source)',
        () async {
      ServerConfig.useLive();
      addTearDown(ServerConfig.resetForTest);
      final t = build();
      final original = [
        {
          'type': 'TX',
          'lat': 45.0,
          'lon': -75.0,
          'timestamp': 1757400000,
          'heard_repeats': '4e(11.5)',
          'ping_counter': 7,
          'wire_tag': 'Kp3x',
          'radio_freq': '910.525,62.5,7,5',
        },
        {'type': 'RX', 'lat': 45.0, 'lon': -75.0, 'timestamp': 1757400001},
      ];
      t.svc.forwardPings(original, source: source);
      final sent = await t.sent.timeout(const Duration(seconds: 5));
      expect(sent, [
        {
          'type': 'TX',
          'lat': 45.0,
          'lon': -75.0,
          'timestamp': 1757400000,
          'heard_repeats': '4e(11.5)',
          'radio_freq': '910.525,62.5,7,5',
          'contact': 'D873B1F2',
          'iata': 'YOW',
        },
        {
          'type': 'RX',
          'lat': 45.0,
          'lon': -75.0,
          'timestamp': 1757400001,
          'contact': 'D873B1F2',
          'iata': 'YOW',
        },
      ]);
      // The queue still needs both to settle the upload with MeshMapper.
      expect(original.first['ping_counter'], 7);
      expect(original.first['wire_tag'], 'Kp3x');
    });
  }

  test('credentials, proofs and server identifiers are never forwarded',
      () async {
    ServerConfig.useLive();
    addTearDown(ServerConfig.resetForTest);
    final forwarded = build();
    forwarded.svc.forwardPings([
      {
        'type': 'RX',
        'lat': 1.0,
        'lon': 2.0,
        'timestamp': 3,
        for (final name in CustomApiService.privateFields) name: 'private',
      }
    ]);
    final item =
        (await forwarded.sent.timeout(const Duration(seconds: 5))).single;
    expect(item.keys.toSet().intersection(CustomApiService.privateFields),
        isEmpty);
    expect(json.encode(item), isNot(contains('private')));
    expect(item['type'], 'RX');
    expect(item['timestamp'], 3);
  });
}
