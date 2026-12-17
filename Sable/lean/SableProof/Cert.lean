/-
  Cert：証明書の JSON を検査器の型に読み込む。この構文解析は証明しない（信頼の基盤に入る）。
  本：doc/11-lean.md §1、§8（信頼の基盤）。
-/
import Lean.Data.Json
import SableProof.Coloring
import SableProof.SSA
import SableProof.PCopy

namespace Sable.Cert

open Lean

abbrev P := Except String

def field (j : Json) (k : String) : P Json :=
  match j.getObjVal? k with
  | .ok v => .ok v
  | .error _ => .error s!"missing field '{k}'"

def optField (j : Json) (k : String) : Option Json :=
  match j.getObjVal? k with
  | .ok Json.null => none
  | .ok v => some v
  | .error _ => none

def arr (j : Json) : P (List Json) := do
  let a ← j.getArr?
  return a.toList

def nat (j : Json) : P Nat := j.getNat?

def nats (j : Json) : P (List Nat) := do (← arr j).mapM nat

def pair (j : Json) : P (Json × Json) := do
  match ← arr j with
  | [a, b] => return (a, b)
  | _ => throw "expected a pair [a, b]"

def natPair (j : Json) : P (Nat × Nat) := do
  let (a, b) ← pair j
  return (← nat a, ← nat b)

def natPairs (j : Json) : P (List (Nat × Nat)) := do (← arr j).mapM natPair

def natsD (j : Json) (k : String) : P (List Nat) :=
  match optField j k with
  | some v => nats v
  | none => .ok []

def instr (j : Json) : P Instr := do
  let kind ← (← field j "kind").getStr?
  match kind with
  | "label" => return .label (← (← field j "label").getStr?)
  | "oper" =>
    let slot ← match optField j "slot" with
      | none => pure none
      | some v => do pure (some (← nat v))
    -- スロットは asm の一部として読む（`Sable.slotAsm`）
    let asm := Sable.slotAsm (← (← field j "asm").getStr?) slot
    let jumps ← match optField j "jumps" with
      | none => pure none
      | some v => do
        let ls ← (← arr v).mapM (·.getStr?)
        pure (some ls)
    return .oper asm (← natsD j "defs") (← natsD j "uses") jumps
  | "move" =>
    let asm ← (← field j "asm").getStr?
    match ← natsD j "defs", ← natsD j "uses" with
    | [d], [s] => return .move asm d s
    | _, _ => throw "move must have exactly one def and one use"
  | k => throw s!"unknown instruction kind '{k}'"

def rematEntry (j : Json) : P RematEntry := do
  return {
    temp := ← nat (← field j "temp")
    orig := ← instr (← field j "def")
    copies := ← nats (← field j "copies") }

def regalloc (j : Json) : P RegallocCert := do
  return {
    allocatable := ← nats (← field j "allocatable")
    instrs := ← (← arr (← field j "instrs")).mapM instr
    liveOut := ← (← arr (← field j "live_out")).mapM nats
    color := ← natPairs (← field j "color")
    result := ← (← arr (← field j "result")).mapM instr
    target := ← match optField j "target" with
      | some t => t.getStr?
      | none => pure "riscv64"
    remat := ← match optField j "remat" with
      | some v => do (← arr v).mapM rematEntry
      | none => pure []
    physical := ← match optField j "physical" with
      | some v => nat v
      | none => pure 32
    classes := ← match optField j "classes" with
      | some v => do (← arr v).mapM nats
      | none => pure []
    removed := ← natsD j "removed"
    input := ← match optField j "input" with
      | some v => do pure (some (← (← arr v).mapM instr))
      | none => pure none }

def succEntry (j : Json) : P (Nat × List Nat) := do
  let (a, b) ← pair j
  return (← nat a, ← nats b)

def dom (j : Json) : P DomCert := do
  return {
    entry := ← nat (← field j "entry")
    succ := ← (← arr (← field j "succ")).mapM succEntry
    idom := ← natPairs (← field j "idom") }

def phi (j : Json) : P Phi := do
  return { dst := ← nat (← field j "dst"), args := ← natPairs (← field j "args") }

def sinstr (j : Json) : P SInstr := do
  return { defs := ← natsD j "defs", uses := ← natsD j "uses" }

def sblock (j : Json) : P SBlock := do
  let term ← field j "term"
  let phis ← match optField j "phis" with
    | some v => do (← arr v).mapM phi
    | none => pure []
  let body ← match optField j "body" with
    | some v => do (← arr v).mapM sinstr
    | none => pure []
  return {
    id := ← nat (← field j "id")
    phis := phis
    body := body
    termUses := ← natsD term "uses"
    termSucc := ← natsD term "succ" }

def ssa (j : Json) : P SSACert := do
  return {
    entry := ← nat (← field j "entry")
    params := ← natsD j "params"
    blocks := ← (← arr (← field j "blocks")).mapM sblock
    idom := ← natPairs (← field j "idom") }

def pcopy (j : Json) : P PCopyCert := do
  return {
    parallel := ← natPairs (← field j "parallel")
    fresh := ← nat (← field j "fresh")
    seq := ← natPairs (← field j "seq") }

end Sable.Cert
