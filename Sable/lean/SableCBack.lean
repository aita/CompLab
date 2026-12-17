/-
  sablec-back：Quad IR の JSON を読み、Lean の後半だけで RISC-V のアセンブリを書く。
  本：doc/17-sablec.md §1。
  使い方: sablec-back in.json out.s [--k N]
          sablec-back --runtime        （埋め込んだランタイムを標準出力へ。crt0.s + rt.s と同じかの検査用）
-/
import SableC.QuadRead
import SableC.Back
import SableC.Runtime

/-- 使い方の 1 行。 -/
def usage : String := "usage: sablec-back in.json out.s [--k N] | sablec-back --runtime"

/-- `sablec-back in.json out.s [--k N]` -/
def main (args : List String) : IO UInt32 := do
  match args with
  | ["--runtime"] =>
    IO.print SableC.runtimeSource
    return 0
  | inp :: out :: rest =>
    let k ← match rest with
      | [] => pure 25
      | ["--k", n] => match n.toNat? with
        | some k => pure k
        | none => IO.eprintln usage; return 2
      | _ => IO.eprintln usage; return 2
    let text ← IO.FS.readFile inp
    match (SableC.QuadRead.parse text).mapError .quadJson >>= (SableC.Back.compile · k) with
    | .error e =>
      IO.eprintln s!"sablec-back: {e}"
      return 1
    | .ok asm =>
      IO.FS.writeFile out asm
      return 0
  | _ =>
    IO.eprintln usage
    return 2
