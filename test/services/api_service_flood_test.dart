import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/carpeater_report.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/app_auth/enrollment_client.dart';
import 'package:mesh_mapper/services/app_auth/grant_coordinator.dart';
import 'package:mesh_mapper/services/app_auth/mapping_authorization.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';

class _Signed extends MappingAuthorization {
  _Signed(this.answer) : super(() => null);
  final http.Response Function(Map<String, dynamic>) answer;

  @override
  String? ownerFor(String id, String radio) => 'test-owner';

  @override
  Future<http.Response> post(String route, Map<String, dynamic> body,
          {bool Function()? stillCurrent,
          String? operationId,
          bool Function(Map<String, Object?>)? acceptSession,
          AuthScope scope = AuthScope.mapping,
          String? text,
          Future<void> Function(Grant grant)? leaving,
          Future<void> Function()? stayed,
          bool ended = false,
          bool openDrive = false}) async =>
      answer(body);
}

void main() {
  final key = 'ab' * 32;
  late Map<String, dynamic> request;
  late Map<String, dynamic> reply;
  var now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  setUp(() {
    reply = {
      'success': true,
      'session_id': 'YOW-20261228-0001',
      'rx_allowed': true,
      'tx_allowed': true,
      'grp_data_app_id': 0x01D0,
      'zone': <String, dynamic>{'code': 'YOW', 'wardriving_scope': 'east'},
      'min_mode_interval': 15,
      'min_flood_interval': 30,
      'hop_bytes': 2,
      'flood_disabled': false,
      'flood_scope': 'east',
      'scopes': ['#*'],
    };
  });
  http.Response answer(Map<String, dynamic> body) {
    request = body;
    ++now;
    return http.Response(jsonEncode({...reply, 'expires_at': now + 300}), 200,
        headers: {
          'date': HttpDate.format(
              DateTime.fromMillisecondsSinceEpoch(now * 1000, isUtc: true))
        });
  }

  ApiService create({bool signed = false, bool capable = true}) {
    final api = ApiService(
      mappingCapable: () => capable,
      client: MockClient((r) async => answer(jsonDecode(r.body))),
      installation: signed ? _Signed(answer) : null,
      reservations:
          TagReservations(load: (_) async => null, save: (_, __) async {}),
      elapsed: () => 100,
    );
    addTearDown(api.dispose);
    return api;
  }

  Future<Map<String, dynamic>?> connect(ApiService api,
          {bool? flood,
          String? scope,
          String? member = 'YOW',
          bool offline = false,
          bool register = false}) =>
      api.requestAuth(
          reason: register ? 'register' : 'connect',
          publicKey: key,
          lat: 45,
          lon: -75,
          iataCode: member,
          requestFlood: flood,
          floodScope: scope,
          offlineMode: offline,
          skipSessionStore: offline);

  test('legacy and offline omit intent, direct differs from incapable radio',
      () async {
    final api = create();
    await connect(api);
    expect(request.containsKey('request_flood'), isFalse);
    expect(api.txAllowed, isTrue);
    await connect(api, flood: false, scope: 'old');
    expect(request['request_flood'], isFalse);
    expect(request.containsKey('flood_scope'), isFalse);
    expect(request.containsKey('rx_only'), isFalse);
    expect(api.txAllowed, isFalse);
    await connect(api, flood: true, offline: true, scope: 'old');
    expect(request.containsKey('request_flood'), isFalse);
    expect(request.containsKey('flood_scope'), isFalse);
    await connect(create(capable: false), flood: true);
    expect(request['rx_only'], isTrue);
    expect(request['request_flood'], isTrue);
  });

  if (ServerConfig.isAlpha) {
    test('signed report changes target the confirmed origin, never the saved list', () async {
      final api = create(signed: true);
      final car = 'EF' * 32;
      Map<String, dynamic> row(String region, bool withdrawn) => {
        'key': car.toLowerCase(), 'region': region, 'withdrawn': withdrawn,
        'remains_filtered': true,
      };
      reply['zone']['group'] = {
        'code': 'ONQC', 'members': ['YOW', 'YGK'],
      };
      reply['my_carpeater_reports'] = [row('YGK', false), row('YOW', false)];
      await connect(api, flood: false);
      expect(request['carpeaters'], isEmpty);
      final prior = api.myCarpeaterReports.first;
      expect(prior.region, 'YGK');
      Future<void> change(CarpeaterReport report) async {
        await api.requestAuth(reason: 'connect', publicKey: key,
            lat: 45, lon: -75, iataCode: 'YOW', requestFlood: false,
            changeCarpeaterReport: report);
      }
      api.carpeaterKeys = [car];
      reply['my_carpeater_reports'] = [row('YGK', true), row('YOW', false)];
      await change(prior);
      expect(request['carpeater_change'], {
        'action': 'withdraw', 'key': car, 'region': 'YGK',
      });
      expect(request.containsKey('carpeaters'), isFalse);
      expect(request['request_flood'], isFalse);
      final withdrawn = prior.confirmation(api.myCarpeaterReports)!;
      expect(withdrawn.remainsFiltered, isTrue);
      expect(api.carpeaterKeys, [car]);
      await expectLater(change(prior), throwsA(isA<GrantFailure>()));
      api.carpeaterKeys = const [];
      reply['my_carpeater_reports'] = [row('YGK', false), row('YOW', false)];
      await change(withdrawn);
      expect(request['carpeater_change'], {
        'action': 'restore', 'key': car, 'region': 'YGK',
      });
      expect(request.containsKey('carpeaters'), isFalse);
      expect(withdrawn.confirmation(api.myCarpeaterReports)?.withdrawn, isFalse);
      final restored = api.myCarpeaterReports.first;
      reply.remove('my_carpeater_reports');
      await change(restored);
      expect(restored.confirmation(api.myCarpeaterReports), isNull);
      expect(api.myCarpeaterReports, isEmpty);
    });

    test('unsigned, ambiguous or missing report rows cannot authorize changes', () async {
      final row = {'key': 'AB' * 32, 'region': 'YOW',
          'withdrawn': false, 'remains_filtered': true};
      final rows = [row, row, {...row, 'region': ''}, {...row, 'withdrawn': 0}];
      expect(CarpeaterReport.parse(rows), isEmpty);
      final api = create();
      reply['my_carpeater_reports'] = [row];
      await connect(api, flood: false);
      expect(api.myCarpeaterReports, isEmpty);
      await expectLater(api.requestAuth(reason: 'connect', publicKey: key,
          lat: 45, lon: -75, changeCarpeaterReport: CarpeaterReport.parse([row]).single),
          throwsA(isA<GrantFailure>()));
    });
  }

  for (final signed in [false, true]) {
    group(signed ? 'signed' : 'App key', () {
      if (ServerConfig.isAlpha) {
        test('direct sessions report both cars and refresh only changed path policy',
            () async {
          final api = create(signed: signed);
          final cars = ['AB' * 32, 'CD' * 32];
          api.carpeaterKeys = cars;
          final changes = <int>[];
          api.onPathPolicyChanged = () => changes.add(api.apiHopBytes);
          reply['tx_allowed'] = false;
          reply['flood_disabled'] = true;
          reply['flood_scope'] = null;
          await connect(api, flood: false, register: true);
          expect(request['carpeaters'], cars);
          expect(api.apiHopBytes, 2);
          reply['zone']['code'] = 'YYZ';
          reply['session_id'] = 'YYZ-20261228-0002';
          await connect(api, flood: false, member: 'YYZ');
          expect(request['carpeaters'], cars);
          reply.remove('zone');
          for (final width in [2, 3, 3, 1, 1]) {
            reply['hop_bytes'] = width;
            await api.sendHeartbeat(lat: 45, lon: -75);
            expect(request.containsKey('carpeaters'), isFalse);
          }
          expect(changes, [3, 1]);
          expect(api.enforceHopBytes, isFalse);
          await connect(api, flood: false, offline: true);
          expect(request.containsKey('carpeaters'), isFalse);
        });
      }

      test('fixed policy and personal choice remain separate on registration',
          () async {
        final api = create(signed: signed);
        await connect(api, flood: true, register: true);
        expect(request['request_flood'], isTrue);
        expect(request.containsKey('flood_scope'), isFalse);
        expect(api.wardrivingScope, 'east');
        expect(api.floodScope, 'east');
        expect(api.minFloodInterval, 30);
        expect(api.minModeInterval, 15);
        reply['zone']['wardriving_scope'] = null;
        reply['flood_scope'] = 'west';
        await connect(api, flood: true, scope: '#West');
        expect(request['flood_scope'], 'west');
        expect(api.wardrivingScopeKnown, isTrue);
        expect(api.wardrivingScope, isNull);
        expect(api.floodScope, 'west');
        expect(api.scopes, ['#*']);
        await api.requestAuth(
            reason: 'disconnect', publicKey: key, keepPolicy: true);
        expect(request.containsKey('request_flood'), isFalse);
        expect(api.floodScope, isNull);
        expect(api.txAllowed, isFalse);
      });

      test('unknown, missing or mismatched grants never use legacy names',
          () async {
        final api = create(signed: signed);
        reply['zone'].remove('wardriving_scope');
        await connect(api, flood: true, scope: 'east');
        expect(api.wardrivingScopeKnown, isFalse);
        expect(api.txAllowed, isFalse);
        reply['zone']['wardriving_scope'] = null;
        await connect(api, flood: true, scope: 'west');
        expect(api.floodScope, isNull);
        expect(api.txAllowed, isFalse);
        reply['zone']['wardriving_scope'] = 'east';
        reply['flood_scope'] = '#*';
        await connect(api, flood: true);
        expect(api.txAllowed, isFalse);
        reply['flood_disabled'] = true;
        reply['zone'].remove('wardriving_scope');
        reply['tx_allowed'] = false;
        reply['reason'] = 'flood_disabled';
        await connect(api, flood: true);
        expect(api.floodReason, 'flood_disabled');
        expect(api.floodDisabled, isTrue);
        expect(api.apiHopBytes, 2);
      });

      test('a personal choice never crosses members, even with the same grant',
          () async {
        final api = create(signed: signed);
        reply['zone'] = {
          'code': 'YGK',
          'wardriving_scope': null,
          'group': {
            'code': 'ONQC',
            'members': ['YOW', 'YGK']
          }
        };
        await connect(api, flood: true, scope: 'east');
        expect(api.rxAllowed, isTrue);
        expect(api.floodScope, isNull);
        expect(api.txAllowed, isFalse);
        await connect(api, flood: true, scope: 'east', member: null);
        expect(request['request_flood'], isFalse);
        expect(request.containsKey('flood_scope'), isFalse);
        await connect(api, flood: true, scope: 'east', member: 'ygk');
        expect(api.floodScope, 'east');
      });

      test('activity updates timing and withdraws without reacquiring',
          () async {
        final api = create(signed: signed);
        await connect(api, flood: true);
        reply.remove('zone');
        reply['wardriving_scope'] = 'east';
        reply['min_flood_interval'] = 120;
        reply['hop_bytes'] = 3;
        await api.sendHeartbeat(lat: 45, lon: -75);
        expect(request.containsKey('request_flood'), isFalse);
        expect(api.minFloodInterval, 120);
        expect(api.apiHopBytes, 3);
        expect(api.txAllowed, isTrue);
        reply['tx_allowed'] = false;
        reply['reason'] = 'zone_full';
        reply['flood_scope'] = null;
        await api.sendHeartbeat(lat: 45, lon: -75);
        expect(api.floodReason, 'zone_full');
        expect(api.floodScope, isNull);
        expect(api.txAllowed, isFalse);
        reply['tx_allowed'] = true;
        reply.remove('reason');
        reply['flood_scope'] = 'east';
        await api.sendHeartbeat(lat: 45, lon: -75);
        expect(api.txAllowed, isFalse);
      });
    });
  }

  test('signed transfer follows a common group while preserving the holder',
      () async {
    final api = create(signed: true);
    await connect(api, flood: true);
    final old = api.permit(key);
    reply['zone'] = {
      'code': 'YGK',
      'wardriving_scope': 'west',
      'group': {
        'code': 'ONQC',
        'members': ['YOW', 'YGK']
      }
    };
    reply['flood_scope'] = 'west';
    await connect(api, flood: true);
    expect(old.allowed(), isFalse);
    expect(api.sessionOrigin, 'YOW');
    expect(api.floodScope, 'west');
    expect(api.permit(key, action: RadioAction.direct).allowed(), isTrue);
    reply['zone']['code'] = 'ABC';
    await expectLater(connect(api, flood: true), throwsA(isA<GrantFailure>()));
  });
}
