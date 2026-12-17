#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NOVNC_VENDOR="$ROOT_DIR/porting/libtsnet/pve/webassets/static/novnc/vendor"
XTERM_VENDOR="$ROOT_DIR/porting/libtsnet/pve/webassets/static/xterm/vendor"

NOVNC_VERSION="${NOVNC_VERSION:-1.5.0}"
XTERM_VERSION="${XTERM_VERSION:-5.5.0}"
XTERM_FIT_VERSION="${XTERM_FIT_VERSION:-0.10.0}"

# 1. Fetch official noVNC core AND vendor (pako zlib modules required by core/inflator.js)
if [ ! -f "$NOVNC_VENDOR/core/rfb.js" ] || [ ! -f "$NOVNC_VENDOR/vendor/pako/lib/zlib/inflate.js" ]; then
  echo "Downloading official noVNC v${NOVNC_VERSION}..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://github.com/novnc/noVNC/archive/refs/tags/v${NOVNC_VERSION}.tar.gz" \
    -o "$TMP_DIR/novnc.tar.gz"
  tar -xzf "$TMP_DIR/novnc.tar.gz" -C "$TMP_DIR"
  mkdir -p "$NOVNC_VENDOR"
  rm -rf "$NOVNC_VENDOR/core" "$NOVNC_VENDOR/vendor"
  cp -R "$TMP_DIR/noVNC-${NOVNC_VERSION}/core" "$NOVNC_VENDOR/core"
  cp -R "$TMP_DIR/noVNC-${NOVNC_VERSION}/vendor" "$NOVNC_VENDOR/vendor"
  cp "$TMP_DIR/noVNC-${NOVNC_VERSION}/LICENSE.txt" "$NOVNC_VENDOR/LICENSE.txt"
  echo "Bundled noVNC v${NOVNC_VERSION} (core + vendor/pako)"
else
  echo "noVNC core + vendor assets already present"
fi

# 2. Fetch official xterm.js & addon-fit UMD bundles
mkdir -p "$XTERM_VENDOR"
if [ ! -f "$XTERM_VENDOR/xterm.js" ]; then
  echo "Downloading official @xterm/xterm@${XTERM_VERSION} and @xterm/addon-fit@${XTERM_FIT_VERSION}..."
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://cdn.jsdelivr.net/npm/@xterm/xterm@${XTERM_VERSION}/lib/xterm.js" \
    -o "$XTERM_VENDOR/xterm.js"
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://cdn.jsdelivr.net/npm/@xterm/xterm@${XTERM_VERSION}/css/xterm.css" \
    -o "$XTERM_VENDOR/xterm.css"
  curl -fsSL --retry 3 --retry-delay 2 \
    "https://cdn.jsdelivr.net/npm/@xterm/addon-fit@${XTERM_FIT_VERSION}/lib/addon-fit.js" \
    -o "$XTERM_VENDOR/addon-fit.js"
  echo "Bundled xterm.js v${XTERM_VERSION}"
else
  echo "xterm.js assets already present"
fi
