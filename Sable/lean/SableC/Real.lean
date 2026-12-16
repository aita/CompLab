/-
  Real：実数（IEEE 754 の binary64、doc/23-real.md）。Quad IR の temp と即値は型を持たないので、
  実数はそのビット列（符号つき 64 ビットの `Int`）で持つ。Python の `quad.py` の `to_real`・`real_bits`・
  `evaluate_real`・`show_real` と、`semant.py` の `real_int`・`real_trunc`・`real_round`。

  四則と平方根と比較だけを機械（Lean の `Float`、C の double）に任せる：どれも IEEE 754 が
  丸めを一つに決めている。10 進から 2 進へ（字句の実数、整数から実数へ）と、Python の `repr` の
  最短の 10 進は、`Nat` の正確な計算で行う（`Float.ofScientific` は正しく丸めるとは限らない）。
-/
namespace SableC.Real

/-- NaN のビット列：作られる NaN はどれもこれ（0x7FF8000000000000）。 -/
def nanBits : Int := 0x7FF8000000000000

/-- 符号なしの 64 ビット。 -/
def u64 (v : Int) : Nat := (v % (2 ^ 64 : Int)).toNat

/-- 符号つき 64 ビットへ。 -/
def s64 (n : Nat) : Int := if n ≥ 2 ^ 63 then (n : Int) - 2 ^ 64 else n

/-- ビット列 `v` の double。 -/
def toFloat (v : Int) : Float := Float.ofBits (UInt64.ofNat (u64 v))

/-- `x` のビット列。NaN はどれも `nanBits`。 -/
def bits (x : Float) : Int := if x.isNaN then nanBits else s64 x.toBits.toNat

/-- NaN か（指数が全部 1 で仮数が 0 でない）。 -/
def isNaN (v : Int) : Bool := (toFloat v).isNaN

/-- 有限か。 -/
def isFinite (v : Int) : Bool := (u64 v >>> 52) % 2048 != 2047

/-- 正の有理数 `n / d`（n > 0）に最も近い double のビット列（偶数への丸め）。
    最大の double を超えて無限大に丸まるなら none。 -/
def ofRatio (n d : Nat) : Option Nat := Id.run do
  if n == 0 then return some 0
  -- q = ⌊n·2^s / d⌋ と余り
  let scaled (s : Int) : Nat × Nat :=
    if s ≥ 0 then let a := n * 2 ^ s.toNat; (a / d, a % d)
    else let b := d * 2 ^ (-s).toNat; (n / b, n % b)
  let k : Int := (n.log2 : Int) - d.log2          -- ⌊log2 (n/d)⌋ は k か k - 1
  let s0 : Int := 52 - k
  let s1 := if (scaled s0).1 < 2 ^ 52 then s0 + 1 else s0
  let e : Int := 52 - s1                           -- n/d ∈ [2^e, 2^(e+1))
  if e > 1023 then return none
  let sub := e < -1022
  let s := if sub then 1074 else s1
  let (q, r) := scaled s
  let den : Nat := if s ≥ 0 then d else d * 2 ^ (-s).toNat
  let q := if 2 * r > den || (2 * r == den && q % 2 == 1) then q + 1 else q
  if sub then return some q                        -- q = 2^52 は最小の正規数
  let (q, e) := if q == 2 ^ 53 then (2 ^ 52, e + 1) else (q, e)
  if e > 1023 then return none
  return some (((e + 1023).toNat <<< 52) + (q - 2 ^ 52))

/-- `m · 10^e` に最も近い double のビット列（m ≥ 0）。無限大になるなら none。 -/
def ofDecimal (m : Nat) (e : Int) : Option Nat :=
  if m == 0 then some 0
  else
    let nd := (Nat.toDigits 10 m).length
    if e + nd - 1 > 309 then none                   -- 10^309 を超える
    else if e + nd < -330 then some 0               -- 10^-330 より小さい：0 に丸まる
    else if e ≥ 0 then ofRatio (m * 10 ^ e.toNat) 1
    else ofRatio m (10 ^ (-e).toNat)

