#!/bin/bash
# Builds dist/Deskhand.app, or Deskhand.app in the folder given.
# macOS ties permissions to the signature. Without a key every rebuild looks like a new app and needs its permissions
# again. Run scripts/signing-key.sh once to avoid that, or set DESKHAND_SIGN to the name of your own certificate.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product DeskhandApp
bin=$(swift build -c release --show-bin-path); app="${1:-dist}/Deskhand.app"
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
<key>NSMicrophoneUsageDescription</key><string>Deskhand listens while its blob is on. Speech is turned into text on this Mac.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Deskhand turns what you say into text on this Mac.</string>
</dict></plist>
P
keys="${DESKHAND_KEYS:-$HOME/Library/Application Support/Deskhand/signing}"
if [ -z "${DESKHAND_SIGN:-}" ] && [ -e "$keys/key.keychain-db" ]; then
  security unlock-keychain -p "$(cat "$keys/pass")" "$keys/key.keychain-db"
  codesign --force --keychain "$keys/key.keychain-db" --sign "$(cat "$keys/id")" "$app"
  security lock-keychain "$keys/key.keychain-db"
else
  codesign --force --sign "${DESKHAND_SIGN:--}" "$app"
fi
codesign --verify --strict "$app" && echo "Built $app"
