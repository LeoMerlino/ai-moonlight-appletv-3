#!/bin/sh
# Basic host-side installer for the Moonlight Apple TV 3 release.
# Usage: ./install.sh [root@APPLE_TV_IP|ssh-alias]
set -eu

REPO="LeoMerlino/ai-moonlight-appletv-3"
ASSET="moonlight-appletv3.tar.gz"
TV_SSH_TARGET=${1:-${TV_SSH_TARGET:-tv}}
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/moonlight-appletv3.XXXXXX")
REMOTE_STAGE="/var/mobile/Media/moonlight-install"

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT HUP INT TERM

need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "Required command not found: $1" >&2
        exit 1
    }
}

need ssh
need scp
need tar

PKG_DIR=$SCRIPT_DIR
if [ ! -d "$PKG_DIR/MoonlightTest.frappliance" ] || \
   [ ! -f "$PKG_DIR/atvblefix.dylib" ] || \
   [ ! -f "$PKG_DIR/atvblefix.plist" ]; then
    need curl
    ARCHIVE="$WORK_DIR/$ASSET"
    URL="https://github.com/$REPO/releases/latest/download/$ASSET"
    echo "Downloading $ASSET from the latest GitHub release..."
    curl -fL --retry 2 -o "$ARCHIVE" "$URL"
    mkdir "$WORK_DIR/package"
    tar -xzf "$ARCHIVE" -C "$WORK_DIR/package"
    PKG_DIR="$WORK_DIR/package"
fi

if [ ! -x "$PKG_DIR/MoonlightTest.frappliance/MoonlightTest" ]; then
    echo "Release package is missing its executable MoonlightTest bundle." >&2
    exit 1
fi

printf 'Checking SSH access to %s...\n' "$TV_SSH_TARGET"
ssh "$TV_SSH_TARGET" 'set -eu
[ "$(id -u)" = 0 ] || { echo "SSH login must be root." >&2; exit 1; }
[ -d /Applications/AppleTV.app/Appliances ] || { echo "AppleTV appliance directory not found; this is not the expected jailbroken Apple TV." >&2; exit 1; }
[ -d /Library/MobileSubstrate/DynamicLibraries ] || { echo "MobileSubstrate is required for BLE discovery." >&2; exit 1; }
[ -d /var/mobile/Media ] || { echo "/var/mobile/Media is missing." >&2; exit 1; }'

ssh "$TV_SSH_TARGET" "rm -rf '$REMOTE_STAGE' /Applications/MoonlightTest.frappliance.new && mkdir -p '$REMOTE_STAGE' /Applications/MoonlightTest.frappliance.new"
scp -q "$PKG_DIR/atvblefix.dylib" "$TV_SSH_TARGET:$REMOTE_STAGE/atvblefix.dylib"
scp -q "$PKG_DIR/atvblefix.plist" "$TV_SSH_TARGET:$REMOTE_STAGE/atvblefix.plist"

# Stream the appliance bundle to a fresh directory, then switch it into place.
tar -C "$PKG_DIR/MoonlightTest.frappliance" -cf - . |
    ssh "$TV_SSH_TARGET" 'tar -xf - -C /Applications/MoonlightTest.frappliance.new'

ssh "$TV_SSH_TARGET" 'set -eu
chmod 755 /Applications/MoonlightTest.frappliance.new/MoonlightTest
rm -rf /Applications/MoonlightTest.frappliance
mv /Applications/MoonlightTest.frappliance.new /Applications/MoonlightTest.frappliance
ln -sfn /Applications/MoonlightTest.frappliance /Applications/AppleTV.app/Appliances/MoonlightTest.frappliance
cp /var/mobile/Media/moonlight-install/atvblefix.dylib /Library/MobileSubstrate/DynamicLibraries/atvblefix.dylib.new
cp /var/mobile/Media/moonlight-install/atvblefix.plist /Library/MobileSubstrate/DynamicLibraries/atvblefix.plist.new
chmod 755 /Library/MobileSubstrate/DynamicLibraries/atvblefix.dylib.new
mv -f /Library/MobileSubstrate/DynamicLibraries/atvblefix.dylib.new /Library/MobileSubstrate/DynamicLibraries/atvblefix.dylib
mv -f /Library/MobileSubstrate/DynamicLibraries/atvblefix.plist.new /Library/MobileSubstrate/DynamicLibraries/atvblefix.plist
rm -rf /var/mobile/Media/moonlight-install'

echo "Installed MoonlightTest.frappliance and the BLE discovery fix on $TV_SSH_TARGET."
echo "Reboot the Apple TV once so BTServer loads the BLE fix, then launch Moonlight from the Apple TV menu."
