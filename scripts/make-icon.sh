#!/usr/bin/env bash
# scripts/make-icon.sh
#
# Rebuilds packaging/AppIcon.icns from packaging/icon/emoji_u1f9ad.svg with
# tools that ship with macOS. Exits 1 and names the tool if one is missing.
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for tool in sips iconutil; do
  if ! command -v "$tool" >/dev/null; then
    echo "make-icon.sh: missing tool: $tool" >&2
    exit 1
  fi
done

SVG="packaging/icon/emoji_u1f9ad.svg"
ICNS="packaging/AppIcon.icns"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
ICONSET="$WORK_DIR/AppIcon.iconset"
mkdir "$ICONSET"

render() {
  sips -s format png --resampleHeightWidth "$1" "$1" "$SVG" --out "$ICONSET/$2" >/dev/null
}

for points in 16 32 128 256 512; do
  render "$points" "icon_${points}x${points}.png"
  render "$((points * 2))" "icon_${points}x${points}@2x.png"
done

iconutil -c icns "$ICONSET" -o "$ICNS"
echo "==> Done: $ICNS"
