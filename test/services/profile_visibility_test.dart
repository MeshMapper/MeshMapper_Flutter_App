import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/profile_visibility.dart';
import 'package:mesh_mapper/services/server_config.dart';

void main() {
  final a = 'AB' * 32;
  final b = 'CD' * 32;
  final target = (account: null, radio: a);
  final linked = (account: 7, radio: a);
  final scoped = <ServerEnvironment, Map<String, String>>{};
  ProfileRequests open(
          {bool legacy = true,
          ServerEnvironment env = ServerEnvironment.dev}) =>
      ProfileRequests(
          migrate: legacy,
          saved: scoped[env],
          persist: (data) async {
            scoped[env] = data;
          });
  setUp(scoped.clear);

  test('new and old Off uploads need no proof or new visibility', () {
    final state = open(legacy: false);
    expect(state.explained, isTrue);
    expect(state.held(a), isFalse);
    expect(state.pending(target), VisibilityIntent.read);
  });
  test('migration survives restart but never crosses radios or environments',
      () async {
    final state = open();
    expect(state.held(a), isTrue);
    expect(state.held(a.substring(0, 8)), isTrue);
    expect(state.explained, isFalse);
    await state.rememberNotice();
    final restarted = open();
    expect(restarted.explained, isTrue);
    expect(restarted.pending(target), VisibilityIntent.migrate);
    await restarted.declineMigration(a.toLowerCase());
    expect(open().held(a), isFalse);
    expect(open().held(b), isTrue);
    expect(open(env: ServerEnvironment.live).held(a), isTrue);
    expect(open(env: ServerEnvironment.live).explained, isFalse);
  });
  test(
      'explicit Private survives migration opt-out and sign-out, scoped to the account',
      () async {
    final state = open();
    await state.request(linked, VisibilityIntent.hide, [a, b]);
    await state.declineMigration(a);
    await state.declineMigration(b);
    expect(open().held(a), isTrue);
    expect(open().held(b), isTrue);
    expect(open().pending((account: 8, radio: a)), VisibilityIntent.read);
    await open().confirmed((account: 8, radio: a), VisibilityIntent.hide);
    expect(open().held(a), isTrue);
    await open().confirmed(linked, VisibilityIntent.hide);
    expect(open().held(a), isFalse);
    expect(open().held(b), isFalse);
  });
  test('pending Public does not block uploads or supersede pending Private',
      () async {
    final state = open();
    await state.request(target, VisibilityIntent.hide, []);
    await state.declineMigration(a);
    expect(open().held(a), isTrue);
    await expectLater(
        state.request(target, VisibilityIntent.publish, []), throwsStateError);
    await state.confirmed(target, VisibilityIntent.hide);
    await state.request(target, VisibilityIntent.publish, []);
    expect(open().pending(target), VisibilityIntent.publish);
    expect(open().held(a), isFalse);
  });
  test('a newly linked radio clears its own hold only after a private read',
      () async {
    final state = open(legacy: false);
    await state.request(target, VisibilityIntent.hide, []);
    await state.request((account: null, radio: b), VisibilityIntent.hide, []);
    await state.confirmed(linked, VisibilityIntent.read);
    expect(state.held(a), isTrue);
    await state.confirmed((account: 7, radio: null), VisibilityIntent.read,
        private: true);
    expect(state.held(a), isTrue);
    await state.confirmed(linked, VisibilityIntent.read, private: true);
    expect(open(legacy: false).held(a), isFalse);
    expect(open(legacy: false).held(b), isTrue);
  });

  test('failed durable release keeps the hold', () async {
    final state = ProfileRequests(
        migrate: true, persist: (_) async => throw StateError('disk'));
    await expectLater(state.declineMigration(a), throwsStateError);
    expect(state.held(a), isTrue);
  });
  final calls = <http.Request>[];
  var nonce = '1' * 64;
  var owner = a;
  var status = 200;
  var visibility = 'private';
  var legacyServer = false;
  late PortalAccountService service;
  setUp(() {
    calls.clear();
    nonce = '1' * 64;
    status = 200;
    owner = a;
    legacyServer = false;
    visibility = 'private';
  });
  Future<void> init({bool signed = false}) async {
    service = PortalAccountService(
        store: InMemoryTokenStore()..token = signed ? 'd' * 64 : null,
        client: MockClient((req) async {
          calls.add(req);
          final action = req.url.queryParameters['action'];
          if (action == 'me') {
            return http.Response(
                jsonEncode({
                  'ok': true,
                  'user': {'id': 7, 'username': 'mapper'}
                }),
                200);
          }
          if (legacyServer) return http.Response('Unknown action', 404);
          if (action == 'visibility_nonce') {
            return http.Response(
                jsonEncode({'nonce': nonce, 'expires_at': 1900000000}), 200);
          }
          final account = req.headers.containsKey('authorization');
          return http.Response(
              jsonEncode({
                'ok': true,
                'scope': account ? 'account' : 'radio',
                'account_id': account ? 7 : null,
                'pubkey': owner,
                'visibility': visibility,
                'overview': {
                  'points': 10,
                  'weekly': 3,
                  'grid': 7,
                  'awards': [
                    {'name': 'First drive'}
                  ]
                },
                'rankings': [
                  {
                    'board': 'Global',
                    'period': 'All time',
                    'points': 10,
                    'rank': 2,
                    'as_of': 1800000000,
                    'eligible': true
                  },
                  {
                    'board': 'YOW',
                    'period': 'Weekly',
                    'points': 3,
                    'rank': null,
                    'as_of': 1800000000,
                    'eligible': false
                  }
                ]
              }),
              status);
        }));
    await service.init();
    if (signed) await service.refreshMe(force: true);
    calls.clear();
  }

  test(
      'radio signs raw challenge in provider, never sends bearer, preserves a prior Public choice',
      () async {
    await init(signed: true);
    visibility = 'public';
    final profile = await service.visibility(
        target: target,
        intent: VisibilityIntent.migrate,
        sign: (value) async {
          expect(value, nonce);
          return 'b' * 128;
        },
        current: () => true);
    expect(calls.map((r) => r.url.queryParameters['action']),
        ['visibility_nonce', 'visibility']);
    for (final req in calls) {
      expect(req.headers.containsKey('authorization'), isFalse);
      expect(req.headers.containsKey('x-mm-app-token'), isFalse);
      expect(req.bodyFields['pubkey'], a);
      expect(req.bodyFields['intent'], 'migrate');
    }
    expect(calls.last.bodyFields['signature'], 'b' * 128);
    expect(profile!.hidden, isFalse);
    expect(profile.overview!.awards.single.name, 'First drive');
    expect(profile.rankings!.map((r) => r.rank), [2, null]);
  });
  test('account proof, private results and wrong identity', () async {
    await init(signed: true);
    Future<OwnerProfile?> request(ProfileTarget who) => service.visibility(
        target: who,
        intent: VisibilityIntent.hide,
        sign: (_) async => fail('unexpected sign'),
        current: () => true);
    expect((await request(linked))!.hidden, isTrue);
    expect(calls.single.bodyFields['intent'], 'private');
    expect(calls.single.headers['authorization'], isNotNull);
    expect(await request((account: 8, radio: a)), isNull);
    expect(calls.length, 1);
    owner = b;
    expect(await request(linked), isNull);
    owner = a;
    visibility = 'public';
    expect(await request(linked), isNull);
    await service.logout();
    expect(await request(linked), isNull);
  });
  test(
      'old server, malformed challenge, unsupported signing and changed selection fail closed',
      () async {
    await init();
    var signs = 0;
    var current = true;
    Future<OwnerProfile?> attempt() => service.visibility(
        target: target,
        intent: VisibilityIntent.hide,
        current: () => current,
        sign: (_) async {
          signs++;
          if (signs == 2) current = false;
          return signs == 1 ? null : 'b' * 128;
        });
    legacyServer = true;
    expect(await attempt(), isNull);
    legacyServer = false;
    nonce = 'invalid';
    expect(await attempt(), isNull);
    expect(signs, 0);
    nonce = 'f' * 64;
    expect(await attempt(), isNull);
    expect(await attempt(), isNull);
    expect(
        calls.every((r) => r.url.query == 'action=visibility_nonce'), isTrue);
  });
  test('no automatic firmware name changes or anonymous reconnect', () {
    final source =
        File('lib/providers/app_state_provider.dart').readAsStringSync();
    expect(source, isNot(contains('.setAdvertName(')));
    expect(source, isNot(contains('setAnonymousMode(')));
    expect(source, isNot(contains('_isAnonymousRenamed')));
  });
}
