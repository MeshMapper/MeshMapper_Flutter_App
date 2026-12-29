import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/services/portal_account_cache_writer.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_switch_rules.dart';

import '../services/server_revision_fixture.dart';

void main() {
  setUp(ServerConfig.resetForTest);
  tearDown(ServerConfig.resetForTest);

  test('a switch completing during preflight invalidates the old connection',
      () async {
    final guard = ServerOperationGuard();
    final preflight = Completer<void>();
    final revision = ServerConfig.revision.value;
    final connects =
        preflight.future.then((_) => guard.beginConnection(revision));
    expect(guard.beginSwitch(), isTrue);
    invalidateServerRevision();
    guard.finishSwitch();
    preflight.complete();
    expect(await connects, isFalse);
    expect(guard.beginConnection(ServerConfig.revision.value), isTrue);
    guard.finishConnection();
  });

  test('a connection keeps its environment through the BLE retry gap',
      () async {
    final guard = ServerOperationGuard();
    final mayRerun = Completer<void>();
    final revision = ServerConfig.revision.value;
    expect(guard.beginConnection(revision), isTrue);
    final rerun = mayRerun.future.then((_) {
      final current = guard.connectionCurrent(revision);
      guard.finishConnection();
      return current;
    });
    // The transport is disconnected while the workflow waits to rerun.
    expect(guard.beginSwitch(), isFalse);
    mayRerun.complete();
    expect(await rerun, isTrue);
    expect(guard.beginSwitch(), isTrue);
    guard.finishSwitch();
  });

  test('a paused cache write cannot overwrite the other server',
      () async {
    final directory =
        await Directory.systemTemp.createTemp('portal_cache_test');
    Hive.init(directory.path);
    final box = await Hive.openBox('portal_cache');
    addTearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });
    final writer = PortalAccountCacheWriter();
    final opening = Completer<void>();
    final allowOpen = Completer<Box<dynamic>?>();
    final pendingFields = <String, Object?>{
      'portal_companions': ['pending-companion'],
      'portal_overview': {'points': 7},
      'portal_link_declined_devices': {'pending-radio': true},
    };
    final pending = writer.save(() {
      opening.complete();
      return allowOpen.future;
    }, accountFields: pendingFields, deviceFields: {'global-device-setting': true});
    await opening.future;
    (pendingFields['portal_companions']! as List).clear();
    (pendingFields['portal_overview']! as Map)['points'] = 0;
    if (ServerConfig.isAlpha) {
      ServerConfig.useLive();
      expect(ServerConfig.isDev, isTrue);
    } else {
      ServerConfig.useDev();
    }
    const savedSuffix = ServerConfig.isAlpha ? '' : '@dev.meshmapper.net';
    const pendingSuffix = ServerConfig.isAlpha ? '@dev.meshmapper.net' : '';
    final saved = <String, Object?>{
      'portal_companions$savedSuffix': ['saved-companion'],
      'portal_overview$savedSuffix': {'points': 52},
      'portal_link_declined_devices$savedSuffix': {'saved-radio': true},
    };
    await box.putAll(saved);
    allowOpen.complete(box);
    await pending;
    expect(box.toMap(), {
      'portal_companions$pendingSuffix': ['pending-companion'],
      'portal_overview$pendingSuffix': {'points': 7},
      'portal_link_declined_devices$pendingSuffix': {'pending-radio': true},
      'global-device-setting': true,
      ...saved,
    });
  });

  final source =
      File('lib/providers/app_state_provider.dart').readAsStringSync();

  test('each radio entry pins the server before waiting for preflight', () {
    for (final entry in ['BLE', 'TCP', 'USB', 'serial']) {
      final boundary = source.indexOf("_refuseConnectIfImprecise('$entry'");
      expect(boundary, greaterThan(0));
      final start = source.lastIndexOf('Future<void> connect', boundary);
      final ownership = source.lastIndexOf('final serverRevision', boundary);
      expect(ownership, greaterThan(start), reason: entry);
    }
  });

  test('a pending BLE rerun participates in the server switch block', () {
    final start = source.indexOf('String? get _serverChangeBlock');
    final end = source.indexOf('Future<String?> setServer(', start);
    expect(source.substring(start, end), contains('_connectRerunPending'));
  });

  test('portal account cache captures one snapshot before waiting on Hive', () {
    final start = source.indexOf('Future<void> _savePortalAccountState()');
    final end = source.indexOf('String _pkPrefix', start);
    final body = source.substring(start, end);
    final open = body.indexOf('await');
    expect(body.substring(0, open), contains('_portalCompanions'));
    expect(body.substring(0, open), contains('_portalLinkDeclinedDevices'));
    expect(body.substring(open), isNot(contains('_portalCompanionsField')));
  });
}
