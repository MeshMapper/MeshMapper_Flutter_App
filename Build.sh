#!/bin/bash

# MeshMapper Build Script
# Builds Android APK, Android AAB, and iOS IPA with the same epoch timestamp,
# checks each artifact and writes the release record that describes them.
#
# Mobile builds carry no shared App key: every protected request is signed by
# the installation (see DEVELOPMENT.md "Signed request transport"). The build
# defines carry the app version and its release type.

set -e  # Exit on any error

# The folder of this script, resolved once: .build_version and .last_build
# live here wherever the script is started from.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# The Flutter SDK every release is built with. Bump this when Flutter is
# upgraded, together with flutter-version in .github/workflows/ci.yml, so the
# store builds and CI never drift onto different SDKs.
REQUIRED_FLUTTER_VERSION="3.47.5"

# Optional operator-owned integration. Keep deployment settings out of the
# checkout and never forward the signing environment to the registration step.
REGISTER_HOOK="$HOME/.config/meshmapper/register-release"
register_release() {
    if [ ! -x "$REGISTER_HOOK" ] || [ ! -f "$REGISTER_HOOK" ] || [ ! -s "$1" ]; then
        echo "Registration requires an executable local hook and a saved record." >&2
        return 1
    fi
    if ! /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
            SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-}" "$REGISTER_HOOK" "$1"; then
        echo "Registration incomplete. Retry without rebuilding:" >&2
        printf '  ./Build.sh --register-only %q\n' "$1" >&2
        return 1
    fi
}

if [ "${1:-}" = "--register-only" ]; then
    if [ "$#" -ne 2 ]; then
        echo "Usage: ./Build.sh --register-only RECORD" >&2
        exit 2
    fi
    register_release "$2"
    exit 0
fi

usage() {
    echo "Usage: ./Build.sh [--type dev|alpha|beta|prod|stable] [--version X.Y.Z] [--apk-only] [--dry-run]"
    echo "       ./Build.sh --register-only RECORD"
    echo "--apk-only requires --type alpha and skips automatic registration."
    echo "Alpha uses Dev only. Beta and Stable use Live only. Dev is for internal testing."
}

APK_ONLY=0
CLI_TYPE=""
CLI_VERSION=""
DRY_RUN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --type|--version)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then echo "Missing value for $1" >&2; exit 2; fi
            if [ "$1" = "--type" ]; then CLI_TYPE="$2"; else CLI_VERSION="$2"; fi
            shift 2 ;;
        --apk-only) APK_ONLY=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *)
            echo "Error: Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done
case "$CLI_TYPE" in
    stable) CLI_TYPE=prod ;;
    dev|alpha|beta|prod|"") ;;
    *) echo "Error: --type must be dev, alpha, beta, prod or stable"; exit 1 ;;
esac
if [ "$APK_ONLY" = 1 ] && [ "$CLI_TYPE" != alpha ]; then
    echo "Error: --apk-only requires --type alpha"
    exit 1
fi
if [ "$DRY_RUN" = "1" ] && { [ -z "$CLI_TYPE" ] || [ -z "$CLI_VERSION" ]; }; then
    echo "Error: --dry-run requires --type and --version"
    exit 1
fi
# Both flags given -> never prompt; missing secrets are an error instead
NONINTERACTIVE=0
if [ -n "$CLI_TYPE" ] && [ -n "$CLI_VERSION" ]; then
    NONINTERACTIVE=1
fi

# maplibre_gl 0.27.1 plugin requires JDK 21 to compile.
# Force the build to use Homebrew openjdk@21, regardless of the user's shell JAVA_HOME.
JDK21_HOME="${JDK21_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}"
if [ ! -d "$JDK21_HOME" ]; then
    echo "Error: JDK 21 not found at $JDK21_HOME"
    echo "Install with: brew install openjdk@21"
    exit 1
fi
export JAVA_HOME="$JDK21_HOME"
export PATH="$JAVA_HOME/bin:$PATH"

