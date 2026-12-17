/-
  PyJson：Python の `json.dumps`（既定の区切り `", "`・`": "`）と同じ文字列を書く JSON。
  本：doc/17-sablec.md §10。
  sablec の `--cert`・`--viz` が Python 版と同じバイト列を書くために使う。

  * 文字列は Python と同じく `"`・`\`・`\b\f\n\r\t` とその他の制御文字（`\u00XX`）を逃がす。
    `ascii` なら（Python の既定の `ensure_ascii=True`）ASCII でない文字も `\uXXXX`（16 進は小文字、
    BMP の外はサロゲートの対）にする。
  * 浮動小数点数は Python の `repr(float)`：元の値に読み戻せる最短の 10 進（`1.0`、`1e+16`、`0.0001`）。
  * `fmtG prec x` は Python の `f"{x:.{prec}g}"`（割付けの事象の `cost 3.33`）。

  10 進への丸めは、浮動小数点数のビットから得た正確な有理数の上で行う（偶数への丸め）。
-/

namespace SableC.PyJson

/-- JSON の値。オブジェクトはキーを書いた順に持つ（Python の dict の挿入順）。 -/
inductive Value where
  | null
  | bool (b : Bool)
  | int (n : Int)
  | float (x : Float)
  | str (s : String)
  | arr (xs : Array Value)
  | obj (kvs : Array (String × Value))
  deriving Inhabited

instance : Coe String Value := ⟨.str⟩
instance : Coe Nat Value := ⟨fun n => .int n⟩

/-- 自然数の配列。 -/
def nats (xs : List Nat) : Value := .arr (xs.toArray.map fun (n : Nat) => .int n)

/-- 自然数の対の配列（`[[a, b], ...]`）。 -/
def natPairs (xs : List (Nat × Nat)) : Value := .arr (xs.toArray.map fun (a, b) => .arr #[.int a, .int b])

/-- `none` は `null`。 -/
def optNat : Option Nat → Value
  | some n => .int n
  | none => .null

/-! ## 浮動小数点数の正確な値と 10 進への丸め -/

/-- 正の有限な `x` の正確な値 `m * 2^e`（`m` は仮数、非正規化数も）。 -/
def decompose (x : Float) : Nat × Int :=
  let b := x.toBits.toNat
  let frac := b % 2 ^ 52
  let ex : Nat := (b / 2 ^ 52) % 2 ^ 11
  if ex == 0 then (frac, -1074) else (frac + 2 ^ 52, (ex : Int) - 1075)

/-- 有理数 `num / den`（どちらも正）。 -/
private structure Q where
  num : Nat
  den : Nat

private def Q.ofBin (m : Nat) (e : Int) : Q :=
  if e ≥ 0 then ⟨m * 2 ^ e.toNat, 1⟩ else ⟨m, 2 ^ (-e).toNat⟩

/-- `q * 10^k`。 -/
private def Q.scale10 (q : Q) (k : Int) : Q :=
  if k ≥ 0 then ⟨q.num * 10 ^ k.toNat, q.den⟩ else ⟨q.num, q.den * 10 ^ (-k).toNat⟩

/-- 10 進の指数：`10^X ≤ q < 10^(X+1)` となる X。 -/
private def Q.exp10 (q : Q) : Int := Id.run do
  -- 桁数から見当をつけて、正しくなるまで動かす（高々数回）
  let mut x : Int := (toString q.num).length - (toString q.den).length
  for _ in [0:8] do
    let lo := q.scale10 (-x)          -- q / 10^x
    if lo.num < lo.den then x := x - 1
    else if lo.num ≥ 10 * lo.den then x := x + 1
    else break
  return x

/-- `q` を有効数字 `p` 桁に丸める（偶数への丸め）：`(N, X)` で `q ≈ N * 10^(X - p + 1)`、`10^(p-1) ≤ N < 10^p`。 -/
private def Q.round (q : Q) (p : Nat) : Nat × Int :=
  let x := q.exp10
  let s := q.scale10 ((p : Int) - 1 - x)
  let n := s.num / s.den
  let r := s.num % s.den
  let n := if 2 * r > s.den || (2 * r == s.den && n % 2 == 1) then n + 1 else n
  if n == 10 ^ p then (n / 10, x + 1) else (n, x)

/-- 10 進 `N * 10^q` が、読み戻すと `x = m * 2^e`（正）になるか（最も近い倍精度、同点は偶数の仮数）。 -/
private def roundTrips (m : Nat) (e : Int) (n : Nat) (q : Int) : Bool :=
  -- 比べるものを全て 2^(e-2) を単位とする有理数に：x = 4m、上の中点 = 4m + 2、下の中点 = 4m - 2
  -- （仮数がちょうど 2^52 で正規化数なら、下の隣りとの間は半分なので 4m - 1）
  let hi := 4 * m + 2
  let lo := if m == 2 ^ 52 && e > -1074 then 4 * m - 1 else 4 * m - 2
  -- D / 2^(e-2) = n * 10^q / 2^(e-2) を num / den に
  let d := (Q.ofBin n (2 - e)).scale10 q
  let even := m % 2 == 0
  let aboveLo := d.num > lo * d.den || (even && d.num == lo * d.den)
  let belowHi := d.num < hi * d.den || (even && d.num == hi * d.den)
  aboveLo && belowHi

/-- 数字の列（末尾の 0 を除く）と 10 進の指数 X（`d.ddd × 10^X`）。 -/
private def digits (n : Nat) : String :=
  let s := toString n
  let t := (s.toList.reverse.dropWhile (· == '0')).reverse
  if t.isEmpty then "0" else String.mk t

/-- 指数の部分（`e+16`、`e-05`）。 -/
private def expPart (x : Int) : String :=
  let a := toString x.natAbs
  "e" ++ (if x < 0 then "-" else "+") ++ (if a.length < 2 then "0" ++ a else a)

/-- 数字 `ds`（先頭が 0 でない）と指数 X から、固定小数点で（小数部がなければ小数点なし）。 -/
private def fixed (ds : String) (x : Int) : String :=
  if x < 0 then "0." ++ String.mk (List.replicate (-x - 1).toNat '0') ++ ds
  else
    let k := x.toNat + 1
    if ds.length ≤ k then ds ++ String.mk (List.replicate (k - ds.length) '0')
    else ds.take k ++ "." ++ ds.drop k

/-- 数字と指数から、指数表記で。 -/
private def sci (ds : String) (x : Int) : String :=
  (if ds.length > 1 then ds.take 1 ++ "." ++ ds.drop 1 else ds) ++ expPart x

/-- Python の `repr(x)`。 -/
def floatRepr (x : Float) : String :=
  if x.isNaN then "nan"
  else if x.isInf then (if x < 0 then "-inf" else "inf")
  else
    let neg := x.toBits.toNat ≥ 2 ^ 63
    let sign := if neg then "-" else ""
    let (m, e) := decompose x
    if m == 0 then sign ++ "0.0"
    else
      let q := Q.ofBin m e
      let (n, xx) := Id.run do
        for p in [1:18] do
          let (n, xx) := q.round p
          if roundTrips m e n (xx - p + 1) then return (n, xx)
          -- 仮数がちょうど 2^52 なら上の隙間が下の倍なので、最も近い p 桁が下に外れても
          -- 1 つ上の p 桁が読み戻せることがある（Python は短い方を取る。2^-24 → 5.960464477539063e-08）
          if m == 2 ^ 52 && e > -1074 && roundTrips m e (n + 1) (xx - p + 1) then
            return (if n + 1 == 10 ^ p then ((n + 1) / 10, xx + 1) else (n + 1, xx))
        return q.round 17
      let ds := digits n
      -- 'r' の書式：小数点の位置 decpt = X + 1 が (-4, 16] なら固定小数点
      let body := if xx + 1 ≤ -4 || xx + 1 > 16 then sci ds xx
        else
          let s := fixed ds xx
          if s.contains '.' then s else s ++ ".0"
      sign ++ body

/-- Python の `f"{x:.{prec}g}"`（`#` なし：末尾の 0 と小数点を落とす）。 -/
def fmtG (prec : Nat) (x : Float) : String :=
  if x.isNaN then "nan"
  else if x.isInf then (if x < 0 then "-inf" else "inf")
  else
    let p := max prec 1
    let neg := x.toBits.toNat ≥ 2 ^ 63
    let sign := if neg then "-" else ""
    let (m, e) := decompose x
    if m == 0 then sign ++ "0"
    else
      let (n, xx) := (Q.ofBin m e).round p
      let ds := digits n
      sign ++ (if xx < -4 || xx ≥ (p : Int) then sci ds xx else fixed ds xx)

