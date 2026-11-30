#!/bin/bash
# Build a real MacGuard.app bundle.
#
# A bare `swift build` produces a loose executable with no Info.plist / bundle identifier. macOS
# features that need an identity (notifications, "launch at login" via SMAppService, Keychain
# access control, the menu-bar-only Dock behaviour) cannot work from it. This script wraps the
# binary in a proper bundle and ad-hoc signs it.
#
#   scripts/build_app.sh                  # -> build/MacGuard.app (release, host architecture)
#   UNIVERSAL=1 scripts/build_app.sh      # arm64 + x86_64 universal binary
#   CONFIG=debug scripts/build_app.sh     # debug build
#   SIGN_IDENTITY="Developer ID Application: ..." scripts/build_app.sh   # real signing
#   scripts/build_app.sh --install        # also copy to /Applications
#   scripts/build_app.sh --run            # also launch it
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
APP="${APP_DIR:-build/MacGuard.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"      # "-" = ad-hoc

INSTALL=0; RUN=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --run)     RUN=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

ARCH_ARGS=()
if [ "${UNIVERSAL:-0}" = "1" ]; then ARCH_ARGS=(--arch arm64 --arch x86_64); fi

echo "▸ swift build -c $CONFIG ${ARCH_ARGS[*]:-}"
swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
BIN_DIR="$(swift build -c "$CONFIG" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MacGuard" "$APP/Contents/MacOS/MacGuard"
cp Resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# App icon: derive AppIcon.icns from the committed 1024px master with the stock macOS tools.
# Never fatal — without it the app simply shows the generic icon (the app also draws its own at runtime).
echo "▸ icon"
if ! (
  set -e
  command -v sips >/dev/null && command -v iconutil >/dev/null
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for spec in 16:icon_16x16 32:icon_16x16@2x 32:icon_32x32 64:icon_32x32@2x \
              128:icon_128x128 256:icon_128x128@2x 256:icon_256x256 512:icon_256x256@2x \
              512:icon_512x512 1024:icon_512x512@2x; do
    size="${spec%%:*}"; name="${spec#*:}"
    sips -z "$size" "$size" Resources/AppIcon.png --out "$ICONSET/$name.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
); then
  echo "  (warning: could not build AppIcon.icns — continuing without it)"
fi

echo "▸ codesign ($SIGN_IDENTITY)"
xattr -cr "$APP" 2>/dev/null || true
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --verbose=1 "$APP" || true

if [ "$INSTALL" = "1" ]; then
  echo "▸ installing to /Applications"
  rm -rf /Applications/MacGuard.app
  cp -R "$APP" /Applications/MacGuard.app
  APP=/Applications/MacGuard.app
fi

echo "✓ built $APP"
if [ "$RUN" = "1" ]; then open "$APP"; fi
