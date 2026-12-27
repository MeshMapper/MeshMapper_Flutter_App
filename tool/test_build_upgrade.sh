#!/usr/bin/env bash
# Run each build in a fresh process over the same simulated phone storage.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
phone=$(mktemp -d "${TMPDIR:?}/meshmapper-upgrade.XXXXXXXX")
trap 'rm -rf "$phone"' EXIT

upgrade() {
  MM_TEST_PHONE="$phone" MM_PREVIOUS_ROW="$2" MM_NEXT_ROW="$3" \
    flutter test --no-pub -r expanded --dart-define="MESH_MAPPER_BUILD=$1" \
      test/services/build_upgrade.dart
}

# Build, pending timestamp to replay (0 on first use), timestamp to leave.
upgrade prod  0   101
upgrade alpha 0   201
upgrade beta  101 102
upgrade prod  102 103
upgrade alpha 201 202
upgrade prod  103 104
# Reopen the original internal Dev selection after toggling developer tools.
upgrade dev   0   0
