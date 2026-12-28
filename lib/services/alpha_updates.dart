import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../utils/store_links.dart';
import 'server_config.dart';

/// Publication and the server's minimum build are independent. A manifest
/// can offer a link, but only a refusal from Dev can require an update.
StoreLink? alphaUpdateLink(
    Object? manifest, TargetPlatform platform, String installedVersion,
    {String? requiredBuild}) {
  if (manifest is! Map) return null;
  final entry = manifest[platform.name.toLowerCase()];
  if (entry is! Map || entry.length != 3) return null;
  final epoch = entry['build_epoch'];
  final version = entry['version'];
  final url = entry['url'];
  if (epoch is! int ||
      epoch < 1000000000 ||
      epoch > 9999999999 ||
      version is! String ||
      !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) ||
      url is! String) {
    return null;
  }

  final installed = RegExp(r'^APP-(\d{10})$').firstMatch(installedVersion);
  if (installed == null || epoch <= int.parse(installed[1]!)) return null;
  if (requiredBuild != null) {
    final minimum = int.tryParse(requiredBuild);
    if (minimum == null || epoch < minimum) return null;
  }
  return StoreLinks.alpha(platform, url);
}

/// The caller owns [client]. Do not use a signed or authenticated transport.
/// A missing or withdrawn release, network problem or bad response yields no
/// action. This check never changes auth, queue or recording state.
Future<StoreLink?> fetchAlphaUpdate(
    http.Client client, TargetPlatform platform, String installedVersion,
    {String? requiredBuild,
    Duration timeout = const Duration(seconds: 4)}) async {
  if (!ServerConfig.isAlpha || kIsWeb) return null;

  Future<StoreLink?> read() async {
    final request = http.Request(
      'GET',
      Uri.https(ServerConfig.devDomain, '/alpha/latest.json'),
    )..followRedirects = false;
    final response = await client.send(request);
    if (response.statusCode != 200) return null;
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 16384) return null;
      bytes.addAll(chunk);
    }
    return alphaUpdateLink(
        jsonDecode(utf8.decode(bytes)), platform, installedVersion,
        requiredBuild: requiredBuild);
  }

  try {
    return await read().timeout(timeout);
  } on Exception {
    return null;
  }
}

/// One instance per app launch. After a refusal this build needs the existing
/// update panel, even if an earlier optional check is still in flight.
class AlphaUpdates {
  AlphaUpdates({this.createClient = http.Client.new});

  final http.Client Function() createClient;
  StoreLink? _optional;
  StoreLink? get optional => _optional;
  bool _refused = false;
  DateTime? _lastCheck;

  Future<StoreLink?> _check(String installedVersion, String? minimum) async {
    final client = createClient();
    try {
      return await fetchAlphaUpdate(
          client, defaultTargetPlatform, installedVersion,
          requiredBuild: minimum);
    } finally {
      client.close();
    }
  }

  Future<bool> refresh(String installedVersion) async {
    if (!ServerConfig.isAlpha || kIsWeb || _refused) return false;
    final now = DateTime.now();
    if (_lastCheck != null &&
        now.difference(_lastCheck!) < const Duration(minutes: 5)) {
      return false;
    }
    _lastCheck = now;
    final offer = await _check(installedVersion, null);
    if (_refused || _optional == offer) return false;
    _optional = offer;
    return true;
  }

  Future<StoreLink?> afterRefusal(String installedVersion, String? minimum) {
    _refused = true;
    _optional = null;
    return _check(installedVersion, minimum);
  }
}
