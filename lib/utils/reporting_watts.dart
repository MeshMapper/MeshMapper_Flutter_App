/// MeshMapper's lowest companion reporting category. The old app used 0.3
/// for the same selection. Never apply this alias to repeater site ratings.
const lowReportingWatts = 0.16;

double reportingWatts(num watts) =>
    watts == 0.3 ? lowReportingWatts : watts.toDouble();

String? wirePower(double? watts) =>
    watts == null ? null : '${reportingWatts(watts)}w';

/// Offline sessions may already contain serialized pings from an older app.
Map<String, dynamic> offlinePowerRow(Map row) {
  final copy = Map<String, dynamic>.from(row);
  final power = copy['power'];
  if (power == 0.3 || power == '0.3w' || power == '0.3W') {
    copy['power'] = wirePower(lowReportingWatts);
  }
  return copy;
}
