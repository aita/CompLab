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

# examples/units のプログラム：使うユニットと一緒に読み、全てのモジュールを 1 つにまとめた Quad JSON
# （Python の --emit-quad と同じ merge）を Python の後半で動かす
for src in "$root"/examples/units/*.pas; do
  grep -qiE '^[[:space:]]*program[[:space:]]' "$src" || continue
  name=units/$(basename "$src" .pas)
  json="$work/units.json"
  if ! "$exe" "$src" "$json" 2> "$work/units.err"; then
    echo "FAIL $name: front end rejected it: $(head -3 "$work/units.err")"; fail=$((fail+1)); continue
  fi
  input=/dev/null
  [ -f "${src%.pas}.in" ] && input="${src%.pas}.in"
  want_code=0
  [ -f "${src%.pas}.code" ] && want_code=$(cat "${src%.pas}.code")
  for opt in -O0 -O; do
    got=$(cd "$root" && python3 -m sable "$json" $opt --run < "$input" 2> "$work/units$opt.err"); code=$?
    if [ "$got" == "$(cat "${src%.pas}.out")" ] && [ "$code" == "$want_code" ]; then
      pass=$((pass+1))
    else
      echo "FAIL $name $opt: exit $code (want $want_code)"; head -5 "$work/units$opt.err"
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
check_error realhalt "program p; var x: Real; begin Halt(x); Halt(2.5); Halt(Trunc(x)) end."
check_error dup "program p; var a: Integer; a: Char; procedure a; begin end; begin end."
# 前半の見直しで直したもの（examples にない、誤りになるべきプログラム）
check_error caserange "program p; var x: Integer; begin x := 7; case x of 5..3: ; 7: end end."
check_error strindex "program p; var s: string[10]; c: Char; begin s[11] := 'x'; c := s[0]; c := s[10]; c := s[-1] end."
check_error lvalues $'program p; const Msg = \'hello\'; var p: ^Char; s: string;\nprocedure Q(var c: Char); begin end;\nfunction F: string; begin F := \'a\' end;\nbegin Msg[1] := \'j\'; p := @Msg[1]; Q(Msg[1]); Read(Msg[2]); Inc(Msg[1]); F[1] := \'x\'; Copy(s, 1, 2)[1] := \'y\' end.'
check_error strordinal $'program p; type S = \'ab\'..\'cd\'; var c: Char; a: array[1..3] of Integer;\nbegin case c of \'ab\': ; \'x\': end; a[\'ab\'] := 1; a[\'\'] := 2 end.'
check_error duproutine $'program p;\nprocedure P; begin WriteLn(\'one\') end;\nprocedure P; begin WriteLn(\'two\') end;\nbegin P end.'
check_error fwdmismatch $'program p;\nprocedure Q(x: Integer); forward;\nprocedure Q(x: string; y: Integer); begin end;\nfunction F(n: Integer): Integer; forward;\nprocedure F; begin end;\nfunction G(n: Integer): Integer; forward;\nfunction G: Char; begin end;\nbegin end.'
check_error constparam $'program p; type R = record a: Integer end; PR = ^R;\nprocedure V(var x: Integer); begin end;\nprocedure Q(const k: Integer; const cs: string; const r: R; const pr: PR);\nbegin Inc(k); Dec(k, 2); for k := 1 to 2 do; cs[1] := \'X\'; V(k); Read(k); Str(1, cs); r.a := 1; pr^.a := 2 end;\nbegin end.'
check_error typedconst $'program p; type Sub = 1..5;\nconst b: Byte = 300; s: Sub = 9; ok: Sub = 5; c: \'a\'..\'z\' = \'A\'; a: array[1..2] of Byte = (1, 256);\nbegin end.'
check_error varstring $'program p; var a: string[3]; b: string[200]; c: string;\nprocedure P(var s: string); begin s := \'overflow\' end;\nbegin P(a); P(b); P(c) end.'
check_error setconst $'program p; var s: set of 0..63; g: set of Byte; x: Integer;\nbegin s := [100]; s := [1, 64..70]; g := [300]; if x in s + [64] then; s := [x, 63] end.'
check_error longstr "program p; begin WriteLn('$(printf 'y%.0s' $(seq 256))') end."
check_error longconcat "program p; const A = '$(printf 'a%.0s' $(seq 200))'; B = A + A; begin WriteLn(B) end."
check_error widechar "program p; begin WriteLn('café €') end."
check_error unexpected "program p; begin x := ² end."
check_error unexpected2 "program p; var x: Integer; begin x := € end."
check_error bom $'\xef\xbb\xbfprogram p; begin end.'
check_error nonascii "program p; var é: Integer; begin end."
check_error trailing "program p; begin end. x"
check_error trailing2 "program p; begin end. end."
# バグ 18（16 章）：選択子の型に入らない case ラベル、関数の名前の引数・局所、2 度目の forward
check_error caseconst $'program p; type E = (ea, eb, ec); TS = eb..ec; var b: Byte; s: 1..10; c: Char; x: TS;\nbegin case b of 1: ; 300: ; 255: end; case s of 0..5: ; 11: ; 7..12: end;\ncase c of #0..#255: end; case x of ea: ; ec: end; case b of -1: end end.'
check_error funcname $'program p;\nfunction f(f: Integer): Integer; begin f := 1 end;\nfunction g: Integer; var g: Integer; begin g := 1 end;\nfunction h: Integer; const h = 3; procedure h; begin end; begin end;\nfunction k(a: Integer): Integer; procedure n; var k: Integer; begin k := 2 end; begin k := a end;\nprocedure q(q: Integer); begin end;\nprocedure d(a: Integer; var b, a: Char); begin end;\nbegin end.'
check_error forward2 $'program p; procedure r; forward; procedure r; forward;\nfunction s(x: Integer): Integer; forward; function s(x: Integer): Integer; forward;\nprocedure r; begin end; function s(x: Integer): Integer; begin s := x end; begin end.'
check_error casesemi "program p; var x: Integer; begin case x of 1: ; ; 2: end end."
check_error deep "program p; var x: Integer; begin x := $(printf '(%.0s' $(seq 300))1$(printf ')%.0s' $(seq 300)) end."
check_error deepstmt "program p; begin $(printf 'begin %.0s' $(seq 300))$(printf 'end %.0s' $(seq 300))end."
check_error complex "program p; var x: Integer; begin x := 1$(printf ' + x%.0s' $(seq 1200)) end."
check_error complex2 "program p; var x: Integer; begin x := x$(printf '^%.0s' $(seq 1200)) end."
check_error crlines $'program p;\rvar x: Integer;\r\nbegin\r  x := \'a\'\rend.'
check_error crstring $'program p; begin WriteLn(\'a\rb\') end.'
check_error reprbackslash "program p; begin WriteLn(1) 'a\\b' end."
check_error reprctl $'program p; begin WriteLn(1) \'a\tb\xc2\xa0c\xc3\xa9\' end.'
# ファジングで見つかったもの（doc/22-fuzz.md。tests/fuzz/cases も下で）
check_error bigrecord $'program p; type A = array[1..8000000] of Integer;\n  R1 = record a, b, c, d, e, f, g, h, i: A end;\n  R2 = record a: array[1..60000000] of Byte; b: array[1..7108865] of Byte end;\n  R3 = record a: array[1..60000000] of Byte; b: array[1..7108864] of Byte end;\n  R4 = record r: R1; s: R3 end;\nbegin end.'
check_error longunit "program p; uses $(printf 'a%.0s' $(seq 300)); begin end."
# ユニット：予約語の unit・interface・implementation、見つからない uses、修飾名 U.T（ユニットのファイルが
# ないとき。ユニットを読む試験は lean/tests/units.sh）
check_error kwunit "program p; var unit: Integer; begin unit := 1; WriteLn(unit) end."
check_error kwiface "program p; var interface: Integer; begin end."
check_error kwimpl "program p; procedure implementation; begin end; begin end."
check_error usesmissing "program p; uses a, b; var x: Integer; begin x := 1 end."
check_error usesdup "program p; uses Nowhere, nowhere; begin end."
check_error qualparam "program p; procedure q(a: Integer.Foo); begin end; begin end."
check_error qualvar "program p; var x: Integer.Foo; begin end."
check_error qualptr "program p; type P = ^Integer.Foo; begin end."
check_error qualmore $'program p; type R = record a: x.y; b: array[1..2] of q.r end; var s: set of z.w;\nfunction f(a: x.t): y.u; forward; function f(a: x.t): y.u; begin end; begin end.'
check_error fwdresult $'program p;\nfunction F; begin end;\nfunction G(n: Integer): Integer; forward;\nprocedure P; forward;\nfunction P; begin end;\nfunction K; forward;\nfunction G; begin G := n end;\nbegin end.'
check_error charconcat $'program p; var c: Char; i: Integer; const A = \'a\'; B = A + 1; begin i := c + c; i := c - c end.'
check_error stringtype $'program p; var i: Integer; s: string;\nbegin i := string; s := String(65); i := SizeOf(string[300]); i := High(string[0]); s := string[3] end.'
check_error setconstexpr $'program p; type CS = set of Char; Small = set of 0..63; PI = ^Integer;\nvar c: Char; g: CS; i: Integer;\nconst L = [\'a\'..\'z\']; M = L - [c]; K = g + L; x: CS = [c]; y: Small = L;\n  z: CS = g; p: PI = @i; q: Integer = nil; r: PI = 0; t: Small = [1, 70];\nbegin end.'
check_error setmix $'program p; type Small = set of 0..63; CS = set of Char;\nvar v: Small; w: CS; b: Boolean; c: Char;\nconst JJ = [\'a\'] + [1]; K: CS = [1]; L: Small = [\'a\'..\'c\'];\nbegin v := [\'a\']; w := [1, 2]; v := v + [\'x\']; w := [65] * w; b := v = w; b := w <= [c, \'q\']; w := [\'a\'] + [c]; v := [] end.'
check_error procname $'program p; type R = record Count: Integer end;\nprocedure MyProc(K: Integer); forward;\nfunction Twice(N: Integer): Integer; begin Twice := 2 * N end;\nprocedure myproc(K: Integer); var r: R; begin r.Total := Twice; myproc; K := MYPROC(1) end;\nbegin end.'

# tests/fuzz/cases（ファジングの回帰。doc/22-fuzz.md）：Python が受け付けるものは出力と終了コードを、
# 誤りになるものは診断を Python の前半と比べる
for src in "$root"/tests/fuzz/cases/*.pas; do
  name=fuzz/$(basename "$src" .pas)
  if (cd "$root" && python3 -m sable "$src" -O0 -o "$work/fz.py.s" < /dev/null > /dev/null 2> "$work/fz.py.err"); then
    if ! "$exe" "$src" "$work/fz.json" 2> "$work/fz.err"; then
      echo "FAIL $name: front end rejected it: $(head -3 "$work/fz.err")"; fail=$((fail+1)); continue
    fi
    want=$(cd "$root" && python3 -m sable "$src" -O0 -o "$work/fz.py.s" --run < /dev/null 2>&1); want_code=$?
    got=$(cd "$root" && python3 -m sable "$work/fz.json" -O0 --run < /dev/null 2>&1); code=$?
    if [ "$got" == "$want" ] && [ "$code" == "$want_code" ]; then pass=$((pass+1))
    else echo "FAIL $name: exit $code (want $want_code)"; fail=$((fail+1)); fi
  elif "$exe" "$src" "$work/fz.json" 2> "$work/fz.err"; then
    echo "FAIL $name: accepted"; fail=$((fail+1))
  elif ! diff "$work/fz.err" "$work/fz.py.err" > /dev/null; then
    echo "FAIL $name: diagnostics differ from Python's"; diff "$work/fz.err" "$work/fz.py.err" | head -5; fail=$((fail+1))
  else
    pass=$((pass+1))
  fi
done

echo "front: $pass passed, $fail failed"
[ "$fail" == 0 ]
