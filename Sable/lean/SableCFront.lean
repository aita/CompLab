/-
  sablec-front：前半だけを動かす。`sablec-front prog.pas out.json` で Quad IR を JSON に書く。
  後半は Python（`python3 -m sable out.json --run`）でも Lean でも動かせる。
-/
import SableC.Front

/-- `sablec-front prog.pas out.json` -/
def main (args : List String) : IO UInt32 := do
  match args with
  | [src, out] =>
    let text ← match ← SableC.Front.readSource src with
      | .ok t => pure t
      | .error e => IO.eprintln s!"sablec-front: cannot read {src}: {e}"; return 1
    match ← SableC.Front.compileFile src text with
    | .ok m =>
      IO.FS.writeFile out (SableC.QuadJson.render m)
      return 0
    | .error ds =>
      for d in ds do IO.eprintln s!"{src}:{d}"
      return 1
  | _ =>
    IO.eprintln "usage: sablec-front prog.pas out.json"
    return 2
