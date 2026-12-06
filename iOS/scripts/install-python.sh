#!/bin/bash
# Xcode build phase: copies the Python standard library, the bundled packages
# (yt-dlp etc.) and the app's own Python code into the app bundle, and turns
# Python's binary modules into frameworks (iOS only loads code from frameworks).
# Runs after resources are copied and before frameworks are embedded and signed.
set -euo pipefail

XCFRAMEWORK="Vendor/Python.xcframework"
if [ ! -d "$PROJECT_DIR/$XCFRAMEWORK" ]; then
    echo "error: $XCFRAMEWORK is missing. Run scripts/ios/fetch-deps.sh first." >&2
    exit 1
fi

# Unsigned device builds (CODE_SIGNING_ALLOWED=NO, re-signed later by AltStore)
# have no identity; sign the module frameworks ad hoc so the bundle stays valid.
if [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    export EXPANDED_CODE_SIGN_IDENTITY="-"
    export EXPANDED_CODE_SIGN_IDENTITY_NAME="ad hoc"
fi

source "$PROJECT_DIR/$XCFRAMEWORK/build/utils.sh"

rsync -au --delete "$PROJECT_DIR/Vendor/app_packages/" "$CODESIGNING_FOLDER_PATH/app_packages/"
rsync -au --delete "$PROJECT_DIR/VideoLibraryiOS/Engine/python/" "$CODESIGNING_FOLDER_PATH/vl_python/"

install_python "$XCFRAMEWORK" app_packages

# Parts of the standard library the app never imports: CPython's own test
# suite (~37 MB), IDLE, Tk, pip's bootstrapper and the docs data. Removing
# them takes the installed app from ~90 MB to ~45 MB.
for stdlib in "$CODESIGNING_FOLDER_PATH"/python/lib/python3.*; do
    rm -rf "$stdlib"/{test,idlelib,tkinter,turtledemo,ensurepip,pydoc_data,lib2to3,__phello__} "$stdlib"/turtle.py
done
