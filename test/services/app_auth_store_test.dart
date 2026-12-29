import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/services/app_auth/auth_store.dart';
import 'package:mesh_mapper/services/app_auth/models.dart';
import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/app_auth/native_storage.dart';
import 'package:mesh_mapper/services/custom_api_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:mesh_mapper/services/server_switch_rules.dart';

import 'drive_fixtures.dart' as drive;

const _digest =
    'd3bfd873fdafcb5eaada198495b5f8af4c0e1fa0c0382fb4d2002933281abbbf';
final _fixtureFile = File('test/fixtures/app_auth/v1.json');
final _fixture =
    jsonDecode(_fixtureFile.readAsStringSync()) as Map<String, dynamic>;
final _android = _fixture['contexts']['android'] as Map<String, dynamic>;
final _jwk = PublicJwk.fromJson(_android['jwk'] as Map<String, dynamic>);
final _dev = ServerEnvironment.dev.audience;
final _live = ServerEnvironment.live.audience;

class _LegacyKeys extends InMemoryTokenStore implements ServerKeyStore {
  String? serverKey;
  bool locked = false;
  bool failAfterDelete = false;
  int reads = 0;
  Completer<void>? allowRead;
  void Function()? onDelete;

  @override
  Future<RetiredKeyPresence> readRetiredDevKey() async {
    reads++;
    if (locked) throw PlatformException(code: 'locked');
    await allowRead?.future;
    final key = serverKey;
    if (key == null) return RetiredKeyPresence.absent;
    return key.trim().isEmpty
        ? RetiredKeyPresence.blank
        : RetiredKeyPresence.nonblank;
  }

  @override
  Future<void> deleteRetiredDevKey() async {
    onDelete?.call();
    if (locked) throw PlatformException(code: 'locked');
    serverKey = null;
    if (failAfterDelete) throw StateError('Interrupted after deletion');
  }
}

class _Storage implements AuthStorage {
  final values = <String, String>{};
  bool locked = false;
  bool loseWrite = false;

  @override
  Future<String?> read(ServerEnvironment server) async {
    if (locked) throw const AuthStoreException(AuthStoreFailure.locked);
    return values[server.name];
  }

  @override
  Future<void> replace(ServerEnvironment server,
      {required String? expected, required String record}) async {
    if (values[server.name] != expected) {
      throw const AuthStoreException(AuthStoreFailure.invalid);
    }
    if (loseWrite) throw const AuthStoreException(AuthStoreFailure.unavailable);
    values[server.name] = record;
  }
}

Future<void> _legacyDev(Box<dynamic> preferences, _LegacyKeys keys) async {
  await preferences.put('preferences', {'developerModeEnabled': true});
  await preferences.put(ServerSettingsStore.settingsKey, {'dev': true});
  keys.serverKey = 'synthetic-retired-dev-key';
}

