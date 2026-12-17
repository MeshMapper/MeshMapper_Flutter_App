import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:mesh_mapper/services/offline_session_service.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart'
    show drainForDisconnect;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/api_queue_service.dart';
import 'package:mesh_mapper/services/api_service.dart';

/// Regression tests for #437: driving without cell coverage loses samples.
///
/// A phone with no signal fails the POST at the socket, so the queue can't
/// tell "the server rejected this" from "I couldn't reach the server". Both
/// come back as UploadResult.retryable and both burn a slot on the 5-attempt
/// retry ladder. Once an item hits _maxRetries it is filtered out of every
/// future batch, nothing ever resets the counter, and `failedItems` (the only
/// thing that can still see it) has no callers, so the ping is stranded in
/// Hive for good.
void main() {
  /// An ApiService holding a live session whose /wardrive posts all fail the
  /// way an out-of-coverage phone fails: the socket never connects.
  Future<({ApiService api, List<String> wardrivePosts})> offlineApi(
      {Future<http.Response> Function()? answer}) async {
    final wardrivePosts = <String>[];
    final api = ApiService(client: MockClient((request) async {
      if (request.url.path.endsWith('/auth')) {
        return http.Response(
          json.encode({
            'success': true,
            'session_id': 'yow-20260824-0001',
            'tx_allowed': true,
            'rx_allowed': true,
            'expires_at': DateTime.now()
                .add(const Duration(hours: 1))
                .toUtc()
                .toIso8601String(),
          }),
          200,
        );
      }
      wardrivePosts.add(request.url.path);
      if (answer != null) return answer();
      throw const SocketException('Network is unreachable');
    }));

    await api.requestAuth(
      reason: 'connect',
      publicKey: 'ab' * 32,
      lat: 45.26974,
      lon: -75.77746,
      accuracyMeters: 5,
    );

    return (api: api, wardrivePosts: wardrivePosts);
  }

  Future<void> enqueueRx(ApiQueueService queue) => queue.enqueueRx(
        latitude: 45.26974,
        longitude: -75.77746,
        heardRepeats: '4e(12.25)',
        timestamp: 1750000000,
        repeaterId: '4e',
        externalAntenna: false,
      );

  for (final includeRx in [false, true]) {
    test('disconnect reports unconfirmed tagged TX with RX=$includeRx',
        () async {
      final harness = await offlineApi();
      final queue = ApiQueueService(apiService: harness.api);
      await queue.enqueueTx(
        latitude: 45,
        longitude: -75,
        heardRepeats: '4e',
        timestamp: 1750000000,
        externalAntenna: false,
        pingCounter: 1,
        wireTag: 'MM:sample',
      );
      if (includeRx) await enqueueRx(queue);
      final result = await drainForDisconnect(queue, harness.api);
      expect(result.tagged, 1);
      expect(result.pending.map((row) => row['type']), includeRx ? ['RX'] : []);
      await queue.clearOnDisconnect();
    });
  }

  test('disconnect preserves stranded RX for a manual offline retry', () async {
    SharedPreferences.setMockInitialValues({});
    final store = OfflineSessionService();
    await store.init();
    final harness = await offlineApi();
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);
    final (:pending, :tagged) = await drainForDisconnect(queue, harness.api);
    expect(tagged, 0);
    await store.saveSession(pending,
        devicePublicKey: 'ab' * 32, deviceName: 'Test');
    await queue.clearOnDisconnect();
    final reopened = OfflineSessionService();
    await reopened.init();
    expect(queue.queueSize, 0);
    final session = reopened.sessions.single;
    expect(session.uploaded, isFalse);
    expect(session.pingCount, 1);
    expect(session.deviceName, 'Test');
    expect(session.data['pings'].single['type'], 'RX');
    expect(harness.wardrivePosts, hasLength(2));
  });

  test('disconnect does not preserve a batch the server accepted', () async {
    final harness = await offlineApi(
        answer: () async => http.Response(jsonEncode({'success': true}), 200));
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);
    final result = await drainForDisconnect(queue, harness.api);
    expect(result.pending, isEmpty);
    expect(result.tagged, 0);
    expect(queue.queueSize, 0);
    await queue.clearOnDisconnect();
  });

  test('disconnect never saves a revoked session for replay', () async {
    final harness = await offlineApi(
        answer: () async => http.Response(
            jsonEncode({
              'success': false,
              'reason': 'session_revoked',
              'sub_reason': 'stationary'
            }),
            401));
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);
    final result = await drainForDisconnect(queue, harness.api);
    expect(result.pending, isEmpty);
    expect(result.tagged, 0);
    expect(harness.api.hasSession, isFalse);
    await queue.clearOnDisconnect();
  });

  test('late upload cannot start a new round after the disconnect bound',
      () async {
    final late = Completer<http.Response>();
    final harness = await offlineApi(answer: () => late.future);
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);
    final (:pending, :tagged) = await drainForDisconnect(queue, harness.api,
        limit: const Duration(milliseconds: 100));
    expect(tagged, 0);
    expect(pending, hasLength(1));
    await queue.clearOnDisconnect();
    late.complete(http.Response('busy', 503));
    await queue.waitForUploadToFinish();
    expect(harness.wardrivePosts, hasLength(1));
  });

  test('a late live acknowledgement cannot update a new offline drive',
      () async {
    final response = Completer<http.Response>();
    final harness = await offlineApi(answer: () => response.future);
    final queue = ApiQueueService(apiService: harness.api);
    addTearDown(queue.dispose);
    var reported = 0;
    queue.onUploadSuccess = (count, items) => reported += count;
    await enqueueRx(queue);
    final saved = await drainForDisconnect(queue, harness.api,
        limit: const Duration(milliseconds: 100));
    expect(saved.pending, hasLength(1));
    await queue.clear();
    queue.offlineMode = true;
    queue.resumeScheduledUploads();
    await enqueueRx(queue);
    response.complete(http.Response('{"success":true}', 200));
    await queue.waitForUploadToFinish();
    expect(reported, 0);
    expect(queue.offlinePingCount, 1);
  });

  test('an unreachable network must not consume the retry ladder', () async {
    final harness = await offlineApi();
    // No init(), so Hive stays closed and the service uses its in-memory
    // queue. Same enqueue/upload code paths, no Hive box needed.
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);

    await queue.flushQueue();
    await queue.flushQueue();

    expect(
      harness.wardrivePosts,
      hasLength(2),
      reason: 'both flushes should have tried the network. If the second was '
          'skipped, the first failure started the backoff ladder, which means '
          'a dead socket is being counted as a server rejection',
    );
  });

  test('a ping is stranded by a 30 second outage', () async {
    final harness = await offlineApi();
    final queue = ApiQueueService(apiService: harness.api);
    await enqueueRx(queue);

    // Walk the real backoff ladder: 1s, 2s, 4s, 8s, 16s. Real time, because
    // isReadyForRetry reads DateTime.now() directly.
    for (var i = 0; i < 6; i++) {
      await queue.flushQueue();
      // Wait out the backoff a failed attempt would have armed, so the next
      // flush is a real attempt. 1s, 2s, 4s, 8s, 16s is the whole ladder.
      if (i < 5) await Future<void>.delayed(Duration(seconds: 1 << i));
    }

    expect(queue.queueSize, 1, reason: 'the sample is still held in the queue');
    expect(
      queue.failedItems,
      isEmpty,
      reason: 'nothing in the app ever reads failedItems or resets retryCount, '
          'so an item that lands here is coverage the user will never get',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('coming back online revives what the ladder wrote off', () async {
    // An item can still exhaust the ladder against a server that is reachable
    // but keeps rejecting: five 500s in a row. Nothing resets the counter, so
    // without a revive it would sit in Hive forever (#437).
    var reachable = false;
    final api = ApiService(client: MockClient((request) async {
      if (request.url.path.endsWith('/auth')) {
        return http.Response(
          json.encode({
            'success': true,
            'session_id': 'yow-20260824-0002',
            'tx_allowed': true,
            'rx_allowed': true,
          }),
          200,
        );
      }
      return reachable
          ? http.Response(json.encode({'success': true}), 200)
          : http.Response('upstream is having a moment', 500);
    }));
    await api.requestAuth(
      reason: 'connect',
      publicKey: 'ab' * 32,
      lat: 45.26974,
      lon: -75.77746,
      accuracyMeters: 5,
    );

    final queue = ApiQueueService(apiService: api);
    await enqueueRx(queue);
    // RX pings sit in the per-repeater buffer until a flush moves them into the
    // queue proper, so this first pass is what makes the item visible at all.
    await queue.flushQueue();

    // Strand it. Set the retry state directly rather than spending 31 seconds
    // of real time climbing the ladder.
    for (final item in queue.heldItems) {
      item.retryCount = 5;
      item.lastRetryAt = null;
    }
    expect(queue.failedItems, hasLength(1),
        reason: 'precondition: the item is past the ladder');

    // A second ping arrives and the server is answering again.
    reachable = true;
    await enqueueRx(queue);
    await queue.flushQueue();

    expect(queue.failedItems, isEmpty,
        reason: 'a successful upload proves the server is reachable, so the '
            'written-off item goes back in the running');
    await queue.flushQueue();
    expect(queue.queueSize, 0,
        reason: 'and on the next pass it actually uploads');
  });
}
