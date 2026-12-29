import '../utils/public_key.dart';

/// A report confirmed for the current installation by its live signed auth.
/// Each response creates fresh instances so a stale confirmation cannot be
/// submitted after another admission, even for the same key and region.
class CarpeaterReport {
  const CarpeaterReport._(
      this.region, this.key, this.withdrawn, this.remainsFiltered);

  final String region;
  final String key;
  final bool withdrawn;
  final bool remainsFiltered;

  static List<CarpeaterReport> parse(Object? raw) {
    if (raw is! List) return const [];
    final reports = <(String, String), CarpeaterReport>{};
    final seen = <(String, String)>{};
    for (final row in raw) {
      if (row is! Map) continue;
      final region = row['region'];
      final rawKey = row['key'];
      final withdrawn = row['withdrawn'];
      final filtered = row['remains_filtered'];
      if (region is! String ||
          !RegExp(r'^[A-Z0-9]{2,8}$').hasMatch(region) ||
          rawKey is! String ||
          withdrawn is! bool ||
          filtered is! bool) {
        continue;
      }
      final key = normalizePublicKey(rawKey);
      if (key == null) continue;
      final id = (region, key);
      if (!seen.add(id)) {
        reports.remove(id);
        continue;
      }
      reports[id] = CarpeaterReport._(region, key, withdrawn, filtered);
    }
    return List.unmodifiable(reports.values);
  }

  Map<String, String> get change => {
        'action': withdrawn ? 'restore' : 'withdraw',
        'region': region,
        'key': key,
      };

  CarpeaterReport? confirmation(Iterable<CarpeaterReport> updated) {
    for (final next in updated) {
      if (next.region == region &&
          next.key == key &&
          next.withdrawn != withdrawn) {
        return next;
      }
    }
    return null;
  }
}
