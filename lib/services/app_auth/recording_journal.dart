import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'models.dart';

/// The store serializes all edits. Each rename replaces only one complete
/// snapshot. Do not release a source or send a proof until both copies have
/// been flushed, renamed and read back. Temporary files are never committed.
class RecordingJournal {
  RecordingJournal(this.directory);

  static Future<RecordingJournal> open() async {
    // Application Support is backup eligible on iOS and Android. Installation
    // keys and grants live elsewhere and never enter these snapshots.
    final root = await getApplicationSupportDirectory();
    return RecordingJournal(
        await Directory('${root.path}/offline-drives').create(recursive: true));
  }

  final Directory directory;
  final legacyTransfers = <String>{};
  String? migratedPreferencesDigest;
  int _generation = 0;
  File _file(String name) => File('${directory.path}/$name');

  Future<void> _replace(String name, String text) async {
    final staged = _file('$name.next');
    await staged.writeAsString(text, flush: true);
    final file = await staged.rename(_file(name).path);
    if (await file.readAsString() != text) throw const FileSystemException();
  }

  Future<List<String>?> read() async {
    final copies = <String, String>{};
    var exists = false;
    String? latest;
    List<String>? rows;
    for (final name in ['recordings', 'mirror']) {
      final file = _file(name);
      if (!await file.exists()) continue;
      exists = true;
      final bytes = await file.readAsBytes();
      try {
        final text = utf8.decode(bytes);
        final split = text.indexOf('\n');
        if (split != 43) continue;
        final body = text.substring(split + 1);
        if (authDigest(utf8.encode(body)) != text.substring(0, split)) continue;
        final entry = jsonDecode(body) as Map;
        final serial = entry['generation'] as int;
        final data = List<String>.from(entry['rows']);
        final eligible = List<String>.from(entry['legacy_transfers']);
        if (entry['format'] != 1) throw const FileSystemException();
        if (serial == _generation && latest != null && latest != text) {
          throw const FileSystemException();
        }
        copies[name] = text;
        if (serial < _generation) continue;
        _generation = serial;
        latest = text;
        rows = data;
        migratedPreferencesDigest = entry['preferences_digest'] as String?;
        legacyTransfers
          ..clear()
          ..addAll(eligible);
      } on FormatException {
        continue;
      }
    }
    if (latest == null) {
      if (exists) throw const FileSystemException();
      return null;
    }
    for (final name in ['recordings', 'mirror']) {
      if (copies[name] != latest) await _replace(name, latest);
    }
    return rows;
  }

  Future<void> write(List<String> rows) async {
    final body = jsonEncode({
      'format': 1,
      'generation': ++_generation,
      'rows': rows,
      if (migratedPreferencesDigest != null)
        'preferences_digest': migratedPreferencesDigest,
      'legacy_transfers': legacyTransfers.toList()
    });
    final text = '${authDigest(utf8.encode(body))}\n$body';
    await _replace('recordings', text);
    await _replace('mirror', text);
  }
}
