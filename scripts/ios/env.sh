# Shared settings for the iOS scripts. Source it; don't run it.
# Xcode lives on an external drive here; /Applications/Xcode.app is only a stub.
# Override with XCODE_DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IOS_DIR="$REPO_ROOT/iOS"

if [ -n "${XCODE_DEVELOPER_DIR:-}" ]; then
    export DEVELOPER_DIR="$XCODE_DEVELOPER_DIR"
elif [ -z "${DEVELOPER_DIR:-}" ] || [ ! -d "${DEVELOPER_DIR:-}" ]; then
    for candidate in \
        "/Volumes/TARDIS/Applications/Xcode.app/Contents/Developer" \
        "/Applications/Xcode.app/Contents/Developer"; do
        if [ -d "$candidate/Platforms/iPhoneOS.platform" ]; then
            export DEVELOPER_DIR="$candidate"
            break
        fi
    done
fi

if [ -z "${DEVELOPER_DIR:-}" ] || [ ! -d "$DEVELOPER_DIR/Platforms/iPhoneOS.platform" ]; then
    echo "error: no Xcode with the iOS SDK found." >&2
    echo "       Is the TARDIS drive plugged in? Or set XCODE_DEVELOPER_DIR." >&2
    exit 1
fi
