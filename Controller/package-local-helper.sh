#!/bin/zsh
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
# Package only. Normal build.sh stays monitor-only and this script never enrolls a service.
: "${MACFANSCOPE_BUILD_DIR:?choose a new directory on an APFS volume}"
: "${MACFANSCOPE_SIGN_IDENTITY:?choose a local Apple Development signing identity}"
test -d "$MACFANSCOPE_BUILD_DIR"
stage="$(cd -- "$MACFANSCOPE_BUILD_DIR" && pwd -P)"
volume="$(/bin/df -P "$stage" | /usr/bin/awk 'NR == 2 { print $1 }')"
if ! filesystem="$(/usr/sbin/diskutil info -plist "$volume" | /usr/bin/plutil -extract FilesystemType raw -)" ||
   [[ "$filesystem" != apfs ]]; then
    print -u2 -- 'MACFANSCOPE_BUILD_DIR must be on an APFS volume.'
    exit 1
fi
if [[ -e "$stage/Mac Fan Scope.app" ]]; then
    print -u2 -- 'Choose a build directory without an existing Mac Fan Scope.app.'
    exit 1
fi
mkdir -p "$stage"/{tmp,modules}
export TMPDIR="$stage/tmp" MACFANSCOPE_BUILD_DIR="$stage"
/bin/zsh ./build.sh
app="$stage/Mac Fan Scope.app"
daemon="$app/Contents/MacOS/MacFanScopeHelper"
plist="$app/Contents/Library/LaunchDaemons/com.popl.macfanscope.fancontrol.plist"
mkdir -p "$(dirname "$plist")"
cp Controller/com.popl.macfanscope.fancontrol.plist "$plist"
plutil -lint "$plist"
if [ -n "${MACFANSCOPE_REUSE_HELPER:-}" ]; then
  # App-only change: ship the already-approved signed helper byte for byte.
  codesign --verify --strict "$MACFANSCOPE_REUSE_HELPER"
  cp -p "$MACFANSCOPE_REUSE_HELPER" "$daemon"
else
  xcrun clang -Wall -Wextra -Werror -O2 -c Controller/HardwareBridge.c -o "$stage/HardwareBridge.o"
  xcrun swiftc -warnings-as-errors -O -parse-as-library -module-cache-path "$stage/modules" \
    -import-objc-header Controller/HardwareBridge.h Sources/FanControlRPC.swift Sources/FanPolicy.swift Sources/FanSession.swift \
    Controller/FanControlService.swift "$stage/HardwareBridge.o" "$stage/FanRead.o" -framework IOKit -framework Security -o "$daemon"
  codesign --force --sign "$MACFANSCOPE_SIGN_IDENTITY" --identifier com.popl.macfanscope.fancontrol --options runtime "$daemon"
fi
team="$(codesign -dv --verbose=4 "$daemon" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p')"
[[ "$team" =~ '^[A-Z0-9]{10}$' ]]
/usr/libexec/PlistBuddy -c "Add :FanControlTeamIdentifier string $team" "$app/Contents/Info.plist"
codesign --force --sign "$MACFANSCOPE_SIGN_IDENTITY" --options runtime "$app"
codesign --verify --strict "$daemon"
codesign --verify --strict "$app"
printf '\nPackaged for local development only. No hardware or service changes.\n'
