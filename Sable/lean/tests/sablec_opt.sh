#!/bin/bash
# sablec -O（Lean の -O の道筋）の振る舞いの試験。全例題、K = 25 と K = 9。
#   sablec -O でコンパイルし（--dump で全ての段のダンプも書かせる）、Sable のアセンブラ・リンカで
#   実行形式にして qemu で走らせ、標準出力と終了コードが examples/X.out・X.code に合うかを見る。
# あわせて bench/big.py の gen(140) を K = 9 で：割り付けた手続きが短い条件分岐の届く範囲を超え、
# 長い条件分岐で選び直す道（Pipeline.lean、compiler.py）を通る。こちらは Python の -O の実行と比べる。
# 段ごとのダンプと .s が Python の -O と違うものの数も知らせる（情報だけ。失敗にしない）。
# --list-passes の表は Python と同じでなければ失敗。パスを 1 つずつ --skip で外したダンプと --stats も
# 比べる（情報だけ）。
# 使い方: bash lean/tests/sablec_opt.sh   （Sable/ から。lake build sablec 済みであること）
set -u
cd "$(dirname "$0")/../.."
BIN=lean/.lake/build/bin/sablec
[ -x "$BIN" ] || { echo "build it first: (cd lean && lake build sablec)"; exit 2; }
DUMPS=quad,ssa,opt,dessa,asm,alloc,peep,sched
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0; differ=0

# 試す：名前 ソース K 期待する標準出力のファイル 期待する終了コード 標準入力
check() {
  local n=$1 p=$2 k=$3 want_out=$4 want_code=$5 in=$6
  rm -rf "$TMP/l" "$TMP/p"; mkdir "$TMP/l" "$TMP/p"
  if ! "$BIN" "$p" -O --k $k --dump "$DUMPS" -o "$TMP/l/a.s" </dev/null >"$TMP/l.d" 2>"$TMP/err"; then
    echo "FAIL $n (K=$k): $(head -3 "$TMP/err")"; fail=$((fail + 1)); return
  fi
  python3 -m sable "$p" -O --k $k --dump "$DUMPS" -o "$TMP/p/a.s" </dev/null >"$TMP/p.d" 2>/dev/null
  { cmp -s "$TMP/l.d" "$TMP/p.d" && diff -r "$TMP/l" "$TMP/p" >/dev/null; } || differ=$((differ + 1))
  # Real を使うプログラムは SysReal の .s（sysreal.s）も隣に書く（doc/23-real.md §3）
  if ! python3 -m sable.asm "$TMP/l/a.s" $(ls "$TMP/l/sysreal.s" 2>/dev/null) -o "$TMP/exe" 2>"$TMP/err"; then
    echo "FAIL $n (K=$k): $(head -3 "$TMP/err")"; fail=$((fail + 1)); return
  fi
  timeout 60 qemu-riscv64 "$TMP/exe" <"$in" >"$TMP/out" 2>/dev/null
  local code=$?
  if cmp -s "$TMP/out" "$want_out" && [ "$code" = "$want_code" ]; then
    pass=$((pass + 1))
  else
    echo "FAIL $n (K=$k): exit $code, want $want_code$(cmp -s "$TMP/out" "$want_out" || echo ', output differs')"
    fail=$((fail + 1))
  fi
}

for k in 25 9; do
  for p in examples/*.pas; do
    n=$(basename "$p" .pas)
    in=/dev/null; [ -f "examples/$n.in" ] && in="examples/$n.in"
    want=0; [ -f "examples/$n.code" ] && want=$(cat "examples/$n.code")
    check "$n" "$p" $k "examples/$n.out" "$want" "$in"
  done
done

python3 -c "from bench.big import gen; print(gen(140), end='')" > "$TMP/big140.pas"
python3 -m sable "$TMP/big140.pas" -O --k 9 -o "$TMP/big140.py.s" --run </dev/null >"$TMP/big140.out" 2>/dev/null
check big140 "$TMP/big140.pas" 9 "$TMP/big140.out" $? /dev/null

# --list-passes：Python と同じ表（名前、段、説明、走る順）でなければ失敗
if cmp -s <("$BIN" --list-passes) <(python3 -m sable --list-passes); then pass=$((pass + 1))
else echo "FAIL --list-passes differs from Python's"; fail=$((fail + 1))
fi
# --skip：パスを 1 つずつ外したダンプと --stats が Python の --skip のものと違う数（情報だけ）
for n in $("$BIN" --list-passes | cut -d' ' -f1); do
  "$BIN" examples/tour.pas --skip "$n" --dump "$DUMPS" --stats -o "$TMP/skip.s" </dev/null \
    >"$TMP/l.d" 2>"$TMP/l.e"
  python3 -m sable examples/tour.pas --skip "$n" --dump "$DUMPS" --stats -o "$TMP/skip.s" </dev/null \
    >"$TMP/p.d" 2>"$TMP/p.e"
  { cmp -s "$TMP/l.d" "$TMP/p.d" && cmp -s "$TMP/l.e" "$TMP/p.e"; } || differ=$((differ + 1))
done

echo "$pass passed, $fail failed ($differ differ from Python's dumps, .s or --skip: information only)"
[ "$fail" = 0 ]
