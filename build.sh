#!/bin/bash
# Builds Keep Awake. With --install, also copies it to ~/Applications and opens it.
set -euo pipefail
cd "$(dirname "$0")"

app="build/Keep Awake.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx13.0" main.swift \
    -o "$app/Contents/MacOS/KeepAwake"
codesign --force --sign - "$app"
echo "Built $app"

if [ "${1:-}" = "--install" ]; then
    installed="$HOME/Applications/Keep Awake.app"
    pkill -x KeepAwake && sleep 1 || true
    mkdir -p "$HOME/Applications"
    rm -rf "$installed"
    cp -R "$app" "$installed"
    open "$installed"
    echo "Installed $installed"
fi
