#!/bin/bash
# Runs the Swift Testing suites without SPM (broken on this toolchain; see CLAUDE.md).
# Compiles the shared sources and every test file into one binary and runs it.
set -euo pipefail
cd "$(dirname "$0")/.."

CLT=/Library/Developer/CommandLineTools
FRAMEWORKS="$CLT/Library/Developer/Frameworks"
mkdir -p .build

# SPM normally supplies the entry point; generate one (outside Tests/ so Package.swift isn't affected).
cat > .build/TestMain.swift <<'SWIFT'
import Testing
@main struct TestMain {
    static func main() async { await Testing.__swiftPMEntryPoint() as Never }
}
SWIFT

swiftc \
  -module-name VideoLibrary \
  -target arm64-apple-macosx26.0 \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -parse-as-library \
  -suppress-warnings \
  -F "$FRAMEWORKS" -framework Testing \
  -plugin-path "$CLT/usr/lib/swift/host/plugins/testing" \
  -Xlinker -rpath -Xlinker "$FRAMEWORKS" \
  -Xlinker -rpath -Xlinker "$CLT/Library/Developer/usr/lib" \
  Sources/Shared/*/*.swift \
  Tests/VideoLibraryTests/*.swift \
  .build/TestMain.swift \
  -o .build/VideoLibraryTests

./.build/VideoLibraryTests "$@"
