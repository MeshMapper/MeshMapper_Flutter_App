/// The path width the companion should use for the current API policy.
///
/// Without regional enforcement, return to the width reported by the device
/// firmware rather than retaining a previously enforced runtime width.
({int desiredHopBytes, bool needsRadioWrite}) resolvePathHashModePolicy({
  required int deviceHopBytes,
  required int currentRuntimeHopBytes,
  required int enforcedHopBytes,
  required bool enforceHopBytes,
}) {
  final desiredHopBytes = enforceHopBytes ? enforcedHopBytes : deviceHopBytes;
  return (
    desiredHopBytes: desiredHopBytes,
    needsRadioWrite: desiredHopBytes != currentRuntimeHopBytes,
  );
}

/// The radio persists every change. A recovery handshake sees the last written
/// value, so keep the first reading separately until a clean disconnect.
class PathWidthSession {
  Object? _radio;
  int? original;
  int? current;
  int _generation = 0;
  Future<void> _pending = Future.value();

  void connect(Object radio, int? reported, {bool recovering = false}) {
    _generation++;
    _pending = Future.value();
    if (!recovering || _radio != radio || original == null) original = reported;
    _radio = radio;
    current = reported;
  }

  /// Queue manual edits, region changes and restoration in wire order. Once a
  /// write has started, an absent acknowledgement leaves the width unknown.
  Future<bool> apply(int desired, Future<bool> Function(int) write) {
    final generation = _generation;
    final result = _pending.then((_) async {
      if (_generation != generation || original == null) return false;
      if (current == desired) return true;
      current = null;
      try {
        if (!await write(desired) || _generation != generation) return false;
        current = desired;
        return true;
      } catch (_) {
        return false;
      }
    });
    _pending = result.then((_) {});
    return result;
  }

  Future<bool> restore(Future<bool> Function(int) write) =>
      original == null ? Future.value(true) : apply(original!, write);
}
