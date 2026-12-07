#!/bin/zsh
set -eu
cd -- "$(dirname -- "$0")"
root="$(pwd -P)"
output="$root/.build"
if [ -n "${MACFANSCOPE_BUILD_DIR:-}" ]; then
    test -d "$MACFANSCOPE_BUILD_DIR"
    output="$(cd -- "$MACFANSCOPE_BUILD_DIR" && pwd -P)"
fi
mkdir -p "$output"/{tmp,modules}
export TMPDIR="$output/tmp"
TMPPREFIX="$TMPDIR/zsh"
export CLANG_MODULE_CACHE_PATH="$output/modules"
bundle="$output/Mac Fan Scope.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp Assets/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
xcrun clang -O2 -Wall -Wextra -Werror -c Sources/FanRead.c -o "$output/FanRead.o"
xcrun swiftc -O -parse-as-library -module-cache-path "$output/modules" \
    -import-objc-header Sources/FanRead.h -framework IOKit \
    Sources/MacFanScope.swift Sources/FanControlClient.swift Sources/FanControlRPC.swift Sources/FanPolicy.swift Sources/FanPresets.swift "$output/FanRead.o" -o "$bundle/Contents/MacOS/MacFanScope"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MacFanScope</string>
<key>CFBundleIdentifier</key><string>com.popl.macfanscope</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>Mac Fan Scope</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
printf '\nBuilt %s\n' "$bundle"
