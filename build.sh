#!/bin/zsh
# Baut MacNotch.app (Release, ad-hoc signiert) nach ./build
# Nutzt swiftc direkt, da SwiftPM in manchen Command-Line-Tools-Versionen defekt ist.
set -e
cd "$(dirname "$0")"
APP=build/MacNotch.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk 2>/dev/null || xcrun --show-sdk-path)
swiftc -O -sdk "$SDK" -module-name MacNotch \
  -target arm64-apple-macos14.0 \
  -framework IOKit -framework CoreAudio -framework AudioToolbox \
  -framework EventKit -framework CoreLocation -framework ServiceManagement \
  Sources/MacNotch/*.swift -o "$APP/Contents/MacOS/MacNotch"
cp Info.plist "$APP/Contents/Info.plist"
cp icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R scripts "$APP/Contents/Resources/scripts"
# Stable self-signed identity keeps Keychain/TCC permissions across rebuilds; ad-hoc as fallback.
IDENTITY=$(security find-identity -p codesigning 2>/dev/null | grep -o '[0-9A-F]\{40\} "MacNotch Dev"' | head -1 | cut -d' ' -f1)
if [ -n "$IDENTITY" ]; then
  codesign --force --deep -s "$IDENTITY" "$APP"
else
  codesign --force --deep -s - "$APP"
fi
echo "✅ Fertig: $APP"