# Local release secrets (optional, never committed; lives outside the repo)
RELEASE_ENV="$HOME/.meshmapper_release.env"
if [ -f "$RELEASE_ENV" ]; then
    # set -a exports everything the file assigns. Gradle reads the signing
    # passwords with System.getenv, so a plain "NAME=value" in the file has to
    # be exported here or the release build fails on a null store password.
    set -a
    source "$RELEASE_ENV"
    set +a
fi

# The shared App key is retired. An old release environment may still hold it:
# drop it so no build step, Gradle or Xcode child process ever sees it.
unset MESHMAPPER_API_KEY

# Store builds are official builds. The personal signing switch and any define
# not listed in FLUTTER_DEFINES below must never reach them.
if [ -n "${PERSONAL_CLIENT+set}" ] || [ -n "${DART_DEFINES:-}" ]; then
    echo "Error: PERSONAL_CLIENT or DART_DEFINES is set in the environment."
    echo "Store builds take no extra defines. Unset it and run again."
    exit 1
fi

# Semver comparison: returns 0 (true) if $1 >= $2
version_gte() {
    local IFS=.
    local i ver1=($1) ver2=($2)
    for ((i=0; i<3; i++)); do
        if ((${ver1[i]:-0} > ${ver2[i]:-0})); then return 0; fi
        if ((${ver1[i]:-0} < ${ver2[i]:-0})); then return 1; fi
    done
    return 0
}

# Match the release record validator before comparing components in Bash.
valid_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}$ ]]
}

# Validate a --version value; exits instead of re-prompting (scripted use)
require_valid_version() {
    if ! valid_version "$1"; then
        echo "Error: Version must be in X.Y.Z format (e.g. 1.0.0)"
        exit 1
    fi
    if ! version_gte "$1" "$LAST_VERSION"; then
        echo "Error: Version must be >= $LAST_VERSION"
        exit 1
    fi
}

if [ "$NONINTERACTIVE" = "1" ]; then
    # Scripted run - secrets must already be set (env or $RELEASE_ENV), never prompt
    MISSING=""
    [ -z "$SIGNING_STORE_PASSWORD" ] && MISSING="$MISSING SIGNING_STORE_PASSWORD"
    if [ -n "$MISSING" ]; then
        echo "Error: Missing required secrets:$MISSING"
        echo "Set them in $RELEASE_ENV or the environment."
        exit 1
    fi
    if [ -z "$SIGNING_KEY_PASSWORD" ]; then
        SIGNING_KEY_PASSWORD="$SIGNING_STORE_PASSWORD"
    fi
    export SIGNING_STORE_PASSWORD SIGNING_KEY_PASSWORD
else
    # Android signing - prompt for passwords if not set
    if [ -z "$SIGNING_STORE_PASSWORD" ]; then
        echo "Enter keystore password:"
        read -s SIGNING_STORE_PASSWORD
        export SIGNING_STORE_PASSWORD
    fi

    if [ -z "$SIGNING_KEY_PASSWORD" ]; then
        echo "Enter key password (or press Enter if same as keystore):"
        read -s SIGNING_KEY_PASSWORD
        if [ -z "$SIGNING_KEY_PASSWORD" ]; then
            SIGNING_KEY_PASSWORD="$SIGNING_STORE_PASSWORD"
        fi
        export SIGNING_KEY_PASSWORD
    fi
fi

# Read last version from .build_version
VERSION_FILE="$SCRIPT_DIR/.build_version"
if [ -f "$VERSION_FILE" ]; then
    LAST_VERSION=$(cat "$VERSION_FILE")
    echo ""
    echo "Current version: $LAST_VERSION"
else
    LAST_VERSION="0.0.0"
    echo ""
    echo "No .build_version found, assuming $LAST_VERSION"
fi

if ! valid_version "$LAST_VERSION"; then
    echo "Error: $VERSION_FILE must contain a version in X.Y.Z format"
    exit 1
fi

# Generate single epoch for all builds. EPOCH is the API epoch in Unix seconds
# (APP-<epoch> on beta builds); NATIVE_BUILD is the store build ID (Android
# versionCode, iOS CFBundleVersion). They start equal but are separate values:
# release tools read the store ID from NATIVE_BUILD, the server reads the epoch.
EPOCH=$(date +%s)
NATIVE_BUILD="$EPOCH"

