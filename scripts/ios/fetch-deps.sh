#!/bin/bash
# Fetches the iOS app's vendored dependencies into iOS/Vendor (gitignored):
#   Python.xcframework  CPython for iOS from BeeWare Python-Apple-support (pinned + SHA-256)
#   app_packages/       yt-dlp, yt-dlp-ejs, the Apple WebKit JS plugin and certifi (iOS/requirements.txt)
# Safe to re-run; it replaces Vendor/ each time.
set -euo pipefail
source "$(dirname "$0")/env.sh"

PY_TAG="3.14-b14"
PY_ASSET="Python-3.14-iOS-support.b14.tar.gz"
PY_SHA256="703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee"

VENDOR="$IOS_DIR/Vendor"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> Python $PY_TAG for iOS"
curl -fsSL -o "$WORK/python.tar.gz" \
    "https://github.com/beeware/Python-Apple-support/releases/download/$PY_TAG/$PY_ASSET"
echo "$PY_SHA256  $WORK/python.tar.gz" | shasum -a 256 -c -
mkdir "$WORK/python"
tar -xzf "$WORK/python.tar.gz" -C "$WORK/python"

echo "==> Python packages"
mkdir "$WORK/wheels" "$WORK/app_packages"
python3 -m pip download --quiet --no-deps --only-binary=:all: \
    --python-version 3.14 --platform any --require-hashes \
    -r "$IOS_DIR/requirements.txt" -d "$WORK/wheels"
for wheel in "$WORK"/wheels/*.whl; do
    unzip -q -o "$wheel" -d "$WORK/app_packages"
done
# Wheel metadata and bytecode caches aren't needed at runtime.
find "$WORK/app_packages" -name "__pycache__" -type d -prune -exec rm -rf {} +
rm -rf "$WORK"/app_packages/*.dist-info/RECORD "$WORK"/app_packages/*.data

rm -rf "$VENDOR"
mkdir -p "$VENDOR"
mv "$WORK/python/Python.xcframework" "$VENDOR/"
cp "$WORK/python/VERSIONS" "$VENDOR/PYTHON_VERSIONS"
mv "$WORK/app_packages" "$VENDOR/"
echo "==> Done: $VENDOR"