Map<String, dynamic> _json(dynamic value) => value as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(ServerConfig.resetForTest);
  tearDown(ServerConfig.resetForTest);

  group('radio tag upgrade', () {
    test('issued v2 ranges reject malformed and duplicate aliases', () {
      for (final tag in [
        'MM:2ABCDEFGHw',
        '2YVNPAr5OIw\n',
        '2YVNPAr5OIx',
        'MM:MM:2YVNPAr5OIw',
        '2YVNPAr5OIw:1,2',
        'MM:2YVNPAr5OIw'
      ]) {
        expect(
            () => IssuedTags.fromJson({
                  'first_counter': 1,
                  'issued_through': 2,
                  'tags': ['2YVNPAr5OIw', tag]
                }),
            throwsFormatException);
      }
    });

    test(
        'upgrade preserves pending capture and old refill bytes, normalizes unused pool',
        () async {
      final pending = drive.capture(IssuedTag(56, 'MM:${drive.token(56)}'));
      final old = {'previous': 64, 'op_id': mappingOperationId()};
      Map saved = {
        'session': 'session',
        'used': 56,
        'issued': 64,
        'tags': [for (var i = 57; i <= 64; i++) 'MM:${drive.token(i)}'],
        'pending': pending,
        'heard': 'AB(1)',
        'refill': old
      };
      final pool = TagReservations(
          load: (_) async => saved,
          save: (_, value) async {
            saved = value;
          });
      await pool.admit('owner', 'session', {'issued_through': 128});
      expect(pool.pending, same(pending));
      expect(pool.pendingHeard, 'AB(1)');
      expect(saved['tags'].first, drive.token(57));
      expect(await pool.refill('session'), old);
      final dup = drive.block(65);
      dup['tags'][0] = 'MM:${drive.token(57)}';
      await expectLater(
          pool.accept('session', old, dup), throwsFormatException);
      expect(pool.issued, 64);
      final legacy = drive.block(65);
      legacy['tags'] = [for (final tag in legacy['tags']) 'MM:$tag'];
      await pool.accept('session', old, legacy);
      expect(saved['tags'].last, drive.token(128));
      await pool.finish('session', 56, (_, item) async {
        expect(item.wireTag, pending.wireTag);
      });
      expect((await pool.consume('session', ping: drive.capture))!.bare,
          drive.token(57));
      await pool.finish('session', 57, null);
      await pool.admit(
          'owner', 'session', {'resume_counter': 122, 'issued_through': 128});
      expect((await pool.refill('session'))!['tag_format'], 'compact');
      saved['tags'][1] = 'MM:${saved['tags'][0]}';
      await expectLater(pool.admit('owner', 'session', {'issued_through': 128}),
          throwsFormatException);
      expect(pool.available, isFalse);
    });
  });

  group('server choice upgrade', () {
    late Directory directory;
    late Box<dynamic> preferences;
    late _LegacyKeys keys;
    late ServerSettingsStore settings;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app_auth_store_test');
      Hive.init(directory.path);
      preferences = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      keys = _LegacyKeys();
      settings = ServerSettingsStore(keys: keys);
    });

    tearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    if (ServerConfig.isAlpha) {
      for (final prior in [
        null,
        {'dev': true},
        {'dev': false},
        {'version': 1, 'environment': 'live', 'legacy_key_removed': false},
        {'version': 1, 'environment': 'dev', 'legacy_key_removed': true},
        {'version': 2, 'environment': 'unknown', 'legacy_key_removed': true},
        {'custom': true, 'domain': 'unknown.example.invalid'},
        'dev',
      ]) {
        test('Alpha starts on Dev without migrating the saved choice $prior',
            () async {
          if (prior != null) {
            await preferences.put(ServerSettingsStore.settingsKey, prior);
          }
          final before = preferences.toMap();
          keys.serverKey = 'synthetic-retired-dev-key';
          keys.locked = true;
          final first = settings.applyAtStartup();
          expect(ServerSettingsStore(keys: keys).applyAtStartup(), same(first));
          expect((await first).dev, isTrue);
          ServerConfig.useLive();
          expect(ServerConfig.isDev, isTrue);
          expect(ServerConfig.apiKey, isEmpty);
          expect(keys.reads, 0);
          expect(keys.serverKey, 'synthetic-retired-dev-key');
          expect(preferences.toMap(), before);
        });
      }

      test('Alpha developer mode leaves the internal server choice intact',
          () async {
        await _legacyDev(preferences, keys);
        const raw = {
          'developerModeEnabled': true,
          'customApiEnabled': true,
          'customApiUrl': 'https://forward.example.invalid/',
          'autoPingInterval': 'malformed',
        };
        await preferences.put('preferences', raw);
        await expectLater(settings.save(preferences, ServerSettings.live),
            throwsStateError);
        await expectLater(settings.disableDeveloperMode(preferences, {}),
            throwsStateError);
        await settings.saveLockedDeveloperMode(preferences, false);
        await preferences.close();
        expect((await settings.applyAtStartup()).dev, isTrue);
        preferences = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
        expect(preferences.get(ServerSettingsStore.settingsKey), {'dev': true});
        expect(preferences.get(ServerSettingsStore.lockedModeKey), isFalse);
        expect(preferences.get('preferences'), raw);
        expect(keys.serverKey, 'synthetic-retired-dev-key');
      });
      return;
    }

    test('upgrade_from_dev preserves the effective choice without the old key',
        () async {
      await _legacyDev(preferences, keys);
      await keys.writeToken('synthetic-live-portal-token');
      await preferences.put('preferences', {
        'developerModeEnabled': true,
        'customApiEnabled': true,
        'customApiKey': 'synthetic-forwarding-key',
        'customApiUrl': 'https://forward.example.invalid/',
      });
      keys.onDelete = () {
        expect(preferences.get(ServerSettingsStore.settingsKey), {
          'version': 1,
          'environment': 'dev',
          'legacy_key_removed': false,
        });
      };

      expect((await settings.applyAtStartup()).dev, isTrue);
      expect(ServerConfig.isDev, isTrue);
      expect(ServerConfig.apiKey, isEmpty);
      expect(keys.serverKey, isNull);

      final savedPrefs = UserPreferences.fromJson(
          Map<String, dynamic>.from(preferences.get('preferences') as Map));
      expect(savedPrefs.customApiEnabled, isTrue);
      expect(savedPrefs.customApiKey, 'synthetic-forwarding-key');
      expect(savedPrefs.customApiUrl, 'https://forward.example.invalid/');
      final sent = <http.Request>[];
      final forwarding = CustomApiService(
        prefsGetter: () => savedPrefs,
        client: MockClient((request) async {
          sent.add(request);
          return http.Response('{}', 200);
        }),
      );
      addTearDown(forwarding.dispose);
      forwarding.forwardPings([
        {'type': 'TX'}
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(sent, isEmpty, reason: 'Dev does not forward');
      expect(await keys.readToken(), isNull,
          reason: 'Dev cannot read the Live token');

      ServerConfig.resetForTest();
      expect(await keys.readToken(), 'synthetic-live-portal-token');
      expect((await settings.applyAtStartup()).dev, isTrue);
    });

    test('fresh_install defaults to Live without creating any identity',
        () async {
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(ServerConfig.isDev, isFalse);
      expect(keys.reads, 0, reason: 'durable deletion needs no readback');
    });

    test('a fresh preference box still retires a surviving legacy key',
        () async {
      keys.serverKey = 'synthetic-keychain-only-key';
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(keys.serverKey, isNull);
    });

    test('upgrade retains the previous effective Live selection', () async {
      await _legacyDev(preferences, keys);
      await preferences.put('preferences', {'developerModeEnabled': false});
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(keys.serverKey, isNull);
    });

    test('a stored legacy Dev flag with no key was effectively Live', () async {
      await _legacyDev(preferences, keys);
      await keys.deleteRetiredDevKey();
      expect((await settings.applyAtStartup()).dev, isFalse);
    });

    test('a locked legacy keystore leaves an unresolved choice untouched',
        () async {
      await _legacyDev(preferences, keys);
      keys.locked = true;
      final before = ServerConfig.revision.value;
      await expectLater(
          settings.applyAtStartup(), throwsA(isA<PlatformException>()));
      expect(preferences.get(ServerSettingsStore.settingsKey), {'dev': true});
      expect(ServerConfig.revision.value, before);

      keys.locked = false;
      expect((await settings.applyAtStartup()).dev, isTrue);
    });

    test('interruption after deletion retries the committed choice', () async {
      await _legacyDev(preferences, keys);
      keys.failAfterDelete = true;
      await expectLater(settings.applyAtStartup(), throwsStateError);
      expect(keys.serverKey, isNull);
      await preferences.close();
      keys.failAfterDelete = false;

      final relaunched = ServerSettingsStore(keys: keys);
      expect((await relaunched.applyAtStartup()).dev, isTrue);
      expect(ServerConfig.isDev, isTrue);
    });

    test('overlapping startup calls share one migration', () async {
      await _legacyDev(preferences, keys);
      keys.allowRead = Completer<void>();
      final first = settings.applyAtStartup();
      final second = ServerSettingsStore(keys: keys).applyAtStartup();
      expect(second, same(first));
      keys.allowRead!.complete();
      expect((await first).dev, isTrue);
      expect((await second).dev, isTrue);
      expect(keys.reads, 1, reason: 'only the legacy selection read');
    });

    for (final malformed in [
      'dev',
      {'custom': true, 'domain': 'unknown.example.invalid'},
      {'version': 2, 'environment': 'dev', 'legacy_key_removed': true},
      {'version': 1, 'environment': 'unknown', 'legacy_key_removed': true},
    ]) {
      test('unknown or malformed server choice stays unresolved: $malformed',
          () async {
        await preferences.put(ServerSettingsStore.settingsKey, malformed);
        ServerConfig.useDev();
        await expectLater(settings.applyAtStartup(), throwsFormatException);
        expect(ServerConfig.isDev, isTrue);
        expect(preferences.get(ServerSettingsStore.settingsKey), malformed);
      });
    }

    test('recovering a malformed preference keeps Dev on restart', () async {
      await _legacyDev(preferences, keys);
      final raw = {
        'developerModeEnabled': true,
        'customApiEnabled': true,
        'customApiKey': 'synthetic-forwarding-key',
        'customApiUrl': 'https://forward.example.invalid',
        'autoPingInterval': 'malformed',
      };
      await preferences.put('preferences', raw);
      expect((await settings.applyAtStartup()).dev, isTrue);

      final hydrated = UserPreferences.fromJson(
          Map<String, dynamic>.from(preferences.get('preferences') as Map));
      await preferences.put(
          'preferences', hydrated.copyWith(autoPingInterval: 45).toJson());
      await preferences.close();
      expect((await settings.applyAtStartup()).dev, isTrue);
      preferences = Hive.box(ServerSettingsStore.preferencesBoxName);
      final saved = preferences.get('preferences') as Map;
      expect(saved['autoPingInterval'], 45);
      expect(saved['customApiEnabled'], isTrue);
      expect(saved['customApiKey'], raw['customApiKey']);
      expect(saved['customApiUrl'], raw['customApiUrl']);
    });

    test('versioned switch is keyless and checks for pending work before save',
        () async {
      await settings.applyAtStartup();
      await preferences.put('preferences', {'developerModeEnabled': true});
      const dev = ServerSettings(dev: true);
      await expectLater(
        settings.save(preferences, dev, canCommit: () => false),
        throwsStateError,
      );
      expect(preferences.get(ServerSettingsStore.settingsKey)['environment'],
          'live');
      keys.locked = true;
      await settings.save(preferences, dev);
      expect((await settings.applyAtStartup()).dev, isTrue);
      await settings.disableDeveloperMode(
          preferences, {'developerModeEnabled': true, 'other': 42});
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(preferences.get('preferences'),
          {'developerModeEnabled': false, 'other': 42});
    });
  });

  test('switch_with_pending_upload refuses to reserve a switch', () {
    final guard = ServerOperationGuard();
    final queued = serverSwitchBlockReason(
      radioConnected: false,
      connecting: false,
      sessionActive: false,
      queuedUploads: 1,
      uploading: false,
      unsavedOfflinePings: 0,
    );
    expect(queued, isNotNull);
    expect(guard.beginSwitch(blockedReason: queued), isFalse);
    expect(guard.beginUpload(), isTrue);
    expect(guard.beginSwitch(), isFalse);
    guard.finishUpload();
    expect(guard.beginSwitch(), isTrue);
    expect(guard.beginUpload(), isFalse);
  });

  test('locked_storage opens no installation and sends no native request',
      () async {
    final storage = _Storage()..locked = true;
    var nativeCalls = 0;
    const channel = MethodChannel(NativeKeys.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      nativeCalls++;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await expectLater(
      AuthStore.open(_live, storage: storage),
      throwsA(isA<AuthStoreException>().having(
          (error) => error.failure, 'failure', AuthStoreFailure.locked)),
    );
    expect(storage.values, isEmpty);
    expect(nativeCalls, 0);
  });

  test('same_radio_two_servers share no installation state', () async {
    final storage = _Storage();
    InstallationState state(String audience, String id) => InstallationState(
          requestKeyAlias:
              NativeKeyAlias.reserve(audience, NativeKeyKind.request),
          provider: AuthProvider.android,
          installId: id,
          generation: 1,
        );
    final live = await AuthStore.open(_live, storage: storage);
    final dev = await AuthStore.open(_dev, storage: storage);
    expect(live.state, isNull);
    expect(dev.state, isNull);
    expect(storage.values, isEmpty);

    final liveState = state(_live, authBase64Url(List.filled(16, 1)));
    final devState = state(_dev, authBase64Url(List.filled(16, 2)));
    await live.replace(liveState);
    await expectLater(dev.replace(liveState), throwsFormatException);
    await dev.replace(devState);
    expect(storage.values.keys, hasLength(2));
    expect(
        storage.values.values
            .where((text) => text.contains(liveState.installId!)),
        hasLength(1));
    await live.close();
    expect(() => live.state, throwsA(isA<AuthStoreException>()));

    final liveAgain = await AuthStore.open(_live, storage: storage);
    expect(liveAgain.state?.requestKeyAlias, liveState.requestKeyAlias);
    expect(dev.state?.requestKeyAlias, devState.requestKeyAlias);
    expect(liveAgain.state?.installId, isNot(dev.state?.installId));

    final devEntry = storage.values.keys.singleWhere((key) => key == 'dev');
    storage.values[devEntry] = storage.values.values
        .singleWhere((value) => value.contains(liveState.installId!));
    await expectLater(
        AuthStore.open(_dev, storage: storage),
        throwsA(isA<AuthStoreException>().having(
            (error) => error.failure, 'failure', AuthStoreFailure.invalid)));
  });

  test('rotation recovery preserves the original request and proposed key',
      () async {
    final storage = _Storage();
    final store = await AuthStore.open(_dev, storage: storage);
    final context = _json(_fixture['contexts']['apple_existing_a']);
    final original = AuthOperation.fromJson(_json(context['operation']));
    final prior = NativeKeyAlias.reserve(_dev, NativeKeyKind.request);
    final proposed = NativeKeyAlias.reserve(_dev, NativeKeyKind.request);
    final id = authBase64Url(List.filled(16, 8));
    InstallationState rotation(String alias, String operationId) =>
        InstallationState(
            requestKeyAlias: prior,
            provider: AuthProvider.apple,
            installId: id,
            generation: 1,
            proposedRequestKeyAlias: alias,
            pendingOperation: original,
            recoveryOperation: AuthOperation.fromJson({
              'action': 'recover',
              'environment': 'dev',
              'platform': 'ios',
              'op_id': id,
              'original_op_id': operationId,
            }));
    await expectLater(
        store.replace(rotation(prior, original.id)), throwsFormatException);
    await expectLater(
        store.replace(rotation(proposed, id)), throwsFormatException);
    await expectLater(
        store.replace(rotation(
            NativeKeyAlias.reserve(_live, NativeKeyKind.request), original.id)),
        throwsFormatException);
    await store.replace(rotation(proposed, original.id));
    await store.close();
    final reopened = await AuthStore.open(_dev, storage: storage);
    expect(reopened.state?.requestKeyAlias, prior);
    expect(reopened.state?.proposedRequestKeyAlias, proposed);
    expect(reopened.state?.pendingOperation?.id, original.id);
    expect(reopened.state?.recoveryOperation?.id, id);
    await reopened.close();
  });

  test('concurrent handles cannot replace a newer installation snapshot',
      () async {
    final storage = _Storage();
    final first = await AuthStore.open(_live, storage: storage);
    final stale = await AuthStore.open(_live, storage: storage);
    final expected = InstallationState(
        requestKeyAlias: NativeKeyAlias.reserve(_live, NativeKeyKind.request),
        provider: AuthProvider.android);
    final results = await Future.wait([
      first.replace(expected).then((_) => true),
      stale.replace(null).then((_) => false, onError: (Object error) {
        expect(error, isA<AuthStoreException>());
        return true;
      }),
    ]);
    expect(results, [true, true]);
    expect(stale.isOpen, isFalse);
    expect(
        (await AuthStore.open(_live, storage: storage)).state?.requestKeyAlias,
        expected.requestKeyAlias);
  });

  test('unverified secure write invalidates the cached handle', () async {
    final storage = _Storage()..loseWrite = true;
    final store = await AuthStore.open(_live, storage: storage);
    await expectLater(store.replace(null), throwsA(isA<AuthStoreException>()));
    expect(store.isOpen, isFalse);
    expect((await AuthStore.open(_live, storage: storage)).state, isNull);
  });

  test('reviewed fixture checksum and signed controls are byte-for-byte', () {
    expect(sha256.convert(_fixtureFile.readAsBytesSync()).toString(), _digest);
    for (final entry in _json(_fixture['contexts']).values) {
      final json = _json(entry);
      final op = AuthOperation.fromJson(_json(json['operation']));
      final challenge = AuthChallenge.fromJson(_json(json['challenge']));
      final jwk = PublicJwk.fromJson(_json(json['jwk']));
      expect(utf8.decode(op.bytes), json['operation_json']);
      expect(jwk.thumbprint, json['thumbprint']);
      expect(utf8.decode(challenge.challengeBytes(op)), json['C']);
      expect(authDigest(challenge.challengeBytes(op)), json['androidHash']);
      expect(utf8.decode(challenge.evidenceBytes(op, jwk)), json['E']);
      expect(authDigest(challenge.evidenceBytes(op, jwk)), json['appleHash']);
    }

    expect(utf8.decode(authControlBytes({'who': 'Écho 🧭', 'a': 0})),
        '{"a":0,"who":"Écho 🧭"}');
    final recordings = _json(_fixture['recordings']);
    final local = _json(recordings['local']);
    final recording = _json(local['recording']);
    final binding = _json(recording['binding']);
    final challenge = AuthChallenge.fromJson(_json(binding['challenge']));
    final operation = AuthOperation.fromJson(_json(binding['operation']));
    expect(utf8.decode(challenge.evidenceBytes(operation, _jwk)),
        local['statement']);
    expect(authDigest(challenge.evidenceBytes(operation, _jwk)),
        local['binding_hash']);
    expect(
        (recording['chunks'] as List)
            .map((chunk) => utf8.decode(authControlBytes(_json(chunk))))
            .join('\n'),
        recordings['chunks_json']);
  });

  test('decode authorization statuses and issued tag boundaries', () {
    for (final entry in _json(_fixture['errors']).entries) {
      final wire = _json(entry.value);
      final parsed =
          AuthReply.fromJson(wire['status'] as int, _json(wire['body']))
              as StatusReply;
      expect(parsed.reply.status.reason, entry.key);
    }
    final token = authBase64Url(List.filled(32, 17));
    final installation = authBase64Url(List.filled(16, 1));
    final grant = (AuthReply.fromJson(200, {
      'install_id': installation,
      'generation': 1,
      'access_token': token,
      'expires_in': 3600,
      'scopes': 'mapping debug.upload',
      'evidence_due_at': null,
    }) as GrantReply)
        .grant;
    expect(grant.installId, installation);
    expect(grant.accessToken, token);
    expect(grant.scopes, [AuthScope.mapping, AuthScope.debugUpload]);

    final issued = IssuedTags.fromJson({
      'first_counter': 2047,
      'tags': ['MM:2YVNPAr5OIw'],
      'issued_through': 2047,
    });
    expect(issued.firstCounter, 2047);
    expect(issued.tags.single, '2YVNPAr5OIw');
    expect(
        IssuedTags.fromJson({
          'first_counter': null,
          'tags': [],
          'issued_through': 2047,
        }).tags,
        isEmpty);
    expect(
        () => IssuedTags.fromJson({
              'first_counter': 2047,
              'tags': ['MM:2YVNPAr5OIw'],
              'issued_through': 2046,
            }),
        throwsFormatException);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('$platform native bridge preserves target and exact input bytes',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel(NativeKeys.channelName);
      const bridge = NativeKeys(channel: channel);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        final args = call.arguments as Map;
        return switch (call.method) {
          'createRequestKey' => {
              'alias': args['alias'],
              'jwk': _jwk.toJson(),
              if (platform == TargetPlatform.android)
                'certificate_chain': [
                  Uint8List.fromList([48, 0])
                ],
            },
          'createAppleKey' => {
              'alias': args['alias'],
              'apple_key_id': 'synthetic-a'
            },
          'createRecordingKey' => {
              'alias': args['alias'],
              'jwk': _jwk.toJson()
            },
          'sign' => Uint8List(64),
          'appleEvidence' => Uint8List.fromList([160]),
          _ => throw PlatformException(code: 'unsupported'),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final context = platform == TargetPlatform.android
          ? _android
          : _json(_fixture['contexts']['apple']);
      final operation = AuthOperation.fromJson(_json(context['operation']));
      final challenge = AuthChallenge.fromJson({
        ..._json(context['challenge']),
        'audience': _dev,
      });
      final hash =
          authDecodeBase64Url(authDigest(challenge.challengeBytes(operation)));
      final evidence = challenge.evidenceBytes(operation, _jwk);
      final key = await bridge.createRequestKey(
          _dev, platform == TargetPlatform.android ? hash : null,
          challengeContext: platform == TargetPlatform.android
              ? challenge.challengeBytes(operation)
              : null);
      final live = await bridge.createRequestKey(_live, null);
      final recording = await bridge.createRecordingKey(_dev);
      expect(key.alias, isNot(live.alias));
      expect(recording.alias, isNot(key.alias));
      expect(calls.first.arguments['environment'], 'dev');
      expect(calls.first.arguments['audience'], _dev);
      expect(calls[1].arguments['environment'], 'live');
      if (platform == TargetPlatform.android) {
        expect(calls.first.arguments['challenge'], hash);
        expect(calls.first.arguments['challenge_context'],
            challenge.challengeBytes(operation));
        expect(key.certificateChain?.single, [48, 0]);
        final sent = calls.length;
        await expectLater(bridge.createRequestKey(_dev, hash),
            throwsA(isA<NativeKeyException>()));
        await expectLater(
            bridge.createRequestKey(_dev, hash, challengeContext: evidence),
            throwsA(isA<NativeKeyException>()));
        expect(calls, hasLength(sent));
      } else {
        final apple = await bridge.createAppleKey(_dev);
        expect(apple.alias, isNot(key.alias));
        final appleHash = authDecodeBase64Url(authDigest(evidence));
        await bridge.appleEvidence(apple.alias, appleHash, true);
        expect(calls.last.arguments['hash'], appleHash);
        await bridge.appleEvidence(apple.alias, appleHash, false);
        expect(calls.last.arguments['initial'], isFalse);
      }

      expect(
          await bridge.sign(key.alias, evidence,
              purpose: SignaturePurpose.enrollment),
          hasLength(64));
      expect(calls.last.arguments['bytes'], evidence);
      expect(calls.last.arguments['purpose'], 'enrollment');
      Uint8List control(String source, {bool pinAudience = true}) {
        final fields = _json(jsonDecode(source));
        return authControlBytes({
          ...fields,
          if (pinAudience) 'audience': _dev,
        });
      }

      Uint8List requestInput(String name) {
        final vector = _json(_fixture['requests'][name]);
        final header = (vector['signing_input'] as String).split('.').first;
        final claims = _json(vector['claims']);
        final original = Uri.parse(claims['htu'] as String);
        return Uint8List.fromList(
            utf8.encode('$header.${authBase64Url(utf8.encode(
          jsonEncode({...claims, 'htu': '$_dev${original.path}'}),
        ))}'));
      }

      final recordings = _json(_fixture['recordings']);
      final local = _json(recordings['local']);
      final registered = _json(recordings['registered']);
      final rotation = _json(_fixture['contexts']['rotation']);
      final previousProof = control(rotation['E'] as String);
      final binding = control(local['statement'] as String);
      final opening = control(local['opening_json'] as String);
      final finalControl =
          control(local['final_json'] as String, pinAudience: false);
      for (final (alias, purpose, bytes) in [
        (key.alias, SignaturePurpose.rotationPrevious, previousProof),
        (key.alias, SignaturePurpose.requestProof, requestInput('batch')),
        (key.alias, SignaturePurpose.requestProof, requestInput('upload')),
        (
          key.alias,
          SignaturePurpose.recordingOpen,
          control(registered['opening_json'] as String)
        ),
        (recording.alias, SignaturePurpose.recordingOpen, opening),
        (recording.alias, SignaturePurpose.recordingFinal, finalControl),
        (recording.alias, SignaturePurpose.firstBinding, binding),
      ]) {
        expect(
            await bridge.sign(alias, bytes, purpose: purpose), hasLength(64));
        expect(calls.last.arguments['bytes'], bytes);
        expect(calls.last.arguments['purpose'], purpose.wire);
      }

      final sent = calls.length;
      final proofParts = utf8.decode(requestInput('batch')).split('.');
      final proofHeader = utf8.decode(authDecodeBase64Url(proofParts.first));
      final duplicateHeader =
          '{"\\u0074yp":"dpop+jwt",${proofHeader.substring(1)}';
      final proofClaims = utf8.decode(authDecodeBase64Url(proofParts.last));
      final duplicateClaims = '{"jti":null,${proofClaims.substring(1)}';
      final withDuplicateHeader =
          '${authBase64Url(utf8.encode(duplicateHeader))}.${proofParts.last}';
      final withDuplicateClaim =
          '${proofParts.first}.${authBase64Url(utf8.encode(duplicateClaims))}';
      final withBom = '${proofParts.first}.${authBase64Url([
            0xef,
            0xbb,
            0xbf,
            ...utf8.encode(proofClaims)
          ])}';
      final finalFields = _json(jsonDecode(utf8.decode(finalControl)));
      final openingFields = _json(jsonDecode(utf8.decode(opening)));
      for (final (alias, purpose, bytes) in [
        (key.alias, SignaturePurpose.rotationPrevious, evidence),
        (key.alias, SignaturePurpose.firstBinding, binding),
        (recording.alias, SignaturePurpose.requestProof, requestInput('batch')),
        (
          recording.alias,
          SignaturePurpose.recordingOpen,
          authControlBytes({...openingFields, 'extra': 'unknown'})
        ),
        (
          recording.alias,
          SignaturePurpose.recordingOpen,
          authControlBytes({...openingFields, 'public_key': 'invalid'})
        ),
        (
          recording.alias,
          SignaturePurpose.recordingOpen,
          authControlBytes({...openingFields, 'radio_freq': '.'})
        ),
        (
          recording.alias,
          SignaturePurpose.recordingOpen,
          Uint8List.fromList([0xef, 0xbb, 0xbf, ...opening])
        ),
        (
          recording.alias,
          SignaturePurpose.recordingFinal,
          authControlBytes({...finalFields, 'chunk_count': 0})
        ),
        for (final proof in [withDuplicateHeader, withDuplicateClaim, withBom])
          (
            key.alias,
            SignaturePurpose.requestProof,
            Uint8List.fromList(utf8.encode(proof))
          ),
      ]) {
        await expectLater(
            bridge.sign(alias, bytes, purpose: purpose),
            throwsA(isA<NativeKeyException>().having(
                (error) => error.failure, 'failure', NativeKeyFailure.denied)));
      }
      await expectLater(
          bridge.sign(live.alias, evidence,
              purpose: SignaturePurpose.enrollment),
          throwsA(isA<NativeKeyException>()));
      await expectLater(
          bridge.sign(recording.alias, evidence,
              purpose: SignaturePurpose.enrollment),
          throwsA(isA<NativeKeyException>()));
      await expectLater(
          bridge.sign(key.alias, Uint8List.fromList(utf8.encode('arbitrary')),
              purpose: SignaturePurpose.enrollment),
          throwsA(isA<NativeKeyException>()));
      await expectLater(bridge.createRequestKey(_live, null, alias: key.alias),
          throwsA(isA<NativeKeyException>()));
      expect(calls, hasLength(sent));
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    test('$platform installation storage needs an explicit native absence',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel(NativeKeys.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return {'status': 'absent'};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final store = await AuthStore.open(_dev);
      expect(store.state, isNull);
      expect(calls.single.method, 'readInstallationState');
      expect(calls.single.arguments['environment'], 'dev');
    });

    test('$platform startup requires a durable native deletion acknowledgement',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final dir = await Directory.systemTemp.createTemp('native_auth_red');
      Hive.init(dir.path);
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      final box = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      await box.put('preferences', {'developerModeEnabled': true});
      await box.put(ServerSettingsStore.settingsKey, {'dev': true});
      const channel = MethodChannel(NativeKeys.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'readRetiredDevKey' => {'status': 'present', 'nonblank': true},
          'deleteRetiredDevKey' => {'status': 'unavailable'},
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      if (ServerConfig.isAlpha) {
        expect((await ServerSettingsStore().applyAtStartup()).dev, isTrue);
        expect(calls, isEmpty);
        expect(box.get(ServerSettingsStore.settingsKey), {'dev': true});
        return;
      }
      await expectLater(
          ServerSettingsStore().applyAtStartup(), throwsException);
      expect(calls, ['readRetiredDevKey', 'deleteRetiredDevKey']);
      expect(box.get(ServerSettingsStore.settingsKey)['environment'], 'dev');
      expect(box.get(ServerSettingsStore.settingsKey)['legacy_key_removed'],
          isFalse);
    });
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    test('$platform typed reads and atomic replacement survive restart',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel(NativeKeys.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final durable = <String, String>{};
      var nextWrite = 'committed';
      var intentionalReadFault = false;
      Object? faultyRead;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        final server = args['environment'] as String;
        expect(
            args['audience'], ServerEnvironment.values.byName(server).audience);
        if (call.method == 'readInstallationState') {
          if (intentionalReadFault) return faultyRead;
          final record = durable[server];
          return record == null
              ? {'status': 'absent'}
              : {'status': 'present', 'record': record};
        }
        expect(call.method, 'replaceInstallationState');
        expect(args['expected_record'], durable[server]);
        if (nextWrite != 'unavailable') {
          durable[server] = args['record'] as String;
        }
        return nextWrite == 'lost' ? null : {'status': nextWrite};
      });

      for (final malformed in [
        null,
        'absent',
        {'status': 'present'},
        {'status': 'absent', 'record': null},
        {'status': 'locked'},
        {'status': 'unavailable'},
        {'status': 'made-up'},
      ]) {
        intentionalReadFault = true;
        faultyRead = malformed;
        await expectLater(
            AuthStore.open(_live),
            throwsA(isA<AuthStoreException>().having(
                (error) => error.failure,
                'failure',
                malformed is Map && malformed['status'] == 'locked'
                    ? AuthStoreFailure.locked
                    : AuthStoreFailure.unavailable)));
      }
      intentionalReadFault = false;

      final first = await AuthStore.open(_live);
      final original = InstallationState(
        requestKeyAlias: NativeKeyAlias.reserve(_live, NativeKeyKind.request),
        provider: AuthProvider.android,
      );
      await first.replace(original);
      nextWrite = 'unavailable';
      await expectLater(
          first.replace(null), throwsA(isA<AuthStoreException>()));
      final restarted = await AuthStore.open(_live);
      expect(restarted.state?.requestKeyAlias, original.requestKeyAlias);
      expect((await AuthStore.open(_dev)).state, isNull);

      nextWrite = 'lost';
      await expectLater(
          restarted.replace(null), throwsA(isA<AuthStoreException>()));
      expect(restarted.isOpen, isFalse);
      expect((await AuthStore.open(_live)).state, isNull,
          reason:
              'only a fresh native read can reconcile a lost acknowledgement');
    });

    test(
        '$platform retiring the old key reconciles locked, blank and lost replies',
        () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final dir =
          await Directory.systemTemp.createTemp('native_legacy_upgrade');
      Hive.init(dir.path);
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      var box = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      await box.put('preferences', {'developerModeEnabled': true});
      await box.put(ServerSettingsStore.settingsKey, {'dev': true});
      const channel = MethodChannel(NativeKeys.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Object? read = {'status': 'locked'};
      var loseDeletionReply = false;
      var failBeforeMarker = false;
      var reads = 0;
      var deletes = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.arguments, isNull);
        if (call.method == 'readRetiredDevKey') {
          reads++;
          if (failBeforeMarker) await box.close();
          return read;
        }
        expect(call.method, 'deleteRetiredDevKey');
        deletes++;
        if (loseDeletionReply) {
          read = {'status': 'absent'};
          return null;
        }
        return {'status': 'committed'};
      });

      for (final outcome in [
        null,
        {'status': 'locked'},
        {'status': 'unavailable'},
        {'status': 'present', 'nonblank': 'yes'},
        {'status': 'unexpected'}
      ]) {
        read = outcome;
        if (ServerConfig.isAlpha) {
          expect((await ServerSettingsStore().applyAtStartup()).dev, isTrue);
          expect(reads, 0);
          expect(deletes, 0);
          expect(box.get(ServerSettingsStore.settingsKey), {'dev': true});
          continue;
        }
        await expectLater(ServerSettingsStore().applyAtStartup(),
            throwsA(isA<AuthStoreException>()));
        expect(box.get(ServerSettingsStore.settingsKey), {'dev': true});
        expect(deletes, 0);
      }
      if (ServerConfig.isAlpha) return;
      read = {'status': 'present', 'nonblank': true};
      failBeforeMarker = true;
      await expectLater(
          ServerSettingsStore().applyAtStartup(), throwsA(isA<HiveError>()));
      expect(deletes, 0);
      box = await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      expect(box.get(ServerSettingsStore.settingsKey), {'dev': true});

      failBeforeMarker = false;
      loseDeletionReply = true;
      await expectLater(ServerSettingsStore().applyAtStartup(),
          throwsA(isA<AuthStoreException>()));
      expect(box.get(ServerSettingsStore.settingsKey)['environment'], 'dev');
      expect(box.get(ServerSettingsStore.settingsKey)['legacy_key_removed'],
          isFalse);
      expect(deletes, 1);
      await box.close();
      loseDeletionReply = false;
      final readsBeforeRetry = reads;
      expect((await ServerSettingsStore().applyAtStartup()).dev, isTrue);
      expect(reads, readsBeforeRetry,
          reason: 'retry uses the committed choice');
      box = Hive.box(ServerSettingsStore.preferencesBoxName);
      expect(box.get(ServerSettingsStore.settingsKey)['legacy_key_removed'],
          isTrue);

      for (final legacy in [
        {'status': 'absent'},
        {'status': 'present', 'nonblank': false},
      ]) {
        await box.put(ServerSettingsStore.settingsKey, {'dev': true});
        read = legacy;
        expect((await ServerSettingsStore().applyAtStartup()).dev, isFalse);
      }
    });
  }

  test('malformed unrelated preferences preserve Dev and forwarding', () {
    final preferences = UserPreferences.fromJson({
      'developerModeEnabled': true,
      'autoPingInterval': 'malformed',
      'customApiEnabled': true,
      'customApiKey': 'synthetic-forwarding-key',
      'customApiUrl': 'https://forward.example.invalid',
    });
    expect(preferences.autoPingInterval, 30);
    expect(preferences.developerModeEnabled, isTrue);
    expect(preferences.customApiEnabled, isTrue);
    expect(preferences.customApiKey, 'synthetic-forwarding-key');
    expect(preferences.customApiUrl, 'https://forward.example.invalid');
  });

  test('signature purposes reject malformed controls and other main paths',
      () async {
    const channel = MethodChannel(NativeKeys.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return Uint8List(64);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const bridge = NativeKeys(channel: channel);
    final request = NativeKeyAlias.reserve(_dev, NativeKeyKind.request);
    final recording = NativeKeyAlias.reserve(_dev, NativeKeyKind.recording);
    final batch = _json(_fixture['requests']['batch']);
    final header = (batch['signing_input'] as String).split('.').first;
    final claims = _json(batch['claims']);
    final forbidden = '$header.${authBase64Url(utf8.encode(jsonEncode({
          ...claims,
          'htu': '$_dev/private',
        })))}';
    final outcomes = await Future.wait([
      for (final (alias, purpose, bytes) in [
        (
          request,
          SignaturePurpose.requestProof,
          Uint8List.fromList(utf8.encode(forbidden))
        ),
        (
          recording,
          SignaturePurpose.recordingOpen,
          authControlBytes({
            'protocol': appAuthProtocol,
            'action': 'open',
            'kind': 'local',
            'audience': _dev,
            'environment': 'dev',
          })
        ),
        (
          recording,
          SignaturePurpose.recordingFinal,
          authControlBytes({
            'protocol': appAuthProtocol,
            'action': 'final',
            'recording_id': authBase64Url(List.filled(16, 2)),
            'chunk_count': 8193,
            'opening_hash': authDigest([1]),
            'chunks_hash': authDigest([2]),
          })
        ),
      ])
        bridge.sign(alias, bytes, purpose: purpose).then(
              (_) => false,
              onError: (Object error) => error is NativeKeyException,
            ),
    ]);
    expect(outcomes, [true, true, true]);
    expect(calls, isEmpty);
  });

  test('all bridge failure categories are typed and credentials stay redacted',
      () async {
    const channel = MethodChannel(NativeKeys.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    for (final failure in NativeKeyFailure.values) {
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(
            code: failure.name, details: 'synthetic-secret');
      });
      await expectLater(
          const NativeKeys().createRequestKey(_live, null),
          throwsA(isA<NativeKeyException>()
              .having((error) => error.failure, 'failure', failure)
              .having((error) => error.toString(), 'text',
                  isNot(contains('secret')))));
    }
    // No platform peer says nothing about the device: that is an error, never
    // the peer's own "this device cannot attest".
    messenger.setMockMethodCallHandler(channel, null);
    await expectLater(
        const NativeKeys().createRequestKey(_live, null),
        throwsA(isA<NativeKeyException>().having((error) => error.failure,
            'failure', NativeKeyFailure.unavailable)));
  });
}
