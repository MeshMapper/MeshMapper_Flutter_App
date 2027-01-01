import 'geo_validation.dart';

/// A positive capability response is required even in a preview build.
/// A missing graph is valid: the server can still report direct contact.
typedef CoverageGraph = ({
  String host,
  String revision,
  int? asOf,
  bool previous,
  bool supportsSightings,
});

typedef CoverageJson = Map<String, dynamic>;

CoverageGraph? coverageGraph(String host, CoverageJson? payload,
    {CoverageGraph? status}) {
  if (payload == null || payload['enabled'] != true) return null;
  final revision = payload['revision'];
  if (revision is! String || revision.isEmpty || revision.length > 128) {
    return null;
  }
  final stamp = payload['graph_as_of'];
  return (
    host: host,
    revision: revision,
    asOf: stamp is int ? stamp : null,
    previous: payload['graph_previous'] == true,
    // Only dynamic_status advertises this capability. A details response
    // must still match its host, revision and graph times independently.
    supportsSightings:
        status?.supportsSightings ?? payload['no_location_pings'] == true,
  );
}

String coverageGraphSuffix(CoverageGraph? graph, String zone,
    {String? squareRevision}) {
  if (graph == null || graph.host.toLowerCase() != zone.toLowerCase()) {
    return '';
  }
  final revision = squareRevision == null
      ? graph.revision
      : '${graph.revision}.$squareRevision';
  return '&dc=1&dcr=${Uri.encodeQueryComponent(revision)}';
}

/// Raw status and source mask always describe the recorded result.
int dynamicDisplayStatus(int st, bool inferred) =>
    st == 2 || st == 5 ? (inferred ? 1 : 2) : st;

const dynamicCoverageLabels = {
  1: 'Connected',
  2: 'Direct contact',
  3: 'Uplink only',
  4: 'Receive only',
  6: 'No reply',
};

/// These counts describe original observations, independent of current inference.
const observationLabels = {
  'BIDIR': 'Two-way',
  'TX': 'Uplink only',
  'RX': 'Receive only',
  'DISC': 'Discovery / Trace',
  'DEAD': 'Flood echo',
  'DROP': 'No reply',
};

bool isRepeaterKey(String key) => RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(key);

/// Graph stamps are the final second of a closed UTC hour. The server may
/// reuse that hour through the first 20 minutes of the following rebuild.
Duration? coverageGraphRemaining(CoverageGraph? graph, DateTime now) {
  final stamp = graph?.asOf;
  if (stamp == null) return null;
  final deadline = (stamp + 1 + 3600 + 1200) * 1000;
  return Duration(milliseconds: deadline - now.millisecondsSinceEpoch);
}

/// Older saved markers have coordinates but no host. Only look up the
/// containing square on a map whose loaded member boundary covers the fix.
/// Missing or invalid rings give no authority to send that square to a host.
bool markerInCoverageArea(
    double lat, double lon, List<CoverageJson> borders, Set<String> members) {
  if (!isValidLatLng(lat, lon)) return false;
  for (final border in borders) {
    final code = border['code'];
    final ring = border['polygon'];
    if (code is! String ||
        !members.contains(code.toUpperCase()) ||
        ring is! List ||
        ring.length < 3) {
      continue;
    }
    var inside = false;
    double? x, y;
    for (var i = 0; i <= ring.length; i++) {
      final point = ring[i % ring.length];
      if (point is! List ||
          point.length != 2 ||
          point[0] is! num ||
          point[1] is! num) {
        inside = false;
        break;
      }
      final nextY = (point[0] as num).toDouble();
      final nextX = (point[1] as num).toDouble();
      if (!isValidLatLng(nextY, nextX) ||
          (x != null && (nextX - x).abs() > 180)) {
        inside = false;
        break;
      }
      if (x != null &&
          y != null &&
          (y > lat) != (nextY > lat) &&
          lon < x + (nextX - x) * (lat - y) / (nextY - y)) {
        inside = !inside;
      }
      x = nextX;
      y = nextY;
    }
    if (inside) return true;
  }
  return false;
}
