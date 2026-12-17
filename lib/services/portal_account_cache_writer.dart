import 'package:hive/hive.dart';

import 'server_config.dart';

/// Scope and copy each save at submission, before opening Hive or waiting
/// behind another save. Device-wide settings keep their existing names.
class PortalAccountCacheWriter {
  Future<void> _writes = Future.value();

  Future<void> save(
    Future<Box<dynamic>?> Function() open, {
    required Map<String, Object?> accountFields,
    required Map<String, Object?> deviceFields,
  }) {
    final snapshot = <String, Object?>{
      for (final entry in accountFields.entries)
        ServerConfig.scoped(entry.key): _copy(entry.value),
      for (final entry in deviceFields.entries) entry.key: _copy(entry.value),
    };
    final write = _writes.then((_) async {
      final box = await open();
      if (box == null) return;
      await box.putAll(snapshot);
      await box.flush();
    });
    _writes = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  Object? _copy(Object? value) => switch (value) {
        Map() => value.map((key, nested) => MapEntry(key, _copy(nested))),
        List() => value.map(_copy).toList(growable: false),
        _ => value,
      };
}
