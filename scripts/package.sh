#!/usr/bin/env bash
# scripts/package.sh [--universal]
#
# Builds PRReviewAgent in release mode and assembles it into a runnable
# dist/PRReviewAgent.app bundle, ad-hoc signed so it runs locally without a
# paid Apple Developer account.
#
# Usage:
#   scripts/package.sh              # host architecture only (fastest)
#   scripts/package.sh --universal  # arm64 + x86_64 fat binary
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ARCH_ARGS=()
if [[ "${1:-}" == "--universal" ]]; then
  ARCH_ARGS=(--arch arm64 --arch x86_64)
fi

APP_NAME="PRReviewAgent"
DIST_DIR="dist"
APP_DIR="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> swift build -c release ${ARCH_ARGS[*]:-}"
# The ${ARR[@]+"${ARR[@]}"} form (rather than plain "${ARR[@]}") avoids
# "unbound variable" under `set -u` on bash 3.2 (macOS's default /bin/bash)
# when ARCH_ARGS is empty.
swift build -c release "${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}"

# NOTE: a universal (--arch x2) build lands under .build/apple/Products/Release,
# NOT .build/release — swift build switches build systems when multiple
# --arch flags are given. --show-bin-path resolves the right directory for
# either case instead of hardcoding one path.
BIN_DIR="$(swift build -c release "${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}" --show-bin-path)"

echo "==> Assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
cp "$BIN_DIR/pra-org-search" "$MACOS_DIR/pra-org-search"
cp packaging/Info.plist "$CONTENTS_DIR/Info.plist"
cp packaging/AppIcon.icns "$RESOURCES_DIR/AppIcon.icns"

echo "==> Ad-hoc signing (runs locally, no Developer account needed)"
codesign --force --deep -s - "$APP_DIR"

echo "==> Done: $APP_DIR"
echo "Run it with: open $APP_DIR   (or copy it to /Applications)"
