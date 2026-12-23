import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';
import 'package:mesh_mapper/utils/coverage_refresh.dart';

void main() {
  const advert = <String, dynamic>{
    'type': 'ADVERT',
    'packet': '1200AB',
    'lat': 45.0,
    'lon': -75.0,
    'timestamp': 42,
    'radio_freq': '915,125,7,5'
  };
  const rx = <String, dynamic>{'type': 'RX'};
  const accepted = '{"success":true,"advert_summary":{"received":1,'
      '"accepted":1,"duplicates":0,"rejected":0,"errors":0}}';
  Future<bool> record(ApiQueueService queue, {int? generation}) =>
      queue.enqueueAdvert(
          packet: '1200AB',
          latitude: 45,
          longitude: -75,
          timestamp: 42,
          radioFreq: '915,125,7,5',
          expectedGeneration: generation ?? queue.generation);

  test(
      'offline stores only wire fields and rejects stale generations and pause',
      () async {
    final api = ApiService();
    addTearDown(api.dispose);
    final queue = ApiQueueService(apiService: api);
    expect(await record(queue), isFalse);
    queue.offlineMode = true;
    expect(await record(queue, generation: -1), isFalse);
    queue.setOfflineRecordingPaused(true);
    expect(await record(queue), isFalse);
    queue.setOfflineRecordingPaused(false);
    expect(await record(queue), isTrue);
    expect(queue.getOfflinePingsSnapshot(), [advert]);
    expect(changesCoverage('ADVERT'), isFalse);
  });

  for (final succeeds in [false, true]) {
    for (final mixed in [false, true]) {
      test(
          'offline success=$succeeds mixed=$mixed preserves failed suffix and never forwards adverts',
          () async {
        final input = [advert, if (mixed) rx];
        final posted = <Map<String, dynamic>>[];
        final forwarded = <Map<String, dynamic>>[];
        var stored = input;
        final result = await runOfflineChunkedUpload(input,
            scopeDiscoveryOffered: true,
            batchSize: 50,
            persistRows: (rows) async {
              stored = rows;
            },
            uploadChunk: (rows, n, count) async {
              posted.addAll(rows);
              return succeeds || rows.single['type'] != 'ADVERT';
            },
            forwardChunk: (rows, n) => forwarded.addAll(rows));
        expect(posted, [if (mixed) rx, advert]);
        expect(forwarded, [if (mixed) rx]);
        expect(result.orderedRows, stored);
        expect(stored.skip(result.uploadedCount), [if (!succeeds) advert]);
      });
    }
  }

  for (final reconnect in [true, false]) {
    test(
        'live batch excludes adverts from stats and retries a stale socket on reconnect=$reconnect',
        () async {
      final posts = <List<dynamic>>[];
      late ApiService api;
      Future<void> auth() => api.requestAuth(
          reason: 'connect', publicKey: 'AB' * 32, lat: 45, lon: -75);
      api = ApiService(client: MockClient((request) async {
        if (request.url.path.endsWith('/auth')) {
          return http.Response(
              jsonEncode({
                'success': true,
                'session_id': 'YOW-20260927-0001',
              }),
              200);
        }
        posts.add(jsonDecode(request.body)['data'] as List);
        if (reconnect && posts.length == 1) {
          await auth();
          throw http.ClientException(
              'Connection closed before full header was received', request.url);
        }
        return http.Response(
            posts.last.single['type'] == 'ADVERT'
                ? accepted
                : '{"success":true}',
            200);
      }));
      addTearDown(api.dispose);
      await auth();
      final queue = ApiQueueService(apiService: api);
      addTearDown(queue.dispose);
      final uploaded = <String>[];
      queue.onUploadSuccess = (count, items) {
        expect(count, 1);
        uploaded.addAll(items.map((item) => item.type));
      };
      expect(await record(queue), isTrue);
      await queue.enqueueDefer(
          latitude: 45, longitude: -75, held: 'TX', timestamp: 42);
      await queue.flushQueue();
      await queue.flushQueue();
      expect(posts, hasLength(reconnect ? 3 : 2));
      expect(posts.first.single, advert);
      expect(posts.last.map((row) => row['type']), ['DEFER']);
      expect(uploaded, ['DEFER']);
      expect(queue.queueSize, 0);
    });
  }
  test('session release flushes pings before the separate advert request',
      () async {
    final posts = <String>[];
    final api = ApiService(client: MockClient((request) async {
      if (request.url.path.endsWith('/auth')) {
        return http.Response(
            '{"success":true,"session_id":"YOW-20260927-0001"}', 200);
      }
      posts.add(jsonDecode(request.body)['data'].single['type'] as String);
      return http.Response(
          posts.last == 'ADVERT' ? accepted : '{"success":true}', 200);
    }));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'AB' * 32, lat: 45, lon: -75);
    final queue = ApiQueueService(apiService: api);
    addTearDown(queue.dispose);
    expect(await record(queue), isTrue);
    await queue.enqueueDefer(
        latitude: 45, longitude: -75, held: 'TX', timestamp: 42);
    await queue.forceUploadWithHoldWait();
    expect(posts, ['DEFER', 'ADVERT']);
    expect(queue.queueSize, 0);
  });

  test('an outage cannot grow the online advert queue without bound', () async {
    final api = ApiService(
        client: MockClient((request) async => http.Response(
            '{"success":true,"session_id":"YOW-20260927-0001"}', 200)));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'AB' * 32, lat: 45, lon: -75);
    final queue = ApiQueueService(apiService: api);
    for (int i = 0; i < ApiQueueService.maxQueuedAdverts; i++) {
      expect(await record(queue), isTrue);
    }
    expect(await record(queue), isFalse);
    await queue.enqueueDefer(
        latitude: 45, longitude: -75, held: 'TX', timestamp: 42);
    expect(queue.queueSize, ApiQueueService.maxQueuedAdverts + 1);
    queue.dispose();
  });

  test(
      'live adverts retry a processing outage until the batch is accounted for',
      () async {
    var attempts = 0;
    final api = ApiService(client: MockClient((request) async {
      if (request.url.path.endsWith('/auth')) {
        return http.Response(
            '{"success":true,"session_id":"YOW-20260927-0001"}', 200);
      }
      expect(jsonDecode(request.body)['data'], [advert]);
      attempts++;
      if (attempts <= 6) {
        return http.Response('{"success":false,"reason":"db_busy"}', 503);
      }
      if (attempts == 7) return http.Response('{"success":true}', 200);
      return http.Response(accepted, 200);
    }));
    addTearDown(api.dispose);
    await api.requestAuth(
        reason: 'connect', publicKey: 'AB' * 32, lat: 45, lon: -75);
    final queue = ApiQueueService(apiService: api);
    addTearDown(queue.dispose);
    expect(await record(queue), isTrue);
    for (var i = 0; i < 7; i++) {
      await queue.flushQueue();
      expect(queue.queueSize, 1);
      queue.heldItems.single.lastRetryAt = DateTime.utc(2000);
    }
    await queue.flushQueue();
    expect(attempts, 8);
    expect(queue.queueSize, 0);
    api.clearSession();
    expect(await record(queue), isFalse);
  });

  test('duplicates and invalid packets are terminal, incomplete counts retry',
      () {
    const summary = {
      'received': 2,
      'accepted': 0,
      'duplicates': 1,
      'rejected': 1,
      'errors': 0
    };
    expect(validAdvertSummary(summary, 2), isTrue);
    expect(validAdvertSummary(summary, 3), isFalse);
    expect(validAdvertSummary({...summary, 'duplicates': 0}, 2), isFalse);
    expect(validAdvertSummary({...summary, 'errors': 1}, 2), isFalse);
  });

  test('offline rate limit keeps the batch for the next upload', () async {
    var attempts = 0;
    final api = ApiService(
        client: MockClient((request) async => ++attempts == 1
            ? http.Response('{"success":false,"reason":"rate_limited"}', 429,
                headers: {'retry-after': '60'})
            : http.Response(accepted, 200)));
    addTearDown(api.dispose);
    expect(await api.uploadBatchWithSessionId([advert], 'offline'),
        UploadResult.held);
    expect(await api.uploadBatchWithSessionId([advert], 'next'),
        UploadResult.success);
  });

  test('partial advert errors can retry without replaying pings', () async {
    final api = ApiService(
        client: MockClient((request) async => http.Response(
            '{"success":true,"advert_summary":{"errors":1}}', 200)));
    addTearDown(api.dispose);
    expect(await api.uploadBatchWithSessionId([advert], 'offline'),
        UploadResult.retryable);
    expect(await api.uploadBatchWithSessionId([rx, advert], 'offline'),
        UploadResult.retryable);
  });

  test('activity drives marker age while last heard stays intact', () {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final old = now - 31 * 86400;
    final row = {'id': 'AB', 'lat': 45, 'lon': -75, 'last_heard': old};
    final stale = Repeater.fromJson(row);
    expect(stale.isHeardRecently, isFalse);
    expect(stale.isActive, isFalse);
    final active = Repeater.fromJson({
      ...row,
      'last_activity': now,
      'last_discovery': now,
      'discovered_via': 'wardriver',
    });
    final cached = Repeater.fromJson(active.copyWith().toJson());
    expect(cached.lastHeard, old);
    expect(cached.heardAt, now);
    expect(cached.lastDiscovery, now);
    expect(cached.discoveredVia, 'wardriver');
    expect(cached.isActive, isTrue);
    expect(cached.isHeardRecently, isTrue);
  });
}
