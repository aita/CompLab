(* The middle end: which passes run, in which order.

   Python counterpart: Sable/sable/pipeline.py.
   Book: Sable/doc/05-scalar.md §6, Sable/doc/06-loops.md. *)

open Sable_ir

(** The scalar passes, repeated while any of them changes something. *)
let scalar (f : Quad.function_) =
  let rec go n =
    if n > 0 then begin
      let c1 = Sccp.sccp f in
      let c2 = Simple.copyprop f in
      let c3 = Simple.dvnt f in
      let c6 = Loads.loadvn f in  (* doc/21-backopt.md §10 *)
      let c7 = Arith.divconst f in  (* §11 *)
      let c8 = Arith.divchecks f in  (* §12 *)
      let c4 = Simple.copyprop f in
      let c5 = Simple.dce f in
      let c9 = Loads.deadslots f in  (* doc/23-real.md §6 *)
      if c1 || c2 || c3 || c6 || c7 || c8 || c4 || c5 || c9 then go (n - 1)
    end
  in
  go 10

let loops (f : Quad.function_) : (string * int) list =
  let ls, d = Forest.loops_with_preheaders f in
  let n = List.length ls in
  let licm = Loopopts.licm f ls in
  let checks = Loopopts.checkelim f ls d in
  let strength = Loopopts.strength_reduce f ls d in
  let pointers, lftr = Loopopts.ivpointers f ls d in
  [ ("loops", n); ("licm", licm); ("checks", checks); ("strength", strength);
    ("pointers", pointers); ("lftr", lftr) ]

let optimize (f : Quad.function_) : (string * int) list =
  scalar f;
  let stats = loops f in
  scalar f;
  ignore (Simple.addrfold f);
  ignore (Simple.dce f);
  stats
