import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/meshcore/connection.dart';
import 'package:mesh_mapper/services/meshcore/mapping_datagram.dart';
import 'package:mesh_mapper/services/meshcore/protocol_constants.dart';

import 'catalog_protocol_transport.dart';

void main() {
  for (final version in [12, 13, 14]) {
    for (final repeat in [false, true]) {
      testWidgets('no channel operations on protocol $version, repeat=$repeat',
          (tester) async {
        final radio =
            CatalogProtocolTransport(version: version, repeat: repeat);
        final conn = MeshCoreConnection(transport: radio)
          ..fixtureCodec = MappingCodec.fixture;
        final connecting = conn.connect((_) async => null);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(seconds: 1));
        await connecting;
        expect(conn.mappingCodec != null, version >= 13 && !repeat);
        expect(conn.deviceInfo?.clientRepeat, repeat);
        await conn.disconnect();
        expect(radio.writes.map((w) => w.first),
            isNot(contains(CommandCodes.getChannel)));
        expect(radio.writes.map((w) => w.first),
            isNot(contains(CommandCodes.setChannel)));
        conn.dispose();
        radio.dispose();
      });
    }
  }
}
