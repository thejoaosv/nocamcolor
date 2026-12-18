#!/bin/sh
# Regenerates AppIcon.icns (from icon.svg) and dmg-background.tiff (drawn by dmg-background.swift). menubar.svg ships as is.
set -e
cd "$(dirname "$0")"
mkdir -p ../build && swiftc -O render.swift -o ../build/render
rm -rf AppIcon.iconset && mkdir AppIcon.iconset
for s in 16 32 128 256 512; do
  ../build/render icon.svg AppIcon.iconset/icon_${s}x${s}.png $s
  ../build/render icon.svg AppIcon.iconset/icon_${s}x${s}@2x.png $((s * 2))
done
iconutil -c icns AppIcon.iconset -o AppIcon.icns
rm -rf AppIcon.iconset
# the DMG window's background, at 1x and 2x in one TIFF
swiftc -O dmg-background.swift -o ../build/dmg-background && ../build/dmg-background dmg-background.tiff
echo "wrote design/AppIcon.icns and design/dmg-background.tiff"
