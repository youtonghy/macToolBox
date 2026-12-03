#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/toolbox-ocr-prune-test.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

runtime="$TEST_ROOT/runtime"
site="$runtime/lib/python3.11/site-packages"
mkdir -p "$runtime/bin" "$runtime/include/python3.11" "$site/paddle/include/phi" \
  "$site/cv2/data" "$site/pip" "$site/setuptools" "$runtime/lib/tcl9.0" "$runtime/lib/tk9.0" \
  "$runtime/lib/python3.11/tkinter" "$runtime/lib/python3.11/lib-dynload"
touch "$runtime/include/python3.11/Python.h" "$site/paddle/include/phi/kernel.h" \
  "$site/paddle/__init__.py" "$site/cv2/data/haarcascade.xml" "$site/pip/__init__.py" \
  "$site/setuptools/__init__.py" "$runtime/lib/tcl9.0/init.tcl" "$runtime/lib/libtcl9.0.dylib" \
  "$runtime/lib/python3.11/tkinter/__init__.py" \
  "$runtime/lib/python3.11/lib-dynload/_tkinter.cpython-311-darwin.so" "$runtime/bin/pip3" \
  "$site/cv2/libOrbbecSDK.dylib" "$site/cv2/libOrbbecSDK.1.9.dylib" "$site/cv2/libOrbbecSDK.1.9.4.dylib"

"$ROOT_DIR/scripts/prune_ocr_worker_runtime.sh" "$runtime"

for removed in "$site/paddle/include" "$site/cv2/data" "$site/pip" "$runtime/lib/tcl9.0" \
  "$runtime/lib/libtcl9.0.dylib" "$runtime/lib/python3.11/tkinter" \
  "$runtime/lib/python3.11/lib-dynload/_tkinter.cpython-311-darwin.so" "$runtime/bin/pip3" \
  "$site/cv2/libOrbbecSDK.dylib" "$site/cv2/libOrbbecSDK.1.9.4.dylib"; do
  [ ! -e "$removed" ] || fail "expected pruned: ${removed#$runtime/}"
done
for kept in "$runtime/include/python3.11/Python.h" "$site/paddle/__init__.py" \
  "$site/setuptools/__init__.py" "$site/cv2/libOrbbecSDK.1.9.dylib"; do
  [ -e "$kept" ] || fail "expected kept: ${kept#$runtime/}"
done

echo "PASS: OCR runtime prune removes unused payloads and keeps linked libraries"
