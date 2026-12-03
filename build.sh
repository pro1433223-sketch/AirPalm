#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"
airpalm_build_mode="${AIRPALM_OPTIMIZATION:--O}"
airpalm_signing_identity="${AIRPALM_SIGNING_IDENTITY:--}"
# Compile first, so a failed build leaves the last good app as it was.
compiled="$(mktemp -d)"
trap 'rm -rf "$compiled"' EXIT
clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework CoreBluetooth -framework IOBluetooth -framework IOKit Sources/ClosedCaseMotion/CaseSustainedRenewal.m -o "$compiled/ClosedCaseMotion.bin"
xcrun swiftc -module-cache-path "$compiled/module-cache" -swift-version 5 -O Sources/ClosedCaseRestore/ClosedCaseRestore.swift -o "$compiled/ClosedCaseRestore.bin" -framework Foundation -framework CoreBluetooth -framework IOBluetooth
xcrun swiftc -module-cache-path "$compiled/module-cache" -swift-version 5 "$airpalm_build_mode" Sources/AirPointer/**/*.swift -o "$compiled/AirPalm" -framework AppKit -framework JavaScriptCore -framework QuartzCore -framework ApplicationServices -framework Carbon -framework AVFoundation -framework CoreAudio -framework CoreBluetooth
app="$compiled/AirPalm.app"
mkdir -p "$app"/Contents/MacOS "$app"/Contents/Resources
cp Assets/AppIcon.icns "$app"/Contents/Resources/AppIcon.icns
# Optional licensed local illustrations; the app has built-in schematic artwork.
if [[ -f Assets/CaseFront.png ]]; then cp Assets/CaseFront.png "$app/Contents/Resources/"; fi
for frame in Assets/CaseLid/lid-*.png(N); do cp "$frame" "$app/Contents/Resources/Case${frame:t:r:s/lid/Lid/}.png"; done
if [[ -f Assets/AirPodsCase/CaseFront.png ]]; then cp Assets/AirPodsCase/CaseFront.png "$app/Contents/Resources/CaseAirPods-Front.png"; fi
for frame in Assets/AirPodsCase/Lid/lid-*.png(N); do cp "$frame" "$app/Contents/Resources/CaseAirPods-${frame:t:r:s/lid/Lid/}.png"; done
cp Assets/TapClick/click.wav "$app"/Contents/Resources/TapClick.wav
cp Assets/NotchShimmer.wav "$app"/Contents/Resources/NotchShimmer.wav
cp Assets/TapClick/LICENSE-cuelume.txt "$app"/Contents/Resources/LICENSE-cuelume.txt
cp Sources/AirPointer/Session/Orientation.js "$app"/Contents/Resources/ClosedCaseOrientation.js
mv -f "$compiled/ClosedCaseMotion.bin" "$compiled/ClosedCaseRestore.bin" "$app"/Contents/Resources/
# The app finds the paired AirPods itself; no address is built in.
cat > "$app"/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AirPalm</string>
<key>CFBundleIdentifier</key><string>local.airpalm</string>
<key>CFBundleName</key><string>AirPalm</string>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.2.3</string>
<key>CFBundleVersion</key><string>17</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSBluetoothAlwaysUsageDescription</key><string>AirPalm 使用蓝牙连接已配对的 AirPods，接收合盖后的运动数据来控制光标。</string>
</dict></plist>
PLIST
mv -f "$compiled/AirPalm" "$app"/Contents/MacOS/AirPalm
codesign --force --sign "$airpalm_signing_identity" --timestamp=none --identifier local.airpalm.closed-case-motion "$app"/Contents/Resources/ClosedCaseMotion.bin
codesign --force --sign "$airpalm_signing_identity" --timestamp=none --identifier local.airpalm.closed-case-restore "$app"/Contents/Resources/ClosedCaseRestore.bin
codesign --force --sign "$airpalm_signing_identity" --timestamp=none "$app"
"$app"/Contents/MacOS/AirPalm --self-test
"$app"/Contents/MacOS/AirPalm --check-closed-case-native
"$app"/Contents/MacOS/AirPalm --check-closed-case-tap Tests/TapFixtures.csv
if "$app"/Contents/Resources/ClosedCaseMotion.bin --self-test > "$compiled/helper-check.log" 2>&1; then
    tail -n 1 "$compiled/helper-check.log"
else
    tail -n 40 "$compiled/helper-check.log"
    exit 1
fi
codesign --verify --deep --strict "$app"
destination="${AIRPALM_OUTPUT:-$PWD/../outputs/AirPalm.app}"
mkdir -p "${destination:h}"
ditto "$app" "$destination"
codesign --verify --deep --strict "$destination"
# Launchpad uses the app directory's modification time to refresh its cached icon.
touch "$destination"
print -r -- "Built $destination"
