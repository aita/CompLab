#!/bin/bash
# Lean 版の前半（sablec-front）の試験。
#   examples/*.pas を Lean の前半で Quad JSON にし、Python の後半（-O0 と -O）で動かして
#   出力（X.out）と終了コード（X.code、なければ 0）を比べる。誤りのあるプログラムが誤りになることも見る。
# 使い方：bash lean/tests/front.sh（PATH に lake があれば先に sablec-front を作る）
set -u
here=$(cd "$(dirname "$0")/.." && pwd)        # lean/
root=$(cd "$here/.." && pwd)                   # Sable/
exe="$here/.lake/build/bin/sablec-front"
if command -v lake > /dev/null; then
  (cd "$here" && lake build sablec-front > /dev/null) || { echo "build of sablec-front failed"; exit 1; }
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0; fail=0

for src in "$root"/examples/*.pas; do
  name=$(basename "$src" .pas)
  json="$work/$name.json"
  if ! "$exe" "$src" "$json" 2> "$work/$name.err"; then
    echo "FAIL $name: front end rejected it: $(head -3 "$work/$name.err")"; fail=$((fail+1)); continue
  fi
  input=/dev/null
  [ -f "$root/examples/$name.in" ] && input="$root/examples/$name.in"
  want_code=0
  [ -f "$root/examples/$name.code" ] && want_code=$(cat "$root/examples/$name.code")
  for opt in -O0 -O; do
    got=$(cd "$root" && python3 -m sable "$json" $opt --run < "$input" 2> "$work/$name$opt.err"); code=$?
    if [ "$got" == "$(cat "$root/examples/$name.out")" ] && [ "$code" == "$want_code" ]; then
      pass=$((pass+1))
    else
      echo "FAIL $name $opt: exit $code (want $want_code)"; head -5 "$work/$name$opt.err"
      diff <(echo "$got") "$root/examples/$name.out" | head -5
      fail=$((fail+1))
    fi
  done
done

# lean/tests/front/*.pas：Python の前半＋後半（-O0）と同じ出力・終了コードになること
for src in "$here"/tests/front/*.pas; do
  name=$(basename "$src" .pas)
  json="$work/$name.json"
  input=/dev/null
  [ -f "${src%.pas}.in" ] && input="${src%.pas}.in"
  if ! "$exe" "$src" "$json" 2> "$work/$name.err"; then
    echo "FAIL front/$name: front end rejected it: $(head -3 "$work/$name.err")"; fail=$((fail+1)); continue
  fi
  want=$(cd "$root" && python3 -m sable "$src" -O0 -o "$work/$name.py.s" --run < "$input" 2>&1); want_code=$?
  for opt in -O0 -O; do
    got=$(cd "$root" && python3 -m sable "$json" $opt --run < "$input" 2>&1); code=$?
    if [ "$got" == "$want" ] && [ "$code" == "$want_code" ]; then
      pass=$((pass+1))
    else
      echo "FAIL front/$name $opt: exit $code (want $want_code)"
      diff <(echo "$got") <(echo "$want") | head -5
      fail=$((fail+1))
    fi
  done
done

# 誤りのあるプログラム：前半が誤り（終了コード 1）を返し、診断が Python の前半と同じであること
check_error() {   # 名前 ソース
  printf '%s\n' "$2" > "$work/bad.pas"
  if "$exe" "$work/bad.pas" "$work/bad.json" 2> "$work/bad.err"; then
    echo "FAIL error/$1: accepted"; fail=$((fail+1)); return
  fi
  (cd "$root" && python3 -m sable "$work/bad.pas" -o "$work/bad.s" 2> "$work/bad.py.err")
  if ! diff "$work/bad.err" "$work/bad.py.err" > /dev/null; then
    echo "FAIL error/$1: diagnostics differ from Python's"; diff "$work/bad.err" "$work/bad.py.err"; fail=$((fail+1))
  elif ! [ -s "$work/bad.err" ]; then
    echo "FAIL error/$1: no message"; fail=$((fail+1))
  else
    pass=$((pass+1))
  fi
}
check_error undeclared "program p; begin x := 1 end."
check_error assign "program p; var a: Integer; begin a := 'x' end."
check_error aggregate "program p; var a: Integer; begin a := (1, 2) + 3 end."
check_error const "program p; const c = 1; begin c := 2 end."
check_error cond "program p; begin if 1 then end."
check_error syntax "program p; begin writeln(1) writeln(2) end."
check_error lexer "program p; begin writeln('abc) end."
check_error charcode "program p; begin writeln(#300) end."
check_error hex "program p; var a: Integer; begin a := $ end."
check_error real "program p; var a: Integer; begin a := / 2 end."
check_error count "program p; const a: array[1..3] of Integer = (1, 2); begin end."
check_error sorted $'program p;\nvar a: Integer;\nbegin x := 1; y := 2;\n  z := 3; a := true; WriteLn(a div 0) end.'
check_error types $'program p;\ntype C = (Red, Green); R = record a, a: Integer end; P = ^Q;\nvar c: C; s: set of 0..300; r: R; arr: array[1..3] of Integer;\nbegin c := 1; arr[5] := 0; r.b := 1; c := Red + Green end.'
check_error routines $'program p;\nprocedure q(var x: Integer); begin end;\nfunction f(a: Integer): Integer; begin f := a end;\nbegin q(1); q; f(1); x := f; break; Inc(3); WriteLn(f(1, 2)) end.'
check_error builtins $'program p;\nvar s: string; i: Integer; c: Char;\nbegin Str(s, i); i := Length(i); c := Chr(c); i := Ord(s); Read(1); New(i);\n  case i of 1: ; 1..2: ; \'a\': end; for c := 1 to 2 do; with i do end.'
check_error hexchar "program a; begin writeln(#\$) end."
check_error untyped "program a; const P = (1, 2); begin end."
check_error constparam "program a; procedure q(const c: Integer); begin c := 1 end; begin q(2) end."
check_error realdiv "program p; var a: Integer; begin a := 1 / 2 end."
check_error dup "program p; var a: Integer; a: Char; procedure a; begin end; begin end."

echo "front: $pass passed, $fail failed"
[ "$fail" == 0 ]
