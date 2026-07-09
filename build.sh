#!/usr/bin/env bash
# Builds Docket.app from scratch: icon + bundle + binary. No dependencies beyond Xcode CLT.
set -euo pipefail
cd "$(dirname "$0")"

APP="Docket.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

# --- icon ---
swift makeicon.swift icon_master.png
rm -rf Docket.iconset && mkdir Docket.iconset
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" icon_master.png --out "Docket.iconset/icon_${sz}x${sz}.png" >/dev/null
  d=$((sz * 2))
  sips -z "$d" "$d" icon_master.png --out "Docket.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns Docket.iconset -o "$APP/Contents/Resources/Docket.icns"
rm -rf Docket.iconset icon_master.png

# --- binary ---
# List sources explicitly: makeicon.swift is a build-time script (top-level code),
# not part of the app — a *.swift glob would pull it in and break the compile.
swiftc -O -parse-as-library main.swift Model.swift Intervals.swift Store.swift Settings.swift Notifications.swift Export.swift -o "$APP/Contents/MacOS/Docket"

# Ad-hoc sign: UNUserNotificationCenter crashes ("bundleProxyForCurrentProcess is nil")
# in unsigned apps. "-" needs no Apple account.
codesign --force --deep --sign - "$APP"

echo "✅ Built & signed (ad-hoc): $APP"
echo "   Install:  cp -R $APP /Applications/"
