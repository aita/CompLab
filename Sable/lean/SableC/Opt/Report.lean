/-
  Report：`--cert` の証明書と `--viz` の記録を、Python 版と同じ JSON の値にする。
  本：doc/17-sablec.md §10、記録の再生は doc/10-viz.md、証明書は doc/11-lean.md。
    証明書：Python の `ssa/dom.dom_cert`・`ssa/build.ssa_cert`・`ssa/destruct.destruct` の返す形・
            `regalloc.certificate`（"target" も）。検査器 `sable-check` がそのまま読む。
    記録  ：Python の `trace.dom_trace` と `trace.regalloc_trace`（`viz/viewer.html` が再生する）。
  どれも値を作るだけで、文字列にするのは `PyJson.Value.render`。
-/
import SableC.PyJson
import SableC.Regalloc
import SableC.Opt.Dom
import SableProof.SSA
import SableProof.PCopy

namespace SableC.Opt.Report

open PyJson Std

/-! ## 証明書 -/

/-- 支配木の証明書（Python の `dom_cert`）。 -/
def dom (c : Sable.DomCert) : Value :=
  .obj #[("entry", (c.entry : Nat)), ("succ", .arr (c.succ.toArray.map fun (b, ss) => .arr #[(b : Nat), nats ss])),
         ("idom", natPairs c.idom)]

