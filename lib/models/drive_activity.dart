import '../utils/debug_logger_io.dart';

/// Count requests separately from responses. An unfinished listen can increase
/// the radar counter but cannot change the response rate.
class DiscoveryTotals {
  const DiscoveryTotals({
    this.sent = 0,
    this.completed = 0,
    this.answered = 0,
    this.replies = 0,
    this.unique = 0,
  });

  final int sent, completed, answered, replies, unique;
  int? get percent =>
      completed == 0 ? null : (100 * answered / completed).round();

  DiscoveryTotals transmitted() => DiscoveryTotals(
      sent: sent + 1,
      completed: completed,
      answered: answered,
      replies: replies,
      unique: unique);

  DiscoveryTotals finish(Iterable<String> keys, Set<String> responders) {
    final distinct = keys.map((key) => key.toUpperCase()).toSet();
    responders.addAll(distinct);
    return DiscoveryTotals(
      sent: sent,
      completed: completed + 1,
      answered: answered + (distinct.isEmpty ? 0 : 1),
      replies: replies + distinct.length,
      unique: responders.length,
    );
  }

  Map<String, int> toMap() => {
        'sent': sent,
        'completed': completed,
        'answered': answered,
        'replies': replies,
        'unique': unique,
      };

  factory DiscoveryTotals.fromMap(Map map) => DiscoveryTotals(
        sent: map['sent'] ?? 0,
        completed: map['completed'] ?? 0,
        answered: map['answered'] ?? 0,
        replies: map['replies'] ?? 0,
        unique: map['unique'] ?? 0,
      );
}

/// A server confirmation contains the cumulative total for this drive in
/// this region. Only consume confirmations bound to adverts in the request.
typedef RegionalDiscovery = ({
  String drive,
  String region,
  String name,
  int count
});
typedef DiscoveriesReceived = Future<void> Function(List<RegionalDiscovery>);

List<RegionalDiscovery> readDiscoveries(Object? data, List rows) {
  if (data is! List || data.isEmpty) return const [];
  final sent = {
    for (final row in rows)
      if (row is Map && row['type'] == 'ADVERT') row['drive_ref']
  };
  final results = <RegionalDiscovery>[];
  for (final item in data) {
    if (item is! Map) continue;
    final id = item['drive_ref'];
    final region = item['region'];
    final count = item['count'];
    final name = item['name'];
    if (id is! String ||
        !sent.contains(id) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ||
        region is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,32}$').hasMatch(region) ||
        count is! int ||
        count <= 0) {
      continue;
    }
    results.add((
      drive: id,
      region: region.toUpperCase(),
      name: name is String && name.trim().isNotEmpty && name.length <= 120
          ? name.trim()
          : region.toUpperCase(),
      count: count
    ));
  }
  return results;
}

/// An absent or unusable optional confirmation must never reject a good batch.
Future<void> deliverDiscoveries(
    Map reply, List rows, DiscoveriesReceived? receive) async {
  if (receive == null || reply['success'] != true) return;
  try {
    final confirmed = readDiscoveries(reply['regional_discoveries'], rows);
    if (confirmed.isNotEmpty) await receive(confirmed);
  } catch (_) {
    debugWarn('[GRAPH] Could not save the regional discovery summary');
  }
}
