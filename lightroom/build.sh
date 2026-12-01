#!/bin/bash
# Stages the Lightroom Classic plug-in as the desktop app carries it:
# build/lightroom/Fotufilm.lrplugin, with the app's version from version.env in its Info.lua.
#   lightroom/build.sh            stage the plug-in
#   lightroom/build.sh --test     also run its round trip and its panel against stand-ins for
#                                 Lightroom and Fotufilm (needs luajit or lua 5.1)
#   lightroom/build.sh --install  also put it where Lightroom Classic loads plug-ins from
set -euo pipefail
cd "$(cd "$(dirname "$0")" && pwd -P)/.."

source version.env
[[ -n "$MARKETING_VERSION" && -n "$CURRENT_PROJECT_VERSION" ]] || {
  echo "error: version.env must define MARKETING_VERSION and CURRENT_PROJECT_VERSION" >&2
  exit 1
}
IFS=. read -r major minor revision <<<"$MARKETING_VERSION"

plugin="build/lightroom/Fotufilm.lrplugin"
rm -rf "$plugin"
mkdir -p build/lightroom
cp -R lightroom/Fotufilm.lrplugin "$plugin"
stamp="  VERSION = { major = ${major:-0}, minor = ${minor:-0}, revision = ${revision:-0}, build = '$CURRENT_PROJECT_VERSION' },"
sed -i '' "s/^  VERSION = .*/$stamp/" "$plugin/Info.lua"
grep -qF "$stamp" "$plugin/Info.lua" || {
  echo "error: Info.lua has no VERSION line to write the version to" >&2
  exit 1
}

if [[ " $* " == *" --test "* ]]; then
  lua="$(command -v luajit || command -v lua5.1 || true)"
  [[ -n "$lua" ]] || { echo "error: the plug-in's test needs luajit or lua5.1" >&2; exit 1; }
  "$lua" lightroom/tests/round-trip.lua "$plugin"
  "$lua" lightroom/tests/panel.lua "$plugin"
  "$lua" lightroom/tests/look.lua "$plugin"
fi

if [[ " $* " == *" --install "* ]]; then
  modules="$HOME/Library/Application Support/Adobe/Lightroom/Modules"
  mkdir -p "$modules"
  rm -rf "$modules/Fotufilm.lrplugin"
  cp -R "$plugin" "$modules/Fotufilm.lrplugin"
  echo "Installed $modules/Fotufilm.lrplugin. Restart Lightroom Classic to load it."
fi
