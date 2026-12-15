#!/bin/bash
# sablec の報告（--stats、--cert、--viz、--verify）を Python のものとバイト列で比べる。
#   全例題と、ユニットを使う例題（examples/units のプログラム）を、-O と -O0、K = 25 と K = 9 で。
#   そして examples/units の各ファイルを -c で、bench/big.py の gen(140) を K = 9 で（-O の割付けが
#   短い条件分岐の届く範囲を超えて選び直す道：報告は最後の選択のもの）。
#   比べるもの：標準エラー（--stats の行と --verify の検査の行）、証明書の JSON、--viz の HTML、.s、
#   終了コード。そして sablec の証明書を Lean の検査器 sable-check にかける。
#   Python 側の検査器（sable.ssa / sable.regalloc の `check_*` と同じ条件）は
#   tests/test_sablec.py の test_sablec_cert_python_checks が見る。
# 使い方: bash lean/tests/sablec_report.sh   （Sable/ から。lake build 済みであること）
#   PYSABLE に Python 版の起動の仕方を書けば、それと比べる（既定は python3 -m sable）。
set -u
cd "$(dirname "$0")/../.."
BIN=lean/.lake/build/bin/sablec
CHECK=lean/.lake/build/bin/sable-check
[ -x "$BIN" ] && [ -x "$CHECK" ] || { echo "build it first: (cd lean && lake build)"; exit 2; }
PYSABLE=${PYSABLE:-python3 -m sable}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
# 比べる：名前 ソース 最適化 K [ほかのオプション]
check() {
  local n=$1 p=$2 o=$3 k=$4
  shift 4
  mkdir -p "$TMP/py" "$TMP/lean"
  rm -f "$TMP"/py/* "$TMP"/lean/*
  $PYSABLE "$p" $o --k $k "$@" --stats --verify --cert "$TMP/py/c.json" --viz "$TMP/py/v.html" \
    -o "$TMP/py/a.s" </dev/null >"$TMP/py/out" 2>"$TMP/py/err"
  local pc=$?
  "$BIN" "$p" $o --k $k "$@" --stats --verify --cert "$TMP/lean/c.json" --viz "$TMP/lean/v.html" \
    -o "$TMP/lean/a.s" </dev/null >"$TMP/lean/out" 2>"$TMP/lean/err"
  local lc=$?
  if [ $pc != 0 ] || [ $lc != 0 ]; then
    echo "FAIL $n ($o K=$k $*): exit $lc, Python $pc: $(head -2 "$TMP/lean/err")"; fail=$((fail + 1)); return
  fi
  for f in out err c.json v.html $(cd "$TMP/py" && ls *.s); do
    if ! cmp -s "$TMP/lean/$f" "$TMP/py/$f"; then
      echo "FAIL $n ($o K=$k $*): $f differs from Python"; fail=$((fail + 1)); return
    fi
  done
  if ! "$CHECK" "$TMP/lean/c.json" >"$TMP/check" 2>&1; then
    echo "FAIL $n ($o K=$k $*): sable-check rejects sablec's certificate: $(grep -v ' ok$' "$TMP/check" | head -2)"
    fail=$((fail + 1)); return
  fi
  pass=$((pass + 1))
}
for o in -O -O0; do
  for k in 25 9; do
    for p in examples/*.pas; do
      check "$(basename "$p" .pas)" "$p" $o $k
    done
    for p in examples/units/*.pas; do
      grep -qiE '^\s*program\b' "$p" && check "units/$(basename "$p" .pas)" "$p" $o $k
    done
  done
  for p in examples/units/*.pas; do
    check "units/$(basename "$p" .pas) -c" "$p" $o 25 -c
  done
done
python3 -c "from bench.big import gen; print(gen(140), end='')" > "$TMP/big140.pas"
check big140 "$TMP/big140.pas" -O 9
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
