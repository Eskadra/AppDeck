#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version=0.2.7
out="$PWD/build"
app="$out/stage-$version/AppDeck.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out/icon/DockGrid.iconset"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
export CLANG_MODULE_CACHE_PATH="$out/cache"
swiftc -sdk "$sdk" Sources/AppCatalog.swift Sources/AppFolders.swift Tests/main.swift -o "$out/tests"
"$out/tests"
for arch in arm64 x86_64; do
  swiftc -swift-version 5 -O -sdk "$sdk" -target "$arch-apple-macosx13.0" Sources/AppCatalog.swift Sources/AppFolders.swift Sources/DockGrid.swift -o "$out/DockGrid-$arch"
done
lipo -create "$out/DockGrid-arm64" "$out/DockGrid-x86_64" -output "$app/Contents/MacOS/DockGrid"
cp Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swift -sdk "$sdk" Scripts/Icon.swift "$out/icon/base.png"
for px in 16 32 128 256 512; do
  sips -z "$px" "$px" "$out/icon/base.png" --out "$out/icon/DockGrid.iconset/icon_${px}x${px}.png" >/dev/null
  sips -z "$((px*2))" "$((px*2))" "$out/icon/base.png" --out "$out/icon/DockGrid.iconset/icon_${px}x${px}@2x.png" >/dev/null
done
iconutil -c icns "$out/icon/DockGrid.iconset" -o "$app/Contents/Resources/DockGrid.icns"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
"$app/Contents/MacOS/DockGrid" --self-check
ditto -c -k --keepParent "$app" "$out/AppDeck-$version-macOS.zip"
unzip -tq "$out/AppDeck-$version-macOS.zip"
lipo -archs "$app/Contents/MacOS/DockGrid"
