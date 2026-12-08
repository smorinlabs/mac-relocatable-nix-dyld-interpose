#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/exp3-real-nix.XXXXXX)"
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

INTERPOSE_DYLIB="$WORK/libstore_interpose.dylib"
clang -O2 -Wall -Wextra -dynamiclib -o "$INTERPOSE_DYLIB" "$ROOT/src/store_interpose.c"

JQ_BIN="${JQ_BIN:-$(ls -d /nix/store/*-jq-*-bin | head -n 1)}"
BASH_PKG="${BASH_PKG:-$(for d in /nix/store/*-bash-interactive-*; do [[ -x "$d/bin/bash" ]] && { echo "$d"; break; }; done)}"
SANDBOX_PROFILE='(version 1)(allow default)(deny file-read* (subpath "/nix/store"))(deny process-exec* (subpath "/nix/store"))'

RELOC_STORE="$WORK/moved/nix/store"
FARM="$WORK/moved/lib-farm"
mkdir -p "$RELOC_STORE" "$FARM"

for p in $(nix-store -qR "$JQ_BIN" "$BASH_PKG"); do
  base="$(basename "$p")"
  [[ ! -e "$RELOC_STORE/$base" ]] && cp -R "$p" "$RELOC_STORE/$base"
done
chmod -R u+w "$RELOC_STORE"

# Build flat dylib farm for initial LC_LOAD_DYLIB resolution
find "$RELOC_STORE" -name '*.dylib' -type f -o -name '*.dylib' -type l | while read -r lib; do
  b="$(basename "$lib")"
  [[ ! -e "$FARM/$b" ]] && ln -s "$lib" "$FARM/$b"
done

JQ_BASE="$(basename "$JQ_BIN")"
BASH_BASE="$(basename "$BASH_PKG")"
BASH_RELOC="$RELOC_STORE/$BASH_BASE/bin/bash"

# Write a marker data file inside the relocated jq package to test open()/stat() remapping
echo "hello-from-relocated-data-file" > "$RELOC_STORE/$JQ_BASE/reloc-marker.txt"

# Create a Nix-style #! script inside the relocated store
SCR_DIR="$RELOC_STORE/dddddddddddddddddddddddddddddddd-demo-script/bin"
mkdir -p "$SCR_DIR"
cat > "$SCR_DIR/demo.sh" <<EOF
#!$BASH_PKG/bin/bash
echo "shebang-worked"
EOF
chmod +x "$SCR_DIR/demo.sh"

echo "=== [Real Nix 1] DYLD_INSERT_LIBRARIES ALONE without DYLD_LIBRARY_PATH (expect FAIL: dyld maps LC_LOAD_DYLIB before interpose hooks) ==="
set +e
sandbox-exec -p "$SANDBOX_PROFILE" env \
  DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
  NIX_RELOC_ORIG=/nix/store \
  NIX_RELOC_ROOT="$RELOC_STORE" \
  "$RELOC_STORE/$JQ_BASE/bin/jq" --version 2>&1
echo "interpose_alone_exit=$?"
set -e

echo ""
echo "=== [Real Nix 2] DYLD_INSERT_LIBRARIES + DYLD_LIBRARY_PATH under sandbox blocking /nix/store ==="
echo "--- Unmodified relocated bash reading /nix/store/<jq>/reloc-marker.txt AND executing /nix/store/<jq>/bin/jq by its HARDCODED /nix/store path! ---"
OUT=$(sandbox-exec -p "$SANDBOX_PROFILE" env \
  DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
  DYLD_LIBRARY_PATH="$FARM" \
  NIX_RELOC_ORIG=/nix/store \
  NIX_RELOC_ROOT="$RELOC_STORE" \
  "$BASH_RELOC" -c "read -r line < \"$JQ_BIN/reloc-marker.txt\"; printf '{\"marker\":\"%s\"}' \"\$line\" | \"$JQ_BIN/bin/jq\" -c .")
echo "interposed_bash_jq_output=$OUT"
test "$OUT" = '{"marker":"hello-from-relocated-data-file"}'

echo ""
echo "=== [Real Nix 3] Limit test A: SIP /bin/sh strips DYLD_INSERT_LIBRARIES ==="
SIP_OUT=$(sandbox-exec -p "$SANDBOX_PROFILE" env \
  DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
  DYLD_LIBRARY_PATH="$FARM" \
  NIX_RELOC_ORIG=/nix/store \
  NIX_RELOC_ROOT="$RELOC_STORE" \
  "$BASH_RELOC" -c '/bin/sh -c "echo INSERT=\${DYLD_INSERT_LIBRARIES:-STRIPPED} LIB=\${DYLD_LIBRARY_PATH:-STRIPPED}"')
echo "inside_sip_bin_sh: $SIP_OUT"

echo ""
echo "=== [Real Nix 4] Limit test B: #! script executed from interposed bash WITHOUT userspace #! rewrite (expect FAIL: XNU kernel #! tries to exec /nix/store/bash) ==="
set +e
sandbox-exec -p "$SANDBOX_PROFILE" env \
  DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
  DYLD_LIBRARY_PATH="$FARM" \
  NIX_RELOC_ORIG=/nix/store \
  NIX_RELOC_ROOT="$RELOC_STORE" \
  "$BASH_RELOC" -c "\"$SCR_DIR/demo.sh\"" 2>&1
echo "shebang_raw_interpose_exit=$?"
set -e

echo ""
echo "=== [Real Nix 5] With userspace #! rewrite inside interposed execve (NIX_RELOC_INTERPOSE_SHEBANG=1, expect PASS from interposed parent) ==="
OUT_SB=$(sandbox-exec -p "$SANDBOX_PROFILE" env \
  DYLD_INSERT_LIBRARIES="$INTERPOSE_DYLIB" \
  DYLD_LIBRARY_PATH="$FARM" \
  NIX_RELOC_ORIG=/nix/store \
  NIX_RELOC_ROOT="$RELOC_STORE" \
  NIX_RELOC_INTERPOSE_SHEBANG=1 \
  "$BASH_RELOC" -c "\"$SCR_DIR/demo.sh\"")
echo "shebang_with_userspace_rewrite=$OUT_SB"
test "$OUT_SB" = "shebang-worked"
