import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/device_catalog.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/device_model_service.dart';
import 'package:mesh_mapper/services/server_config.dart';

import 'device_model_service_catalog_test.dart' show catalogJson;
import 'server_revision_fixture.dart';

class _DelayedStorage implements DeviceCatalogStorage {
  final blocked = Completer<void>(), resume = Completer<void>();
  final values = <String, String>{};
  @override
  Future<void> reload() async {}
  @override
  String? getString(String key) => values[key];
  @override
  Future<bool> remove(String key) async {
    values.remove(key);
    return true;
  }

  @override
  Future<bool> setString(String key, String value) async {
    if (key == ServerConfig.scoped('device_catalog_slot_a_v1') && !blocked.isCompleted) {
      blocked.complete();
      await resume.future;
    }
    values[key] = value;
    return true;
  }
}

void main() {
  tearDown(ServerConfig.resetForTest);
  test('late catalog write leaves the new server and its slot untouched',
      () async {
    ServerConfig.resetForTest();
    final storage = _DelayedStorage();
    const devPointer = 'device_catalog_active_slot_v1@dev.meshmapper.net';
    const otherSuffix = ServerConfig.isAlpha ? '' : '@dev.meshmapper.net';
    const otherPointer = 'device_catalog_active_slot_v1$otherSuffix';
    const otherSlot = 'device_catalog_slot_a_v1$otherSuffix';
    storage.values[otherPointer] = 'a';
    final other = DeviceCatalog.fromJson(catalogJson(1)).toJsonString();
    storage.values[otherSlot] = other;
    final service = DeviceModelService(
        loadStorage: () async => storage,
        fetchCatalog: () async =>
            DeviceCatalog.fromJson(catalogJson(ServerConfig.isDev ? 3 : 2)));
    await service.initialize();
    final pending = service.refreshFuture;
    await storage.blocked.future;
    if (ServerConfig.isAlpha) {
      ServerConfig.useLive();
      expect(ServerConfig.isDev, isTrue);
      storage.resume.complete();
      await pending;
      expect(storage.values[otherSlot], other);
      expect(storage.values[otherPointer], 'a');
      expect(storage.values[devPointer], 'a');
    } else {
      ServerConfig.useDev();
      await service.reloadForServer();
      await service.refreshFuture;
      expect(service.catalog?.revision, 3);
      expect(storage.values[devPointer], 'b');
      storage.resume.complete();
      await pending;
      expect(storage.values[devPointer], 'b');
    }
    expect(service.catalog?.revision, 3);
    ServerConfig.resetForTest();
  });
  for (final dev in [false, true]) {
    for (final status in [false, true]) {
      test('swap during ${status ? 'status' : 'repeater'} read, start dev=$dev',
          () async {
        ServerConfig.resetForTest();
        ServerConfig.buildKeyForTest = 'mock-live';
        if (dev) ServerConfig.useDev();
        ServerConfig.devKeyForTest = 'mock-dev';
        final started = Completer<void>(), resume = Completer<void>();
        final requests = <String>[];
        final api = ApiService(client: MockClient((r) async {
          final key =
              status ? jsonDecode(r.body)['key'] : r.headers['X-API-Key'];
          requests.add(r.url.host);
          expect(key, dev || ServerConfig.isAlpha ? 'mock-dev' : 'mock-live');
          if (requests.length == 1) {
            started.complete();
            await resume.future;
            throw http.ClientException(
                'Connection closed before full header was received', r.url);
          }
          return http.Response(status ? '{"in_zone":true}' : '[]', 200);
        }));
        final response = status
            ? api.checkZoneStatus(
                lat: 45, lon: -75, accuracyMeters: 5, appVersion: 'test')
            : api.fetchRepeaters('SEA');
        await started.future;
        api.resetForServerChange();
        invalidateServerRevision();
        resume.complete();
        try {
          await response;
        } on Exception {/* A cancelled read may throw. */}

        expect(requests, hasLength(1));
        ServerConfig.resetForTest();
      });
    }
  }
}