/-! ## 文字列と全体 -/

private def hex4 (n : Nat) : String :=
  let d := "0123456789abcdef".toList
  String.mk ((List.range 4).reverse.map fun i => d[(n / 16 ^ i) % 16]!)

/-- Python の JSON の文字列（引用符つき）。 -/
def quote (s : String) (ascii : Bool) : String := Id.run do
  let mut out := "\""
  for c in s.toList do
    let n := c.toNat
    out := match c with
      | '"' => out ++ "\\\""
      | '\\' => out ++ "\\\\"
      | '\n' => out ++ "\\n"
      | '\r' => out ++ "\\r"
      | '\t' => out ++ "\\t"
      | '\x08' => out ++ "\\b"
      | '\x0c' => out ++ "\\f"
      | _ =>
        if n < 0x20 then out ++ "\\u" ++ hex4 n
        else if ascii && n > 0x7e then
          if n < 0x10000 then out ++ "\\u" ++ hex4 n
          else
            let v := n - 0x10000
            out ++ "\\u" ++ hex4 (0xd800 + v / 0x400) ++ "\\u" ++ hex4 (0xdc00 + v % 0x400)
        else out.push c
  return out.push '"'

/-- `json.dumps(v, ensure_ascii=ascii)`。 -/
partial def Value.render (ascii : Bool) : Value → String
  | .null => "null"
  | .bool b => if b then "true" else "false"
  | .int n => toString n
  | .float x =>
    if x.isNaN then "NaN" else if x.isInf then (if x < 0 then "-Infinity" else "Infinity") else floatRepr x
  | .str s => quote s ascii
  | .arr xs => "[" ++ ", ".intercalate (xs.toList.map (·.render ascii)) ++ "]"
  | .obj kvs => "{" ++ ", ".intercalate (kvs.toList.map fun (k, v) => quote k ascii ++ ": " ++ v.render ascii) ++ "}"

