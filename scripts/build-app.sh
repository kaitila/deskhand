#!/bin/bash
# Builds dist/Deskhand.app.
# macOS ties permissions to the signature. Without a certificate every rebuild looks like a new app and needs
# its permissions again. To avoid that, make a code signing certificate once in Keychain Access
# (Certificate Assistant > Create a Certificate, type Code Signing) and run: DESKHAND_SIGN="its name" scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product DeskhandApp
bin=$(swift build -c release --show-bin-path); app=dist/Deskhand.app
rm -rf "$app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/DeskhandApp" "$app/Contents/MacOS/Deskhand"
cp Sources/DeskhandCore/Resources/checker.py "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.deskhand.app</string>
<key>CFBundleName</key><string>Deskhand</string>
<key>CFBundleExecutable</key><string>Deskhand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Deskhand listens only while its bar is open. Speech is turned into text on this Mac.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Deskhand turns what you say into text on this Mac.</string>
</dict></plist>
P
codesign --force --sign "${DESKHAND_SIGN:--}" "$app"
codesign --verify --strict "$app" && echo "Built $app"
