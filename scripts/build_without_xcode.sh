#!/bin/bash
# Builds "Pluck Aux.app" for this Mac with only Apple's Command Line Tools (no Xcode).
set -uo pipefail
cd "$(dirname "$0")/.."

if ! xcode-select -p >/dev/null 2>&1; then
    echo "Faltan las herramientas de Apple. Ejecuta: xcode-select --install"
    exit 1
fi

OUT="build/Pluck Aux.app"
SRC="build/clt-src"
LOG="build/errores.txt"
rm -rf "$OUT" "$SRC"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources" "$OUT/Contents/Frameworks" "$SRC"

echo "1/4 Preparando..."
./scripts/fetch_sparkle.sh || exit 1
python3 scripts/generate_icons.py >/dev/null || exit 1
cp Pluck/*.swift scripts/ViewStateShim.swift "$SRC/"
sed -i '' 's/@State /@ViewState /g' "$SRC"/[!V]*.swift

echo "2/4 Compilando (tarda unos minutos)..."
if ! xcrun swiftc -O -wmo -parse-as-library -swift-version 5 -module-name Pluck \
    -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
    -target "$(uname -m)-apple-macosx12.0" \
    -F vendor/Sparkle -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -import-objc-header Pluck/PluckAtomics.h \
    "$SRC"/*.swift -o "$OUT/Contents/MacOS/Pluck" >"$LOG" 2>&1; then
    { sw_vers; xcrun swiftc --version 2>/dev/null; grep "error" "$LOG" | sort -u | head -60; } | tee build/para-copiar.txt
    pbcopy < build/para-copiar.txt
    echo
    echo "No compiló. Los errores ya están copiados: pégalos en el chat."
    exit 1
fi

echo "3/4 Armando la app..."
PLIST="$OUT/Contents/Info.plist"
cp Pluck/Info.plist "$PLIST"
set_key() {
    /usr/libexec/PlistBuddy -c "Delete :$1" "$PLIST" >/dev/null 2>&1
    /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$PLIST"
}
set_key CFBundleExecutable string Pluck
set_key CFBundleIconFile string AppIcon
set_key NSHighResolutionCapable bool true
ditto vendor/Sparkle/Sparkle.framework "$OUT/Contents/Frameworks/Sparkle.framework"
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
cp Pluck/Assets.xcassets/AppIcon.appiconset/*.png "$ICONSET/"
iconutil -c icns "$ICONSET" -o "$OUT/Contents/Resources/AppIcon.icns" || echo "Aviso: la app quedó sin ícono."

echo "4/4 Firmando..."
./scripts/codesign_app.sh "$OUT" - || exit 1

echo "Listo: $(pwd)/$OUT"
open "$OUT"
