import '../models/noise_floor_session.dart';
import 'ping_symbol.dart';

/// Match the Log clock without changing the observation's time zone.
String formatActivityTime(DateTime time) {
  String pad(int value) => value.toString().padLeft(2, '0');
  return '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}';
}

/// The title identifies the activity. Its outcome has a separate symbol.
String historyActivityLabel(PingEventType type) => switch (type) {
      PingEventType.txSuccess ||
      PingEventType.txFail ||
      PingEventType.txMultiHopOnly =>
        PingSymbol.flood.label,
      PingEventType.discSuccess ||
      PingEventType.discFail =>
        PingSymbol.discovery.label,
      PingEventType.traceSuccess ||
      PingEventType.traceFail =>
        PingSymbol.trace.label,
      PingEventType.rx => PingSymbol.received.label,
      PingEventType.deferred => PingSymbol.skipped.label,
    };
