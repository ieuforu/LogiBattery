#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_DEST="/Applications/LogiBattery.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

echo "==> Building LogiBattery (native $(uname -m))..."
xcodebuild \
  -project "$ROOT_DIR/LogiBattery.xcodeproj" \
  -target LogiBattery \
  -configuration Release \
  ONLY_ACTIVE_ARCH=YES \
  CONFIGURATION_BUILD_DIR="$BUILD_DIR" \
  build

echo "==> Installing to $APP_DEST..."
killall LogiBattery 2>/dev/null || true
rm -rf "$APP_DEST"
cp -R "$BUILD_DIR/LogiBattery.app" "$APP_DEST"

echo "==> Registering app & WidgetKit extension..."
"$LSREGISTER" -u "$BUILD_DIR/LogiBattery.app" 2>/dev/null || true
"$LSREGISTER" -f -R -trusted "$APP_DEST"
pluginkit -a "$APP_DEST/Contents/PlugIns/LogiBatteryWidget.appex"

echo "==> Launching LogiBattery..."
open "$APP_DEST"

echo "Done! Add the widget via Notification Center -> Edit Widgets -> search 'LogiBattery'."
