import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';

import '../app_auth/drive_deadline.dart';

/// The plugin waits for both its GATT and invocation locks inside write().
/// Only the platform dispatch runs after those waits. Forward all other
/// streams and operations unchanged to the registered mobile implementation.
final class GuardedBluetoothPlatform extends FlutterBluePlusPlatform {
  GuardedBluetoothPlatform._(this._platform);
  final FlutterBluePlusPlatform _platform;

  static void install() {
    final platform = FlutterBluePlusPlatform.instance;
    if (platform is! GuardedBluetoothPlatform) {
      FlutterBluePlusPlatform.instance = GuardedBluetoothPlatform._(platform);
    }
  }

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest request) {
    RadioPermit.current?.submitting();
    return _platform.writeCharacteristic(request);
  }

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged =>
      _platform.onAdapterStateChanged;
  @override
  Stream<BmBondStateResponse> get onBondStateChanged =>
      _platform.onBondStateChanged;
  @override
  Stream<BmCharacteristicData> get onCharacteristicReceived =>
      _platform.onCharacteristicReceived;
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten =>
      _platform.onCharacteristicWritten;
  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      _platform.onConnectionStateChanged;
  @override
  Stream<BmDescriptorData> get onDescriptorRead => _platform.onDescriptorRead;
  @override
  Stream<BmDescriptorData> get onDescriptorWritten =>
      _platform.onDescriptorWritten;
  @override
  Stream<BmDetachedFromEngineResponse> get onDetachedFromEngine =>
      _platform.onDetachedFromEngine;
  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices =>
      _platform.onDiscoveredServices;
  @override
  Stream<BmMtuChangedResponse> get onMtuChanged => _platform.onMtuChanged;
  @override
  Stream<BmNameChanged> get onNameChanged => _platform.onNameChanged;
  @override
  Stream<BmReadRssiResult> get onReadRssi => _platform.onReadRssi;
  @override
  Stream<BmScanResponse> get onScanResponse => _platform.onScanResponse;
  @override
  Stream<BmBluetoothDevice> get onServicesReset => _platform.onServicesReset;
  @override
  Stream<BmTurnOnResponse> get onTurnOnResponse => _platform.onTurnOnResponse;
  @override
  Future<bool> clearGattCache(BmClearGattCacheRequest request) =>
      _platform.clearGattCache(request);
  @override
  Future<bool> connect(BmConnectRequest request) => _platform.connect(request);
  @override
  Future<bool> createBond(BmCreateBondRequest request) =>
      _platform.createBond(request);
  @override
  Future<bool> disconnect(BmDisconnectRequest request) =>
      _platform.disconnect(request);
  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest request) =>
      _platform.discoverServices(request);
  @override
  Future<BmBluetoothAdapterName> getAdapterName(
          BmBluetoothAdapterNameRequest request) =>
      _platform.getAdapterName(request);
  @override
  Future<BmBluetoothAdapterState> getAdapterState(
          BmBluetoothAdapterStateRequest request) =>
      _platform.getAdapterState(request);
  @override
  Future<BmBondStateResponse> getBondState(BmBondStateRequest request) =>
      _platform.getBondState(request);
  @override
  Future<BmDevicesList> getBondedDevices(BmBondedDevicesRequest request) =>
      _platform.getBondedDevices(request);
  @override
  Future<PhySupport> getPhySupport(PhySupportRequest request) =>
      _platform.getPhySupport(request);
  @override
  Future<BmDevicesList> getSystemDevices(BmSystemDevicesRequest request) =>
      _platform.getSystemDevices(request);
  @override
  Future<bool> isSupported(BmIsSupportedRequest request) =>
      _platform.isSupported(request);
  @override
  Future<bool> readCharacteristic(BmReadCharacteristicRequest request) =>
      _platform.readCharacteristic(request);
  @override
  Future<bool> readDescriptor(BmReadDescriptorRequest request) =>
      _platform.readDescriptor(request);
  @override
  Future<bool> readRssi(BmReadRssiRequest request) =>
      _platform.readRssi(request);
  @override
  Future<bool> removeBond(BmRemoveBondRequest request) =>
      _platform.removeBond(request);
  @override
  Future<bool> requestConnectionPriority(BmConnectionPriorityRequest request) =>
      _platform.requestConnectionPriority(request);
  @override
  Future<bool> requestMtu(BmMtuChangeRequest request) =>
      _platform.requestMtu(request);
  @override
  Future<bool> setLogLevel(BmSetLogLevelRequest request) =>
      _platform.setLogLevel(request);
  @override
  Future<bool> setNotifyValue(BmSetNotifyValueRequest request) =>
      _platform.setNotifyValue(request);
  @override
  Future<bool> setOptions(BmSetOptionsRequest request) =>
      _platform.setOptions(request);
  @override
  Future<bool> setPreferredPhy(BmPreferredPhy request) =>
      _platform.setPreferredPhy(request);
  @override
  Future<bool> startScan(BmScanSettings request) =>
      _platform.startScan(request);
  @override
  Future<bool> stopScan(BmStopScanRequest request) =>
      _platform.stopScan(request);
  @override
  Future<bool> turnOff(BmTurnOffRequest request) => _platform.turnOff(request);
  @override
  Future<bool> turnOn(BmTurnOnRequest request) => _platform.turnOn(request);
  @override
  Future<bool> writeDescriptor(BmWriteDescriptorRequest request) =>
      _platform.writeDescriptor(request);
}
