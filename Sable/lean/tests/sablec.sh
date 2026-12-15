#!/bin/sh
# sablec -O0（Lean だけのコンパイラ）で全例題をコンパイルし、Sable のアセンブラ・リンカで実行形式にして
# qemu で走らせ、.out と .code に合うかを見る。K = 25 と K = 9 の両方。
# あわせて、出力した .s が Python の `python3 -m sable -O0` の .s とバイト単位で同じかを cmp で見る。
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
    grep -qx "$n" examples/reals.list && continue   # Real はまだ移植していない
    if "$BIN" "$p" -O0 -o "$TMP/$n.s" --k $k 2>"$TMP/err" && python3 -m sable.asm "$TMP/$n.s" -o "$TMP/$n" 2>>"$TMP/err"; then
      if ! python3 -m sable "$p" -O0 --k $k -o "$TMP/$n.py.s" </dev/null 2>>"$TMP/err" || ! cmp -s "$TMP/$n.s" "$TMP/$n.py.s"; then
        echo "FAIL $n (K=$k): .s differs from python3 -m sable -O0"
        fail=$((fail + 1)); continue
      fi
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
