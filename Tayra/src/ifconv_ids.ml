open Cdfg

let max_id (f : func) =
  Array.fold_left (fun acc (b : block) ->
      List.fold_left (fun acc (i : instr) ->
          List.fold_left (fun acc (v : value) -> max acc v.id)
            (match i.dst with Some d -> max acc d.id | None -> acc) (operands i.op)) acc b.instrs)
    0 f.blocks
