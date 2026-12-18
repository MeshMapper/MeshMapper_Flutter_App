import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show compute;

import 'offline_session_service.dart';

/// The JSON an exported offline session file holds: the session's data
/// payload, pretty-printed with two-space indent. Every export path (the
/// single-session share, the web download and Export all) writes this, so the
/// files are the same whichever button made them.
String offlineSessionJson(Map<String, dynamic> data) =>
    const JsonEncoder.withIndent('  ').convert({
      ..._observations(data, const {
        'offline',
        'created_at',
        'ping_count',
        'device_public_key',
        'device_name',
        'radio_config',
        'device_model',
        'power_level',
        'power_dbm',
        'app_version',
      }),
      if (data['pings'] is List)
        'pings': [
          for (final row in (data['pings'] as List).whereType<Map>())
            {
              ..._observations(row, const {
                'type',
                'seq',
                'lat',
                'lon',
                'timestamp',
                'noisefloor',
                'external_antenna',
                'power',
                'power_dbm',
                'auto_mode',
                'radio_freq',
                'altitude',
                'altitude_ref',
                'altitude_acc',
                'repeater_id',
                'node_type',
                'local_snr',
                'remote_snr',
                'local_rssi',
                'public_key',
                'heard_repeats',
                'held',
                'packet',
              }),
              if (row['scopes'] is List)
                'scopes': (row['scopes'] as List).whereType<String>().toList(),
            }
        ]
    });

Map<String, dynamic> _observations(Map data, Set<String> fields) => {
      for (final key in fields)
        if (data.containsKey(key) &&
            (data[key] == null ||
                data[key] is num ||
                data[key] is bool ||
                data[key] is String))
          key: data[key],
    };

/// Writes one export file per session into [dir] and returns them in the
/// order of [sessions].
///
/// Each file is named after its session (`2026-11-09.json`), the same name
/// the single-session export uses. A name already taken earlier in this export
/// gets ` (2)`, ` (3)` and so on before `.json`, so no session overwrites
/// another (the service can reuse a name after a delete).
///
/// Only reads the sessions: nothing is deleted, changed or marked uploaded.
/// Encoding runs off the UI isolate ([compute]) so a large drive does not
/// stall the screen.
Future<List<File>> writeOfflineSessionExports(
  List<OfflineSession> sessions,
  Directory dir,
) async {
  final files = <File>[];
  final used = <String>{};
  for (final session in sessions) {
    final name =
        _uniqueName(session.filename.split(RegExp(r'[/\\]')).last, used);
    used.add(name);
    final json = await compute(offlineSessionJson, session.data);
    final file = File('${dir.path}/$name');
    await file.writeAsString(json);
    files.add(file);
  }
  return files;
}

String _uniqueName(String filename, Set<String> used) {
  if (!used.contains(filename)) return filename;
  final dot = filename.lastIndexOf('.');
  final stem = dot > 0 ? filename.substring(0, dot) : filename;
  final ext = dot > 0 ? filename.substring(dot) : '';
  var n = 2;
  while (used.contains('$stem ($n)$ext')) {
    n++;
  }
  return '$stem ($n)$ext';
}
