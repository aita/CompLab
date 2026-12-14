/-
  sablec-front：前半だけを動かす。`sablec-front prog.pas out.json` で Quad IR を JSON に書く。
  後半は Python（`python3 -m sable out.json --run`）でも Lean でも動かせる。
-/
import SableC.Front

def main (args : List String) : IO UInt32 := do
  match args with
  | [src, out] =>
    let text ← IO.FS.readFile src
    match SableC.Front.compile text with
    | .ok m =>
      IO.FS.writeFile out (SableC.QuadJson.render m)
      return 0
    | .error msg =>
      for line in msg.splitOn "\n" do
        IO.eprintln s!"{src}:{line}"
      return 1
  | _ =>
    IO.eprintln "usage: sablec-front prog.pas out.json"
    return 2
