#!/bin/zsh
set -euo pipefail

fail() {
    print -u2 -r -- "$*"
    exit 1
}

usage='Usage: /bin/zsh setup.sh [--fan-control]'
(( $# <= 1 )) || fail "$usage"
case "${1:-}" in
    '') fan_control=false ;;
    --fan-control) fan_control=true ;;
    -h|--help) print -r -- "$usage"; exit 0 ;;
    *) fail "$usage" ;;
esac

cd -- "$(dirname -- "$0")"
[[ "$(uname -s)" == Darwin ]] || fail 'Run setup on your Mac.'
if ! xcrun --find swiftc >/dev/null 2>&1 || ! xcrun --find clang >/dev/null 2>&1; then
    fail 'Install Apple’s Command Line Tools with xcode-select --install, then rerun setup.'
fi

install_dir="$HOME/Applications"
if $fan_control; then
    [[ "$(/usr/sbin/sysctl -n hw.model)" == Mac16,10 ]] ||
        fail 'Fan control currently supports the M4 Mac mini (Mac16,10). Run setup without --fan-control for monitoring.'
    install_dir=/Applications
fi

app_name='Mac Fan Scope.app'
destination="$install_dir/$app_name"
if [[ -e "$destination" || -L "$destination" ]]; then
    fail "An app already exists at $destination. Quit it and move it aside before rerunning setup."
fi

identity="${MACFANSCOPE_SIGN_IDENTITY:-}"
if $fan_control && [[ -z "$identity" ]]; then
    identities="$(/usr/bin/security find-identity -v -p codesigning |
        /usr/bin/awk '/^[[:space:]]*[0-9]+\).*"Apple Development: / { print $2 }')"
    case "$identities" in
        '') fail 'No valid Apple Development signing identity was found. See Fan control in the Quick Start for Xcode signing setup.' ;;
        *$'\n'*) fail 'More than one Apple Development identity was found. Set MACFANSCOPE_SIGN_IDENTITY to the hash of the identity to use.' ;;
        *) identity="$identities" ;;
    esac
fi

mkdir -p -- "$install_dir"
[[ -w "$install_dir" ]] || fail "You need write access to $install_dir."
stage="$(mktemp -d "${TMPDIR:-/private/tmp}/mac-fan-scope.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
if $fan_control; then
    MACFANSCOPE_BUILD_DIR="$stage" MACFANSCOPE_SIGN_IDENTITY="$identity" MACFANSCOPE_REUSE_HELPER='' \
        /bin/zsh ./Controller/package-local-helper.sh
else
    MACFANSCOPE_BUILD_DIR="$stage" /bin/zsh ./build.sh
fi

app="$stage/$app_name"
mv -n -- "$app" "$install_dir/"
[[ ! -e "$app" && -d "$destination" ]] || fail "Could not install at $destination. Check for an existing app there."
print -r -- "Installed $destination"
if $fan_control; then
    print -r -- 'In Mac Fan Scope, open Controls → Enable Fan Controller. Approve it in System Settings if prompted, then click Reconnect.'
fi
open "$destination"
