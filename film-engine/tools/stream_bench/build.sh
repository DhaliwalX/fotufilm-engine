#!/bin/bash
# Builds stream_bench against an existing CMake build of film-engine.
#   build.sh mac    <cmake-build-dir> <out-dir>
#   build.sh device <cmake-build-dir> <out-dir>   # signed app; needs the three variables below
# FOTUFILM_BENCH_BUNDLE_ID, FOTUFILM_BENCH_PROFILE (.mobileprovision), FOTUFILM_BENCH_IDENTITY
set -euo pipefail
KIND="$1"; BUILD="$2"; OUT="$3"
HERE="$(cd "$(dirname "$0")" && pwd)"
LIBS=("$BUILD"/libFilmCAPI.a "$BUILD"/libFilmSession.a "$BUILD"/libFilmGraph.a "$BUILD"/libFilmCompute.a "$BUILD"/libFilmAssets.a)
FLAGS=(-std=c++20 -O2 -fobjc-arc -I "$HERE/../../include" "$HERE/stream_bench.mm" "${LIBS[@]}" -framework Metal -framework Foundation)
if [[ "$KIND" == mac ]]; then
  mkdir -p "$OUT/shaders"
  xcrun clang++ "${FLAGS[@]}" -o "$OUT/stream_bench"
  rm -rf "$OUT/shaders/metal" && mkdir -p "$OUT/shaders/metal"
  cp "$BUILD"/shaders/metal/*.metallib "$OUT/shaders/metal/"
  cp "$BUILD/assets/full_catalog.ffpack" "$OUT/"
  exit 0
fi
APP="$OUT/VogelStreamBench.app"
rm -rf "$APP" && mkdir -p "$APP/shaders/metal"
xcrun --sdk iphoneos clang++ -target arm64-apple-ios18.0 "${FLAGS[@]}" -framework UIKit -o "$APP/VogelStreamBench"
cp "$BUILD"/shaders/metal/*.metallib "$APP/shaders/metal/"
cp "$BUILD/assets/full_catalog.ffpack" "$APP/"
[[ -n "${FOTUFILM_BENCH_OVERLAYS:-}" ]] && cp -R "$FOTUFILM_BENCH_OVERLAYS"/. "$APP/"   # folders for --shader-overlay
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$FOTUFILM_BENCH_BUNDLE_ID</string>
<key>CFBundleExecutable</key><string>VogelStreamBench</string>
<key>CFBundleName</key><string>Vogel Bench</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>18.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>LSRequiresIPhoneOS</key><true/>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
</dict></plist>
PLIST
cp "$FOTUFILM_BENCH_PROFILE" "$APP/embedded.mobileprovision"
ENT="$(mktemp -d)/entitlements.plist"
security cms -D -i "$FOTUFILM_BENCH_PROFILE" > "$ENT.full"
TEAM="$(plutil -extract TeamIdentifier.0 raw "$ENT.full")"
cat > "$ENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>application-identifier</key><string>$TEAM.$FOTUFILM_BENCH_BUNDLE_ID</string>
<key>com.apple.developer.team-identifier</key><string>$TEAM</string>
<key>get-task-allow</key><true/>
</dict></plist>
PLIST
codesign --force --sign "$FOTUFILM_BENCH_IDENTITY" --entitlements "$ENT" "$APP"
echo "$APP"
