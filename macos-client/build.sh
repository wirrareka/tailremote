#!/bin/bash
# Builds "TailRemote Viewer.app" into .build/. Pass --install to copy it to ~/Applications,
# or --dmg to also create .build/TailRemote-Viewer-<version>-<arch>.dmg.
set -euo pipefail
cd "$(dirname "$0")"

configuration=${CONFIGURATION:-release}
swift build -c "$configuration" --product TailRemoteViewer
products=$(swift build -c "$configuration" --show-bin-path)
app="$PWD/.build/TailRemote Viewer.app"

rm -rf "$app"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks}
cp Packaging/Info.plist "$app/Contents/"
cp ../macos/Packaging/TailRemote.icns "$app/Contents/Resources/"
cp "$products/TailRemoteViewer" "$app/Contents/MacOS/"
cp -R "$products/WebRTC.framework" "$app/Contents/Frameworks/"
rm -rf "$app/Contents/Frameworks/WebRTC.framework/"{Headers,Modules,Versions/A/Headers,Versions/A/Modules}
arch=$(uname -m)
webrtc="$app/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"
lipo "$webrtc" -thin "$arch" -output "$webrtc.thin" && mv "$webrtc.thin" "$webrtc"
install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/TailRemoteViewer" 2>/dev/null || true

# A stable identity keeps the Accessibility permission valid across rebuilds; ad-hoc does not.
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:|Apple Development:/ {print $2; exit}')}
identity=${identity:--}
codesign --force --timestamp=none --sign "$identity" "$app/Contents/Frameworks/WebRTC.framework"
codesign --force --timestamp=none --sign "$identity" "$app"
codesign --verify --deep --strict "$app"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    rsync -a --delete "$app/" "$HOME/Applications/TailRemote Viewer.app/"
    app="$HOME/Applications/TailRemote Viewer.app"
elif [[ "${1:-}" == "--dmg" ]]; then
    version=$(plutil -extract CFBundleShortVersionString raw Packaging/Info.plist)
    dmg="$PWD/.build/TailRemote-Viewer-$version-$arch.dmg"
    staging=$(mktemp -d)
    trap 'rm -rf "$staging"' EXIT
    ditto "$app" "$staging/TailRemote Viewer.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -quiet -ov -volname "TailRemote Viewer" -srcfolder "$staging" -fs HFS+ -format UDZO "$dmg"
    codesign --force --timestamp=none --sign "$identity" "$dmg"
    app="$dmg"
fi
printf '%s\n' "$app"
