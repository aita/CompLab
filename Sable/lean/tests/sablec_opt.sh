#!/bin/bash
# sablec -O（Lean の -O の道筋）を、Python の -O と段ごとに比べる。全例題、K = 25 と K = 9。
#   各段のダンプ（quad, ssa, opt, dessa, asm, alloc）と、最後の .s を cmp で比べる。
# -O の全てのパスを写し終えるまでは、まだ写していないパス（SKIP）を両方で外して比べる：
# Python 側は lean/tests/pyopt.py（実行中に属性を差し替えて外す。Sable/sable は変えない）。
# SKIP が空なら、Python 側は `python3 -m sable -O` そのもの。
# 使い方: bash lean/tests/sablec_opt.sh   （Sable/ から。lake build sablec 済みであること）
set -u
cd "$(dirname "$0")/../.."
BIN=lean/.lake/build/bin/sablec
[ -x "$BIN" ] || { echo "build it first: (cd lean && lake build sablec)"; exit 2; }
# まだ写していないパス（sablec -O はこれらを --skip で外したときだけ走る）
SKIP=inplace,inline,promote,merge,wrap,rotate,hoist,near,light
# 比べる段（写し終えた段まで）
DUMPS=quad,ssa,opt,dessa
CMP_ASM=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
for k in 25 9; do
  for p in examples/*.pas; do
    n=$(basename "$p" .pas)
    if [ -z "$SKIP" ]; then
      python3 -m sable "$p" -O --k $k --dump "$DUMPS" -o "$TMP/$n.py.s" </dev/null >"$TMP/$n.py.d" 2>"$TMP/err"
    else
      python3 lean/tests/pyopt.py "$p" --k $k --skip "$SKIP" --dump "$DUMPS" -o "$TMP/$n.py.s" </dev/null >"$TMP/$n.py.d" 2>"$TMP/err"
    fi
    sk=(); [ -n "$SKIP" ] && sk=(--skip "$SKIP")
    if ! "$BIN" "$p" -O --k $k "${sk[@]}" --dump "$DUMPS" -o "$TMP/$n.s" </dev/null >"$TMP/$n.d" 2>>"$TMP/err"; then
      echo "FAIL $n (K=$k): $(head -3 "$TMP/err")"; fail=$((fail + 1)); continue
    fi
    if ! cmp -s "$TMP/$n.d" "$TMP/$n.py.d"; then
      st=$(diff "$TMP/$n.d" "$TMP/$n.py.d" | head -1)
      echo "FAIL $n (K=$k): --dump $DUMPS differs from Python ($st)"; fail=$((fail + 1)); continue
    fi
    if [ "$CMP_ASM" = 1 ] && ! cmp -s "$TMP/$n.s" "$TMP/$n.py.s"; then
      echo "FAIL $n (K=$k): .s differs from Python"; fail=$((fail + 1)); continue
    fi
    pass=$((pass + 1))
  done
done
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