# Keep the existing numeric choices for interactive builds.
RELEASE_TYPE="$CLI_TYPE"
if [ -z "$RELEASE_TYPE" ]; then
    echo "Release type?"
    echo "  1) Dev     (internal testing)"
    echo "  2) Stable  (Live only)"
    echo "  3) Beta    (Live only)"
    echo "  4) Alpha   (Dev only)"
    read -p "Select [1]: " selection
    case "${selection:-1}" in
        1) RELEASE_TYPE=dev ;;
        2) RELEASE_TYPE=prod ;;
        3) RELEASE_TYPE=beta ;;
        4) RELEASE_TYPE=alpha ;;
        *) echo "Invalid release type"; exit 1 ;;
    esac
fi

if [ -n "$CLI_VERSION" ]; then
    VERSION_NUMBER="$CLI_VERSION"
    require_valid_version "$VERSION_NUMBER"
else
    while true; do
        read -p "Enter version [$LAST_VERSION]: " VERSION_NUMBER
        VERSION_NUMBER=${VERSION_NUMBER:-$LAST_VERSION}
        if ! valid_version "$VERSION_NUMBER"; then
            echo "Error: Version must be in X.Y.Z format (e.g. 1.0.0)"
        elif ! version_gte "$VERSION_NUMBER" "$LAST_VERSION"; then
            echo "Error: Version must be >= $LAST_VERSION"
        else
            break
        fi
    done
fi

# The Apple beta channel is shared. Keep the audience and server explicit.
if [ "$RELEASE_TYPE" = prod ]; then
    FILE_TAG="$VERSION_NUMBER"
    CHANNEL=stable
else
    FILE_TAG="$EPOCH"
    CHANNEL=beta
fi
APP_VERSION="APP-$FILE_TAG"
case "$RELEASE_TYPE" in
    dev)   RECORD_ENV=dev;  AUDIENCE="Internal testing" ;;
    alpha) RECORD_ENV=dev;  AUDIENCE="Alpha testers, Dev mapping only" ;;
    beta)  RECORD_ENV=live; AUDIENCE="Beta testers, Live mapping only" ;;
    prod)  RECORD_ENV=live; AUDIENCE="Stable, Live mapping only" ;;
esac

print_target() {
    echo "Release type: $RELEASE_TYPE"
    echo "Audience: $AUDIENCE"
    echo "Registration targets: $RECORD_ENV"
    if [ "$RELEASE_TYPE" = alpha ]; then
        echo "Android destination: https://dev.meshmapper.net/alpha/latest.apk"
        echo "Mapping goes to Dev only and will not update Live."
    fi
    if [ "$APK_ONLY" = 1 ]; then
        echo "Local verification only. Register on Dev separately before distribution."
    fi
}

# Output directories
ANDROID_DIR="$HOME/Documents/MeshMapper_Apps/Andriod"
IOS_DIR="$HOME/Documents/MeshMapper_Apps/IOS"
RECORD_DIR="$HOME/Documents/MeshMapper_Apps/records"
RECORD_PATH="$RECORD_DIR/MeshMapper-$FILE_TAG.release.json"

# The only build defines. Every build below uses exactly this list.
FLUTTER_DEFINES=(--dart-define="APP_VERSION=$APP_VERSION" --dart-define="MESH_MAPPER_BUILD=$RELEASE_TYPE")
BUILD_FLAGS=(--release --build-name="$VERSION_NUMBER" --build-number="$NATIVE_BUILD" "${FLUTTER_DEFINES[@]}")
IPA_FLAGS=("${BUILD_FLAGS[@]}" --export-options-plist=ios/ExportOptions.plist)

# The artifact checker and the release record need python3
if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 not found on PATH"
    exit 1
fi
CHECK=(python3 tool/check_app_artifacts.py)

