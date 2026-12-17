/-
  sable-check：証明書を読み、関数ごとに全ての検査器を走らせる（検査そのものは `SableProof.Check`）。
  本：doc/11-lean.md §1（使い方）と §8（信頼の基盤）。
-/
import SableProof
import SableProof.Check

/-- `sable-check cert.json` -/
def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let r := Sable.Check.run (← IO.FS.readFile path)
    for l in r.out do IO.println l
    for l in r.err do IO.eprintln l
    return r.code
  | _ =>
    IO.eprintln "usage: sable-check <cert.json>"
    return 2
