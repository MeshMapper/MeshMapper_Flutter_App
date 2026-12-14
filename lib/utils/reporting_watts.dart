import 'dart:math' as math;

/// Legacy companion categories are wire compatibility values, not firmware settings.
const lowReportingWatts = 0.16;
const _legacyWatts = <int, double>{
  14: 0.025,
  17: 0.05,
  20: 0.1,
  22: lowReportingWatts,
  28: 0.6,
  30: 1.0,
  33: 2.0,
};

double reportingWatts(num watts) =>
    watts == 0.3 ? lowReportingWatts : watts.toDouble();

int outputDbm(num watts) {
  final w = reportingWatts(watts);
  if (!w.isFinite || w <= 0) {
    throw const FormatException('Invalid radio output');
  }
  return (30 + 10 * math.log(w) / math.ln10).round();
}

double wattsForDbm(int dbm) {
  if (dbm < -30 || dbm > 50) throw const FormatException('Invalid dBm');
  return _legacyWatts[dbm] ?? math.pow(10, (dbm - 30) / 10).toDouble();
}

/// Keep a compatible custom watt value when it represents the same output.
double readOutput(Object? dbm, num watts) {
  if (dbm == null) return reportingWatts(watts);
  if (dbm is! int || dbm < -30 || dbm > 50) {
    throw const FormatException('Invalid reported dBm');
  }
  return outputDbm(watts) == dbm ? reportingWatts(watts) : wattsForDbm(dbm);
}

String? wirePower(double? watts) =>
    watts == null ? null : '${reportingWatts(watts)}w';

/// Upgrade the copy sent by an offline retry without editing the original.
Map<String, dynamic> offlinePowerRow(Map row) {
  final copy = Map<String, dynamic>.from(row);
  final value = copy['power'];
  final watts = value is num
      ? value
      : double.tryParse(
          '$value'.trim().toLowerCase().replaceFirst(RegExp(r'w$'), ''));
  if (watts != null && watts.isFinite && watts > 0 && watts <= 100) {
    copy['power'] = wirePower(reportingWatts(watts));
    // An older low-power category only meant up to 22 dBm.
    if (reportingWatts(watts) != lowReportingWatts) {
      copy['power_dbm'] ??= outputDbm(watts);
    }
  }
  return copy;
}