if [ "$APK_ONLY" = 0 ]; then
    # An official iOS build without production App Attest would offer account
    # approval to every user, so refuse before building anything
    "${CHECK[@]}" project ios/Runner.xcodeproj/project.pbxproj
    IOS_TEAM="$(sed -n 's/^[[:space:]]*MESHMAPPER_DEVELOPMENT_TEAM = \([A-Z0-9]\{10\}\);/\1/p' ios/Runner.xcodeproj/project.pbxproj | head -1)"
fi

# The Flutter SDK on PATH builds everything, and regenerates code with it too
FLUTTER_BIN="$(command -v flutter || true)"
if [ -z "$FLUTTER_BIN" ]; then
    echo "Error: flutter not found on PATH"
    exit 1
fi
FLUTTER_VERSION_LINE="$(flutter --version 2>/dev/null | head -1)"
FLUTTER_FRAMEWORK_VERSION="$(flutter --version --machine 2>/dev/null | sed -n 's/.*"frameworkVersion": *"\([^"]*\)".*/\1/p' | head -1)"
if [ "$FLUTTER_FRAMEWORK_VERSION" != "$REQUIRED_FLUTTER_VERSION" ]; then
    echo "Error: Flutter $REQUIRED_FLUTTER_VERSION is required, but the flutter on PATH"
    echo "($FLUTTER_BIN) is ${FLUTTER_FRAMEWORK_VERSION:-unknown}."
    echo "Install or switch to $REQUIRED_FLUTTER_VERSION, or bump REQUIRED_FLUTTER_VERSION"
    echo "at the top of Build.sh (and ci.yml) if you are upgrading on purpose."
    exit 1
fi

# Dry run: everything is resolved and validated - print the plan and stop
if [ "$DRY_RUN" = "1" ]; then
    echo ""
    echo "============================================"
    echo "DRY RUN - nothing will be built"
    print_target
    if [ "$APK_ONLY" = 0 ] && [ ! -x "$REGISTER_HOOK" ]; then echo "Registration skipped (no local hook)"; fi
    echo "Version: $APP_VERSION"
    echo "Build name: $VERSION_NUMBER"
    echo "Channel: $CHANNEL"
    echo "API epoch: $EPOCH"
    echo "Build number: $NATIVE_BUILD"
    echo "Secrets: signing passwords present (mobile builds carry no App key)"
    echo "Flutter SDK: $FLUTTER_VERSION_LINE ($FLUTTER_BIN)"
    echo ""
    echo "Would run first:"
    echo "  flutter pub run build_runner build --delete-conflicting-outputs"
    echo "  (fails the build if it fails or rewrites pubspec.lock)"
    echo ""
    echo "Would build:"
    echo "  flutter build apk ${BUILD_FLAGS[*]}"
    if [ "$APK_ONLY" = 0 ]; then
        echo "  flutter build appbundle ${BUILD_FLAGS[*]}"
        echo "  flutter build ipa ${IPA_FLAGS[*]}"
    fi
    echo ""
    echo "Would produce, scan and record:"
    echo "  APK: $ANDROID_DIR/MeshMapper-$FILE_TAG.apk"
    if [ "$APK_ONLY" = 0 ]; then
        echo "  AAB: $ANDROID_DIR/MeshMapper-$FILE_TAG.aab"
        echo "  IPA: $IOS_DIR/MeshMapper-$FILE_TAG.ipa"
    fi
    echo "  Release record: $RECORD_PATH"
    echo ""
    echo ".build_version and .last_build not modified"
    echo "============================================"
    exit 0
fi

echo ""
echo "============================================"
echo "MeshMapper Build Script"
print_target
echo "Version: $APP_VERSION"
echo "Channel: $CHANNEL"
echo "Build number: $NATIVE_BUILD"
echo "Flutter SDK: $FLUTTER_VERSION_LINE ($FLUTTER_BIN)"
echo "============================================"
echo ""

# Gradle resolves these from the environment or android/key.properties.
# A new checkout may have the passwords but no location or alias.
if [ ! -f android/key.properties ] && { [ -z "${SIGNING_STORE_FILE:-}" ] || [ -z "${SIGNING_KEY_ALIAS:-}" ]; }; then
    echo "Error: configure android/key.properties or set SIGNING_STORE_FILE and SIGNING_KEY_ALIAS."
    exit 1
fi

# Regenerate generated code (Hive adapters). *.g.dart is gitignored, so a
# stale local copy would otherwise ship and silently drop newer Hive fields.
BUILD_COUNT=3
if [ "$APK_ONLY" = 1 ]; then BUILD_COUNT=1; fi
echo "[0/$BUILD_COUNT] Regenerating generated code (build_runner)..."
LOCK_BEFORE="$(shasum pubspec.lock 2>/dev/null || true)"
if ! flutter pub run build_runner build --delete-conflicting-outputs; then
    echo "Error: build_runner failed, not building"
    exit 1
fi
LOCK_AFTER="$(shasum pubspec.lock 2>/dev/null || true)"
if [ "$LOCK_BEFORE" != "$LOCK_AFTER" ]; then
    echo "Error: build_runner rewrote pubspec.lock. The Flutter SDK on PATH"
    echo "($FLUTTER_VERSION_LINE) is likely not the one the lock was resolved"
    echo "with. Restore pubspec.lock and put the right SDK first on PATH."
    exit 1
fi
echo "✓ Generated code is up to date"
echo ""

# Ensure output directories exist
mkdir -p "$ANDROID_DIR"
if [ "$APK_ONLY" = 0 ]; then mkdir -p "$IOS_DIR"; fi
mkdir -p "$RECORD_DIR"

# Each artifact is scanned in the build output, before it is copied to the
# release folder, so a failing artifact never sits there under a release
# name: the compiled app must carry the official build flavour and no
# personal one, no radio tag encoder, production App Attest on iOS. Set
# MESHMAPPER_SCAN_SECRETS_FILE to a file of values that must not appear
# (one per line), such as the retired App key: a key compiled into the app
# is found only by its value. Matches are reported by location, never
# printed. Without the file the scan and the record say no value was checked.
APK_PATH="$ANDROID_DIR/MeshMapper-$FILE_TAG.apk"
AAB_PATH="$ANDROID_DIR/MeshMapper-$FILE_TAG.aab"
IPA_PATH="$IOS_DIR/MeshMapper-$FILE_TAG.ipa"

# Stage the entire set beside the release folders. Rebuilding the same
# stable version must leave the old files intact if any build or scan fails.
STAGE_DIR="$RECORD_DIR"
if [ "$APK_ONLY" = 1 ]; then STAGE_DIR="${TMPDIR:-$RECORD_DIR}"; fi
STAGE="$(mktemp -d "$STAGE_DIR/.build.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
STAGED_APK="$STAGE/${APK_PATH##*/}"
STAGED_AAB="$STAGE/${AAB_PATH##*/}"
STAGED_IPA="$STAGE/${IPA_PATH##*/}"
STAGED_RECORD="$STAGE/${RECORD_PATH##*/}"

# Build Android APK
echo "[1/$BUILD_COUNT] Building Android APK..."
flutter build apk "${BUILD_FLAGS[@]}"
"${CHECK[@]}" scan --official build/app/outputs/flutter-apk/app-release.apk --build-type "$RELEASE_TYPE"
cp build/app/outputs/flutter-apk/app-release.apk "$STAGED_APK"
echo "✓ Built: MeshMapper-$FILE_TAG.apk"
echo ""

if [ "$APK_ONLY" = 0 ]; then
    # Build Android AAB
    echo "[2/3] Building Android AAB..."
    flutter build appbundle "${BUILD_FLAGS[@]}"
    "${CHECK[@]}" scan --official build/app/outputs/bundle/release/app-release.aab --build-type "$RELEASE_TYPE"
    cp build/app/outputs/bundle/release/app-release.aab "$STAGED_AAB"
    echo "✓ Built: MeshMapper-$FILE_TAG.aab"
    echo ""

    # Build iOS IPA
    echo "[3/3] Building iOS IPA..."
    (cd ios && pod install)
    flutter build ipa "${IPA_FLAGS[@]}"
    "${CHECK[@]}" scan --official build/ios/ipa/mesh_mapper.ipa --build-type "$RELEASE_TYPE"
    cp build/ios/ipa/mesh_mapper.ipa "$STAGED_IPA"
    echo "✓ Built: MeshMapper-$FILE_TAG.ipa"
    echo ""

    PLATFORM_ARGS=(--ios-team "$IOS_TEAM" --aab "$STAGED_AAB" --ipa "$STAGED_IPA")
    ARCHIVE_PATH="$(pwd)/build/ios/archive/Runner.xcarchive"
else
    PLATFORM_ARGS=()
    AAB_PATH=""
    IPA_PATH=""
    ARCHIVE_PATH=""
fi

# Release record: what was built, from this build step. The APK names its own
# signer; the Play delivery signer and the store registration of the IPA are
# confirmed later, when the manifest for the server is written (DEVELOPMENT.md
# "Release records").
"${CHECK[@]}" record --channel "$CHANNEL" --version "$VERSION_NUMBER" --epoch "$EPOCH" \
    --environment "$RECORD_ENV" --build-type "$RELEASE_TYPE" \
    --native-build "$NATIVE_BUILD" \
    --git-commit "$(git rev-parse HEAD 2>/dev/null || echo unknown)" \
    ${MESHMAPPER_SCAN_SECRETS_FILE:+--secrets-file "$MESHMAPPER_SCAN_SECRETS_FILE"} \
    --apk "$STAGED_APK" "${PLATFORM_ARGS[@]}" --out "$STAGED_RECORD"

if [ "$RELEASE_TYPE" = alpha ]; then
    "${CHECK[@]}" verify-alpha-apk --record "$STAGED_RECORD" --apk "$STAGED_APK" \
        --trust "$HOME/.config/meshmapper/trust.json" --git-commit "$(git rev-parse HEAD)"
fi
mv -f "$STAGED_APK" "$APK_PATH"
if [ "$APK_ONLY" = 0 ]; then
    mv -f "$STAGED_AAB" "$AAB_PATH"
    mv -f "$STAGED_IPA" "$IPA_PATH"
fi
mv -f "$STAGED_RECORD" "$RECORD_PATH"
echo ""

echo "============================================"
echo "Build Complete!"
print_target
echo "Version: $APP_VERSION"
echo "Build number: $NATIVE_BUILD"
echo ""
echo "Outputs:"
echo "  APK: $APK_PATH"
if [ "$APK_ONLY" = 0 ]; then
    echo "  AAB: $AAB_PATH"
    echo "  IPA: $IPA_PATH"
fi
echo "  Release record: $RECORD_PATH"
echo "============================================"

# Record build metadata for the release flow (gitignored; only written on full success)
LAST_BUILD_FILE="$SCRIPT_DIR/.last_build"
{
    echo "RELEASE_TYPE=$RELEASE_TYPE"
    echo "REGISTRATION_ENVIRONMENT=$RECORD_ENV"
    echo "CHANNEL=$CHANNEL"
    echo "VERSION_NUMBER=$VERSION_NUMBER"
    echo "EPOCH=$EPOCH"
    echo "NATIVE_BUILD=$NATIVE_BUILD"
    echo "APP_VERSION=$APP_VERSION"
    echo "FILE_TAG=$FILE_TAG"
    echo "APK_PATH=$APK_PATH"
    echo "AAB_PATH=$AAB_PATH"
    echo "IPA_PATH=$IPA_PATH"
    echo "RELEASE_RECORD=$RECORD_PATH"
    echo "ARCHIVE_PATH=$ARCHIVE_PATH"
    echo "GIT_COMMIT=$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$LAST_BUILD_FILE"
# Only a completed release advances the default and minimum for the next run.
if [ "$APK_ONLY" = 0 ]; then echo "$VERSION_NUMBER" > "$VERSION_FILE"; fi

if [ "$APK_ONLY" = 1 ]; then
    echo "APK verified locally. Use verify-alpha-apk --out to prepare the Dev registration."
elif [ -e "$REGISTER_HOOK" ] || [ -L "$REGISTER_HOOK" ]; then
    register_release "$RECORD_PATH"
else
    echo "Registration skipped (no local hook)."
fi
