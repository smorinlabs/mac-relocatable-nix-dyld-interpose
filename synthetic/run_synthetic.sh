#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp3-synthetic.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

INTERPOSE_DYLIB="$WORK/libstore_interpose.dylib"
clang -O2 -Wall -Wextra -dynamiclib -o "$INTERPOSE_DYLIB" "$ROOT/src/store_interpose.c"

ORIG_STORE="$WORK/orig/nix/store"
PKG_HASH="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bakedapp-1.0"
mkdir -p "$ORIG_STORE/$PKG_HASH/bin" "$ORIG_STORE/$PKG_HASH/lib" "$ORIG_STORE/$PKG_HASH/share"

echo "secret_setting=relocated-ok" > "$ORIG_STORE/$PKG_HASH/share/app.conf"

clang -dynamiclib \
  -install_name "$ORIG_STORE/$PKG_HASH/lib/libplugin.dylib" \
  -o "$ORIG_STORE/$PKG_HASH/lib/libplugin.dylib" \
  "$ROOT/synthetic/libplugin.c"

clang -o "$ORIG_STORE/$PKG_HASH/bin/helper" "$ROOT/synthetic/helper.c"

clang \
  -DBAKED_CONF="\"$ORIG_STORE/$PKG_HASH/share/app.conf\"" \
  -DBAKED_PLUGIN="\"$ORIG_STORE/$PKG_HASH/lib/libplugin.dylib\"" \
  -DBAKED_HELPER="\"$ORIG_STORE/$PKG_HASH/bin/helper\"" \
  -o "$ORIG_STORE/$PKG_HASH/bin/app" \
  "$ROOT/synthetic/app.c"

mkdir -p "$WORK/moved/nix"
cp -R "$ORIG_STORE" "$WORK/moved/nix/store"
rm -rf "$WORK/orig"

echo "=== [Synthetic 1] Without interposition after deleting original store (expect all 3 baked paths FAIL) ==="
"$WORK/moved/nix/store/$PKG_HASH/bin/app"

echo ""
echo "=== [Synthetic 2] With DYLD_INSERT_LIBRARIES interposition (expect access/fopen, dlopen, execv ALL PASS) ==="
DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
NIX_RELOC_ORIG="$ORIG_STORE" \
NIX_RELOC_ROOT="$WORK/moved/nix/store" \
  "$WORK/moved/nix/store/$PKG_HASH/bin/app"
