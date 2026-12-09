#!/usr/bin/env bash
# puts meow into the application launchers of the user: a desktop entry and the icon in every size
# usage: install-linux.sh [install|remove]
# MEOW_GUI_BIN: the binary the entry starts, default ../target/release/meow
# MEOW_GUI_PREFIX: where the files go, default $XDG_DATA_HOME or ~/.local/share
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bin="${MEOW_GUI_BIN:-$here/../target/release/meow}"
data="${MEOW_GUI_PREFIX:-${XDG_DATA_HOME:-$HOME/.local/share}}"
sizes=(16 32 48 64 128 256 512)

case "${1:-install}" in
install)
  [[ -x "$bin" ]] || { echo "install-linux: $bin is not an executable, build it or set MEOW_GUI_BIN" >&2; exit 1; }
  bin="$(cd "$(dirname "$bin")" && pwd)/$(basename "$bin")"
  mkdir -p "$data/applications"
  sed "s|@BIN@|$bin|" "$here/meow.desktop.in" > "$data/applications/meow.desktop"
  for s in "${sizes[@]}"; do
    mkdir -p "$data/icons/hicolor/${s}x${s}/apps"
    install -m 644 "$here/icons/meow-$s.png" "$data/icons/hicolor/${s}x${s}/apps/meow.png"
  done
  command -v update-desktop-database >/dev/null && update-desktop-database "$data/applications" || true
  command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q -t "$data/icons/hicolor" || true
  echo "install-linux: entry in $data/applications/meow.desktop"
  ;;
remove)
  rm -f "$data/applications/meow.desktop"
  for s in "${sizes[@]}"; do rm -f "$data/icons/hicolor/${s}x${s}/apps/meow.png"; done
  echo "install-linux: removed"
  ;;
*)
  echo "usage: install-linux.sh [install|remove]" >&2
  exit 2
  ;;
esac
