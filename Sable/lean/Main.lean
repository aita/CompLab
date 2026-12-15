/-
  sable-check：証明書を読み、関数ごとに全ての検査器を走らせる。
  ここで呼ぶ checkRegalloc / checkDom / checkPCopy は、定理の対象そのものである
  （checkRegalloc と checkDom は、仕様と等しいことを証明した速い版に `@[csimp]` で置き換えて
  コンパイルされる）。SSA は速い版 checkSSAF を呼ぶ。受理すれば checkSSA も受理する
  （`checkSSAF_sound`）。
-/
import SableProof
import SableProof.Cert

open Lean Sable

/-- 失敗した検査の名前（理由）を並べる。判定そのものは `check*` が行う。 -/
def reasons (cs : List (String × Bool)) : String :=
  ", ".intercalate ((cs.filter (fun c => !c.2)).map (·.1))

/-- 診断用（判定には使わない）：最初に問題のある命令の位置。 -/
def regallocDiag (c : RegallocCert) : String :=
  let pa := c.instrs.toArray
  let la := c.liveOut.toArray
  let lm := labelMap c.instrs
  let col := colorFast (firstMap c.color)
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

/-- 検査一つの結果を 1 行に書く。 -/
def report (name check : String) (ok : Bool) (why : Unit → String) : IO Bool := do
  if ok then
    IO.println s!"{name} {check} ok"
  else
    IO.println s!"{name} {check} FAIL: {why ()}"
  return ok

/-- 関数一つの証明書の全ての検査。 -/
def checkFunction (j : Json) : IO Bool := do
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

/-- `sable-check cert.json` -/
def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let text ← IO.FS.readFile path
    match Json.parse text with
    | .error e =>
      IO.eprintln s!"sable-check: JSON parse error: {e}"
      return 1
    | .ok j =>
      match (Cert.field j "version" >>= Cert.nat), (Cert.field j "functions" >>= Cert.arr) with
      | .ok 1, .ok fs =>
        let mut ok := true
        for f in fs do
          ok := (← checkFunction f) && ok
        return if ok then 0 else 1
      | .ok 1, .error e =>
        IO.eprintln s!"sable-check: {e}"
        return 1
      | .ok v, _ =>
        IO.eprintln s!"sable-check: unsupported version {v}"
        return 1
      | .error e, _ =>
        IO.eprintln s!"sable-check: {e}"
        return 1
  | _ =>
    IO.eprintln "usage: sable-check <cert.json>"
    return 2
