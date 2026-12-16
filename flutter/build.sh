#!/bin/bash
# Builds Fotufilm, the desktop app: the engine library, the Resolve, Final Cut and Lightroom
# Classic plug-ins it installs, and the Flutter editor around them.
#   flutter/build.sh               build build/flutter-host/Fotufilm.app (Release)
#   flutter/build.sh --debug       build a Debug bundle (enables debug-only dev panels)
#   flutter/build.sh --no-plugins  leave the plug-ins out (the Plugins menu then says none are bundled)
# FLUTTER names the flutter tool (default: the one on PATH). FOTUFILM_APP_OUT names the folder
# the app is built into (default: build/flutter-host), so a build need not replace an app that
# is running. An official build
# (FOTUFILM_SOURCE_BUILD=0) takes the Mac app's identity and release feed, so it replaces the
# installed app in place; a source build is an app of its own, with no feed.
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."
flutter_tool="${FLUTTER:-flutter}"

if [[ "$(uname -s)" != Darwin ]]; then
  echo "error: the Flutter app builds on macOS only for now" >&2
  exit 1
fi
# Host links fail against some Command Line Tools SDKs; use Xcode's.
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
tools/build-desktop-engine.sh
if [[ " $* " == *" --no-plugins "* ]]; then
  export FOTUFILM_PLUGINS_DIR=
else
  tools/build-editor-plugins.sh
  export FOTUFILM_PLUGINS_DIR="$PWD/build"
fi
export FOTUFILM_ENGINE_BUILD="$PWD/build/engine"

tool_dir="$PWD/flutter"
(cd flutter && tool/prepare.sh)
# Dart names the generated plug-in registrant by its absolute path and offers no way to remap
# it, so the app compiles from a copy at a neutral path: no local path reaches the bundle
# (tools/audit-apple-bundle.sh).
stage="$(mktemp -d /tmp/fotufilm.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
rsync -a --exclude /build --exclude /.dart_tool \
  --exclude /macos/Flutter/ephemeral --exclude /macos/Runner/Configs/Build.xcconfig \
  "$tool_dir/" "$stage/flutter/"
# What the Xcode project reads from beside it: the engine's C header.
mkdir -p "$stage/Sources/CFotufilmHost"
cp -R Sources/CFotufilmHost/include "$stage/Sources/CFotufilmHost/include"

version="$(sed -n 's/^MARKETING_VERSION=//p' version.env)"
build="$(sed -n 's/^CURRENT_PROJECT_VERSION=//p' version.env)"
# The bundle states version.env's version as written: Flutter's build name pads "1.13" to
# "1.13.0", which would name the release and its feed differently. An official build also takes
# the Mac app's identity and feed. xcconfig reads `//` as a comment, so the URLs' slashes are
# kept apart by an empty $().
xcconfig_url() { printf '%s' "$1" | sed 's#//#/$()/#g'; }
{
  echo "FOTUFILM_MARKETING_VERSION = $version"
  if [[ "${FOTUFILM_SOURCE_BUILD:-1}" == 0 && "${FOTUFILM_USE_SOURCE_IDENTITY:-0}" != 1 ]]; then
    feed="${FOTUFILM_UPDATE_FEED_URL:-https://github.com/DhaliwalX/fotufilm-engine/releases/latest/download/Fotufilm-macOS-update.json}"
    list="${FOTUFILM_RELEASE_LIST_URL:-https://api.github.com/repos/DhaliwalX/fotufilm-engine/releases?per_page=100}"
    echo "FOTUFILM_BUNDLE_ID = com.muastudio.fotufilm"
    echo "FOTUFILM_UPDATE_FEED = $(xcconfig_url "$feed")"
    echo "FOTUFILM_RELEASE_LIST = $(xcconfig_url "$list")"
  fi
} > "$stage/flutter/macos/Runner/Configs/Build.xcconfig"
if [[ " $* " == *" --debug "* ]]; then
  flutter_mode="--debug"
  xcode_config="Debug"
else
  flutter_mode="--release"
  xcode_config="Release"
fi

# Guard against flutter/flutter#198113 (macOS Impeller ContextMTL::UpdateOffscreenLayerPixelFormat
# frees device_capabilities_ without synchronization on every frame, causing SIGSEGV in concurrent
# ImageDecoderImpeller::Decode workers). Fixed upstream in flutter/flutter#198657. When building
# with an unpatched Flutter SDK, disable Impeller in the staged Info.plist before code signing so
# builds keep working safely; patched SDKs keep Impeller Metal enabled automatically.
flutter_bin="$(command -v "$flutter_tool")"
flutter_root="$(cd "$(dirname "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$flutter_bin")")/.." && pwd -P)"
context_mtl="$flutter_root/engine/src/flutter/impeller/renderer/backend/metal/context_mtl.mm"
if [[ "${FOTUFILM_ALLOW_UNPATCHED_IMPELLER:-0}" != 1 && -f "$context_mtl" ]] && \
   grep -q 'device_capabilities_ = InferMetalCapabilities(device_, format);' "$context_mtl"; then
  echo "note: disabling Impeller on macOS (FLTEnableImpeller=false) for this unpatched Flutter SDK (flutter/flutter#198113); use a Flutter SDK with PR #198657 to enable Impeller." >&2
  /usr/libexec/PlistBuddy -c "Add :FLTEnableImpeller bool false" "$stage/flutter/macos/Runner/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :FLTEnableImpeller false" "$stage/flutter/macos/Runner/Info.plist"
fi

(
  cd "$stage/flutter"
  "$flutter_tool" --suppress-analytics build macos "$flutter_mode" \
    --build-name "$version" --build-number "$build"
)

out="${FOTUFILM_APP_OUT:-build/flutter-host}"
mkdir -p "$out"
rm -rf "$out/Fotufilm.app"
ditto "$stage/flutter/build/macos/Build/Products/$xcode_config/Fotufilm.app" "$out/Fotufilm.app"
echo "Built $out/Fotufilm.app ($version build $build, $xcode_config)"
