#!/bin/sh
# Lean の後半（sablec-back）を examples/*.pas で試す。
#   Python の前半（--emit-quad）→ sablec-back → as/ld → qemu → examples/X.out と終了コード（X.code、既定 0）を比べる。
#   K=25 と K=9（spill を起こす）の両方で走らせる。埋め込んだランタイムが crt0.s + rt.s と同じことも確かめる。
# 使い方: lean/ で `sh tests/back.sh`（先に `lake build sablec-back`）
cd "$(dirname "$0")/.." || exit 2
LEAN=$(pwd)
ROOT=$(cd .. && pwd)
BIN=$LEAN/.lake/build/bin/sablec-back
[ -x "$BIN" ] || { echo "build first: lake build sablec-back"; exit 2; }
CROSS=${SABLE_CROSS:-riscv64-linux-gnu-}
QEMU=${SABLE_QEMU:-qemu-riscv64}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

# ランタイム：Runtime.lean は gen-runtime.sh の出力そのもので、埋め込んだ文字列は crt0.s + rt.s と同じ
sh tests/gen-runtime.sh > "$TMP/Runtime.lean"
sh tests/gen-runtime.sh --raw > "$TMP/rt.want"
if cmp -s "$TMP/Runtime.lean" SableC/Runtime.lean && "$BIN" --runtime > "$TMP/rt.s" && cmp -s "$TMP/rt.s" "$TMP/rt.want"; then
  pass=$((pass+1)); echo "PASS runtime"
else
  fail=$((fail+1)); echo "FAIL runtime (run: sh tests/gen-runtime.sh > SableC/Runtime.lean && lake build)"
fi

for src in "$ROOT"/examples/*.pas; do
  x=$(basename "$src" .pas)
  grep -qx "$x" "$ROOT/examples/reals.list" && continue   # Real はまだ移植していない
  (cd "$ROOT" && python3 -m sable "$src" --emit-quad "$TMP/$x.json" -o /dev/null </dev/null >/dev/null 2>&1)
  if [ ! -s "$TMP/$x.json" ]; then fail=$((fail+1)); echo "FAIL $x (python --emit-quad)"; continue; fi
  want_code=0
  [ -f "$ROOT/examples/$x.code" ] && want_code=$(cat "$ROOT/examples/$x.code")
  input=/dev/null
  [ -f "$ROOT/examples/$x.in" ] && input="$ROOT/examples/$x.in"
  for k in 25 9; do
    name="$x K=$k"
    if ! "$BIN" "$TMP/$x.json" "$TMP/$x.s" --k "$k" 2>"$TMP/err"; then
      fail=$((fail+1)); echo "FAIL $name (sablec-back)"; sed 's/^/    /' "$TMP/err"; continue
    fi
    if ! { "${CROSS}as" -o "$TMP/$x.o" "$TMP/$x.s" && "${CROSS}ld" --no-relax -o "$TMP/$x" "$TMP/$x.o"; } 2>"$TMP/err"; then
      fail=$((fail+1)); echo "FAIL $name (as/ld)"; sed 's/^/    /' "$TMP/err"; continue
    fi
    timeout 60 "$QEMU" "$TMP/$x" <"$input" >"$TMP/$x.out" 2>/dev/null
    code=$?
    if cmp -s "$TMP/$x.out" "$ROOT/examples/$x.out" && [ "$code" = "$want_code" ]; then
      pass=$((pass+1)); echo "PASS $name"
    else
      fail=$((fail+1)); echo "FAIL $name (exit $code, want $want_code)"
      diff "$TMP/$x.out" "$ROOT/examples/$x.out" | head -5 | sed 's/^/    /'
    fi
  done
done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
