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
import 'package:mesh_mapper/services/app_auth/native_keys.dart';
import 'package:mesh_mapper/services/custom_api_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:mesh_mapper/services/server_switch_rules.dart';

const _digest =
    'd3bfd873fdafcb5eaada198495b5f8af4c0e1fa0c0382fb4d2002933281abbbf';
final _fixtureFile = File('test/fixtures/app_auth/v1.json');
final _fixture =
    jsonDecode(_fixtureFile.readAsStringSync()) as Map<String, dynamic>;
final _android = _fixture['contexts']['android'] as Map<String, dynamic>;
final _jwk = PublicJwk.fromJson(_android['jwk'] as Map<String, dynamic>);
final _dev = ServerEnvironment.dev.audience;
final _live = ServerEnvironment.live.audience;

class _LegacyKeys extends InMemoryTokenStore {
  bool locked = false;
  bool failAfterDelete = false;
  int reads = 0;
  Completer<void>? allowRead;
  void Function()? onDelete;

  @override
  Future<String?> readServerKey() async {
    reads++;
    if (locked) throw PlatformException(code: 'locked');
    await allowRead?.future;
    return super.readServerKey();
  }

  @override
  Future<void> deleteServerKey() async {
    onDelete?.call();
    if (locked) throw PlatformException(code: 'locked');
    await super.deleteServerKey();
    if (failAfterDelete) throw StateError('Interrupted after deletion');
  }
}

class _Storage implements AuthStorage {
  final values = <String, String>{};
  bool locked = false;
  bool loseWrite = false;

  @override
  Future<String?> read(String key) async {
    if (locked) throw PlatformException(code: 'locked');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (!loseWrite) values[key] = value;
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
      expect(await keys.readServerKey(), isNull);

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
      expect(keys.reads, 1, reason: 'only the legacy key deletion check');
    });

    test('a fresh preference box still retires a surviving legacy key',
        () async {
      keys.serverKey = 'synthetic-keychain-only-key';
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(await keys.readServerKey(), isNull);
    });

    test('upgrade retains the previous effective Live selection', () async {
      await _legacyDev(preferences, keys);
      await preferences.put('preferences', {'developerModeEnabled': false});
      expect((await settings.applyAtStartup()).dev, isFalse);
      expect(await keys.readServerKey(), isNull);
    });

    test('a stored legacy Dev flag with no key was effectively Live', () async {
      await _legacyDev(preferences, keys);
      await keys.deleteServerKey();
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
      expect(await keys.readServerKey(), isNull);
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
      expect(keys.reads, 2,
          reason: 'read before migration and one deletion check');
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

    final devEntry =
        storage.values.keys.singleWhere((key) => key.endsWith('_dev'));
    storage.values[devEntry] = storage.values.values
        .singleWhere((value) => value.contains(liveState.installId!));
    await expectLater(
        AuthStore.open(_dev, storage: storage),
        throwsA(isA<AuthStoreException>().having(
            (error) => error.failure, 'failure', AuthStoreFailure.invalid)));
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
      'tags': ['MM:2ABCDEFGHIJ'],
      'issued_through': 2047,
    });
    expect(issued.firstCounter, 2047);
    expect(issued.tags.single, 'MM:2ABCDEFGHIJ');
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
              'tags': ['MM:2ABCDEFGHIJ'],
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
          _dev, platform == TargetPlatform.android ? hash : null);
      final live = await bridge.createRequestKey(_live, null);
      final recording = await bridge.createRecordingKey(_dev);
      expect(key.alias, isNot(live.alias));
      expect(recording.alias, isNot(key.alias));
      expect(calls.first.arguments['environment'], 'dev');
      expect(calls.first.arguments['audience'], _dev);
      expect(calls[1].arguments['environment'], 'live');
      if (platform == TargetPlatform.android) {
        expect(calls.first.arguments['challenge'], hash);
        expect(key.certificateChain?.single, [48, 0]);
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
      final sent = calls.length;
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
    messenger.setMockMethodCallHandler(channel, null);
    await expectLater(
        const NativeKeys().createRequestKey(_live, null),
        throwsA(isA<NativeKeyException>().having((error) => error.failure,
            'failure', NativeKeyFailure.unsupported)));
  });
}
