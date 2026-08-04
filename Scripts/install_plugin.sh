#!/usr/bin/env bash
# Install MAXReframe.pluginkit into the user FxPlug folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_BUILD="${1:-$ROOT/Apps/ReframePlugin/build/MAXReframe.pluginkit}"
DEST="$HOME/Library/Plug-Ins/FxPlug"
mkdir -p "$DEST"

if [[ ! -d "$PLUGIN_BUILD" ]]; then
  echo "Built pluginkit not found at: $PLUGIN_BUILD" >&2
  echo "Build Apps/ReframePlugin with Xcode + FxPlug SDK first." >&2
  exit 1
fi

rm -rf "$DEST/MAXReframe.pluginkit"
cp -R "$PLUGIN_BUILD" "$DEST/MAXReframe.pluginkit"
killall FxPlug 2>/dev/null || true
echo "Installed to $DEST/MAXReframe.pluginkit"
echo "Restart Final Cut Pro / Motion to load the effect."
