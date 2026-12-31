import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/debug_submit_service.dart';
import 'package:mesh_mapper/services/device_model_service.dart';
import 'package:mesh_mapper/services/portal_account_service.dart';
import 'package:mesh_mapper/services/portal_token_store.dart';
import 'package:mesh_mapper/services/repeater_admin/repeater_admin_api.dart';
import 'package:mesh_mapper/services/server_config.dart';

const _liveKey = 'live-key-for-tests';
const _devKey = 'dev-key-for-tests';

void main() {
  setUp(() {
    ServerConfig.resetForTest();
    ServerConfig.buildKeyForTest = _liveKey;
  });
  tearDown(ServerConfig.resetForTest);

  group('build default', () {
    const host = ServerConfig.isAlpha ? 'dev.meshmapper.net' : 'meshmapper.net';
    const suffix = ServerConfig.isAlpha ? '@dev.meshmapper.net' : '';
    test('every address is the one the app has always used', () {
      expect(ServerConfig.isDev, ServerConfig.isAlpha);
      expect(ServerConfig.baseDomain, host);
      expect(ApiService.baseUrl, 'https://$host');
      expect(ApiService.wardriveEndpoint,
          'https://$host/wardrive-api.php/wardrive');
      expect(
          ApiService.geoAuthStatusUrl, 'https://$host/wardrive-api.php/status');
      expect(ApiService.geoAuthUrl, 'https://$host/wardrive-api.php/auth');
      expect(ApiService.borderUrl, 'https://$host/wardrive-api.php/border');
      expect(ApiService.deviceCatalogUrl,
          'https://$host/wardrive-api.php/devices');
      expect(
          RepeaterAdminApi.endpoint, 'https://$host/wardrive-api.php/repeater');
      expect(ServerConfig.regionHost('YOW'), 'yow.$host');
      expect(ServerConfig.regionUrl('ONQC'), 'https://onqc.$host');
      expect(PortalApi.baseUrl, 'https://portal.$host');
      expect(ServerConfig.portalHost, 'portal.$host');
      expect(DebugSubmitService.baseUrl, 'https://$host/debug/submitdebug.php');
      expect(ServerConfig.onboardingUrl, 'https://$host/?onboarding');
    });

    test('the key is the build-time key', () {
      expect(ApiService.apiKey, ServerConfig.isAlpha ? '' : _liveKey);
      expect(ServerConfig.apiKey, ServerConfig.isAlpha ? '' : _liveKey);
    });

    test('storage names are the ones a normal install already has', () {
      expect(ServerConfig.storageSuffix, suffix);
      expect(
          ServerConfig.scoped('offline_sessions'), 'offline_sessions$suffix');
      expect(SecureTokenStore.tokenKey, 'portal_app_token$suffix');
      expect(SecureTokenStore.pendingPkceKey, 'portal_pending_pkce$suffix');
      expect(DeviceModelService.catalogCacheKey, 'device_catalog_v1$suffix');
      expect(DeviceModelService.outboxKey,
          'device_catalog_unknown_outbox_v1$suffix');
      expect(ServerConfig.recordTag, ServerConfig.isAlpha ? host : null);
    });
  });

  const lockedLive = ServerConfig.buildType != 'dev' && !ServerConfig.isAlpha;
  group('server selection', () {
    if (lockedLive) {
      test('locked Live ignores Dev even with a Dev key available', () {
        final before = ServerConfig.revision.value;
        ServerConfig.devKeyForTest = _devKey;
        ServerConfig.useDev();
        expect(ServerConfig.environment, ServerEnvironment.live);
        expect(ApiService.baseUrl, 'https://meshmapper.net');
        expect(ServerConfig.regionHost('YOW'), 'yow.meshmapper.net');
        expect(PortalApi.baseUrl, 'https://portal.meshmapper.net');
        expect(ApiService.apiKey, _liveKey);
        expect(ServerConfig.revision.value, before);
      });

      test('locked Live keeps its storage and rejects Dev records', () {
        ServerConfig.useDev();
        expect(ServerConfig.scoped('offline_sessions'), 'offline_sessions');
        expect(SecureTokenStore.tokenKey, 'portal_app_token');
        expect(
            DeviceModelService.outboxKey, 'device_catalog_unknown_outbox_v1');
        expect(ServerConfig.recordTag, isNull);
        expect(ServerConfig.ownsRecord(null), isTrue);
        expect(ServerConfig.ownsRecord('dev.meshmapper.net'), isFalse);
        expect(ServerConfig.ownsRecord(''), isFalse);
      });
      return;
    }

    setUp(() {
      ServerConfig.useDev();
      ServerConfig.devKeyForTest = _devKey;
    });

    test('every address derives from the one fixed dev domain', () {
      expect(ServerConfig.isDev, isTrue);
      expect(ServerConfig.devDomain, 'dev.meshmapper.net');
      expect(ServerConfig.baseDomain, 'dev.meshmapper.net');
      expect(ApiService.baseUrl, 'https://dev.meshmapper.net');
      expect(ApiService.wardriveEndpoint,
          'https://dev.meshmapper.net/wardrive-api.php/wardrive');
      expect(ApiService.geoAuthStatusUrl,
          'https://dev.meshmapper.net/wardrive-api.php/status');
      expect(ApiService.geoAuthUrl,
          'https://dev.meshmapper.net/wardrive-api.php/auth');
      expect(ApiService.borderUrl,
          'https://dev.meshmapper.net/wardrive-api.php/border');
      expect(ApiService.deviceCatalogUrl,
          'https://dev.meshmapper.net/wardrive-api.php/devices');
      expect(RepeaterAdminApi.endpoint,
          'https://dev.meshmapper.net/wardrive-api.php/repeater');
      expect(ServerConfig.regionHost('YOW'), 'yow.dev.meshmapper.net');
      expect(ServerConfig.regionUrl('yul'), 'https://yul.dev.meshmapper.net');
      expect(PortalApi.baseUrl, 'https://portal.dev.meshmapper.net');
      expect(PortalApi.action('me').toString(),
          'https://portal.dev.meshmapper.net/portal_app_api.php?action=me');
      expect(DebugSubmitService.baseUrl,
          'https://dev.meshmapper.net/debug/submitdebug.php');
    });

    test('the key is the dev key, and Live gets its own back', () {
      expect(ApiService.apiKey, _devKey);
      ServerConfig.useLive();
      expect(ApiService.apiKey, ServerConfig.isAlpha ? _devKey : _liveKey);
    });

    test('everything stored is named for the server', () {
      expect(ServerConfig.storageSuffix, '@dev.meshmapper.net');
      expect(SecureTokenStore.tokenKey, 'portal_app_token@dev.meshmapper.net');
      expect(SecureTokenStore.pendingPkceKey,
          'portal_pending_pkce@dev.meshmapper.net');
      expect(DeviceModelService.catalogCacheKey,
          'device_catalog_v1@dev.meshmapper.net');
      expect(DeviceModelService.outboxKey,
          'device_catalog_unknown_outbox_v1@dev.meshmapper.net');
      expect(ServerConfig.recordTag, 'dev.meshmapper.net');
    });

    test('a record only belongs to the server it names', () {
      expect(ServerConfig.ownsRecord('dev.meshmapper.net'), isTrue);
      expect(ServerConfig.ownsRecord(null), isFalse, reason: 'untagged = Live');
      expect(ServerConfig.ownsRecord('other.example.org'), isFalse);
      ServerConfig.useLive();
      expect(ServerConfig.ownsRecord(null), !ServerConfig.isAlpha);
      expect(ServerConfig.ownsRecord(''), isFalse);
      expect(
          ServerConfig.ownsRecord('dev.meshmapper.net'), ServerConfig.isAlpha);
    });

    test('a change of server bumps the revision, a repeat does not', () {
      final before = ServerConfig.revision.value;
      const step = ServerConfig.isAlpha ? 0 : 1;
      ServerConfig.useDev();
      expect(ServerConfig.revision.value, before);
      ServerConfig.useLive();
      expect(ServerConfig.revision.value, before + step);
      ServerConfig.useLive();
      expect(ServerConfig.revision.value, before + step);
      ServerConfig.useDev();
      expect(ServerConfig.revision.value, before + 2 * step);
    });
  });

  test('native transport has no shared App credential on either server', () {
    ServerConfig.resetForTest();
    expect(ApiService.apiKey, isEmpty);
    ServerConfig.useDev();
    expect(ApiService.apiKey, isEmpty);
  });

  group('the app cannot be pointed anywhere else', () {
    test('there are exactly two base domains, both fixed', () {
      expect(
          ServerConfig.baseDomain,
          ServerConfig.isAlpha
              ? ServerConfig.devDomain
              : ServerConfig.liveDomain);
      const expected = lockedLive ? 'meshmapper.net' : 'dev.meshmapper.net';
      ServerConfig.useDev();
      expect(ServerConfig.baseDomain, expected);
      expect(
        () => ServerEnvironment.fromAudience('https://evil.example.org'),
        throwsFormatException,
      );
      expect(ServerConfig.baseDomain, expected);
    });

    test('nothing under lib/ offers a way to type or store an address', () {
      final source = [
        'lib/services/server_config.dart',
        'lib/services/server_settings_store.dart',
        'lib/services/server_probe.dart',
        'lib/screens/settings/server_settings_card.dart',
      ].map((path) => File(path).readAsStringSync()).join('\n');
      for (final gone in [
        'normalizeDomain',
        'useCustom',
        'Server URL',
        "'domain'",
        'required String domain',
      ]) {
        expect(source.contains(gone), isFalse, reason: gone);
      }
    });
  });
}
