#!/bin/bash
# Build a side-by-side performance test app. Does not install or launch anything.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT"
OUTPUT="$ROOT/build/performance-preview"
mkdir -p "$OUTPUT/modulecache"
BUILD="$(mktemp -d "$OUTPUT/test.XXXXXX")"
APP="$BUILD/SysPulse Test.app"
EXECUTABLE="$APP/Contents/MacOS/SysPulseTest"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

for arch in arm64 x86_64; do
    swiftc -O -wmo -swift-version 5 -warnings-as-errors -D SYSPULSE_TEST_BUILD \
        -target "$arch-apple-macosx14.0" -module-cache-path "$OUTPUT/modulecache" \
        -framework AppKit -framework SwiftUI -framework IOKit -framework ServiceManagement \
        -o "$BUILD/SysPulseTest-$arch" Sources/SysPulse/*.swift
done
lipo -create -output "$EXECUTABLE" "$BUILD/SysPulseTest-arm64" "$BUILD/SysPulseTest-x86_64"
# Keep the unstripped slices for local diagnostics; distribute only the slim binary.
# Strip local symbols before signing, without removing code or Swift metadata.
/usr/bin/strip -x "$EXECUTABLE"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
PLIST="$APP/Contents/Info.plist"
cp Resources/Info.plist "$PLIST"
STAMP="$(git rev-parse --short HEAD)-performance-test@$(date '+%Y%m%d-%H%M%S')"
/usr/libexec/PlistBuddy \
    -c 'Set :CFBundleIdentifier com.local.syspulse.performance-test' \
    -c 'Set :CFBundleExecutable SysPulseTest' \
    -c 'Set :CFBundleName SysPulse Test' \
    -c 'Set :CFBundleDisplayName SysPulse Test' \
    -c "Add :SysPulseBuildStamp string $STAMP" "$PLIST"
plutil -lint "$PLIST"
codesign --force --sign - "$APP"
codesign --verify --all-architectures --deep --strict "$APP"
printf '%s\n' "$APP"
