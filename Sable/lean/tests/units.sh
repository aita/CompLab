#!/bin/bash
# sablec のユニット（付録 B §1、doc/14・doc/17 §8）の振る舞いの試験。Python（python3 -m sable）と、
# -O0 と -O の両方で比べる（以下の全てを OPT=-O0 と OPT=-O で 1 回ずつ）。
#   1. examples/units の各プログラムを K = 25 と K = 9 でコンパイルし、書かれた .s（プログラムと
#      ユニットごと）の名前の集合が Python と同じか。実行形式にして qemu で走らせ、.out と .code に合うか。
#   2. examples/units の各ファイル（プログラムもユニットも）を -c で、ユニットは -c なしでも、
#      同じく比べる。
#   3. lean/tests/units/*/ の各 .pas（main.pas と、ユニットのファイルも根として）を、-c ありとなしで：
#      終了コード、標準エラー（誤りのメッセージとその順序、ファイル名）、書かれた .s の名前が同じか。
#      inc/ があれば -I inc、args があればその -I を足す。
#   また 1. の各プログラムの --emit-quad の JSON（前半の出力。機械語ではない）が、JSON の値として
#   Python と同じか（違えば失敗）。
# .s の中身が Python と違うものは、失敗にせず数だけ知らせる（sablec の .s は Python とバイト単位で
# 同じでなくてよい。同じ振る舞いであればよい）。
# 使い方：bash lean/tests/units.sh   （Sable/ からでも、どこからでも。lake build sablec 済み）
set -u
here=$(cd "$(dirname "$0")/.." && pwd)        # lean/
root=$(cd "$here/.." && pwd)                   # Sable/
BIN="$here/.lake/build/bin/sablec"
[ -x "$BIN" ] || { echo "build it first: (cd lean && lake build sablec)"; exit 2; }
cd "$root"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0; fail=0; differ=0

# 両方でコンパイルして比べる。引数：名前 ソース [オプション...]
#   成功なら $work/L と $work/P に .s が残る
compare() {
  local name=$1 src=$2 f; shift 2
  rm -rf "$work/L" "$work/P"; mkdir -p "$work/L" "$work/P"
  "$BIN" "$src" $OPT -o "$work/L/out.s" "$@" < /dev/null > "$work/L.stdout" 2> "$work/L.err"; local lc=$?
  python3 -m sable "$src" $OPT -o "$work/P/out.s" "$@" < /dev/null > "$work/P.stdout" 2> "$work/P.err"; local pc=$?
  sed -i "s/^sablec: /sable: /" "$work/L.err"     # sablec の自分の文は "sablec:"、Python は "sable:"
  if [ $lc != $pc ]; then
    echo "FAIL $name $OPT: exit $lc, Python $pc"; head -3 "$work/L.err" "$work/P.err"; fail=$((fail+1)); return 1
  fi
  if ! cmp -s "$work/L.err" "$work/P.err"; then
    echo "FAIL $name $OPT: stderr differs"; diff "$work/L.err" "$work/P.err" | head -6; fail=$((fail+1)); return 1
  fi
  if [ "$(cd "$work/L" && ls)" != "$(cd "$work/P" && ls)" ]; then
    echo "FAIL $name $OPT: wrote $(cd "$work/L" && ls | tr '\n' ' '), Python $(cd "$work/P" && ls | tr '\n' ' ')"
    fail=$((fail+1)); return 1
  fi
  for f in "$work/P"/*.s; do
    [ -e "$f" ] || continue
    cmp -s "$f" "$work/L/$(basename "$f")" || differ=$((differ+1))
  done
  pass=$((pass+1))
  return $lc
}

is_unit() { grep -qi '^[[:space:]]*unit[[:space:]]' "$1"; }

for OPT in -O0 -O; do
# 1. 例題のプログラム：書いた .s の名前、実行、Quad の JSON
for p in examples/units/*.pas; do
  is_unit "$p" && continue
  n=$(basename "$p" .pas)
  for k in 25 9; do
    compare "$n (K=$k)" "$p" --k $k || continue
    in=/dev/null; [ -f "examples/units/$n.in" ] && in="examples/units/$n.in"
    want=0; [ -f "examples/units/$n.code" ] && want=$(cat "examples/units/$n.code")
    if ! python3 -m sable.asm "$work/L"/*.s -o "$work/exe" 2> "$work/asm.err"; then
      echo "FAIL $n (K=$k) $OPT: $(head -3 "$work/asm.err")"; fail=$((fail+1)); continue
    fi
    timeout 20 qemu-riscv64 "$work/exe" < "$in" > "$work/out" 2> /dev/null; code=$?
    if cmp -s "$work/out" "examples/units/$n.out" && [ "$code" = "$want" ]; then
      pass=$((pass+1))
    else
      echo "FAIL $n (K=$k) $OPT: run: exit $code, want $want"; fail=$((fail+1))
    fi
  done
  rm -f "$work/l.json" "$work/p.json"
  "$BIN" "$p" $OPT -o "$work/l.s" --emit-quad "$work/l.json" < /dev/null
  python3 -m sable "$p" $OPT -o "$work/p.s" --emit-quad "$work/p.json" < /dev/null
  if python3 -c "import json, sys; sys.exit(json.load(open(sys.argv[1])) != json.load(open(sys.argv[2])))" \
       "$work/l.json" "$work/p.json" 2> /dev/null; then
    pass=$((pass+1))
  else
    echo "FAIL $n $OPT: --emit-quad JSON differs from Python's"; fail=$((fail+1))
  fi
done

# 2. 例題の各ファイルを -c で。ユニットは -c なしでも（ユニットだけの .s）
for f in examples/units/*.pas; do
  n=$(basename "$f" .pas)
  for k in 25 9; do
    compare "-c $n (K=$k)" "$f" -c --k $k
    if is_unit "$f"; then compare "unit $n (K=$k)" "$f" --k $k; fi
  done
done

# 3. lean/tests/units：誤りと、成功したものの .s の名前
for dir in lean/tests/units/*/; do
  dir=${dir%/}; args=()
  [ -d "$dir/inc" ] && args=(-I "$dir/inc")
  if [ -f "$dir/args" ]; then for a in $(cat "$dir/args"); do
    if [ "$a" == "-I" ]; then args+=(-I); else args+=("$dir/$a"); fi; done; fi
  for f in "$dir"/*.pas; do
    [ -f "$f" ] || continue
    compare "$f" "$f" "${args[@]}"
    compare "-c $f" "$f" -c "${args[@]}"
  done
done
# パスの綴り：Python は pathlib の形で書く（./ や // を除く）
compare "./ path" "./lean/tests/units/implerr//main.pas"
compare "./ path -I" "lean/tests/units/include/./main.pas" -I "./lean/tests/units/include/inc/"
done

echo "units: $pass passed, $fail failed ($differ .s files differ from Python's: information only)"
[ "$fail" == 0 ]
