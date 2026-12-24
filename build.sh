#!/bin/bash
# Сборка Doc-S.app из SPM-пакета и упаковка в бандл.
#
#   ./build.sh              release
#   ./build.sh debug        debug
#   ./build.sh release install   собрать и поставить в /Applications
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

CONFIG="${1:-release}"
DO_INSTALL="${2:-}"
APP="Build/Doc-S.app"
BIN=".build/$CONFIG/DocS"
VERSION="1.10.2"

echo "== сборка ($CONFIG) =="
swift build -c "$CONFIG"

if [[ ! -f "$BIN" ]]; then
    echo "бинарник не найден: $BIN" >&2
    exit 1
fi

echo "== иконка =="
# Есть ico.png в корне — собираем icns из него; иначе рисуем заглушку.
if [[ -f ico.png ]]; then
    SET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$SET"
    for s in 16 32 128 256 512; do
        sips -z "$s" "$s" ico.png --out "$SET/icon_${s}x${s}.png" >/dev/null
        d=$((s * 2))
        sips -z "$d" "$d" ico.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$SET" -o Resources/AppIcon.icns
    rm -rf "$(dirname "$SET")"
elif [[ ! -f Resources/AppIcon.icns ]]; then
    swift Tools/make_icon.swift Resources
fi

echo "== упаковка =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Doc-S"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Doc-S</string>
    <key>CFBundleDisplayName</key>
    <string>Doc-S</string>
    <key>CFBundleIdentifier</key>
    <string>com.mb.docs</string>
    <key>CFBundleExecutable</key>
    <string>Doc-S</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Doc-S $VERSION</string>
</dict>
</plist>
PLIST

echo "== подпись =="
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | head -1 | sed -E 's/.*"(.*)"/\1/')
if [ -n "$IDENTITY" ]; then
    echo "подписываю как: $IDENTITY"
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
    echo "нет сертификата, ad-hoc"
    codesign --force --sign - "$APP"
fi

echo "готово: $APP"

if [[ "$CONFIG" == "release" ]]; then
    echo "== релизные архивы =="
    ZIP="Build/Doc-S-$VERSION.zip"
    DMG="Build/Doc-S-$VERSION.dmg"
    rm -f "$ZIP" "$DMG"
    # ZIP — для скриптов и старых инструкций.
    ditto -c -k --keepParent "$APP" "$ZIP"
    # DMG — привычный образ: Doc-S.app и ярлык Applications рядом.
    STAGE="$(mktemp -d)"
    cp -R "$APP" "$STAGE/Doc-S.app"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -quiet -volname "Doc-S" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
    rm -rf "$STAGE"
    echo "собрано: $ZIP"
    echo "собрано: $DMG"
fi

if [[ "$DO_INSTALL" == "install" ]]; then
    echo "== установка =="
    TARGET="/Applications/Doc-S.app"
    # Панель уже может работать — гасим её штатно, чтобы DockSuppressor
    # успел вернуть системный док до подмены бандла.
    if pgrep -f "Doc-S.app/Contents/MacOS/Doc-S" >/dev/null; then
        osascript -e 'tell application "Doc-S" to quit' 2>/dev/null || true
        sleep 1
    fi
    rm -rf "$TARGET"
    cp -R "$APP" "$TARGET"
    codesign --verify --deep --strict "$TARGET"
    echo "поставлено: $TARGET"
fi
