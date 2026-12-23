/// MeshCore protocol constants
/// Ported from content/mc/constants.js in WebClient repo
/// CRITICAL: These values must match exactly for device compatibility
class ProtocolConstants {
  ProtocolConstants._();

  /// Supported companion protocol version
  static const int supportedCompanionProtocolVersion = 4;

  /// FIRMWARE_VER_CODE in the device info reply. Independent of the app
  /// target version sent in deviceQuery and the vendor's release string.
  static const int minimumCompanionCode = 13;

  /// Serial frame types
  static const int serialFrameTypeIncoming = 0x3e; // ">"
  static const int serialFrameTypeOutgoing = 0x3c; // "<"

  /// A contact's out_path_len when no route is known (OUT_PATH_UNKNOWN):
  /// the next send floods.
  static const int outPathUnknown = 0xFF;
}

/// BLE GATT UUIDs for MeshCore devices
class BleUuids {
  BleUuids._();

  /// Nordic UART Service UUID
  static const String serviceUuid = '6E400001-B5A3-F393-E0A9-E50E24DCCA9E';

  /// RX Characteristic (we write to this, device reads from it)
  static const String characteristicRxUuid =
      '6E400002-B5A3-F393-E0A9-E50E24DCCA9E';

  /// TX Characteristic (device writes to this, we read from it)
  static const String characteristicTxUuid =
      '6E400003-B5A3-F393-E0A9-E50E24DCCA9E';
}

/// Command codes sent to device
class CommandCodes {
  CommandCodes._();

  static const int appStart = 1;
  static const int sendTxtMsg = 2;
  static const int sendChannelTxtMsg = 3;
  static const int getContacts = 4;
  static const int getDeviceTime = 5;
  static const int setDeviceTime = 6;
  static const int sendSelfAdvert = 7;
  static const int setAdvertName = 8;
  static const int addUpdateContact = 9;
  static const int syncNextMessage = 10;
  static const int setRadioParams = 11;
  static const int setTxPower = 12;
  static const int resetPath = 13;
  static const int setAdvertLatLon = 14;
  static const int removeContact = 15;
  static const int shareContact = 16;
  static const int exportContact = 17;
  static const int importContact = 18;
  static const int reboot = 19;
  static const int getBatteryVoltage = 20;
  static const int setTuningParams = 21;
  static const int deviceQuery = 22;
  static const int exportPrivateKey = 23;
  static const int importPrivateKey = 24;
  static const int sendRawData = 25;
  static const int sendLogin = 26;
  static const int sendStatusReq = 27;

  /// CMD_GET_CONTACT_BY_KEY: [30][pubkey 32] -> RESP_CODE_CONTACT or ERR NOT_FOUND.
  static const int getContactByKey = 30;
  static const int getChannel = 31;
  static const int setChannel = 32;
  static const int signStart = 33;
  static const int signData = 34;
  static const int signFinish = 35;
  static const int sendTracePath = 36;
  static const int sendControlData =
      55; // 0x37 - CMD_SEND_CONTROL_DATA (discovery)
  static const int setOtherParams = 38;
  static const int sendTelemetryReq = 39;
  static const int setFloodScope = 54; // 0x36 - CMD_SET_FLOOD_SCOPE
  static const int getStats = 56; // 0x38
  /// CMD_SEND_ANON_REQ: [57][pubkey 32][request]. Non-contact targets need
  /// firmware code 13+. Answered by PUSH_CODE_BINARY_RESPONSE (0x8C).
  static const int sendAnonReq = 57;
  static const int sendBinaryReq = 50;

  /// CMD_FACTORY_RESET: [51]["reset"]. Never sent by the app; listed so the
  /// reply ledger knows it answers nothing (the radio drops the link first).
  static const int factoryReset = 51;
  static const int setPathHashMode = 61; // 0x3D - CMD_SET_PATH_HASH_MODE

  static const int getDefaultFloodScope = 64;
  static const int sendRawPacket = 65;

  /// CMD_RUN_CLI_COMMAND: [66][text], answered by one CLI reply, except
  /// `reboot`, which answers nothing. Never sent by the app.
  static const int runCliCommand = 66;
}

/// Anonymous request types for CMD_SEND_ANON_REQ
class AnonRequestTypes {
  AnonRequestTypes._();

  /// Repeater regions (scope list) request. Direct route only on the repeater.
  static const int regions = 0x01;
}

/// Response codes received from device
class ResponseCodes {
  ResponseCodes._();

