import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/services/custom_api_service.dart';

void main() {
  const request = '0123456789abcdef0123456789abcdef';
  final key = 'ab' * 32;
  const at = 1798934400;

  test('matching and overheard replies survive cold retry and offline capture',
      () async {
    final dir = await Directory.systemTemp.createTemp('mm_discovery_');
    Hive.init(dir.path);
    if (!Hive.isAdapterRegistered(3)) {
      Hive.registerAdapter(ApiQueueItemAdapter());
    }
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });

    final box = await Hive.openBox<ApiQueueItem>('discovery');
    final queue = ApiQueueService(apiService: ApiService())..offlineMode = true;
    for (final match in [true, false, null]) {
      final id = match == null ? null : request;
      await queue.enqueueDisc(
        discoveryRequestId: id,
        discoveryMatched: match,
        latitude: 45,
        longitude: -75,
        repeaterId: 'ABABAB',
        nodeType: 'REPEATER',
        localSnr: 0,
        localRssi: -80,
        remoteSnr: 3,
        pubkeyFull: key,
        timestamp: at,
        externalAntenna: false,
      );
      await box.add(ApiQueueItem.fromDisc(
        discoveryRequestId: id,
        discoveryMatched: match,
        latitude: 45,
        longitude: -75,
        repeaterId: 'ABABAB',
        nodeType: 'REPEATER',
        localSnr: 0,
        localRssi: -80,
        remoteSnr: 3,
        pubkeyFull: key,
        timestamp: at,
        externalAntenna: false,
      ));
    }
    await box.close();
    final reopened = await Hive.openBox<ApiQueueItem>('discovery');
    final saved = [
      for (final row in reopened.values) row.copy().recordingRow()!
    ];
    expect(saved, queue.getOfflinePingsSnapshot());
    expect(saved[0]['discovery_matched'], true);
    expect(saved[1]['discovery_matched'], false);
    expect(saved[2], isNot(contains('discovery_matched')));
    expect(saved[2], isNot(contains('discovery_request_id')));
    for (final row in saved.take(2)) {
      expect(row['discovery_request_id'], request);
      expect(row['timestamp'], at);
      expect(row['public_key'], key);
      final forwarded = Map.of(row)
        ..removeWhere((name, _) => CustomApiService.privateFields.contains(name));
      expect(forwarded, saved.last);
    }
  });
}
