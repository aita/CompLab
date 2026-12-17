/-
  QuadJson：Quad IR を JSON に書く（形は `lean/QUAD.md`、Python の `sable/quadjson.py` の書く側）。
  本：doc/17-sablec.md §1（前半と後半を JSON でつなぐ）。
-/
import Lean.Data.Json
import SableC.Quad

namespace SableC.QuadJson

open Lean (Json)

private def opnd : Operand → Json
  | .temp t => Json.num t
  | .imm v => Json.mkObj [("imm", Json.num v)]

private def optNat : Option Nat → Json
  | some n => Json.num n
  | none => Json.null

private def quad : Quad → Json
  | .bin d op a b => Json.mkObj [("k", "bin"), ("dst", Json.num d), ("op", Json.str op.spelling),
                                 ("a", opnd a), ("b", opnd b)]
  | .copy d s => Json.mkObj [("k", "copy"), ("dst", Json.num d), ("src", opnd s)]
  | .load d b o w => Json.mkObj [("k", "load"), ("dst", Json.num d), ("base", Json.num b),
                                 ("off", Json.num o), ("width", Json.num w)]
  | .store b o s w => Json.mkObj [("k", "store"), ("base", Json.num b), ("off", Json.num o),
                                  ("src", opnd s), ("width", Json.num w)]
  | .frameAddr d s b => Json.mkObj [("k", "frameaddr"), ("dst", Json.num d), ("slot", optNat s),
                                    ("base", optNat b)]
  | .addr d s => Json.mkObj [("k", "addr"), ("dst", Json.num d), ("sym", Json.str s)]
  | .call d fn args link => Json.mkObj [("k", "call"), ("dst", optNat d), ("fn", Json.str fn),
      ("args", Json.arr (args.map opnd).toArray), ("link", match link with | some l => opnd l | none => Json.null)]
  | .check c r a b => Json.mkObj [("k", "check"), ("code", Json.num c), ("rel", Json.str r.spelling),
                                  ("a", opnd a), ("b", opnd b)]

private def term : Term → Json
  | .branch r a b t e => Json.mkObj [("k", "branch"), ("rel", Json.str r.spelling), ("a", opnd a),
                                     ("b", opnd b), ("then", Json.num t), ("else", Json.num e)]
  | .jump t => Json.mkObj [("k", "jump"), ("target", Json.num t)]
  | .ret v => Json.mkObj [("k", "ret"), ("value", match v with | some v => opnd v | none => Json.null)]

private def block (b : Block) : Json :=
  Json.mkObj [("id", Json.num b.id), ("phis", Json.arr #[]),
              ("body", Json.arr (b.body.map quad)), ("term", term b.term)]

private def function (f : Function) : Json :=
  Json.mkObj <| (if f.fregs then [("fregs", Json.bool true)] else []) ++ [
    ("name", Json.str f.name), ("params", Json.arr (f.params.map fun (t : Nat) => Json.num t).toArray),
    ("link", optNat f.link), ("entry", Json.num f.entry),
    ("next_temp", Json.num f.nextTemp), ("next_block", Json.num f.nextBlock),
    ("slots", Json.arr (f.slots.map fun s =>
      Json.arr #[Json.num s.id, Json.num s.size, Json.num s.align, Json.str s.name])),
    ("blocks", Json.arr (f.blocks.map block))]

private def data (d : Data) : Json :=
  Json.mkObj [("label", Json.str d.label), ("size", Json.num d.size), ("align", Json.num d.align),
              ("init", match d.init with
                | some b => Json.arr (b.toList.map fun x => Json.num x.toNat).toArray
                | none => Json.null),
              ("readonly", Json.bool d.readonly)]

/-- モジュール全体の JSON。 -/
def module (m : Module) : Json :=
  -- 実数（doc/23-real.md）：実数の引数・結果を持つ手続き。無ければ書かない
  let sig := m.fsig.toList.map fun (k, (a, r)) =>
    (k, Json.arr #[Json.arr (a.map Json.bool).toArray, Json.bool r])
  Json.mkObj <| [("version", Json.num 1), ("main", Json.str m.main),
              ("data", Json.arr (m.data.map data)), ("functions", Json.arr (m.functions.map function))]
    ++ (if sig.isEmpty then [] else [("fsig", Json.mkObj sig)])

/-- JSON の文字列（一行）。 -/
def render (m : Module) : String := (module m).compress

end SableC.QuadJson
