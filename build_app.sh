#!/bin/bash
# Собирает "nanoDLA.app" в dist/.
#   ./build_app.sh            — только собрать
#   ./build_app.sh --install  — собрать и скопировать в /Applications
# Переменные окружения (всё необязательно, нужно CI — .github/workflows/release.yml):
#   VERSION, BUILD   — CFBundleShortVersionString и CFBundleVersion (по умолчанию 1.0 и 1)
#   SWIFT_FLAGS      — доп. флаги swift build, напр. "--arch arm64 --arch x86_64"
#   SIGN_IDENTITY    — сертификат Developer ID Application; тогда подпись с hardened runtime
#                      (нужно для нотаризации). Без него — ad-hoc.
set -e
cd "$(dirname "$0")"
APP="nanoDLA"
OUT="dist/$APP.app/Contents"

swift build -c release $SWIFT_FLAGS
BIN="$(swift build -c release $SWIFT_FLAGS --show-bin-path)"
rm -rf "dist/$APP.app" && mkdir -p "$OUT/MacOS" "$OUT/Resources"
cp "$BIN/NanoDLA" "$OUT/MacOS/$APP"
cp Resources/fx2lafw-saleae-logic.fw "$OUT/Resources/"   # прошивка sigrok fx2lafw (GPLv2+)
cp -R Resources/*.lproj "$OUT/Resources/"                # локализации: язык выбирает macOS

ICONSET=.build/icon.iconset
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s assets/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) assets/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$OUT/Resources/icon.icns"

cat > "$OUT/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundleIdentifier</key><string>ge.nanodla.app</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION:-1.0}</string>
  <key>CFBundleVersion</key><string>${BUILD:-1}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHumanReadableCopyright</key><string>GPL-3.0-or-later</string>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
if [ -n "$SIGN_IDENTITY" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "dist/$APP.app"
else
  codesign --force --sign - "dist/$APP.app" 2>/dev/null
fi

echo "✓ Готово: dist/$APP.app"
if [ "$1" = "--install" ]; then
  rm -rf "/Applications/$APP.app"
  cp -R "dist/$APP.app" /Applications/
  echo "✓ Установлено в /Applications"
fi
