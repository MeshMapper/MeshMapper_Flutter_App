/// Pure retry-policy decisions for BLE connection failures (#500).
///
/// connect() used to retry only Android error 133, so the 15s GATT connect
/// timeout, transient GATT errors and service discovery failures all gave up
/// on attempt 1 of 3, and users re-tapped Connect to do the loop's work.
/// These decisions are pure functions so the policy is unit-testable without
/// flutter_blue_plus.
library;

/// Core Bluetooth distinguishes a lost pairing (14) from an encryption
/// timeout (15). Only a lost pairing requires action in iOS Settings.
enum IosPairingFailure implements Exception {
  removed(
    'Your companion lost its Bluetooth pairing. In Settings > Bluetooth, '
    'tap the info button next to it, choose Forget This Device, then '
    'reconnect in MeshMapper.',
  ),
  encryptionTimeout('Bluetooth encryption timed out. Try connecting again.');

  const IosPairingFailure(this.message);

  final String message;
  bool get needsUser => this == removed;

  @override
  String toString() => message;
}

/// What connect() should do with a failed attempt.
enum BleConnectFailureAction {
  /// Transient failure: clean up and run the next attempt.
  retry,

  /// Stop the internal BLE retry loop and let the session handle the
  /// specific iOS pairing failure.
  pairingRemoved(IosPairingFailure.removed),
  encryptionTimeout(IosPairingFailure.encryptionTimeout),

  /// Attempts exhausted: surface the error to the caller.
  fail;

  const BleConnectFailureAction([this.pairingFailure]);
  final IosPairingFailure? pairingFailure;
}

/// Decide how connect() handles a failed attempt.
///
/// Every failure is retryable while attempts remain, except iOS bond errors
/// which stop the internal retry loop immediately.
BleConnectFailureAction classifyBleConnectFailure({
  required String errorString,
  required bool isIos,
  required int attempt,
  required int maxRetries,
}) {
  if (isIos) {
    final code = RegExp(r'\bapple-code:\s*(\d+)\b').firstMatch(errorString)?[1];
    if (code == '14' ||
        errorString.contains('Peer removed pairing information')) {
      return BleConnectFailureAction.pairingRemoved;
    }
    if (code == '15') return BleConnectFailureAction.encryptionTimeout;
  }
  if (attempt < maxRetries) {
    return BleConnectFailureAction.retry;
  }
  return BleConnectFailureAction.fail;
}

/// How soon after a successful transport connect a workflow death still counts
/// as "the link died right after connecting". 20s covers a single 15s
/// writeCharacteristic timeout on the first protocol command.
const Duration handshakeRerunWindow = Duration(seconds: 20);

/// Decide whether connectToDevice() re-runs the 9-step connection workflow
/// after it died shortly after a successful transport connect.
///
/// Deliberately excluded:
/// - server auth verdicts (AUTH_FAILED:) are deterministic, a re-run just
///   hits the server again with the same answer;
/// - auto-reconnect already re-runs the whole workflow per attempt;
/// - a disposed connection means something else tore the attempt down.
bool shouldRerunConnectionWorkflow({
  required bool transportConnected,
  required Duration? sinceTransportConnect,
  required String errorString,
  required bool isAutoReconnecting,
  required bool userRequestedDisconnect,
  required bool alreadyRerun,
}) {
  if (alreadyRerun || isAutoReconnecting || userRequestedDisconnect) {
    return false;
  }
  if (!transportConnected || sinceTransportConnect == null) {
    return false;
  }
  if (sinceTransportConnect > handshakeRerunWindow) {
    return false;
  }
  if (errorString.contains('AUTH_FAILED:')) {
    return false;
  }
  if (errorString.contains('has been disposed')) {
    return false;
  }
  if (errorString.contains('superseded')) {
    return false;
  }
  return true;
}
