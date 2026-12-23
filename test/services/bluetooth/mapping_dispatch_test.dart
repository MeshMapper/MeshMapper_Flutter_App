import 'dart:async';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' as fbp;
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/app_auth/drive_deadline.dart';
import 'package:mesh_mapper/services/bluetooth/mobile_bluetooth.dart';
import 'package:mesh_mapper/services/transport/android_serial_service.dart';
import 'package:mesh_mapper/services/bluetooth/bluetooth_service.dart'
    show DiscoveredDevice;
import 'package:mesh_mapper/services/transport/stream_transport_base.dart';

final class _Platform extends FlutterBluePlusPlatform {
  final states =
      StreamController<BmConnectionStateResponse>.broadcast(sync: true);
  final results = StreamController<BmCharacteristicData>.broadcast(sync: true);
  final entered = Completer<void>();
  final release = Completer<bool>();
  final writes = <int>[];
  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      states.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => results.stream;
  @override
  Future<bool> setOptions(BmSetOptionsRequest request) {
    entered.complete();
    return release.future;
  }

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest request) async {
    writes.add(request.value.first);
    results.add(BmCharacteristicData(
        remoteId: request.remoteId,
        primaryServiceUuid: null,
        serviceUuid: request.serviceUuid,
        characteristicUuid: request.characteristicUuid,
        instanceId: 0,
        value: request.value,
        success: true,
        errorCode: 0,
        errorString: ''));
    return true;
  }
}

class _Link extends StreamTransportBase {
  int writes = 0;
  @override
  Future<void> openConnection() async {}
  @override
  Future<void> closeConnection() async {}
  @override
  Future<void> writeRawBytes(Uint8List data) async {
    writes++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final raw = MappingCodec.fixture
      .encode('2YVNPAr5OIw', 1781179200)
      .command(hopBytes: 1, scopeKey: null);
  test('plugin invoke and GATT mutexes recheck wake and Stop before dispatch',
      () async {
    final platform = _Platform();
    FlutterBluePlusPlatform.instance = platform;
    final service = MobileBluetoothService();
    final busy = fbp.FlutterBluePlus.setOptions();
    await platform.entered.future;
    const id = DeviceIdentifier('fixture');
    platform.states.add(BmConnectionStateResponse(
        remoteId: id,
        connectionState: BmConnectionStateEnum.connected,
        disconnectReasonCode: null,
        disconnectReasonString: null));
    final ch = fbp.BluetoothCharacteristic(
        remoteId: id,
        serviceUuid: Guid('abcd'),
        characteristicUuid: Guid('aaaa'));
    var now = 0, running = true;
    final wake = RadioPermit(() => now < 300000).dispatch(() => ch.write(raw));
    final stop = RadioPermit(() => running).dispatch(() => ch.write(raw));
    await Future<void>.delayed(Duration.zero);
    now = 300000;
    running = false;
    final checked = Future.wait([
      for (final f in [wake, stop])
        expectLater(f, throwsA(isA<TransmissionPaused>()))
    ]);
    platform.release.complete(true);
    await busy;
    await checked;
    await RadioPermit(() => true).dispatch(() => ch.write(raw));
    expect(platform.writes, [65]);
    service.dispose();
  });
  test('USB distinguishes no submission from ambiguous write failure',
      () async {
    const channel = MethodChannel('net.meshmapper.app/usb_serial');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    var code = 'usb_write_not_submitted';
    messenger.setMockMethodCallHandler(
        channel, (call) async => throw PlatformException(code: code));
    final service =
        AndroidSerialService(deviceName: 'fixture', productName: 'fixture');
    await expectLater(
        service.writeRawBytes(raw), throwsA(isA<TransmissionPaused>()));
    code = 'usb_write_failed';
    await expectLater(
        service.writeRawBytes(raw), throwsA(isA<PlatformException>()));
  });

  test('a stream link that dropped before the write submits nothing', () async {
    final link = _Link();
    addTearDown(link.dispose);
    var submitted = 0;
    final permit =
        RadioPermit(() => true).trackingSubmission(() => submitted++);
    // A mapping command under a permit was certainly not transmitted.
    await expectLater(permit.dispatch(() => link.write(raw)),
        throwsA(isA<TransmissionPaused>()));
    expect(link.writes, 0);
    expect(submitted, 0);
    // Other writes keep the plain not connected error.
    await expectLater(link.write(raw), throwsA(isA<StateError>()));
    expect(link.writes, 0);
    link.setConnected(const DiscoveredDevice(id: 'fixture', name: 'fixture'));
    await permit.dispatch(() => link.write(raw));
    expect(link.writes, 1);
    expect(submitted, 1);
    link.setDisconnected();
    await expectLater(permit.dispatch(() => link.write(raw)),
        throwsA(isA<TransmissionPaused>()));
    expect(link.writes, 1);
    expect(submitted, 1);
  });
}
