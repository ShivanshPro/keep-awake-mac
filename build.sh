#!/bin/bash
# Builds Keep Awake for Apple silicon and Intel Macs.
#   --install  also copies it to ~/Applications and opens it
#   --dmg      also makes build/Keep-Awake.dmg
set -euo pipefail
cd "$(dirname "$0")"

app="build/Keep Awake.app"
rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macosx13.0" main.swift -o "build/KeepAwake-$arch" &
    pids="${pids:-} $!"
done
for pid in $pids; do wait "$pid"; done
lipo -create build/KeepAwake-* -output "$app/Contents/MacOS/KeepAwake"
rm build/KeepAwake-*
codesign --force --sign - "$app"
echo "Built $app"

case "${1:-}" in
--install)
    installed="$HOME/Applications/Keep Awake.app"
    pkill -x KeepAwake && sleep 1 || true
    mkdir -p "$HOME/Applications"
    rm -rf "$installed"
    cp -R "$app" "$installed"
    open "$installed"
    echo "Installed $installed"
    ;;
--dmg)
    mkdir build/dmg
    cp -R "$app" build/dmg/
    ln -s /Applications build/dmg/Applications
    hdiutil create -quiet -volname "Keep Awake" -srcfolder build/dmg -format UDZO build/Keep-Awake.dmg
    rm -rf build/dmg
    echo "Built build/Keep-Awake.dmg"
    ;;
esac
