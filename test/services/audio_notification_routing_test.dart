import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:just_audio/just_audio.dart';
import 'package:mesh_mapper/services/audio_service.dart';
import 'package:mesh_mapper/services/sound_notification_service.dart';

class _Session extends Fake implements AudioSession {
  final changes = <bool>[];

  @override
  Future<void> configure(AudioSessionConfiguration configuration) async {}

  @override
  Future<bool> setActive(bool active,
      {AVAudioSessionSetActiveOptions? avAudioSessionSetActiveOptions,
      AndroidAudioFocusGainType? androidAudioFocusGainType,
      AndroidAudioAttributes? androidAudioAttributes,
      bool? androidWillPauseWhenDucked,
      AudioSessionConfiguration fallbackConfiguration =
          const AudioSessionConfiguration.music()}) async {
    changes.add(active);
    return true;
  }
}

class _Player extends Fake implements AudioPlayer {
  int disposals = 0;
  bool failLoad = false;
  Completer<void>? loading;
  final started = Completer<void>();

  @override
  Future<Duration?> setAsset(String assetPath,
      {String? package,
      bool preload = true,
      Duration? initialPosition,
      dynamic tag}) async {
    if (!started.isCompleted) started.complete();
    await loading?.future;
    if (failLoad) throw StateError('asset unavailable');
    return Duration.zero;
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {}
  @override
  Future<void> play() async => throw StateError('interrupted');
  @override
  Future<void> stop() async {}
}

class _RecordingNotifications extends SoundNotificationService {
  final enabledSounds = <SoundNotification>[];

  @override
  Future<void> play({
    SoundNotification sound = SoundNotification.disconnected,
    bool enabled = true,
    required AppLifecycleState? lifecycleState,
    required Future<void> Function() playAudio,
  }) async {
    if (enabled) enabledSounds.add(sound);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _RecordingNotifications notifications;
  late AudioService audio;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('audio-routing-test-');
    Hive.init(directory.path);
    notifications = _RecordingNotifications();
    audio = AudioService(notifications: notifications);
  });

  tearDown(() async {
    audio.dispose();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('master off suppresses TX and RX notifications', () async {
    await audio.playTransmitSound();
    await audio.playReceiveSound();
    expect(notifications.enabledSounds, isEmpty);
  });

  test('a preference open error must not delete an existing box', () async {
    final box = await Hive.openBox<bool>('audio_preferences');
    await box.put('rx_sound_enabled', false);
    await audio.setEnabled(true);
    expect(box.isOpen, isTrue);
    expect(box.get('rx_sound_enabled'), isFalse);
  });

  test('overlapping initialization preloads one pair of players', () async {
    final players = <_Player>[];
    audio = AudioService(
        session: _Session(),
        createPlayer: () {
          final player = _Player();
          players.add(player);
          return player;
        });
    await Future.wait([audio.initialize(), audio.initialize()]);
    expect(audio.isInitialized, isTrue);
    expect(players, hasLength(2));
  });

  test('failed preload frees both players and allows retry', () async {
    final players = List.generate(4, (_) => _Player());
    players[1].failLoad = true;
    var i = 0;
    audio = AudioService(session: _Session(), createPlayer: () => players[i++]);
    await audio.initialize();
    expect(audio.isInitialized, isFalse);
    expect(players.map((p) => p.disposals), [1, 1, 0, 0]);
    await audio.initialize();
    expect(audio.isInitialized, isTrue);
  });

  test('disposing during preload cannot resurrect the service', () async {
    final tx = _Player();
    final rx = _Player()..loading = Completer<void>();
    final players = [tx, rx];
    audio = AudioService(
        session: _Session(), createPlayer: () => players.removeAt(0));
    final ready = audio.initialize();
    await rx.started.future;
    audio.dispose();
    rx.loading!.complete();
    await ready;
    expect(audio.isInitialized, isFalse);
    expect([tx.disposals, rx.disposals], [1, 1]);
  });

  test('playback errors still release audio focus', () async {
    final session = _Session();
    audio = AudioService(session: session, createPlayer: _Player.new);
    await audio.initialize();
    await audio.setEnabled(true);
    fakeAsync((async) {
      unawaited(audio.playTransmitSound());
      async.elapse(const Duration(seconds: 4));
      unawaited(audio.playAlertSound());
      async.elapse(const Duration(seconds: 4));
      expect(session.changes, [true, false, true, false]);
    });
  });

  test('TX and RX toggles independently gate their notification sounds',
      () async {
    await audio.setEnabled(true);
    await audio.setTxEnabled(false);
    await audio.playTransmitSound();
    await audio.playReceiveSound();
    expect(notifications.enabledSounds, [SoundNotification.received]);
    notifications.enabledSounds.clear();
    await audio.setTxEnabled(true);
    await audio.setRxEnabled(false);
    await audio.playTransmitSound();
    await audio.playReceiveSound();
    expect(notifications.enabledSounds, [SoundNotification.transmitted]);
  });

  test('turning master off suppresses previously enabled sounds', () async {
    await audio.setEnabled(true);
    await audio.setEnabled(false);
    await audio.playTransmitSound();
    await audio.playReceiveSound();
    expect(notifications.enabledSounds, isEmpty);
  });
}
