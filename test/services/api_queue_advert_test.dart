import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';

/// An ADVERT item carries a repeater advert heard on air. It is only queued
/// live once the server has offered advert collection; Offline Mode records
/// it and the offline upload strips it if the offer is missing. No init(),
/// so Hive stays closed and writes fall back to the memory queue.
void main() {
  ApiQueueService newQueue() => ApiQueueService(apiService: ApiService());

  const fields = <String, dynamic>{
    'packet': '1100AABB',
    'public_key': 'AB',
    'advert_timestamp': 1765500000,
    'node_type': 'REPEATER',
    'name': 'Osler',
    'hops': 0,
    'snr': 9.5,
    'rssi': -92,
  };

  Future<bool> enqueue(ApiQueueService queue,
          {double? altitude, String? altitudeRef}) =>
      queue.enqueueAdvert(
        advertFields: fields,
        latitude: 39.40,
        longitude: -76.60,
        timestamp: 1765500200,
        externalAntenna: true,
        noiseFloor: -104,
        altitude: altitude,
        altitudeRef: altitudeRef,
      );

  test('the row is the advert fields plus where and when it was heard',
      () async {
    final queue = newQueue()
      ..autoModeGetter = (() => 'passive')
      ..radioConfigGetter = (() => '910.525,62.5,7,5');

    expect(await enqueue(queue, altitude: 84.4, altitudeRef: 'msl'), isTrue);

    expect((await queue.extractAllAsJson()).single, {
      'type': 'ADVERT',
      'lat': 39.40,
      'lon': -76.60,
      'timestamp': 1765500200,
      ...fields,
      'noisefloor': -104,
      'external_antenna': true,
      'altitude': 84,
      'altitude_ref': 'msl',
      'radio_freq': '910.525,62.5,7,5',
    });
  });

  test('live, an advert is refused while the server has not offered it',
      () async {
    final queue = newQueue()..advertsAllowedGetter = (() => false);

    expect(await enqueue(queue), isFalse);
    expect(await queue.extractAllAsJson(), isEmpty);
  });

  test('Offline Mode records it whatever the gate says', () async {
    final queue = newQueue()
      ..advertsAllowedGetter = (() => false)
      ..offlineMode = true;

    expect(await enqueue(queue), isTrue);
    expect(queue.offlinePingCount, 1);
  });

  test('a non-finite position is refused', () async {
    final queue = newQueue();

    expect(
        await queue.enqueueAdvert(
          advertFields: fields,
          latitude: double.nan,
          longitude: -76.60,
          timestamp: 1765500200,
          externalAntenna: false,
        ),
        isFalse);
  });

  group('the live upload door', () {
    Future<({ApiQueueService queue, List<List<Map<String, dynamic>>> posted})>
        build() async {
      final posted = <List<Map<String, dynamic>>>[];
      final api = ApiService(client: MockClient((request) async {
        if (request.url.path.endsWith('/auth')) {
          return http.Response(
            json.encode({
              'success': true,
              'session_id': 'BWI-20261212-0001',
              'tx_allowed': true,
              'rx_allowed': true,
            }),
            200,
          );
        }
        final body = json.decode(request.body) as Map<String, dynamic>;
        posted.add((body['data'] as List).cast<Map<String, dynamic>>());
        return http.Response(json.encode({'success': true}), 200);
      }));
      await api.requestAuth(
        reason: 'connect',
        publicKey: 'AB' * 32,
        lat: 39.40,
        lon: -76.60,
        accuracyMeters: 5,
      );
      return (queue: ApiQueueService(apiService: api), posted: posted);
    }

    Future<void> enqueueTx(ApiQueueService queue) => queue.enqueueTx(
          latitude: 39.40,
          longitude: -76.60,
          heardRepeats: '4E(12.25)',
          timestamp: 1765500100,
          externalAntenna: false,
        );

    test('offered: the advert uploads beside the pings', () async {
      final t = await build();
      t.queue.advertsAllowedGetter = () => true;
      await enqueueTx(t.queue);
      await enqueue(t.queue);

      await t.queue.flushQueue();

      expect(t.posted.single.map((p) => p['type']), ['TX', 'ADVERT']);
      expect(t.posted.single.last['packet'], '1100AABB');
      expect(t.queue.queueSize, 0);
    });

    test('an offer withdrawn before the upload drops the queued advert',
        () async {
      final t = await build();
      var offered = true;
      t.queue.advertsAllowedGetter = () => offered;
      await enqueueTx(t.queue);
      await enqueue(t.queue);
      offered = false;

      await t.queue.flushQueue();

      expect(t.posted.single.map((p) => p['type']), ['TX']);
      expect(t.queue.queueSize, 0);
    });
  });

  group('offline upload', () {
    Map<String, dynamic> row(String type, int seq) =>
        {'type': type, 'seq': seq};

    final rows = [
      row('RX', 1),
      row('ADVERT', 2),
      row('TX', 3),
      row('ADVERT', 4),
    ];

    Future<
        ({
          OfflineChunkedUploadResult result,
          List<Map<String, dynamic>> sent,
          List<List<Map<String, dynamic>>> persisted,
        })> run({required bool offered}) async {
      final sent = <Map<String, dynamic>>[];
      final persisted = <List<Map<String, dynamic>>>[];
      final result = await runOfflineChunkedUpload(
        rows,
        scopeDiscoveryOffered: true,
        advertCollectionOffered: offered,
        batchSize: 50,
        persistRows: (ordered) async => persisted.add(ordered),
        uploadChunk: (chunk, _, __) async {
          sent.addAll(chunk);
          return true;
        },
        forwardChunk: (_, __) {},
      );
      return (result: result, sent: sent, persisted: persisted);
    }

    test('not offered: adverts are stripped and the strip is persisted first',
        () async {
      final r = await run(offered: false);

      expect(r.sent.map((e) => e['seq']), [1, 3]);
      expect(r.result.removedAdvertCount, 2);
      expect(r.result.removedScopesCount, 0);
      expect(r.result.uploadedCount, 2);
      expect(r.persisted.single.map((e) => e['seq']), [1, 3]);
    });

    test('offered: adverts upload in place and nothing is rewritten', () async {
      final r = await run(offered: true);

      expect(r.sent.map((e) => e['seq']), [1, 2, 3, 4]);
      expect(r.result.removedAdvertCount, 0);
      expect(r.persisted, isEmpty);
    });
  });
}
