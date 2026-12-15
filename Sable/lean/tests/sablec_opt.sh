#!/bin/bash
# sablec -O（Lean の -O の道筋）を、Python の -O と段ごとに比べる。全例題、K = 25 と K = 9。
#   各段のダンプ（quad, ssa, opt, dessa, asm, alloc, peep, sched）と、最後の .s を cmp で比べる。
# あわせて bench/big.py の gen(140) を K = 9 で：割り付けた手続きが短い条件分岐の届く範囲を超え、
# 長い条件分岐で選び直す道（Pipeline.lean、compiler.py）を通る。
# パスを外して比べたいときは、sablec の --skip と lean/tests/pyopt.py --skip に同じ名前を書く。
# 使い方: bash lean/tests/sablec_opt.sh   （Sable/ から。lake build sablec 済みであること）
set -u
cd "$(dirname "$0")/../.."
BIN=lean/.lake/build/bin/sablec
[ -x "$BIN" ] || { echo "build it first: (cd lean && lake build sablec)"; exit 2; }
DUMPS=quad,ssa,opt,dessa,asm,alloc,peep,sched
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
# 比べる：名前 ソース K
check() {
  local n=$1 p=$2 k=$3
  python3 -m sable "$p" -O --k $k --dump "$DUMPS" -o "$TMP/$n.py.s" </dev/null >"$TMP/$n.py.d" 2>"$TMP/err"
  if ! "$BIN" "$p" -O --k $k --dump "$DUMPS" -o "$TMP/$n.s" </dev/null >"$TMP/$n.d" 2>>"$TMP/err"; then
    echo "FAIL $n (K=$k): $(head -3 "$TMP/err")"; fail=$((fail + 1)); return
  fi
  if ! cmp -s "$TMP/$n.d" "$TMP/$n.py.d"; then
    st=$(diff "$TMP/$n.d" "$TMP/$n.py.d" | head -1)
    echo "FAIL $n (K=$k): --dump $DUMPS differs from Python ($st)"; fail=$((fail + 1)); return
  fi
  if ! cmp -s "$TMP/$n.s" "$TMP/$n.py.s"; then
    echo "FAIL $n (K=$k): .s differs from Python"; fail=$((fail + 1)); return
  fi
  pass=$((pass + 1))
}
for k in 25 9; do
  for p in examples/*.pas; do
    grep -qx "$(basename "$p" .pas)" examples/reals.list && continue   # Real はまだ移植していない
    check "$(basename "$p" .pas)" "$p" $k
  done
done
python3 -c "from bench.big import gen; print(gen(140), end='')" > "$TMP/big140.pas"
check big140 "$TMP/big140.pas" 9
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
