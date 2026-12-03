#!/usr/bin/env bash
set -euo pipefail

RUNTIME_ROOT="${1:?runtime root is required}"

if [ ! -d "$RUNTIME_ROOT" ]; then
  echo "error: runtime root missing: $RUNTIME_ROOT" >&2
  exit 1
fi

# Remove test suites, bytecode, Windows launchers, static archives, and TLS
# fixtures that are not needed by the OCR worker. certifi's CA bundle is kept.
find "$RUNTIME_ROOT" -type d \( -name tests -o -name test \) -prune -exec rm -rf {} +
find "$RUNTIME_ROOT" -type d \( -name __pycache__ -o -name idlelib -o -name turtledemo -o -name ensurepip \) -prune -exec rm -rf {} +
find "$RUNTIME_ROOT" -type f \( -name '*.pyc' -o -name '*.exe' -o -name '*.a' \) -delete
find "$RUNTIME_ROOT" -type f -name '*.pem' ! -path '*/certifi/*' -delete

# Nothing in the worker builds extensions, uses Tk, installs packages, or
# runs OpenCV's Haar cascades, so drop package headers, Tcl/Tk, pip and
# cv2/data. The interpreter's own include/ is kept for sysconfig.
SITE_PACKAGES="$RUNTIME_ROOT/lib/python3.11/site-packages"
if [ -d "$SITE_PACKAGES" ]; then
  find "$SITE_PACKAGES" -type f \( -name '*.h' -o -name '*.hpp' -o -name '*.cuh' \) -delete
  find "$SITE_PACKAGES" -type d -empty -delete
  rm -rf "$SITE_PACKAGES/cv2/data" "$SITE_PACKAGES/pip"
fi
rm -rf "$RUNTIME_ROOT"/lib/tcl9* "$RUNTIME_ROOT"/lib/tk9* "$RUNTIME_ROOT"/lib/itcl* \
  "$RUNTIME_ROOT"/lib/thread[0-9]* "$RUNTIME_ROOT"/lib/libtcl9* \
  "$RUNTIME_ROOT/lib/python3.11/tkinter" "$RUNTIME_ROOT/lib/python3.11/idlelib"
rm -f "$RUNTIME_ROOT"/lib/python3.11/lib-dynload/_tkinter*.so \
  "$RUNTIME_ROOT"/bin/pip* "$RUNTIME_ROOT"/bin/idle3*

# The opencv wheel ships libOrbbecSDK three times as full copies (20 MB each);
# cv2 links only the major.minor name, so drop the bare and full-version ones.
if [ -d "$SITE_PACKAGES/cv2" ]; then
  for dylib in "$SITE_PACKAGES"/cv2/libOrbbecSDK.[0-9]*.[0-9]*.dylib; do
    [ -f "$dylib" ] || continue
    short="${dylib%.*.dylib}.dylib"
    if [ "$short" != "$dylib" ] && [ -f "$short" ]; then
      rm -f "$dylib"
    fi
  done
  if ls "$SITE_PACKAGES"/cv2/libOrbbecSDK.[0-9]*.dylib >/dev/null 2>&1; then
    rm -f "$SITE_PACKAGES/cv2/libOrbbecSDK.dylib"
  fi
  # Every @loader_path dependency of cv2's binaries must still exist.
  while IFS= read -r binary; do
    while IFS= read -r dependency; do
      name="${dependency#@loader_path/}"
      if [ ! -e "$(dirname "$binary")/$name" ]; then
        echo "error: pruning removed $name needed by $binary" >&2
        exit 1
      fi
    done < <(otool -L "$binary" 2>/dev/null | awk 'NR > 1 && $1 ~ /^@loader_path\// {print $1}')
  done < <(find "$SITE_PACKAGES/cv2" -maxdepth 1 -type f \( -name '*.so' -o -name '*.dylib' \))
fi

if find "$RUNTIME_ROOT" -type f -name '*.exe' -print -quit | grep -q .; then
  echo "error: Windows executables remain in OCR runtime" >&2
  exit 1
fi
if find "$RUNTIME_ROOT" -type d -name tests -print -quit | grep -q .; then
  echo "error: test directories remain in OCR runtime" >&2
  exit 1
fi

# Record a content digest so later builds can reject a stale or modified cache.
# C locale keeps the file order stable across machines and macOS collations.
cd "$RUNTIME_ROOT"
find . -type f ! -name runtime.manifest.sha256 -print0 \
  | LC_ALL=C sort -z \
  | xargs -0 shasum -a 256 \
  > runtime.manifest.sha256
