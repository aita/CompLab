/-
  QuadRead：Quad IR の JSON（`lean/QUAD.md`、Python の `sable/quadjson.py`）を読んで `SableC.Module` にする。
  本：doc/17-sablec.md §1（前半と後半を JSON でつなぐ）。
  -O0 の境界なので φ は無いはず（あれば拒否する）。
-/
import SableC.Quad
import Lean.Data.Json

namespace SableC.QuadRead

open Lean

abbrev R := Except String

private def field (j : Json) (k : String) : R Json :=
  match j.getObjVal? k with
  | .ok v => .ok v
  | .error _ => .error s!"missing field '{k}'"

private def int (j : Json) : R Int :=
  match j.getInt? with
  | .ok v => .ok v
  | .error _ => .error s!"expected an integer, got {j.compress}"

private def nat (j : Json) : R Nat := do
  let v ← int j
  if v < 0 then throw s!"expected a non-negative integer, got {v}"
  return v.toNat

private def str (j : Json) : R String :=
  match j.getStr? with
  | .ok v => .ok v
  | .error _ => .error s!"expected a string, got {j.compress}"

private def arr (j : Json) : R (Array Json) :=
  match j.getArr? with
  | .ok v => .ok v
  | .error _ => .error s!"expected an array, got {j.compress}"

private def opt (j : Json) (f : Json → R α) : R (Option α) :=
  if j.isNull then .ok none else some <$> f j

private def fInt (j : Json) (k : String) : R Int := field j k >>= int
private def fNat (j : Json) (k : String) : R Nat := field j k >>= nat
private def fStr (j : Json) (k : String) : R String := field j k >>= str

private def operand (j : Json) : R Operand :=
  match j.getObjVal? "imm" with
  | .ok v => .imm <$> int v
  | .error _ => .temp <$> nat j

private def fOpnd (j : Json) (k : String) : R Operand := field j k >>= operand

private def op (s : String) : R Op :=
  match Op.ofSpelling? s with
  | some o => .ok o
  | none => .error s!"unknown operator '{s}'"

private def width (j : Json) : R Nat := do
  let w ← fNat j "width"
  if w != 1 && w != 8 then throw s!"width {w}"
  return w

private def quad (j : Json) : R Quad := do
  match ← fStr j "k" with
  | "bin" => return .bin (← fNat j "dst") (← op (← fStr j "op")) (← fOpnd j "a") (← fOpnd j "b")
  | "copy" => return .copy (← fNat j "dst") (← fOpnd j "src")
  | "load" => return .load (← fNat j "dst") (← fNat j "base") (← fInt j "off") (← width j)
  | "store" => return .store (← fNat j "base") (← fInt j "off") (← fOpnd j "src") (← width j)
  | "frameaddr" => return .frameAddr (← fNat j "dst") (← opt (← field j "slot") nat) (← opt (← field j "base") nat)
  | "addr" => return .addr (← fNat j "dst") (← fStr j "sym")
  | "call" =>
    let args ← (← arr (← field j "args")).mapM operand
    return .call (← opt (← field j "dst") nat) (← fStr j "fn") args.toList (← opt (← field j "link") operand)
  | "check" => return .check (← fNat j "code") (← op (← fStr j "rel")) (← fOpnd j "a") (← fOpnd j "b")
  | "phi" => throw "phi in Quad JSON: the back end expects code before SSA"
  | k => throw s!"unknown quad kind {k}"

private def term (j : Json) : R Term := do
  match ← fStr j "k" with
  | "branch" => return .branch (← op (← fStr j "rel")) (← fOpnd j "a") (← fOpnd j "b") (← fNat j "then") (← fNat j "else")
  | "jump" => return .jump (← fNat j "target")
  | "ret" => return .ret (← opt (← field j "value") operand)
  | k => throw s!"unknown terminator kind {k}"

private def block (j : Json) : R Block := do
  if let .ok ps := j.getObjVal? "phis" then
    if !(← arr ps).isEmpty then throw "phi in Quad JSON: the back end expects code before SSA"
  let body ← (← arr (← field j "body")).mapM quad
  return { id := ← fNat j "id", body, term := ← term (← field j "term") }

private def slot (j : Json) : R Slot := do
  let a ← arr j
  if a.size != 4 then throw "slot must be [id, size, align, name]"
  return { id := ← nat a[0]!, size := ← nat a[1]!, align := ← nat a[2]!, name := ← str a[3]! }

private def function (j : Json) : R Function := do
  let name ← fStr j "name"
  try
    return {
      name
      params := (← (← arr (← field j "params")).mapM nat).toList
      link := ← opt (← field j "link") nat
      entry := ← fNat j "entry"
      blocks := ← (← arr (← field j "blocks")).mapM block
      slots := ← (← arr (← field j "slots")).mapM slot
      nextTemp := ← fNat j "next_temp"
      nextBlock := ← fNat j "next_block"
      fregs := ← match j.getObjVal? "fregs" with
        | .ok v => match v.getBool? with
          | .ok b => pure b
          | .error _ => throw "fregs must be a boolean"
        | .error _ => pure false }
  catch e => throw s!"{name}: {e}"

private def data (j : Json) : R Data := do
  let init ← opt (← field j "init") fun a => do
    let bs ← (← arr a).mapM nat
    if bs.any (· > 255) then throw "byte out of range"
    return ByteArray.mk (bs.map (·.toUInt8))
  let ro ← match j.getObjVal? "readonly" with
    | .ok v => match v.getBool? with
      | .ok b => pure b
      | .error _ => throw "readonly must be a boolean"
    | .error _ => pure false
  return { label := ← fStr j "label", size := ← fNat j "size", align := ← fNat j "align", init, readonly := ro }

private def module (j : Json) : R Module := do
  match j.getObjVal? "version" >>= (·.getNat?) with
  | .ok 1 => pure ()
  | _ => throw "Quad JSON version must be 1"
  let bool (v : Json) : R Bool := match v.getBool? with
    | .ok b => pure b
    | .error _ => throw "fsig: a boolean expected"
  -- 実数の引数・結果を持つ手続き（doc/23-real.md）
  let fsig ← match j.getObjVal? "fsig" with
    | .ok (.obj kvs) => kvs.foldM (init := ({} : Std.HashMap String FSig)) fun m k v => do
        let a ← arr v
        if a.size != 2 then throw "fsig: [args, result] expected"
        return m.insert k ((← (← arr a[0]!).mapM bool).toList, ← bool a[1]!)
    | .ok _ => throw "fsig must be an object"
    | .error _ => pure {}
  return { functions := ← (← arr (← field j "functions")).mapM function
           data := ← (← arr (← field j "data")).mapM data
           main := ← fStr j "main"
           fsig }

def parse (text : String) : R Module := do
  module (← Json.parse text)

end SableC.QuadRead