/-- 整数 `n` を double に（偶数への丸め、Python の `float(n)`）。 -/
def ofInt (n : Int) : Int :=
  let b := (ofDecimal n.natAbs 0).getD 0
  if n < 0 then s64 (b + 2 ^ 63) else b

/-- 字句の実数（`1.5`、`2e10`、`1.0E-3`）の double。無限大になるなら none。 -/
def ofLiteral (text : String) : Option Int :=
  let low := text.toLower
  let (mant, ex) := match low.splitOn "e" with
    | [m, x] => (m, if x.startsWith "+" then (x.drop 1).toInt! else x.toInt!)
    | _ => (low, (0 : Int))
  let (ip, fp) := match mant.splitOn "." with
    | [i, f] => (i, f)
    | _ => (mant, "")
  ((ofDecimal (ip ++ fp).toNat! (ex - fp.length)).map fun b => (b : Int))

/-- 有限の正の double の正確な値 `num / den`。 -/
def ratio (v : Int) : Nat × Nat :=
  let u := u64 v % 2 ^ 63
  let ex := u >>> 52
  let fr := u % 2 ^ 52
  let (m, e) : Nat × Int := if ex == 0 then (fr, -1074) else (fr + 2 ^ 52, (ex : Int) - 1075)
  if e ≥ 0 then (m * 2 ^ e.toNat, 1) else (m, 2 ^ (-e).toNat)

/-- `n / d ≥ 10^k` か。 -/
private def atLeastPow10 (n d : Nat) (k : Int) : Bool :=
  if k ≥ 0 then n ≥ d * 10 ^ k.toNat else n * 10 ^ (-k).toNat ≥ d

/-- ⌊log10 (n / d)⌋（n, d > 0）。 -/
private def log10 (n d : Nat) : Int := Id.run do
  let mut k : Int := ((n.log2 : Int) - d.log2) * 30103 / 100000
  for _ in [0:20] do
    if !atLeastPow10 n d k then k := k - 1
    else if atLeastPow10 n d (k + 1) then k := k + 1
    else break
  return k

/-- `n / d · 10^s` を偶数への丸めで整数に。 -/
private def roundScaled (n d : Nat) (s : Int) : Nat :=
  let (a, b) := if s ≥ 0 then (n * 10 ^ s.toNat, d) else (n, d * 10 ^ (-s).toNat)
  let q := a / b
  let r := a % b
  if 2 * r > b || (2 * r == b && q % 2 == 1) then q + 1 else q

/-- 正の有限の double（ビット列 `v`）の最短の 10 進：数字の列（末尾の 0 なし）と小数点の位置
    （x = 0.d1d2... × 10^decpt）。SableOCaml の `Pyfloat.shortest` と同じ道筋：精度 p ごとに、
    正しく丸めた p 桁 d、だめなら d + 1、d - 1 を試す（2 の冪では両隣の間隔が違う）。 -/
def shortest (v : Int) : String × Int := Id.run do
  let (n, d) := ratio v
  let k := log10 n d
  let back (c : Nat) (ex : Int) : Bool := c > 0 && ofDecimal c ex == some (u64 v % 2 ^ 63)
  let mut res : String × Int := ("", 0)
  for p in [1:18] do
    let s : Int := (p : Int) - 1 - k
    let q := roundScaled n d s
    -- %.*e の仮数と指数：丸めで 10^p になれば 1 桁上がる
    let (dg, ex) : Nat × Int := if q == 10 ^ p then (10 ^ (p - 1), -s + 1) else (q, -s)
    let found := [dg, dg + 1, dg - 1].find? (back · ex)
    match found with
    | some c => res := (toString c, ex); break
    | none => if p ≥ 17 then res := (toString dg, ex); break
  let (ds, ex) := res
  let cs := ds.toList
  let kept := (cs.reverse.dropWhile (· == '0')).reverse
  let kept := if kept.isEmpty then ['0'] else kept
  return (String.mk kept, ds.length + ex)

