import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'server_config.dart';

/// A status answer is a small JSON object. Anything larger is not one.
const int maxProbeBodyBytes = 64 * 1024;

/// Reads the fixed Dev server's public status without changing selection.
/// It sends no credential, follows no redirect and reads at most
/// [maxProbeBodyBytes] within [timeout].
Future<String> probeDevServer({
  required http.Client client,
  required double lat,
  required double lon,
  required double accuracyMeters,
  required String appVersion,
  Duration timeout = const Duration(seconds: 10),
}) async {
  if (ServerConfig.serverLocked) return 'This build has a fixed server.';
  const host = ServerConfig.devDomain;

  int status;
  List<int>? body;
  try {
    final request = http.Request(
      'POST',
      Uri.https(host, '/wardrive-api.php/status'),
    )
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json'
      ..body = json.encode({
        'lat': lat,
        'lng': lon,
        'accuracy_m': accuracyMeters,
        'ver': appVersion,
        'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      });
    (status, body) = await _read(client, request).timeout(timeout);
  } on TimeoutException {
    return 'No answer from $host within ${timeout.inSeconds} seconds. Check '
        'that this phone can reach it.';
  } on HandshakeException {
    return 'The certificate of $host was not accepted.';
  } catch (_) {
    return 'Could not reach $host. Check that this phone can reach it.';
  }

  Map<String, dynamic>? data;
  try {
    final decoded = body == null ? null : json.decode(utf8.decode(body));
    if (decoded is Map<String, dynamic>) data = decoded;
  } catch (_) {}
  if (data == null) {
    return '$host answered (HTTP $status), but not as a MeshMapper server.';
  }

  final reason = data['reason'];
  if (status == 401 || reason == 'bad_key' || reason == 'invalid_key') {
    return '$host answered, but public status is unavailable there.';
  }
  if (data['maintenance'] == true) {
    return '$host answered: it is in maintenance mode.';
  }
  if (data['success'] != true || status != 200) {
    final message = data['message'];
    final detail = message is String && message.trim().isNotEmpty
        ? message.trim()
        : (reason is String ? reason : 'HTTP $status');
    return '$host accepted the request but refused it: $detail';
  }
  if (data['in_zone'] == true) {
    final zone = data['zone'];
    final name = zone is Map ? zone['name'] : null;
    final code = zone is Map ? zone['code'] : null;
    final where = [
      if (name is String && name.isNotEmpty) name,
      if (code is String && code.isNotEmpty) '($code)',
    ].join(' ');
    return 'Working. $host places you in '
        '${where.isEmpty ? 'a region' : where}.';
  }
  final nearest = data['nearest_zone'];
  final nearestName = nearest is Map ? nearest['name'] : null;
  final distance = nearest is Map ? nearest['distance_km'] : null;
  final near = nearestName is String && nearestName.isNotEmpty
      ? ' The nearest is $nearestName'
          '${distance is num ? ', ${distance.toStringAsFixed(1)} km away' : ''}.'
      : '';
  return 'Working. $host reports that you are outside every region '
      'there.$near';
}

/// The status code and body, or a null body when it is over the limit.
Future<(int, List<int>?)> _read(
    http.Client client, http.Request request) async {
  final response = await client.send(request);
  final body = <int>[];
  await for (final chunk in response.stream) {
    body.addAll(chunk);
    if (body.length > maxProbeBodyBytes) return (response.statusCode, null);
  }
  return (response.statusCode, body);
}
