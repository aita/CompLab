/-
  sablec：Lean だけで書いた Sable コンパイラ。ソースから RISC-V のアセンブリまで、Python を使わない。
    前半 SableC.Front.compile ：ソース → 構文解析 → 意味解析 → 下降 → Quad IR
    後半 SableC.Back.compile  ：tidy → 命令選択 → IRC（証明済みの検査器で確かめる）→ emit
  Python 版の `-O0 --regalloc irc` と同じ段を持つ（SSA と最適化はない）。

  使い方: sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]
  -o を省くと prog.s（拡張子を .s に替えた名前）に書く。誤りは 行:桁: メッセージ で標準エラーへ、終了コード 1。
-/
import SableC.Front
import SableC.Back
import SableC.QuadJson

/-- コマンド行の引数。 -/
structure Args where
  src : Option String := none
  out : Option String := none
  k : Nat := 25
  quad : Option String := none

/-- 使い方の 1 行。 -/
def usage : String := "usage: sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]"

/-- コマンド行の引数を読む。 -/
def parseArgs : List String → Args → Except String Args
  | [], a => .ok a
  | "-o" :: f :: rest, a => parseArgs rest { a with out := some f }
  | "--k" :: n :: rest, a => match n.toNat? with
    | some k =>
      if 9 ≤ k ∧ k ≤ 25 then parseArgs rest { a with k := k }
      else .error "--k must be between 9 and 25: a0..a7 are needed for every call"
    | none => .error s!"--k expects a number, got '{n}'"
  | "--emit-quad" :: f :: rest, a => parseArgs rest { a with quad := some f }
  | f :: rest, a =>
    if f.startsWith "-" then .error s!"unknown option '{f}'"
    else match a.src with
      | none => parseArgs rest { a with src := some f }
      | some _ => .error "only one source file"

/-- `prog.pas` → `prog.s` -/
def defaultOut (src : String) : String :=
  if src.endsWith ".pas" then (src.dropRight 4) ++ ".s" else src ++ ".s"

/-- `sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]` -/
def main (argv : List String) : IO UInt32 := do
  let a ← match parseArgs argv {} with
    | .ok a => pure a
    | .error e => IO.eprintln s!"sablec: {e}\n{usage}"; return 2
  let some src := a.src | IO.eprintln usage; return 2
  let text ← match ← SableC.Front.readSource src with
    | .ok t => pure t
    | .error e => IO.eprintln s!"sablec: cannot read {src}: {e}"; return 1
  match SableC.Front.compile text with
  | .error ds =>
    -- 前半の誤りは Python 版と同じ形：ファイル名:行:桁: メッセージ
    for d in ds do IO.eprintln s!"{src}:{d}"
    return 1
  | .ok m =>
    if let some q := a.quad then
      IO.FS.writeFile q (SableC.QuadJson.render m)
    match SableC.Back.compile m a.k with
    | .error e =>
      IO.eprintln s!"sablec: {e}"
      return 1
    | .ok asm =>
      IO.FS.writeFile (a.out.getD (defaultOut src)) asm
      return 0
