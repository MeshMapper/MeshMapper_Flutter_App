import 'dart:typed_data';

import 'protocol_constants.dart';

typedef ScopeReplySignal = ({double snr, int rssi});

/// The companion logs a zero-hop direct response immediately before
/// dispatching its decoded answer. This is a display hint only. The normal
/// binary response tag check must succeed before using the measurement.
class ScopeSignalMatch {
  ScopeSignalMatch(this.local, this.remote);
  final int local;
  final int remote;
  DateTime? _received;
  ScopeReplySignal? _reading;
  int _length = 0;
  bool _ambiguous = false;

  ScopeReplySignal? observe(Uint8List frame, DateTime now) {
    final prior = _reading;
    _reading = null;
    if (frame.isEmpty) return null;
    if (frame[0] == PushCodes.binaryResponse && prior != null && !_ambiguous) {
      final age = now.difference(_received!);
      // RX log + route/path + endpoints + MAC vs push code + reserved.
      if (frame.length + 7 == _length &&
          !age.isNegative &&
          age <= const Duration(milliseconds: 500)) {
        return prior;
      }
    }
    const directResponse =
        (PayloadType.response << PacketHeader.typeShift) | RouteType.direct;
    if (frame[0] == PushCodes.logRxData &&
        frame.length >= 25 &&
        (frame.length - 9) % 16 == 0 &&
        frame[3] == directResponse &&
        frame[4] == 0 &&
        frame[5] == local &&
        frame[6] == remote) {
      if (_received != null) _ambiguous = true;
      _received = now;
      _length = frame.length;
      _reading = (snr: frame[1].toSigned(8) / 4, rssi: frame[2].toSigned(8));
    }
    return null;
  }
}
