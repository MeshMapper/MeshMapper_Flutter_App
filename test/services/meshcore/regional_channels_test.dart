import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/channel_service.dart';

void main() {
  setUp(ChannelService.initializePublicChannel);
  tearDown(ChannelService.clearRegionalChannels);

  test('regional RX keys match the server for underscores and Unicode',
      () async {
    await ChannelService.setRegionalChannels(['ott_mesh', '#CAFÉ']);
    final allowed = ChannelService.getAllowedChannelsForValidator();
    for (final entry in {
      '#ott_mesh': '03192e1a20073d4526470ae11e0514bf',
      '#CAFÉ': '7dc4f56faecbda50558edb29c331db26',
    }.entries) {
      final channel = allowed[ChannelService.getChannelHash(entry.key)]!;
      expect(channel.channelName, entry.key);
      expect(channel.key.map((v) => v.toRadixString(16).padLeft(2, '0')).join(),
          entry.value);
    }
  });

  test('a malformed entry cannot block the rest of connection setup', () async {
    await ChannelService.setRegionalChannels([
      'before',
      '',
      '#',
      'bad name',
      'bad/path',
      'a+b',
      'a*b',
      'a#b',
      'é' * 17,
      'é' * 16,
      'after'
    ]);
    expect(ChannelService.getRegionalChannelNames(),
        ['#before', "#${'é' * 16}", '#after']);
    expect(ChannelService.getChannelKey('Public'), isNotNull);
    expect(ChannelService.getChannelKey('#wardriving'), isNotNull);
  });
}
