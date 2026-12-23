/-
  Passes：パスとは何か、パスの並びをどう走らせるか（Python の `sable/passes.py`、doc/05-scalar.md §6）。

  パスは、名前（`--skip` と `--list-passes` の書く名前）、働く段（`Level`）、1 行の説明、`--stats` に
  報告する数の名前、そして走らせる関数を持つ。パイプラインはデータで、段（`Step`）の並び：パス 1 つ、
  不動点（どれかが何かを変える間、繰り返すパスの並び）、入れ子（ループの森のように、パスのために作る
  構造の上のパスの並び）。`run` が並びを走らせ、`skip` に挙げたパスを飛ばし、報告を集める。
-/
import Std.Data.HashMap

namespace SableC.Opt

/-- パスの働くもの（コンパイラがそこに着く順）：-/
inductive Level where
  /-- モジュール全体（Quad IR、手続きをコンパイルする前） -/
  | module
  /-- 1 つの手続きの、SSA でない Quad IR（SSA の前か、SSA から出た後） -/
  | quad
  /-- SSA の 1 つの手続き -/
  | ssa
  /-- SSA の 1 つの手続きのループの森 -/
  | loops
  /-- 命令選択と emit の選ぶこと -/
  | select
  /-- 1 つの手続きの、割り付けた機械語 -/
  | code
  deriving BEq

/-- `--list-passes` の書く段の名前。 -/
def Level.name : Level → String
  | .module => "module" | .quad => "quad" | .ssa => "ssa" | .loops => "loops"
  | .select => "select" | .code => "code"

/-- `--stats` の数（名前の順）。 -/
abbrev Counts := Array (String × Nat)

/-- パスの報告：何かを変えたか、`--stats` の数、または（モジュールのパス）手続きごとの数。 -/
inductive Report where
  | changed (b : Bool)
  | counts (cs : Counts)
  | byRoutine (rs : Array (String × Counts))
  | nothing

/-- パスの名前、段、説明、報告する数の名前（飛ばしたときは 0）。 -/
structure Info where
  name : String
  level : Level
  doc : String
  stats : List String := []

/-- `α`（その段の IR、またはそれを持つ文脈）の上のパス。 -/
structure Pass (α : Type) where
  info : Info
  run : α → α × Report

/-- パイプラインの段：パス、不動点（並びを、どれかが何かを変える間、`rounds` 回まで）、入れ子
    （`α` の上に `β` を作り（`enter`、その数も報告する）、その上のパスを 1 度ずつ走らせ、`leave` で
    `α` に戻す。`info.name` で全体を飛ばす）。 -/
inductive Step (α : Type) : Type 1 where
  | pass (p : Pass α)
  | fixpoint (rounds : Nat) (ps : List (Pass α))
  | nest {β : Type} (info : Info) (enter : α → β × Counts) (leave : β → α) (ps : List (Pass β))

/-- `cs` に `more` を足す（知っている名前は足し合わせ、新しい名前は後ろに）。 -/
def Counts.add (cs more : Counts) : Counts :=
  more.foldl (init := cs) fun acc (k, n) =>
    match acc.findIdx? (·.1 == k) with
    | some i => acc.modify i fun (k, m) => (k, m + n)
    | none => acc.push (k, n)

private def zero (names : List String) : Counts := names.toArray.map (·, 0)

/-- 段の報告する全ての数（0、順に）。 -/
def Step.counters {α : Type} : Step α → Counts
  | .pass p => zero p.info.stats
  | .fixpoint _ ps => zero (ps.flatMap (·.info.stats))
  | .nest info _ _ ps => zero (info.stats ++ ps.flatMap (·.info.stats))

/-- 並びの報告する全ての数（0、順に）。 -/
def zeros {α : Type} (steps : List (Step α)) : Counts :=
  steps.foldl (fun acc s => acc.add s.counters) #[]

/-- 並びの全てのパスと入れ子（順に、1 度ずつ）。 -/
def infos {α : Type} (steps : List (Step α)) : List Info :=
  let all := steps.flatMap fun
    | .pass p => [p.info]
    | .fixpoint _ ps => ps.map (·.info)
    | .nest info _ _ ps => info :: ps.map (·.info)
  all.foldl (fun acc i => if acc.any (·.name == i.name) then acc else acc ++ [i]) []

/-- 走らせた報告の行き先：自分の数と、（モジュールのパスの）手続きごとの数。 -/
structure Sink where
  counts : Counts := #[]
  routines : Std.HashMap String Counts := {}

/-- 報告を `Sink` に入れる。何かを変えたか。 -/
def Sink.record (s : Sink) : Report → Sink × Bool
  | .changed c => (s, c)
  | .counts cs => ({ s with counts := s.counts.add cs }, false)
  | .byRoutine rs =>
    (rs.foldl (fun s (r, cs) => { s with routines := s.routines.insert r ((s.routines.getD r #[]).add cs) }) s, false)
  | .nothing => (s, false)

/-- パスを 1 つ（`skip` にあれば走らせず、数は 0。モジュールのパスの数は手続きごとなので入れない）。 -/
def Pass.runIn {α : Type} (skip : List String) (p : Pass α) (x : α) (s : Sink) : α × Sink × Bool :=
  if skip.contains p.info.name then
    (x, if p.info.level == .module then s else { s with counts := s.counts.add (zero p.info.stats) }, false)
  else
    let (x, r) := p.run x
    let (s, c) := s.record r
    (x, s, c)

/-- `steps` を `x` の上で走らせる（`skip` に挙げたパスは飛ばす）。数は `s` に足していき、何かを
    変えたかも返す。`after name x` は、パスと入れ子のそれぞれの後に（飛ばしても）呼ぶ（ダンプと
    `SABLE_CHECK_PASSES` のため）。 -/
def run {α : Type} {m : Type → Type} [Monad m] (skip : List String) (after : String → α → m Unit)
    (steps : List (Step α)) (x0 : α) (s0 : Sink) : m (α × Sink × Bool) := do
  let mut x := x0
  let mut s := s0
  let mut changed := false
  for step in steps do
    match step with
    | .pass p =>
      let (x', s', c) := p.runIn skip x s
      (x, s) := (x', s')
      changed := changed || c
      after p.info.name x
    | .fixpoint rounds ps =>
      for _ in [0:rounds] do
        let mut round := false
        for p in ps do
          let (x', s', c) := p.runIn skip x s
          (x, s) := (x', s')
          round := round || c
          after p.info.name x
        changed := changed || round
        if !round then break
    | .nest info enter leave ps =>
      if skip.contains info.name then
        s := { s with counts := s.counts.add step.counters }
      else
        let (y0, cs) := enter x
        let mut y := y0
        s := { s with counts := s.counts.add cs }
        for p in ps do
          let (y', s', _) := p.runIn skip y s
          (y, s) := (y', s')
        x := leave y
      after info.name x
  return (x, s, changed)

/-- `run` を純粋に（`after` なし）：結果と、数。 -/
def runPure {α : Type} (skip : List String) (steps : List (Step α)) (x : α) : α × Counts :=
  let (x, s, _) := Id.run (run skip (fun _ _ => pure ()) steps x {})
  (x, s.counts)

end SableC.Opt
