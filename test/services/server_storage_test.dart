import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The keystore as a plain map, so the names written can be inspected.
class _MapSecureStorage extends FlutterSecureStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    values.remove(key);
  }
}

class _PausePortalDelete extends InMemoryTokenStore {
  final deleting = Completer<void>();
  final allowDelete = Completer<void>();

  @override
  Future<void> deleteToken() async {
    await super.deleteToken();
    deleting.complete();
    await allowDelete.future;
  }
}

void _useDev() => ServerConfig.useDev();

List<Map<String, dynamic>> _pings(int n) =>
    List.generate(n, (i) => {'type': 'TX', 'seq': i});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    ServerConfig.resetForTest();
  });
  tearDown(ServerConfig.resetForTest);

  group('portal sign-in (keystore)', () {
    test('each server has its own token and pending sign-in', () async {
      final storage = _MapSecureStorage();
      final store = SecureTokenStore(storage: storage);
      final pending = PendingPkce(
          verifier: 'v' * 43, state: 'live-state', createdAt: DateTime.now());

      await store.writeToken('live-token');
      await store.writePendingPkce(pending);

      _useDev();
      expect(await store.readToken(), isNull,
          reason: 'the live sign-in is not visible on the dev server');
      expect(await store.readPendingPkce(), isNull);
      await store.writeToken('dev-token');
      expect(await store.readToken(), 'dev-token');

      ServerConfig.useLive();
      expect(await store.readToken(), 'live-token');
      expect((await store.readPendingPkce())?.state, 'live-state');

      expect(storage.values['portal_app_token'], 'live-token');
      expect(
          storage.values['portal_app_token@dev.meshmapper.net'], 'dev-token');
    });

    test('signing out on one server leaves the other signed in', () async {
      final storage = _MapSecureStorage();
      final store = SecureTokenStore(storage: storage);
      await store.writeToken('live-token');
      _useDev();
      await store.writeToken('dev-token');
      await store.deleteToken();
      await store.deletePendingPkce();
      expect(await store.readToken(), isNull);
      ServerConfig.useLive();
      expect(await store.readToken(), 'live-token');
    });
  });

  group('portal account service', () {
    late InMemoryTokenStore store;
    late List<http.Request> requests;

    PortalAccountService build(
            Future<http.Response> Function(http.Request) responder) =>
        PortalAccountService(
          client: MockClient((request) async {
            requests.add(request);
            return responder(request);
          }),
          store: store,
          launcher: (uri) async => true,
        );

    setUp(() {
      store = InMemoryTokenStore();
      requests = [];
    });

    test('a switch drops the old sign-in from memory and loads the new one',
        () async {
      store.token = 'L' * 64;
      final service = build((_) async => http.Response(
          jsonEncode({
            'ok': true,
            'user': {'id': 7, 'username': 'live-user'},
            'pubkeys': [],
          }),
          200));
      await service.init();
      expect(service.isSignedIn, isTrue);
      await service.refreshMe(force: true);
      expect(service.account?.username, 'live-user');

      _useDev();
      await service.reloadForServer();
      expect(service.isSignedIn, isFalse);
      expect(service.account, isNull);
      expect(service.linkedPubkeys, isEmpty);

      // Nothing authenticated is sent while signed out on the new server.
      requests.clear();
      await service.refreshMe(force: true);
      expect(requests, isEmpty,
          reason: 'the live token must never be sent to another server');

      ServerConfig.useLive();
      await service.reloadForServer();
      expect(service.isSignedIn, isTrue, reason: 'the live sign-in is kept');
    });

    test('the token only ever goes to the portal of its own server', () async {
      store.token = 'L' * 64;
      _useDev();
      store.token = 'C' * 64;
      ServerConfig.useLive();

      final service = build((_) async => http.Response(
          jsonEncode({
            'ok': true,
            'user': {'id': 7, 'username': 'someone'},
            'pubkeys': [],
          }),
          200));
      await service.init();
      await service.refreshMe(force: true);
      _useDev();
      await service.reloadForServer();
      await service.refreshMe(force: true);

      expect(requests, hasLength(2));
      expect(requests[0].url.host, 'portal.meshmapper.net');
      expect(requests[0].headers['X-MM-App-Token'], 'L' * 64);
      expect(requests[1].url.host, 'portal.dev.meshmapper.net');
      expect(requests[1].headers['X-MM-App-Token'], 'C' * 64);
    });

    test('a pending Live sign-out cannot touch Dev after a switch', () async {
      final paused = _PausePortalDelete()..token = 'L' * 64;
      final service = PortalAccountService(
        store: paused,
        client: MockClient((request) async {
          requests.add(request);
          return http.Response('{"ok":true}', 200);
        }),
      );
      await service.init();
      final logout = service.logout();
      await paused.deleting.future;

      _useDev();
      paused.token = 'D' * 64;
      await paused.writePendingPkce(PendingPkce(
          verifier: 'v' * 43, state: 'dev-state', createdAt: DateTime.now()));
      await service.reloadForServer();
      paused.allowDelete.complete();
      await logout;

      expect(requests, isEmpty);
      expect(await paused.readToken(), 'D' * 64);
      expect((await paused.readPendingPkce())?.state, 'dev-state');
      expect(service.isSignedIn, isTrue);
    });

    test('an answer that lands after a switch is dropped', () async {
      store.token = 'L' * 64;
      final service = build((_) async {
        // The server changes while the request is on the wire.
        _useDev();
        return http.Response(
            jsonEncode({
              'ok': true,
              'user': {'id': 7, 'username': 'live-user'},
              'pubkeys': [
                {'pubkey': 'AB' * 32, 'label': 'x', 'name': 'x', 'points': 1}
              ],
            }),
            200);
      });
      await service.init();
      final refreshed = await service.refreshMe(force: true);
      expect(refreshed, isFalse);
      expect(service.account, isNull,
          reason: 'a live answer must not become the dev server state');
      expect(service.linkedPubkeys, isEmpty);
    });
  });

  group('offline sessions', () {
    Future<OfflineSessionService> fresh() async {
      final service = OfflineSessionService();
      await service.init();
      return service;
    }

    test('a session recorded on Live is untagged, as it always was', () async {
      SharedPreferences.setMockInitialValues({});
      final service = await fresh();
      await service.saveSession(_pings(2), deviceName: 'Radio');
      final stored = (await SharedPreferences.getInstance())
          .getStringList('offline_sessions')!;
      final json = jsonDecode(stored.single) as Map<String, dynamic>;
      expect(json.containsKey('server'), isFalse);
      expect(service.sessions.single.server, isNull);
    });

    test('a session recorded on the dev server names it', () async {
      SharedPreferences.setMockInitialValues({});
      _useDev();
      final service = await fresh();
      await service.saveSession(_pings(2));
      expect(service.sessions.single.server, 'dev.meshmapper.net');
      // The tag is storage metadata: it is not part of what is uploaded.
      expect(service.sessions.single.data.containsKey('server'), isFalse);
    });

    test('an untagged stored session means Live', () async {
      SharedPreferences.setMockInitialValues({
        'offline_sessions': [
          jsonEncode({
            'filename': '2026-01-01.json',
            'createdAt': '2026-01-01T10:00:00.000',
            'pingCount': 1,
            'data': {'pings': _pings(1)},
          })
        ],
      });
      final service = await fresh();
      expect(service.sessions, hasLength(1));
      _useDev();
      service.onServerChanged();
      expect(service.sessions, isEmpty);
      expect(service.getSession('2026-01-01.json'), isNull);
      expect(service.getSessionData('2026-01-01.json'), isNull);
    });

    test('ambiguous destinations stay local and retain their original value',
        () async {
      final values = [
        '',
        42,
        'unknown.example.invalid',
        ' DEV.MESHMAPPER.NET '
      ];
      final rows = [
        for (final (index, value) in values.indexed)
          jsonEncode({
            'filename': 'unknown-$index.json',
            'createdAt': '2026-01-01T10:00:00.000',
            'pingCount': 1,
            'data': {'pings': _pings(1)},
            'server': value,
          }),
      ];
      SharedPreferences.setMockInitialValues({'offline_sessions': rows});
      final service = await fresh();
      expect(service.sessions, isEmpty);
      _useDev();
      service.onServerChanged();
      expect(service.sessions, isEmpty);
      await service.clearAll();
      final stored = (await SharedPreferences.getInstance())
          .getStringList('offline_sessions')!
          .map(jsonDecode)
          .toList();
      expect(stored.map((row) => row['server']), values);
      expect(
          stored.map((row) => row['data']['pings']), everyElement(_pings(1)));
    });

    test('only the active server can list, read, change or delete its own',
        () async {
      SharedPreferences.setMockInitialValues({});
      final service = await fresh();
      await service.saveSession(_pings(3));
      final liveName = service.sessions.single.filename;

      _useDev();
      service.onServerChanged();
      expect(service.sessionCount, 0);
      await service.updateCurrentSession(_pings(4));
      service.finalizeCurrentSession();
      final devName = service.sessions.single.filename;
      expect(devName, isNot(liveName));

      // From the custom server, the live session cannot be touched.
      await service.markAsUploaded(liveName);
      await service.removeProcessedPings(liveName, 1);
      await service.replacePings(liveName, _pings(1));
      await service.deleteSession(liveName);
      await service.clearAll();
      expect(service.sessions, isEmpty);

      ServerConfig.useLive();
      service.onServerChanged();
      final live = service.sessions.single;
      expect(live.filename, liveName);
      expect(live.pingCount, 3);
      expect(live.uploaded, isFalse);
    });

    test('the tag survives every rewrite of the session', () async {
      SharedPreferences.setMockInitialValues({});
      _useDev();
      final service = await fresh();
      await service.updateCurrentSession(_pings(2));
      await service.updateCurrentSession(_pings(5));
      final name = service.sessions.single.filename;
      await service.removeProcessedPings(name, 1);
      await service.replacePings(name, _pings(2));
      await service.markAsUploaded(name);

      final reloaded = await fresh();
      expect(reloaded.sessions.single.server, 'dev.meshmapper.net');
      expect(reloaded.sessions.single.uploaded, isTrue);
    });

    test('an auto-save after a switch never updates the other server\'s file',
        () async {
      SharedPreferences.setMockInitialValues({});
      final service = await fresh();
      await service.updateCurrentSession(_pings(2));
      final liveName = service.sessions.single.filename;

      _useDev();
      service.onServerChanged();
      await service.updateCurrentSession(_pings(9));
      expect(service.sessions.single.filename, isNot(liveName));
      expect(service.sessions.single.server, 'dev.meshmapper.net');

      ServerConfig.useLive();
      service.onServerChanged();
      expect(service.sessions.single.pingCount, 2);
    });

    test('listeners get the new server\'s list on a switch', () async {
      SharedPreferences.setMockInitialValues({});
      final service = await fresh();
      await service.saveSession(_pings(1));
      List<OfflineSession>? seen;
      service.onSessionsUpdated = (sessions) => seen = sessions;
      _useDev();
      service.onServerChanged();
      expect(seen, isEmpty);
    });
  });
}
