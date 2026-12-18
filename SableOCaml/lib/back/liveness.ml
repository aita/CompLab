(* Liveness over machine instructions.

   Python counterpart: Sable/sable/liveness.py.
   Book: Sable/doc/08-regalloc.md.
   Algorithm: backward dataflow to a fixpoint (Appel, ch. 10). *)

open Assem
module IS = Set.Make (Int)

let successors (code : instr array) : int list array =
  let where = Hashtbl.create 64 in
  Array.iteri
    (fun k i -> match i with Label { label; _ } -> Hashtbl.replace where label k | _ -> ())
    code;
  let n = Array.length code in
  Array.mapi
    (fun k i ->
      let jumps = match i with Oper { jumps; _ } -> jumps | _ -> None in
      match jumps with
      | None -> if k + 1 < n then [ k + 1 ] else []
      | Some js -> List.filter_map (Hashtbl.find_opt where) js)
    code

(** live-out of every instruction. *)
let liveness (code : instr array) : IS.t array =
  let succ = successors code in
  let use = Array.map (fun i -> IS.of_list (uses i)) code in
  let dfn = Array.map (fun i -> IS.of_list (defs i)) code in
  let n = Array.length code in
  let live_in = Array.make n IS.empty and live_out = Array.make n IS.empty in
  (* backwards over the code until nothing changes; the arrays are updated in place *)
  let rec fixpoint () =
    let changed = ref false in
    for k = n - 1 downto 0 do
      let out = List.fold_left (fun acc s -> IS.union acc live_in.(s)) IS.empty succ.(k) in
      let inn = IS.union use.(k) (IS.diff out dfn.(k)) in
      if not (IS.equal out live_out.(k) && IS.equal inn live_in.(k)) then begin
        live_out.(k) <- out;
        live_in.(k) <- inn;
        changed := true
      end
    done;
    if !changed then fixpoint ()
  in
  fixpoint ();
  live_out
