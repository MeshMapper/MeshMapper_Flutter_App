import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_switch_rules.dart';

import 'server_revision_fixture.dart';

String? _reason({
  bool radioConnected = false,
  bool connecting = false,
  bool sessionActive = false,
  int queuedUploads = 0,
  bool uploading = false,
  int unsavedOfflinePings = 0,
}) =>
    serverSwitchBlockReason(
      radioConnected: radioConnected,
      connecting: connecting,
      sessionActive: sessionActive,
      queuedUploads: queuedUploads,
      uploading: uploading,
      unsavedOfflinePings: unsavedOfflinePings,
    );

void main() {
  group('offline upload and server change', () {
    setUp(ServerConfig.resetForTest);
    tearDown(ServerConfig.resetForTest);

    for (final dev in [false, true]) {
      test('either operation excludes the other, starting dev=$dev', () {
        if (dev) ServerConfig.useDev();
        final guard = ServerOperationGuard();
        expect(guard.beginSwitch(), isTrue);
        expect(guard.beginUpload(), isFalse);
        expect(guard.beginSwitch(), isFalse);
        guard.finishSwitch();

        expect(guard.beginUpload(), isTrue);
        expect(guard.beginSwitch(), isFalse);
        expect(guard.beginUpload(), isFalse);
        expect(guard.uploadCurrent, isTrue);
        guard.finishUpload();
        expect(guard.beginSwitch(), isTrue);
        guard.finishSwitch();
      });

      test('changing away and back invalidates the whole upload, dev=$dev', () {
        if (dev) ServerConfig.useDev();
        final guard = ServerOperationGuard();
        expect(guard.beginUpload(), isTrue);
        if (ServerConfig.isAlpha) {
          ServerConfig.useLive();
          expect(guard.uploadCurrent, isTrue);
        }
        invalidateServerRevision();
        expect(guard.uploadCurrent, isFalse);
        invalidateServerRevision();
        expect(guard.uploadCurrent, isFalse);
        guard.finishUpload();
        expect(guard.beginUpload(), isTrue);
        expect(guard.uploadCurrent, isTrue);
        guard.finishUpload();
      });
    }
  });

  test('allowed when nothing of the current server is in flight', () {
    expect(_reason(), isNull);
  });

  test('refused while a wardrive session is active, saying so', () {
    final reason = _reason(sessionActive: true, radioConnected: true);
    expect(reason, contains('session is active'));
    expect(reason, contains('Disconnect'));
  });

  test('refused while a radio is connected or connecting', () {
    expect(_reason(radioConnected: true), contains('radio is connected'));
    expect(_reason(connecting: true), contains('radio is connected'));
  });

  test('refused while pings are waiting to upload, with the count', () {
    expect(_reason(queuedUploads: 1), contains('1 ping is still waiting'));
    expect(_reason(queuedUploads: 12), contains('12 pings are still waiting'));
  });

  test('refused while an upload is running', () {
    expect(_reason(uploading: true), contains('upload is in progress'));
  });

  test('refused while an offline drive is not saved yet', () {
    expect(_reason(unsavedOfflinePings: 3), contains('offline drive'));
  });

  test('every refusal is a full sentence', () {
    for (final reason in [
      _reason(sessionActive: true),
      _reason(radioConnected: true),
      _reason(queuedUploads: 2),
      _reason(uploading: true),
      _reason(unsavedOfflinePings: 1),
    ]) {
      expect(reason, isNotNull);
      expect(reason, endsWith('.'));
    }
  });

  group('a refused key', () {
    tearDown(ServerConfig.resetForTest);

    test('in the browser uses the default server for the build', () {
      ServerConfig.resetForTest();
      expect(badKeyMessage(browser: true),
          ServerConfig.isAlpha
              ? 'This key is not valid on dev.meshmapper.net.'
              : 'Invalid API key. Please check configuration.');
    });

    test('in the browser on the dev server names that server', () {
      ServerConfig.useDev();
      expect(badKeyMessage(browser: true),
          'This key is not valid on dev.meshmapper.net.');
    });

    test('on a phone never mentions a key', () {
      for (final dev in [false, true]) {
        ServerConfig.resetForTest();
        if (dev) ServerConfig.useDev();
        final message = badKeyMessage();
        expect(message, isNot(contains('key')));
        expect(message, contains(ServerConfig.baseDomain));
        expect(message, contains('Update MeshMapper'));
      }
    });
  });
}
