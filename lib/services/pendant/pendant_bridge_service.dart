import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/debug_logger_io.dart';
import 'pendant_protocol.dart';

/// One round of encoded messages for the pendant. A null entry means
/// "unchanged, don't send".
class PendantFrame {
  const PendantFrame({
    required this.status,
    this.pings,
    this.repeaters,
    this.coverage,
  });

  final Uint8List status;
  final Uint8List? pings;
  final Uint8List? repeaters;
  final Uint8List? coverage;
}

typedef PendantFrameBuilder = PendantFrame? Function({required bool full});

/// A cheap scalar summary of what the pendant must show promptly (session,
/// phase, deadline, connection, ping counts). Read before any frame is
/// built, so an unchanged key lets a flush wait without doing the work.
typedef PendantUrgencyKeyBuilder = String Function();

enum PendantLinkState { notPaired, disconnected, connecting, connected }

@immutable
class PendantInfo {
  const PendantInfo({
    this.state = PendantLinkState.notPaired,
    this.deviceId,
    this.deviceName,
    this.batteryPercent,
    this.batteryMv,
    this.lastSentAt,
    this.error,
  });

  final PendantLinkState state;
  final String? deviceId;
  final String? deviceName;
  final int? batteryPercent;
  final int? batteryMv;
  final DateTime? lastSentAt;
  final String? error;

  PendantInfo copyWith({
    PendantLinkState? state,
    String? deviceId,
    String? deviceName,
    int? batteryPercent,
    int? batteryMv,
    DateTime? lastSentAt,
    String? error,
    bool clearError = false,
    bool clearDevice = false,
  }) =>
      PendantInfo(
        state: state ?? this.state,
        deviceId: clearDevice ? null : (deviceId ?? this.deviceId),
        deviceName: clearDevice ? null : (deviceName ?? this.deviceName),
        batteryPercent: batteryPercent ?? this.batteryPercent,
        batteryMv: batteryMv ?? this.batteryMv,
        lastSentAt: lastSentAt ?? this.lastSentAt,
        error: clearError ? null : (error ?? this.error),
      );
}

/// Owns the BLE link to the MeshMapper pendant (ESP32-S3 round display).
///
/// Runs beside the MeshCore companion link: the phone is central to both.
/// It never scans on its own (scanning is shared, process-wide state in
/// flutter_blue_plus and belongs to the companion flow). Scanning happens only
/// from the pairing screen; afterwards the remembered address is connected
/// directly with Android's autoConnect, which also reconnects by itself when
/// the pendant comes back into range.
class PendantBridgeService {
  PendantBridgeService();

  static const _prefId = 'pendant_device_id';
  static const _prefName = 'pendant_device_name';

  /// Coalesces bursts of state changes into one send.
  static const Duration debounce = Duration(milliseconds: 600);

  /// The pendant greys its screen if it hears nothing for 15 s; this keeps a
  /// quiet but healthy link visibly alive.
  static const Duration keepAlive = Duration(seconds: 5);

  /// Floor between sends while the urgency key is unchanged. The countdown
  /// timers call [schedule] about twice a second for a whole session; the
  /// pendant renders the countdown itself from the deadline, so those ticks
  /// must not each build and send a frame.
  static const Duration minInterval = Duration(seconds: 2);

  /// How long a flush should wait, or null to send now. Pure, for tests.
  static Duration? holdFor({
    required bool full,
    required String? key,
    required String? lastKey,
    required DateTime? lastSentAt,
    required DateTime now,
  }) {
    if (full || key == null || key != lastKey || lastSentAt == null) {
      return null;
    }
    final wait = minInterval - now.difference(lastSentAt);
    return wait > Duration.zero ? wait : null;
  }

  final ValueNotifier<PendantInfo> info = ValueNotifier(const PendantInfo());

  PendantFrameBuilder? _builder;
  PendantUrgencyKeyBuilder? _urgencyKey;
  String? _lastUrgencyKey;
  DateTime? _lastFlushAt;
  fbp.BluetoothDevice? _device;
  fbp.BluetoothCharacteristic? _rx;
  StreamSubscription<fbp.BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _notifySub;
  Timer? _debounceTimer;
  Timer? _keepAliveTimer;
  bool _sending = false;
  bool _pending = false;
  bool _pendingFull = false;
  bool _disposed = false;
  int _seq = 0;
  int _mtu = 23;

