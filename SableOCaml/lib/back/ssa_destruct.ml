(* Leaving SSA: φs become parallel copies on edges, then ordinary moves
   (port of Sable/sable/ssa/destruct.py). *)

open Sable_ir
open Quad

(** Put a parallel copy [(d, s)] in sequence; [fresh] breaks the cycles. *)
let sequentialize (par : (temp * operand) list) (fresh : temp) : (temp * operand) list =
  let pending = ref (List.filter (fun (d, s) -> s <> Temp d) par) in
  let out = ref [] in
  let rec remove_first x = function [] -> [] | y :: r -> if y = x then r else y :: remove_first x r in
  while !pending <> [] do
    let reads = List.filter_map (fun (_, s) -> match s with Temp t -> Some t | Imm _ -> None) !pending in
    match List.find_opt (fun (d, _) -> not (List.mem d reads)) !pending with
    | Some ((d, s) as c) ->
      out := (d, s) :: !out;
      pending := remove_first c !pending
    | None -> (
      match !pending with
      | (d, s) :: rest ->
        out := (fresh, s) :: !out;
        pending := (d, Temp fresh) :: rest
      | [] -> ())
  done;
  List.rev !out

let destruct (f : function_) =
  ignore (Cfg.split_critical_edges f);
  let copies : (block_id, (temp * operand) list) Odict.t = Odict.create () in
  List.iter
    (fun b ->
      List.iter
        (fun p ->
          List.iter
            (fun (pred, a) ->
              let l = Option.value ~default:[] (Odict.find_opt copies pred) in
              Odict.replace copies pred (l @ [ (p.pdst, a) ]))
            p.pargs)
        b.phis;
      b.phis <- [])
    (blocks f);
  Odict.iter
    (fun pred par ->
      let blk = block f pred in
      (match blk.term with
       | Jump _ -> ()
       | _ -> failwith (Printf.sprintf "B%d ends in a branch but feeds φs" pred));
      let fresh = new_temp f in
      let seq = sequentialize par fresh in
      blk.body <- blk.body @ List.map (fun (d, s) -> Copy { dst = d; src = s }) seq)
    copies