/-- 厳格 SSA の証明書（Python の `ssa_cert`）。 -/
def ssa (c : Sable.SSACert) : Value :=
  let block (b : Sable.SBlock) : Value := .obj #[
    ("id", (b.id : Nat)),
    ("phis", .arr (b.phis.toArray.map fun p => .obj #[("dst", (p.dst : Nat)), ("args", natPairs p.args)])),
    ("body", .arr (b.body.toArray.map fun i => .obj #[("defs", nats i.defs), ("uses", nats i.uses)])),
    ("term", .obj #[("uses", nats b.termUses), ("succ", nats b.termSucc)])]
  .obj #[("entry", (c.entry : Nat)), ("params", nats c.params), ("blocks", .arr (c.blocks.toArray.map block)),
         ("idom", natPairs c.idom)]

/-- 並列コピーの証明書（Python の `destruct` の返すもの）。 -/
def pcopy (c : Sable.PCopyCert) : Value :=
  .obj #[("parallel", natPairs c.parallel), ("fresh", (c.fresh : Nat)), ("seq", natPairs c.seq)]

/-- 命令 1 つ（Python の `instr_json`）。 -/
def instr : Sable.Instr → Value
  | .label l => .obj #[("kind", "label"), ("label", l)]
  | .move a d s => .obj #[("kind", "move"), ("asm", a), ("defs", nats [d]), ("uses", nats [s]), ("jumps", .null)]
  | .oper a d s js => .obj #[("kind", "oper"), ("asm", a), ("defs", nats d), ("uses", nats s),
      ("jumps", match js with | some ls => .arr (ls.toArray.map .str) | none => .null)]

/-- 命令 1 つ（Python の `instr_json`）。スロットのある oper は `slot` も書く。 -/
def asmInstr : Assem.Instr → Value
  | .oper a d s js sl =>
    let base : Array (String × Value) := #[("kind", .str "oper"), ("asm", .str a), ("defs", nats d),
      ("uses", nats s), ("jumps", match js with | some ls => .arr (ls.toArray.map .str) | none => .null)]
    .obj (base ++ (match sl with | some n => #[("slot", .int n)] | none => #[]))
  | i => instr i.toMach

/-- 割付けの結果から、その証明書（Python の `regalloc.certificate`。スロットは `Regalloc.slotNumbers` の番号。Back と Pipeline が検査した
    `Regalloc.certificate` と同じものを、スロットつきで書く）。 -/
def regallocOf (r : Regalloc.Result) (colours : List Temp) : Value :=
  let sm := Regalloc.slotNumbers (r.code ++ r.input)
  let asmInstr (i : Assem.Instr) := asmInstr (Regalloc.numberSlot sm i)
  let remat := r.remat.map fun (t, o, cs) =>
    Value.obj #[("temp", .int t), ("def", asmInstr o), ("copies", nats cs.toList)]
  let alloc := if r.classes.isEmpty then colours else r.classes.foldr (· ++ ·) []
  let fields : Array (String × Value) := #[("allocatable", nats alloc), ("instrs", .arr (r.code.map asmInstr)),
         ("live_out", .arr ((Liveness.liveness r.code).map fun s => nats s.toList)),
         ("color", natPairs r.colour.toList),
         ("result", .arr ((Regalloc.applyColour r.code r.colour).map asmInstr)), ("target", .str "riscv64")]
  .obj (fields ++ (if remat.isEmpty then #[] else #[("remat", .arr remat)]) ++
    (if r.removed.isEmpty then #[] else #[("removed", nats r.removed.toList)]) ++
    #[("input", .arr (r.input.map asmInstr))] ++
    (if r.phys == 32 then #[] else #[("physical", .int r.phys)]) ++
    (if r.classes.isEmpty then #[] else #[("classes", .arr (r.classes.toArray.map fun c => nats c))]))

/-! ## 記録（`--viz`） -/

/-- 支配木の計算の結果（Python の `dom_trace`）。`f` は SSA にした関数、`d` はその前に求めた支配木。 -/
def domTrace (f : Fn) (d : DomInfo) : Value :=
  let block (b : BlockId) : Value :=
    let x := f.blk b
    let code := x.phis.map showPhi ++ x.body.map showQuad ++ #[showTerm x.term]
    .obj #[("id", (b : Nat)), ("code", .arr (code.map .str)), ("succ", nats (successors x.term))]
  .obj #[("entry", (f.entry : Nat)), ("rpo", nats d.rpo.toList), ("blocks", .arr (d.rpo.map block)),
         ("idom", .obj ((d.rpo.filter (· != f.entry)).map fun b => (toString b, .int (d.idom.getD b b)))),
         ("frontier", .obj (d.rpo.map fun b =>
           (toString b, nats ((d.frontier.getD b {}).toArray.qsort (· < ·)).toList)))]

/-- 事象 1 つ：`[kind, node, other, note]`。 -/
private def event (e : Regalloc.Event) : Value :=
  .arr #[.str e.kind, optNat e.node, optNat e.other, .str e.note]

/-- Build の直後のグラフ（Python の `regalloc_trace` が整えた `snapshot`）。 -/
private def graph (g : Regalloc.Snapshot) : Value :=
  .obj #[("nodes", nats g.nodes.toList), ("edges", natPairs g.edges.toList),
         ("precolored", .obj (g.precolored.map fun (n, rs) => (toString n, nats rs.toList))),
         ("moves", natPairs g.moves.toList),
         ("cost", .obj (g.cost.map fun (n, c) => (toString n, .float c))),
         ("K", (g.K : Nat)), ("colours", nats g.colours)]

/-- 色の表の順（Python の `irc.color` の挿入の順に近く）：最後の回で色を選んだ順、次に併合された
    temp を併合した順に（重複なし）。 -/
private def colourOrder (events : Array Regalloc.Event) : Array Nat :=
  let selected := events.filterMap fun e => if e.kind == "select" then e.node else none
  let merged := events.filterMap fun e =>
    if e.kind == "coalesce" && e.note != "same" then e.other else none
  selected ++ (OrderedSet.ofArray merged).toArray

/-- 割付けの記録（Python の `regalloc_trace`）。`selected` は選んだ命令列（割付けの前）。 -/
def regallocTrace (r : Regalloc.Result) : Value :=
  let cm : HashMap Temp Temp := r.colour.foldl (fun m (t, c) => m.insert t c) {}
  let last := if r.lastEvents.isEmpty then #[(r.traceRounds.back?.map (·.1)).getD #[]] else r.lastEvents
  let colour := (last.foldl (fun a e => a ++ colourOrder e) #[]).filterMap fun t =>
    (cm.get? t).map fun (c : Nat) => (toString t, Value.int c)
  let fmt (i : Assem.Instr) := Assem.formatInstr i (phys := r.phys)
  .obj (#[("names", .arr ((Assem.NAMES ++ (if r.phys > 32 then Assem.FNAMES else #[])).map .str)),
         ("rounds", .arr (r.traceRounds.map fun (evs, g) =>
           .obj (#[("events", .arr (evs.map event))] ++ (match g with | some g => #[("graph", graph g)] | none => #[])))),
         ("code", .arr (r.code.map fun i => .str (fmt i))),
         ("live_out", .arr ((Liveness.liveness r.code).map fun s => nats s.toList)),
         ("colour", .obj colour),
         ("final", .arr ((Regalloc.applyColour r.code r.colour).map fun i => .str (fmt i))),
         ("spilled", nats r.spilled.toList)] ++
    (if r.phys == 32 then #[] else #[("physical", .int r.phys)]))

end SableC.Opt.Report
