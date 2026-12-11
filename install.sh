#!/bin/bash
# Install upstream-plugin-graft: CLI scripts + the bar widget plugin.

set -euo pipefail

BIN_DIR="$HOME/.local/bin"
LIB_DIR="$HOME/.local/lib/omarchy-plugin-graft"
PLUGIN_ID="io.github.tmartinppc.plugin-graft"
PLUGIN_DIR="$HOME/.config/omarchy/plugins/$PLUGIN_ID"
LINK=1

for arg in "$@"; do
  case "$arg" in
  --copy) LINK=0 ;;
  -h | --help)
    echo "Usage: ./install.sh [--copy]"
    echo ""
    echo "Installs the graft CLI scripts into $BIN_DIR and the plugin into"
    echo "$PLUGIN_DIR."
    echo "  default: symlinked to this checkout (live edit while developing)"
    echo "  --copy : installs standalone copies instead"
    echo ""
    echo "You can also install the plugin directly with Omarchy 4.6:"
    echo "  omarchy plugin add https://github.com/TMartinPPC/upstream-plugin-graft.git --enable"
    exit 0
    ;;
  *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done

REPO_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
cd "$REPO_DIR"

mkdir -p "$BIN_DIR"
if (( LINK )); then
  for script in bin/omarchy-plugin-graft bin/omarchy-plugin-diverged bin/omarchy-plugin-fork; do
    chmod +x "$REPO_DIR/$script"
    ln -sfn "$REPO_DIR/$script" "$BIN_DIR/$(basename "$script")"
    echo "linked $BIN_DIR/$(basename "$script")"
  done
else
  mkdir -p "$LIB_DIR"
  cp lib/omarchy-plugin-graft-common.sh "$LIB_DIR/omarchy-plugin-graft-common.sh"
  for script in bin/omarchy-plugin-graft bin/omarchy-plugin-diverged bin/omarchy-plugin-fork; do
    cp "$script" "$BIN_DIR/$(basename "$script")"
    chmod +x "$BIN_DIR/$(basename "$script")"
    echo "installed $BIN_DIR/$(basename "$script")"
  done
fi

mkdir -p "$(dirname "$PLUGIN_DIR")"
if (( LINK )); then
  ln -sfn "$REPO_DIR" "$PLUGIN_DIR"
  echo "linked plugin directory into $PLUGIN_DIR"
else
  rm -rf "$PLUGIN_DIR"
  mkdir -p "$PLUGIN_DIR"
  cp manifest.json BarWidget.qml "$PLUGIN_DIR/"
  cp -r i18n bin lib "$PLUGIN_DIR/"
  chmod +x "$PLUGIN_DIR"/bin/omarchy-plugin-*
  echo "copied plugin into $PLUGIN_DIR"
fi

if command -v omarchy-shell >/dev/null 2>&1; then
  omarchy-shell -q shell rescanPlugins >/dev/null 2>&1 || true
fi

echo
echo "Enable it from the Omarchy bar settings (look for 'Plugin Graft'), or run:"
echo "  omarchy plugin enable $PLUGIN_ID --section right"
echo "  # or, idempotently:"
echo "  omarchy bar put $PLUGIN_ID --section right"
