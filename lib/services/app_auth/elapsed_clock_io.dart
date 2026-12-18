import 'dart:ffi';
import 'dart:io';

final _libc = DynamicLibrary.process();
final _darwin = _libc.lookupFunction<Uint64 Function(Int32), int Function(int)>(
    'clock_gettime_nsec_np');
final _linux = _libc.lookupFunction<Int32 Function(Int32, Pointer<Long>),
    int Function(int, Pointer<Long>)>('clock_gettime');
final _allocate = _libc.lookupFunction<Pointer<Long> Function(IntPtr),
    Pointer<Long> Function(int)>('malloc');
final _free = _libc.lookupFunction<Void Function(Pointer<Long>),
    void Function(Pointer<Long>)>('free');

/// A synchronous check at dispatch, including after an asynchronous BLE wait.
/// Darwin CLOCK_MONOTONIC_RAW and Android CLOCK_BOOTTIME both include sleep.
/// Bionic timespec uses two longs on both 32 and 64 bit targets.
int elapsedMilliseconds() {
  try {
    if (Platform.isIOS || Platform.isMacOS) {
      final ns = _darwin(4);
      return ns > 0 ? ns ~/ 1000000 : -1;
    }
    if (Platform.isAndroid || Platform.isLinux) {
      final ts = _allocate(2 * sizeOf<Long>());
      if (ts == nullptr) return -1;
      try {
        if (_linux(7, ts) != 0) return -1;
        return ts[0] * 1000 + ts[1] ~/ 1000000;
      } finally {
        _free(ts);
      }
    }
  } catch (_) {
    // An unavailable symbol cannot be replaced by the wall clock.
  }
  return -1;
}

int? serverDate(String? header) {
  if (header == null) return null;
  try {
    final time = HttpDate.parse(header);
    if (HttpDate.format(time) == header) {
      return time.millisecondsSinceEpoch ~/ 1000;
    }
  } catch (_) {
    return null;
  }
  return null;
}
