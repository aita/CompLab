#!/bin/sh
# sablec（Lean だけのコンパイラ）で全例題をコンパイルし、Sable のアセンブラ・リンカで実行形式にして
# qemu で走らせ、.out と .code に合うかを見る。K = 25 と K = 9 の両方。
# 使い方: sh lean/tests/sablec.sh   （Sable/ から。lake build sablec 済みであること）
set -u
cd "$(dirname "$0")/../.."
BIN=lean/.lake/build/bin/sablec
[ -x "$BIN" ] || { echo "build it first: (cd lean && lake build sablec)"; exit 2; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
for k in 25 9; do
  for p in examples/*.pas; do
    n=$(basename "$p" .pas)
    if "$BIN" "$p" -o "$TMP/$n.s" --k $k 2>"$TMP/err" && python3 -m sable.asm "$TMP/$n.s" -o "$TMP/$n" 2>>"$TMP/err"; then
      in=/dev/null; [ -f "examples/$n.in" ] && in="examples/$n.in"
      timeout 20 qemu-riscv64 "$TMP/$n" <"$in" >"$TMP/out" 2>/dev/null
      code=$?
      want=0; [ -f "examples/$n.code" ] && want=$(cat "examples/$n.code")
      if cmp -s "$TMP/out" "examples/$n.out" && [ "$code" = "$want" ]; then
        pass=$((pass + 1)); continue
      fi
      echo "FAIL $n (K=$k): exit $code, want $want"
    else
      echo "FAIL $n (K=$k): $(head -3 "$TMP/err")"
    fi
    fail=$((fail + 1))
  done
done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