  /// Last bytes delivered per message type, for dedupe.
  final Map<int, Uint8List> _lastSent = {};

  bool get isConnected => info.value.state == PendantLinkState.connected;

  /// True while another scan (the companion's) is running. Starting a scan
  /// then would restart it under the companion flow's feet.
  bool get scanBusy => fbp.FlutterBluePlus.isScanningNow;

  static bool get isSupportedPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Reconnects to the remembered pendant, if any. Does nothing (and never
  /// touches Bluetooth) until a pendant has been paired.
  Future<void> init(
    PendantFrameBuilder builder, {
    PendantUrgencyKeyBuilder? urgencyKey,
  }) async {
    _builder = builder;
    _urgencyKey = urgencyKey;
    if (!isSupportedPlatform) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = prefs.getString(_prefId);
      if (id == null) return;
      info.value = info.value.copyWith(
        state: PendantLinkState.disconnected,
        deviceId: id,
        deviceName: prefs.getString(_prefName),
      );
      unawaited(_connect(id));
    } catch (e) {
      debugError('[PENDANT] Init failed: $e');
    }
  }

  /// Scan for pendants. Only call from the pairing UI.
  Stream<List<fbp.ScanResult>> scan(
      {Duration timeout = const Duration(seconds: 8)}) {
    unawaited(fbp.FlutterBluePlus.startScan(
      withServices: [fbp.Guid(PendantWire.serviceUuid)],
      timeout: timeout,
    ).catchError((Object e) {
      debugWarn('[PENDANT] Scan failed: $e');
    }));
    return fbp.FlutterBluePlus.scanResults.map((results) => results
        .where((r) =>
            r.advertisementData.serviceUuids
                .contains(fbp.Guid(PendantWire.serviceUuid)) ||
            r.device.platformName.startsWith(PendantWire.namePrefix))
        .toList());
  }

  Future<void> stopScan() => fbp.FlutterBluePlus.stopScan();

