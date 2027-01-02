import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/services/server_config.dart';

/// Expire operations started under the current server selection. An internal
/// build can actually switch. Locked builds keep their origin. Prove that
/// the attempted switch is ignored, then simulate only a stale revision.
void invalidateServerRevision() {
  final before = ServerConfig.revision.value;
  if (ServerConfig.isDev) {
    ServerConfig.useLive();
  } else {
    ServerConfig.useDev();
  }
  if (ServerConfig.serverLocked) {
    expect(ServerConfig.isDev, ServerConfig.isAlpha);
    expect(ServerConfig.revision.value, before);
    ServerConfig.revision.value++;
  }
  expect(ServerConfig.revision.value, before + 1);
}
