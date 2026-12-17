#!/bin/bash
# sablec の報告（--stats、--cert、--viz、--verify）の振る舞いの試験。
#   全例題と、ユニットを使う例題（examples/units のプログラム）を、-O と -O0、K = 25 と K = 9 で。
#   そして examples/units の各ファイルを -c で、bench/big.py の gen(140) を K = 9 で（-O の割付けが
#   短い条件分岐の届く範囲を超えて選び直す道：報告は最後の選択のもの）。
#   見るもの：終了コードと書いた .s の名前が Python と同じか、--verify が `certificate accepted` で
#   終わるか、証明書と --viz のページが書かれるか、そして sablec の証明書を Lean の検査器 sable-check
#   にかけて受理されるか。
#   標準エラー（--stats の行）・証明書・ページ・.s が Python のものとバイト列で違うものは、失敗にせず
#   数だけ知らせる（sablec は Python と同じ命令列を書かなくてよい）。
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
pass=0; fail=0; differ=0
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
  if [ "$(tail -1 "$TMP/lean/err")" != "certificate accepted" ] || [ ! -s "$TMP/lean/c.json" ] \
     || [ ! -s "$TMP/lean/v.html" ] || [ -s "$TMP/lean/out" ]; then
    echo "FAIL $n ($o K=$k $*): no 'certificate accepted', no certificate or page, or output on stdout"
    fail=$((fail + 1)); return
  fi
  if [ "$(cd "$TMP/lean" && ls)" != "$(cd "$TMP/py" && ls)" ]; then
    echo "FAIL $n ($o K=$k $*): wrote $(cd "$TMP/lean" && ls | tr '\n' ' '), Python $(cd "$TMP/py" && ls | tr '\n' ' ')"
    fail=$((fail + 1)); return
  fi
  for f in err c.json v.html $(cd "$TMP/py" && ls *.s); do
    cmp -s "$TMP/lean/$f" "$TMP/py/$f" || { differ=$((differ + 1)); break; }
  done
  if ! "$CHECK" "$TMP/lean/c.json" >"$TMP/check" 2>&1; then
    echo "FAIL $n ($o K=$k $*): sable-check rejects sablec's certificate: $(grep -v ' ok$' "$TMP/check" | head -2)"
    fail=$((fail + 1)); return
  fi
  pass=$((pass + 1))
}
# --viz の型紙は sablec に埋め込む（include_str）。Lake は sable/viz/viewer.html の変化を追わないので、
# 埋め込んだものがファイルと同じかを、別の場所へ写した sablec の書くページで確かめる：
# ページは型紙の @@TITLE@@ に題を、@@DATA@@ に記録の JSON を入れたもの（Python の viz/page.py と同じ）
cp "$BIN" "$TMP/sablec-copy"
(cd "$TMP" && ./sablec-copy "$OLDPWD/examples/hanoi.pas" --viz viz-lean.html -o viz-lean.s </dev/null >/dev/null 2>&1)
if python3 - sable/viz/viewer.html "$TMP/viz-lean.html" <<'PY'
import sys
page = open(sys.argv[1]).read().replace("@@TITLE@@", "hanoi.pas")
before, after = page.split("@@DATA@@")
got = open(sys.argv[2]).read()
sys.exit(not (got.startswith(before) and got.endswith(after) and len(got) > len(page)))
PY
then pass=$((pass + 1))
else
  echo "FAIL viewer: the page of a copied sablec is not the template filled in" \
    "(stale template? touch lean/SableCMain.lean && (cd lean && lake build))"; fail=$((fail + 1))
fi
# 検査器が退ける証明書（SABLEC_DEBUG_BAD_COLOUR：色を全て 1 つに）。--verify がなければ割付けの検査で
# 止まる（終了コード 1）。--verify があれば Python と同じく全てを書いてから `certificate REJECTED`、終了コード 3
SABLEC_DEBUG_BAD_COLOUR=1 "$BIN" examples/hanoi.pas -o "$TMP/bad.s" </dev/null >/dev/null 2>"$TMP/bad.err"
bc=$?
SABLEC_DEBUG_BAD_COLOUR=1 "$BIN" examples/hanoi.pas -o "$TMP/badv.s" --cert "$TMP/badv.json" --verify \
  </dev/null >/dev/null 2>"$TMP/badv.err"
vc=$?
if [ $bc = 1 ] && grep -q 'rejected by the checker' "$TMP/bad.err" && [ $vc = 3 ] \
   && [ "$(tail -1 "$TMP/badv.err")" = "certificate REJECTED" ] && [ -s "$TMP/badv.s" ] && [ -s "$TMP/badv.json" ]; then
  pass=$((pass + 1))
else
  echo "FAIL bad certificate: exit $bc without --verify (want 1), $vc with --verify (want 3)"; fail=$((fail + 1))
fi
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
echo "$pass passed, $fail failed ($differ differ from Python's reports or .s: information only)"
[ "$fail" = 0 ]
