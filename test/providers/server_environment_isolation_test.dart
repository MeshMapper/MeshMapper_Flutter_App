import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/services/portal_account_cache_writer.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_switch_rules.dart';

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
    ServerConfig.useDev();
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

  test('a paused Live cache write cannot overwrite populated Dev fields',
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
    final live = <String, Object?>{
      'portal_companions': ['live-companion'],
      'portal_overview': {'points': 7},
      'portal_link_declined_devices': {'live-radio': true},
    };
    final pending = writer.save(() {
      opening.complete();
      return allowOpen.future;
    }, accountFields: live, deviceFields: {'global-device-setting': true});
    await opening.future;
    (live['portal_companions']! as List).clear();
    (live['portal_overview']! as Map)['points'] = 0;
    ServerConfig.useDev();
    final dev = <String, Object?>{
      ServerConfig.scoped('portal_companions'): ['dev-companion'],
      ServerConfig.scoped('portal_overview'): {'points': 52},
      ServerConfig.scoped('portal_link_declined_devices'): {'dev-radio': true},
    };
    await box.putAll(dev);
    allowOpen.complete(box);
    await pending;
    expect(box.toMap(), {
      'portal_companions': ['live-companion'],
      'portal_overview': {'points': 7},
      'portal_link_declined_devices': {'live-radio': true},
      'global-device-setting': true,
      ...dev,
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