end SableC.PyJson

/-! ## 試験（`lake build` のたびに評価する。値は Python の `repr`） -/

section Tests
open SableC.PyJson
#guard floatRepr (Float.ofBits 0x3E70000000000000) == "5.960464477539063e-08"    -- 2^-24
#guard floatRepr (Float.ofBits 0x0D70000000000000) == "5.858190679279809e-244"
#guard floatRepr (Float.ofBits 0x4AB0000000000000) == "5.986310706507379e+51"
#guard floatRepr (Float.ofBits 0x5300000000000000) == "6.518515124270356e+91"
#guard floatRepr (Float.ofBits 0x43B0000000000000) == "1.152921504606847e+18"    -- 2^60
#guard floatRepr (Float.ofBits 0x0010000000000000) == "2.2250738585072014e-308"  -- 最小の正規化数
#guard floatRepr (Float.ofBits 0x4341C37937E08000) == "1e+16"
#guard floatRepr (Float.ofBits 0x3FB999999999999A) == "0.1"
#guard floatRepr (Float.ofBits 0x3EE4F8B588E368F1) == "1e-05"
#guard floatRepr (Float.ofBits 0x0000000000000001) == "5e-324"
#guard floatRepr (Float.ofBits 0x7FEFFFFFFFFFFFFF) == "1.7976931348623157e+308"
#guard floatRepr 1.0 == "1.0"
#guard floatRepr 3.0 == "3.0"
#guard fmtG 3 (10.0 / 3.0) == "3.33"
end Tests
