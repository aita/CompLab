/-
  Check：証明書（JSON の文字列）の全ての関数に全ての検査器を走らせる。sable-check（`Main.lean`）と、
  本：doc/11-lean.md §1、doc/17-sablec.md §10（`--verify`）。
  `sablec --verify`（同じ証明書をその場で検査する）が使う。
  ここで呼ぶ checkRegalloc / checkDom / checkPCopy は、定理の対象そのものである
  （checkRegalloc と checkDom は、仕様と等しいことを証明した速い版に `@[csimp]` で置き換えて
  コンパイルされる）。SSA は速い版 checkSSAF を呼ぶ。受理すれば checkSSA も受理する
  （`checkSSAF_sound`）。
-/
import SableProof.Cert
import SableProof.Dom
import SableProof.SSAFast

namespace Sable.Check

open Lean

/-- 失敗した検査の名前（理由）を並べる。判定そのものは `check*` が行う。 -/
def reasons (cs : List (String × Bool)) : String :=
  ", ".intercalate ((cs.filter (fun c => !c.2)).map (·.1))

/-- 診断用（判定には使わない）：最初に問題のある命令の位置。 -/
def regallocDiag (c : RegallocCert) : String :=
  let pa := c.instrs.toArray
  let la := c.liveOut.toArray
  let lm := labelMap c.instrs
  let col := colorFast c.physical (firstMap c.color)
  let badLive := (List.range pa.size).find? fun i =>
    let s := setOf ((la[i]?).getD [])
    !((succsF pa lm i).all fun j => (liveInF pa la j).all fun x => s.contains x)
  let badInt := (List.range pa.size).find? fun i =>
    match pa[i]? with
    | some ins => !interfOk col ins ((la[i]?).getD [])
    | none => false
  let s1 := match badLive with | some i => s!" [liveness first fails at instr {i}]" | none => ""
  let s2 := match badInt with | some i => s!" [interference first fails at instr {i}]" | none => ""
  s1 ++ s2

/-- 検査の結果の行（標準出力に書くもの）。 -/
abbrev CheckM := StateM (Array String)

/-- 検査一つの結果を 1 行に書く。 -/
def report (name check : String) (ok : Bool) (why : Unit → String) : CheckM Bool := do
  if ok then
    modify (·.push s!"{name} {check} ok")
  else
    modify (·.push s!"{name} {check} FAIL: {why ()}")
  return ok

/-- 関数一つの証明書の全ての検査。 -/
def checkFunction (j : Json) : CheckM Bool := do
  let name := match (Cert.field j "name") >>= (·.getStr?) with
    | .ok n => n
    | .error _ => "<anonymous>"
  let mut ok := true
  -- dom
  if let some dj := Cert.optField j "dom" then
    match Cert.dom dj with
    | .error e => ok := (← report name "dom" false fun _ => s!"parse error: {e}") && ok
    | .ok d => ok := (← report name "dom" (checkDom d) fun _ => reasons (domChecks d)) && ok
  -- ssa
  if let some sj := Cert.optField j "ssa" then
    match Cert.ssa sj with
    | .error e => ok := (← report name "ssa" false fun _ => s!"parse error: {e}") && ok
    | .ok s => ok := (← report name "ssa" (checkSSAF s) fun _ => reasons (ssaChecksF s)) && ok
  -- pcopies
  if let some pj := Cert.optField j "pcopies" then
    match Cert.arr pj >>= (·.mapM Cert.pcopy) with
    | .error e => ok := (← report name "pcopy" false fun _ => s!"parse error: {e}") && ok
    | .ok ps =>
      let bad := (List.range ps.length).zip ps |>.filter (fun (_, p) => !checkPCopy p)
      ok := (← report name "pcopy" bad.isEmpty fun _ =>
        "; ".intercalate (bad.map fun (i, p) => s!"#{i}: {reasons (pcopyChecks p)}")) && ok
  -- regalloc（常にある）
  match Cert.field j "regalloc" >>= Cert.regalloc with
  | .error e => ok := (← report name "regalloc" false fun _ => s!"parse error: {e}") && ok
  | .ok r =>
    ok := (← report name "regalloc" (checkRegalloc r)
      fun _ => reasons (regallocChecks r) ++ regallocDiag r) && ok
  return ok

/-- 検査の結果：標準出力の行、標準エラーの行、終了コード（0 は全て受理）。 -/
structure Outcome where
  out : Array String := #[]
  err : Array String := #[]
  code : UInt32 := 0

/-- 証明書の文字列を検査する（`sable-check cert.json` がファイルの中身に対してすること）。 -/
def run (text : String) : Outcome :=
  match Json.parse text with
  | .error e => { err := #[s!"sable-check: JSON parse error: {e}"], code := 1 }
  | .ok j =>
    match (Cert.field j "version" >>= Cert.nat), (Cert.field j "functions" >>= Cert.arr) with
    | .ok 1, .ok fs =>
      let (ok, out) := (fs.foldlM (fun ok f => return (← checkFunction f) && ok) true).run #[]
      { out, code := if ok then 0 else 1 }
    | .ok 1, .error e => { err := #[s!"sable-check: {e}"], code := 1 }
    | .ok v, _ => { err := #[s!"sable-check: unsupported version {v}"], code := 1 }
    | .error e, _ => { err := #[s!"sable-check: {e}"], code := 1 }

end Sable.Check
