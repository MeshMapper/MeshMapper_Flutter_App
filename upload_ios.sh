#!/bin/bash

# MeshMapper iOS upload script
# Uploads the Xcode archive produced by Build.sh (flutter build ipa) to
# App Store Connect using an ASC API key, via xcodebuild -exportArchive
# with ios/ExportOptionsUpload.plist (destination: upload).
#
# Auth: expects ASC_KEY_ID and ASC_ISSUER_ID (optionally ASC_KEY_PATH) in the
# environment or ~/.meshmapper_release.env. The .p8 key lives at
# ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 by default.
#
# Fallback if a future Xcode breaks this path (altool is deprecated but still ships):
#   xcrun altool --upload-app -f <ipa> -t ios --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
#
# The TestFlight "What to Test" text is not part of the archive and cannot be set
# here. Run ./set_whats_new.sh after this, once App Store Connect registers the build.
#
# Before any credential is read, the archive is checked with
# tool/check_app_artifacts.py: the compiled app must carry the official build
# flavour (a personal build fails), production App Attest in the metadata
# and in the signed entitlement (an unsigned build fails) and no retired
# radio tag encoder. A key compiled into the app is found only by its value:
# MESHMAPPER_SCAN_SECRETS_FILE, from the environment or the release env file,
# names the values to look for, and the scan says when none were checked. A
# failing archive is never sent.
#
# Usage: ./upload_ios.sh [path/to/Runner.xcarchive]

set -e

cd "$(dirname "$0")"

# Archive path: argument > .last_build metadata > default flutter output location
ARCHIVE_PATH="$1"
SCAN_ARGS=()
if [ -f .last_build ] && grep -qx 'RELEASE_TYPE=alpha' .last_build; then
    SAVED_ARCHIVE="$(sed -n 's/^ARCHIVE_PATH=//p' .last_build)"
    if [ -z "$SAVED_ARCHIVE" ] || { [ -n "$ARCHIVE_PATH" ] && [ "$SAVED_ARCHIVE" != "$ARCHIVE_PATH" ]; }; then
        echo "No matching iOS archive for this Alpha build. Nothing uploaded." >&2
        exit 1
    fi
    SCAN_ARGS=(--build-type alpha)
fi
if [ -z "$ARCHIVE_PATH" ] && [ -f .last_build ]; then
    ARCHIVE_PATH=$(grep '^ARCHIVE_PATH=' .last_build | cut -d= -f2-)
fi
ARCHIVE_PATH="${ARCHIVE_PATH:-build/ios/archive/Runner.xcarchive}"
if [ ! -d "$ARCHIVE_PATH" ]; then
    echo "Error: No archive at $ARCHIVE_PATH - run ./Build.sh first."
    exit 1
fi

# Only the secrets file setting is taken from the release env file here; the
# credentials are read after the archive passed.
RELEASE_ENV="$HOME/.meshmapper_release.env"
if [ -z "${MESHMAPPER_SCAN_SECRETS_FILE:-}" ] && [ -f "$RELEASE_ENV" ]; then
    MESHMAPPER_SCAN_SECRETS_FILE="$(set -a; . "$RELEASE_ENV" >/dev/null 2>&1; printf '%s' "${MESHMAPPER_SCAN_SECRETS_FILE:-}")"
fi
export MESHMAPPER_SCAN_SECRETS_FILE

if ! python3 tool/check_app_artifacts.py scan --official "$ARCHIVE_PATH" "${SCAN_ARGS[@]}"; then
    echo "Error: $ARCHIVE_PATH failed the release artifact check. Nothing was uploaded."
    exit 1
fi

if [ "${#SCAN_ARGS[@]}" -gt 0 ]; then
    BUILD="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$ARCHIVE_PATH/Info.plist")"
    if [ "$BUILD" != "$(sed -n 's/^NATIVE_BUILD=//p' .last_build)" ]; then
        echo "Wrong archive build number for Alpha. Nothing uploaded." >&2
        exit 1
    fi
    python3 -m tool.alpha_release
fi

# Local release secrets (optional, never committed; lives outside the repo)
if [ -f "$RELEASE_ENV" ]; then
    source "$RELEASE_ENV"
fi

if [ -z "$ASC_KEY_ID" ] || [ -z "$ASC_ISSUER_ID" ]; then
    echo "Error: ASC_KEY_ID and ASC_ISSUER_ID must be set (env or $RELEASE_ENV)."
    echo "Create an App Store Connect API key under Users and Access > Integrations."
    exit 1
fi

ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
if [ ! -f "$ASC_KEY_PATH" ]; then
    echo "Error: API key file not found: $ASC_KEY_PATH"
    echo "Download the .p8 from App Store Connect and place it there (chmod 600)."
    exit 1
fi

echo "Uploading $ARCHIVE_PATH to App Store Connect..."
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist ios/ExportOptionsUpload.plist \
    -exportPath build/ios/upload \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"

echo ""
echo "Upload accepted. The build appears in TestFlight after Apple-side processing (~5-15 min)."
echo ""
echo "To set the TestFlight \"What to Test\" text for this build:"
echo "  ./set_whats_new.sh --notes-file <file>"
