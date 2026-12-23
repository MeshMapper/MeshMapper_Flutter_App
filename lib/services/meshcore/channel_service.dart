import 'dart:typed_data';

import '../../utils/debug_logger_io.dart';
import 'crypto_service.dart';

/// Software-only receive filters. No radio channel slots are used.
class ChannelService {
  /// Pre-computed channel keys and hashes for allowed RX channels
  /// These are channels we monitor for passive RX wardriving
  static final Map<String, _ChannelData> _allowedChannels = {};

  /// Wardriving channel name
  static const String wardrivingChannelName = '#wardriving';

  /// Initialize ONLY Public channel (app startup)
  /// Regional channels are added after auth via setRegionalChannels()
  static Future<void> initializePublicChannel() async {
    debugLog('[CHANNEL] Initializing Public channel only');
    _allowedChannels.clear();

    final publicKey = CryptoService.publicChannelFixedKey;
    final publicHash = CryptoService.computeChannelHash(publicKey);
    _allowedChannels['Public'] = _ChannelData(key: publicKey, hash: publicHash);
    debugLog('[CHANNEL] Public channel initialized (hash=$publicHash)');
  }

  /// Set regional channels from API (after auth)
  /// Always includes #wardriving for legacy RX, plus channels from API response
  static Future<void> setRegionalChannels(List<String> channelNames) async {
    debugLog('[CHANNEL] Setting regional channels: $channelNames');

    // Keep Public, clear regional
    _allowedChannels.removeWhere((key, _) => key != 'Public');

    // Always add #wardriving (legacy RX)
    final wardrivingKey = CryptoService.getChannelKey(wardrivingChannelName);
    final wardrivingHash = CryptoService.computeChannelHash(wardrivingKey);
    _allowedChannels[wardrivingChannelName] =
        _ChannelData(key: wardrivingKey, hash: wardrivingHash);
    debugLog('[CHANNEL] Added: $wardrivingChannelName -> hash=$wardrivingHash');

    // Add regional channels from API
    for (final name in channelNames) {
      final channelName = name.toLowerCase() == 'public'
          ? 'Public'
          : name.startsWith('#')
              ? name
              : '#$name';

      // Skip if already added
      if (_allowedChannels.containsKey(channelName)) continue;

      final Uint8List key;
      try {
        key = CryptoService.getChannelKey(channelName);
      } on FormatException {
        debugWarn('[CHANNEL] Skipping invalid regional channel');
        continue;
      }
      final hash = CryptoService.computeChannelHash(key);
      _allowedChannels[channelName] = _ChannelData(key: key, hash: hash);
      debugLog('[CHANNEL] Added: $channelName -> hash=$hash');
    }

    debugLog('[CHANNEL] Total channels: ${_allowedChannels.length}');
  }

  /// Clear regional channels (disconnect)
  /// Keeps only Public channel
  static void clearRegionalChannels() {
    debugLog('[CHANNEL] Clearing regional channels');
    _allowedChannels.removeWhere((key, _) => key != 'Public');
  }

  /// Get regional channel names (for UI display)
  /// Excludes Public and #wardriving (those are always present)
  static List<String> getRegionalChannelNames() {
    return _allowedChannels.keys
        .where((name) => name != 'Public' && name != wardrivingChannelName)
        .toList();
  }

  /// Get channel key for a known channel
  static Uint8List? getChannelKey(String channelName) {
    return _allowedChannels[channelName]?.key;
  }

  /// Get channel hash for a known channel
  static int? getChannelHash(String channelName) {
    return _allowedChannels[channelName]?.hash;
  }

  /// Check if a channel hash matches any allowed channel
  static String? findChannelByHash(int hash) {
    for (final entry in _allowedChannels.entries) {
      if (entry.value.hash == hash) {
        return entry.key;
      }
    }
    return null;
  }

  /// Get all allowed channels for RX validation
  /// Returns a map of channel hash -> channel info for use with PacketValidator
  static Map<int, ({String channelName, Uint8List key, int hash})>
      getAllowedChannelsForValidator() {
    final result = <int, ({String channelName, Uint8List key, int hash})>{};
    for (final entry in _allowedChannels.entries) {
      result[entry.value.hash] = (
        channelName: entry.key,
        key: entry.value.key,
        hash: entry.value.hash,
      );
    }
    return result;
  }
}

/// Internal class to store pre-computed channel data
class _ChannelData {
  final Uint8List key;
  final int hash;

  _ChannelData({required this.key, required this.hash});
}
