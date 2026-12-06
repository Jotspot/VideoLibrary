#!/bin/bash
# Builds an unsigned VideoLibrary.ipa for sideloading (AltStore / FlareStore
# re-sign it with your Apple ID). Output: VideoLibrary.ipa in the repo root.
set -euo pipefail
source "$(dirname "$0")/env.sh"

if [ ! -d "$IOS_DIR/Vendor/Python.xcframework" ]; then
    "$REPO_ROOT/scripts/ios/fetch-deps.sh"
fi

# One version for both apps: the Mac's Info.plist. BUILD_NUMBER (CI's run
# number) becomes CFBundleVersion.
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$REPO_ROOT/Info.plist")
BUILD="${BUILD_NUMBER:-1}"

cd "$IOS_DIR"
xcodegen --quiet

ARCHIVE="$IOS_DIR/build/VideoLibrary.xcarchive"
rm -rf "$ARCHIVE"
xcodebuild -project VideoLibraryiOS.xcodeproj -scheme VideoLibrary \
    -configuration Release -sdk iphoneos -destination "generic/platform=iOS" \
    -derivedDataPath "$IOS_DIR/build" -archivePath "$ARCHIVE" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
    archive | grep -E "error:|warning: .*\.swift|\*\* ARCHIVE" || true

APP="$ARCHIVE/Products/Applications/VideoLibrary.app"
if [ ! -d "$APP" ]; then
    echo "error: archive failed (no VideoLibrary.app)" >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
rm -f "$REPO_ROOT/VideoLibrary.ipa"
(cd "$STAGE" && zip -qry "$REPO_ROOT/VideoLibrary.ipa" Payload)
echo "==> $(du -h "$REPO_ROOT/VideoLibrary.ipa" | cut -f1)  $REPO_ROOT/VideoLibrary.ipa"
