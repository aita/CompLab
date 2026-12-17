/-
  sablec-front：前半だけを動かす。`sablec-front prog.pas out.json` で Quad IR を JSON に書く。
  本：doc/17-sablec.md §1、ユニットは doc/14-units.md §7。
  後半は Python（`python3 -m sable out.json --run`）でも Lean でも動かせる。
  ユニットを使うプログラムは、使う全てのユニットのモジュールを 1 つにまとめて書く
  （Python の `--emit-quad` と同じ `merge`）。
-/
import SableC.Front

/-- `sablec-front prog.pas out.json` -/
def main (args : List String) : IO UInt32 := do
  match args with
  | [src, out] =>
    let text ← match ← SableC.Front.readSource src with
      | .ok t => pure t
      | .error e => IO.eprintln s!"sablec-front: cannot read {src}: {e}"; return 1
    match ← SableC.Front.frontFile src text with
    | .ok parts =>
      let m := if let [p] := parts then p.module else SableC.Front.merge (parts.map (·.module))
      IO.FS.writeFile out (SableC.QuadJson.render m)
      return 0
    | .error e =>
      for l in e.lines do IO.eprintln l
      return 1
  | _ =>
    IO.eprintln "usage: sablec-front prog.pas out.json"
    return 2
