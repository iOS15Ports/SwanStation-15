#!/bin/sh
# Build SwanStation-15.ipa: libretro core (static, Metal) + iOS frontend.
# Deployment target iOS 15.2 (keep in sync with Makefile.libretro and ios/Info.plist).
set -eu
cd "$(dirname "$0")/.."
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
make -f Makefile.libretro platform=ios -j"$(sysctl -n hw.ncpu)"
APP=build/Payload/SwanStation-15.app
rm -rf build/Payload
mkdir -p "$APP"
clang++ -target arm64-apple-ios15.2 -isysroot "$SDK" -O2 -fobjc-arc -Werror=unguarded-availability \
  -Idep/libretro-common/include \
  ios/main.mm swanstation_libretro_ios.a \
  -framework UIKit -framework Foundation -framework Metal -framework QuartzCore \
  -framework AudioToolbox -framework GameController -framework UniformTypeIdentifiers \
  -framework CoreFoundation -lobjc -lz -lm \
  -o "$APP/SwanStation-15"
cp ios/Info.plist "$APP/Info.plist"
printf 'APPL????' > "$APP/PkgInfo"
codesign --force --sign - --timestamp=none "$APP"
cd build && zip -qry SwanStation-15.ipa Payload
ls -l SwanStation-15.ipa