  static const int ok = 0;
  static const int err = 1;
  static const int contactsStart = 2;
  static const int contact = 3;
  static const int endOfContacts = 4;
  static const int selfInfo = 5;
  static const int sent = 6;
  static const int contactMsgRecv = 7;
  static const int channelMsgRecv = 8;
  static const int currTime = 9;
  static const int noMoreMessages = 10;
  static const int exportContact = 11;
  static const int batteryVoltage = 12;
  static const int deviceInfo = 13;
  static const int privateKey = 14;
  static const int disabled = 15;
  static const int contactMsgRecvV3 = 16;
  static const int channelMsgRecvV3 = 17;
  static const int channelInfo = 18;
  static const int signStart = 19;
  static const int signature = 20;
  static const int advertPath = 22; // 0x16
  static const int channelDataRecv = 27;
  static const int defaultFloodScope = 28;
  static const int stats = 24; // 0x18
}

/// Push codes (unsolicited messages from device)
class PushCodes {
  PushCodes._();

  static const int advert = 0x80;
  static const int pathUpdated = 0x81;
  static const int sendConfirmed = 0x82;
  static const int msgWaiting = 0x83;
  static const int rawData = 0x84;
  static const int loginSuccess = 0x85;
  static const int loginFail = 0x86;
  static const int statusResponse = 0x87;
  static const int logRxData = 0x88;
  static const int traceData = 0x89;
  static const int newAdvert = 0x8A;
  static const int telemetryResponse = 0x8B;
  static const int binaryResponse = 0x8C;
  static const int controlData =
      0x8E; // PUSH_CODE_CONTROL_DATA (discovery response)
  static const int contactDeleted = 0x8F;
  static const int contactsFull = 0x90;
}

/// Text message types
class TxtTypes {
  TxtTypes._();

  static const int plain = 0;
  static const int cliData = 1;
  static const int signedPlain = 2;
}

/// Stats types for GetStats command
class StatsTypes {
  StatsTypes._();

  static const int core = 0;
  static const int radio = 1;
  static const int packets = 2;
}

/// Packet header constants
class PacketHeader {
  PacketHeader._();

  static const int routeMask = 0x03; // 2-bits
  static const int typeShift = 2;
  static const int typeMask = 0x0F; // 4-bits
  static const int verShift = 6;
  static const int verMask = 0x03; // 2-bits
}

/// Route types
class RouteType {
  RouteType._();

  static const int reserved1 = 0x00;
  static const int flood = 0x01;
  static const int direct = 0x02;
  static const int reserved2 = 0x03;
}

/// Payload types
class PayloadType {
  PayloadType._();

  static const int req = 0x00;
  static const int response = 0x01;
  static const int txtMsg = 0x02;
  static const int ack = 0x03;
  static const int advert = 0x04;
  static const int grpTxt = 0x05;
  static const int grpData = 0x06;
  static const int anonReq = 0x07;
  static const int path = 0x08;
  static const int trace = 0x09;
  static const int rawCustom = 0x0F;
}

/// Discovery protocol constants
class DiscoveryConstants {
  DiscoveryConstants._();

  /// Discovery request flag (DISCOVER_REQ, not prefix-only)
  static const int discoverReqFlag = 0x80;

  /// Discovery response flag (upper nibble of response byte 0)
  static const int discoverRespFlag = 0x90;

  /// Node type filter: REPEATER (0x02) | ROOM (0x04)
  static const int typeFilterRepeaterRoom = 0x06;

  /// Node types (lower nibble of response byte 0)
  static const int nodeTypeRepeater = 0x02;
  static const int nodeTypeRoom = 0x04;
}

/// Advert node types (ADV_TYPE_* in the firmware).
class AdvTypes {
  AdvTypes._();

  static const int none = 0;
  static const int chat = 1;
  static const int repeater = 2;
  static const int room = 3;
  static const int sensor = 4;
}

/// Binary request types carried by CMD_SEND_BINARY_REQ (REQ_TYPE_* in the
/// repeater firmware).
class BinaryReqTypes {
  BinaryReqTypes._();

  static const int getStatus = 0x01;
  static const int keepAlive = 0x02;
  static const int getTelemetryData = 0x03;
  static const int getAccessList = 0x05;
  static const int getNeighbours = 0x06;
}

/// ERR frame codes (ERR_CODE_* in examples/companion_radio/MyMesh.cpp).
class ErrorCodes {
  ErrorCodes._();

  static const int unsupportedCmd = 1;
  static const int notFound = 2;
  static const int tableFull = 3;
  static const int badState = 4;
  static const int fileIoError = 5;
  static const int illegalArg = 6;
}