  Future<void> pair(String id, String name) async {
    await _teardown();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefId, id);
    await prefs.setString(_prefName, name);
    info.value = PendantInfo(
      state: PendantLinkState.disconnected,
      deviceId: id,
      deviceName: name,
    );
    await _connect(id);
  }

  Future<void> forget() async {
    await _teardown();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefId);
    await prefs.remove(_prefName);
    info.value = const PendantInfo();
  }

  Future<void> _connect(String id) async {
    if (_disposed) return;
    final device = fbp.BluetoothDevice.fromId(id);
    _device = device;
    await _connSub?.cancel();
    _connSub = device.connectionState.listen((s) {
      if (s == fbp.BluetoothConnectionState.connected) {
        unawaited(_onConnected(device));
      } else if (s == fbp.BluetoothConnectionState.disconnected) {
        _onDisconnected();
      }
    });
    info.value = info.value
        .copyWith(state: PendantLinkState.connecting, clearError: true);
    try {
      // autoConnect lets Android hold a background connection request open
      // and reconnect whenever the pendant is in range. It requires mtu: null;
      // the MTU is requested once connected instead.
      await device.connect(
        autoConnect: true,
        mtu: null,
        timeout: const Duration(days: 365),
      );
    } catch (e) {
      debugWarn('[PENDANT] Connect request failed: $e');
      info.value = info.value
          .copyWith(state: PendantLinkState.disconnected, error: '$e');
    }
  }

  Future<void> _onConnected(fbp.BluetoothDevice device) async {
    if (_disposed || !identical(device, _device)) return;
    try {
      try {
        _mtu = await device.requestMtu(247);
      } catch (_) {
        _mtu = device.mtuNow;
      }
      final services = await device.discoverServices();
      final service = services.firstWhere(
          (s) => s.uuid == fbp.Guid(PendantWire.serviceUuid),
          orElse: () => throw StateError('Pendant service not found'));
      _rx = service.characteristics
          .firstWhere((c) => c.uuid == fbp.Guid(PendantWire.rxCharUuid));
      final tx = service.characteristics
          .where((c) => c.uuid == fbp.Guid(PendantWire.txCharUuid))
          .firstOrNull;
      if (tx != null) {
        await _notifySub?.cancel();
        _notifySub = tx.onValueReceived.listen(_onNotify);
        device.cancelWhenDisconnected(_notifySub!);
        await tx.setNotifyValue(true);
      }
      _lastSent.clear();
      _lastUrgencyKey = null;
      info.value = info.value
          .copyWith(state: PendantLinkState.connected, clearError: true);
      debugLog('[PENDANT] Connected, MTU $_mtu');
      await _write(PendantEncoder.hello());
      _keepAliveTimer?.cancel();
      _keepAliveTimer = Timer.periodic(keepAlive, (_) => schedule());
      schedule(full: true, immediate: true);
    } catch (e) {
      debugWarn('[PENDANT] Setup failed: $e');
      info.value = info.value.copyWith(error: '$e');
      try {
        await device.disconnect();
      } catch (_) {}
    }
  }

  void _onDisconnected() {
    if (_disposed) return;
    _rx = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    if (info.value.deviceId == null) return;
    if (info.value.state == PendantLinkState.connected) {
      debugLog('[PENDANT] Disconnected; Android will reconnect when in range');
    }
    info.value = info.value.copyWith(state: PendantLinkState.connecting);
  }

  void _onNotify(List<int> value) {
    if (value.isEmpty) return;
    switch (value[0]) {
      case PendantWire.evtBattery:
        if (value.length >= 4) {
          info.value = info.value.copyWith(
            batteryPercent: value[1],
            batteryMv: value[2] | (value[3] << 8),
          );
        }
      case PendantWire.evtRefresh:
        _lastSent.clear();
        schedule(full: true, immediate: true);
    }
  }

  /// Ask for a send. Cheap to call often; bursts collapse into one flush.
  void schedule({bool full = false, bool immediate = false}) {
    if (_disposed || !isConnected) return;
    _pendingFull |= full;
    if (immediate) {
      _debounceTimer?.cancel();
      _debounceTimer = null;
      unawaited(_flush());
      return;
    }
    _debounceTimer ??= Timer(debounce, () {
      _debounceTimer = null;
      unawaited(_flush());
    });
  }

  Future<void> _flush() async {
    if (_sending) {
      _pending = true;
      return;
    }
    final builder = _builder;
    if (builder == null || _rx == null) return;
    final full = _pendingFull;
    final key = full ? null : _urgencyKey?.call();
    final hold = holdFor(
      full: full,
      key: key,
      lastKey: _lastUrgencyKey,
      lastSentAt: _lastFlushAt,
      now: DateTime.now(),
    );
    if (hold != null) {
      _debounceTimer ??= Timer(hold, () {
        _debounceTimer = null;
        unawaited(_flush());
      });
      return;
    }
    _sending = true;
    try {
      _pendingFull = false;
      final frame = builder(full: full);
      if (frame == null || _disposed) return;
      // Status always goes (it is the keep-alive); the rest only on change.
      await _write(frame.status);
      for (final msg in [frame.pings, frame.repeaters, frame.coverage]) {
        if (msg == null || msg.isEmpty) continue;
        final type = msg[0];
        if (!full && listEquals(_lastSent[type], msg)) continue;
        await _write(msg);
        _lastSent[type] = msg;
      }
      if (_disposed) return;
      _lastUrgencyKey = key ?? _urgencyKey?.call();
      _lastFlushAt = DateTime.now();
      info.value = info.value.copyWith(lastSentAt: _lastFlushAt);
    } catch (e) {
      debugWarn('[PENDANT] Send failed: $e');
    } finally {
      _sending = false;
      if (_pending) {
        _pending = false;
        schedule();
      }
    }
  }

  Future<void> _write(Uint8List message) async {
    final rx = _rx;
    if (rx == null) return;
    // ATT payload is MTU - 3.
    final maxWrite = (_mtu - 3).clamp(20, 244);
    final chunks = PendantWire.chunk(message, maxWrite, _seq);
    _seq = (_seq + chunks.length) & 0x3F;
    for (final c in chunks) {
      await rx.write(c, withoutResponse: false, timeout: 5);
    }
  }

  Future<void> _teardown() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    await _connSub?.cancel();
    _connSub = null;
    await _notifySub?.cancel();
    _notifySub = null;
    final d = _device;
    _device = null;
    _rx = null;
    if (d != null) {
      try {
        await d.disconnect();
      } catch (_) {}
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(_teardown());
    info.dispose();
  }
}