/-- Python の `repr(float)`（`show_real`：NaN は "nan"）。 -/
def repr (v : Int) : String :=
  let u := u64 v
  let neg := u ≥ 2 ^ 63
  let a : Nat := u % 2 ^ 63
  if isNaN v then "nan"
  else if a == 0x7FF0000000000000 then (if neg then "-inf" else "inf")
  else
    let sign := if neg then "-" else ""
    if a == 0 then sign ++ "0.0"
    else
      let (ds, decpt) := shortest a
      let nd : Int := ds.length
      let body :=
        if -4 < decpt && decpt ≤ 16 then
          if decpt ≤ 0 then "0." ++ "".pushn '0' (-decpt).toNat ++ ds
          else if decpt ≥ nd then ds ++ "".pushn '0' (decpt - nd).toNat ++ ".0"
          else (ds.take decpt.toNat) ++ "." ++ (ds.drop decpt.toNat)
        else
          let m := if nd == 1 then ds else (ds.take 1) ++ "." ++ (ds.drop 1)
          let e := decpt - 1
          let es := toString e.natAbs
          m ++ "e" ++ (if e < 0 then "-" else "+") ++ (if es.length < 2 then "0" ++ es else es)
      sign ++ body

/-- 切り捨て（0 へ向かう）：有限の double の整数部。 -/
def truncInt (v : Int) : Int :=
  if !isFinite v then 0 else
  let (n, d) := ratio v
  let q : Int := (n / d : Nat)
  if u64 v ≥ 2 ^ 63 then -q else q

/-- f2i：切り捨て。-2^63 ≤ x < 2^63 の外（と NaN）は -2^63（Python の `real_to_int`）。 -/
def toInt (v : Int) : Int :=
  let x := toFloat v
  if !(-9223372036854775808.0 ≤ x && x < 9223372036854775808.0) then -(2 ^ 63) else truncInt v

/-- 演算子の意味（Python の `evaluate_real`）。`a` と `b` はビット列。 -/
def neg (a : Int) : Int := if isNaN a then nanBits else s64 (u64 a ^^^ 2 ^ 63)
def abs (a : Int) : Int := if isNaN a then nanBits else s64 (u64 a % 2 ^ 63)
def add (a b : Int) : Int := bits (toFloat a + toFloat b)
def sub (a b : Int) : Int := bits (toFloat a - toFloat b)
def mul (a b : Int) : Int := bits (toFloat a * toFloat b)
def div (a b : Int) : Int := bits (toFloat a / toFloat b)
def eq (a b : Int) : Bool := toFloat a == toFloat b
def lt (a b : Int) : Bool := toFloat a < toFloat b
def le (a b : Int) : Bool := toFloat a ≤ toFloat b
def sqrt (a : Int) : Int :=
  let x := toFloat a
  if x ≥ 0 then bits x.sqrt else nanBits

/-- 正規化した値の比較用：無限大か NaN か。 -/
def isInfOrNaN (v : Int) : Bool := !isFinite v

/-- Int(x)：小数部を捨てた実数。0 の符号は残し、NaN・無限大・2^52 以上はそのまま
    （Python の `semant.real_int`）。 -/
def int (v : Int) : Int :=
  if !(toFloat (abs v) < 4503599627370496.0) then v
  else
    let t := truncInt v
    if t == 0 then (if u64 v ≥ 2 ^ 63 then s64 (2 ^ 63) else 0) else ofInt t

/-- Trunc(x)：整数の範囲の外（と NaN）は none（実行時エラー 207）。 -/
def trunc (v : Int) : Option Int :=
  let x := toFloat v
  if !(-9223372036854775808.0 ≤ x && x < 9223372036854775808.0) then none else some (truncInt v)

/-- Round(x)：最も近い整数、半分は 0 から遠い方（Turbo Pascal）。 -/
def round (v : Int) : Option Int :=
  let t := int v
  let f := sub v t
  let one := ofInt 1
  let t := if le 0x3FE0000000000000 f then add t one        -- 0.5 ≤ x - t
    else if le f (-4620693217682128896) then sub t one    -- x - t ≤ -0.5（-0.5 のビット列）
    else t
  trunc t

/-- π の double。 -/
def pi : Int := 0x400921FB54442D18

end SableC.Real
