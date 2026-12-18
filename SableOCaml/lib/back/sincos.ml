(* A Sin and a Cos of the same value become one call (doc/23-real.md §6).

   Python counterpart: Sable/sable/opt/sincos.py.
   Book: Sable/doc/23-real.md §6, Sable/doc/21-backopt.md.

   SysReal's SinCos(x, c) reduces x once and returns Sin(x), with Cos(x) in
   c, exactly the bits of the two calls. At -O, before inlining, a call
   s := SysReal$Sin(x) and a later c := SysReal$Cos(x) in one block (or the
   other way round), with nothing between them assigning x and the later
   result neither read nor assigned between them, become

     a := frameaddr slot sincos;  s := SysReal$SinCos(x, a);  c := load8 [a]

   where the first was, and the later call goes. One slot per routine. *)

open Sable_ir
open Quad

let sin_ = "SysReal$Sin"
let cos_ = "SysReal$Cos"
let sincos = "SysReal$SinCos"
let other fn = if fn = sin_ then Some cos_ else if fn = cos_ then Some sin_ else None

(* A call of Sin or Cos of one argument with a result. *)
type trig_call = {
  routine : string;  (** the label of Sin or Cos *)
  arg : operand;
  result : temp;  (** the call's destination *)
}

let trig = function
  | Call { dst = Some d; fn; args = [ x ]; _ } when other fn <> None ->
    Some { routine = fn; arg = x; result = d }
  | _ -> None

(* The calls still open for pairing: (routine, argument) -> the index of an
   earlier unpaired call still valid. *)
type open_calls = ((string * operand) * int) list

(* Whether [d] is neither read nor assigned in [body.(i .. j - 1)]. *)
let free_between (body : quad array) i j d =
  let rec go k =
    k >= j || ((not (List.mem d (uses body.(k)) || List.mem d (defs body.(k)))) && go (k + 1))
  in
  go i

let call_dst (body : quad array) k = match body.(k) with Call { dst; _ } -> dst | _ -> None

(* The open call that [later], at index [j], pairs with: its key and index. *)
let partner body (open_ : open_calls) j later =
  let key = (Option.get (other later.routine), later.arg) in
  match List.assoc_opt key open_ with
  | Some i when free_between body i j later.result -> Some (key, i)
  | _ -> None

(* [body] with the call at [i] made [a := frameaddr slot; s := SinCos(x, a);
   c := load8 [a]], and the later call at [j] gone. *)
let merge_pair f (body : quad array) slot i j later =
  let first = Option.get (trig body.(i)) in
  let s, c =
    if first.routine = sin_ then (first.result, later.result) else (later.result, first.result)
  in
  let a = new_temp f in
  let at_first =
    [ FrameAddr { dst = a; slot = Some slot; base = None };
      Call { dst = Some s; fn = sincos; args = [ later.arg; Temp a ]; link = None };
      Load { dst = c; base = a; off = 0L; width = 8 } ]
  in
  let without_later = List.filteri (fun k _ -> k <> j) (Array.to_list body) in
  Array.of_list
    (List.concat (List.mapi (fun k q -> if k = i then at_first else [ q ]) without_later))

(* The open calls after a pair merged at [i]: the pair's key goes, and the
   removed call defined [d], so calls whose argument it is are no longer
   open; those after [i] moved by 2. *)
let after_pair (open_ : open_calls) key i d =
  List.filter_map
    (fun (k, v) -> if k = key || snd k = Temp d then None else Some (k, if v > i then v + 2 else v))
    open_

(* The open calls after [q] at [j], not paired: those whose argument or result
   [q] defines are closed, and [q] opens itself. *)
let after_unpaired body (open_ : open_calls) j q =
  let close open_ t =
    List.filter (fun ((_, x), v) -> x <> Temp t && call_dst body v <> Some t) open_
  in
  let open_ = List.fold_left close open_ (defs q) in
  match trig q with
  | Some c when c.arg <> Temp c.result && not (List.mem_assoc (c.routine, c.arg) open_) ->
    open_ @ [ ((c.routine, c.arg), j) ]
  | _ -> open_

(* Rewrite the pairs in block b, with frame slot [slot]; returns how many. *)
let pair_block f (b : block) slot =
  let rec scan body open_ j n =
    if j >= Array.length body then (body, n)
    else
      let q = body.(j) in
      let pair =
        match trig q with
        | Some later -> Option.map (fun p -> (p, later)) (partner body open_ j later)
        | None -> None
      in
      match pair with
      | Some ((key, i), later) ->
        let body = merge_pair f body slot i j later in
        scan body (after_pair open_ key i later.result) (j + 2) (n + 1)
      | None -> scan body (after_unpaired body open_ j q) (j + 1) n
  in
  let body, n = scan (Array.of_list b.body) [] 0 0 in
  b.body <- Array.to_list body;
  n

(* Pair the Sin and Cos calls of every routine of m; returns how many pairs each had. *)
let sincos_module (m : module_) : (string * int) list =
  let slot =
    1
    + List.fold_left (fun acc f -> List.fold_left max acc (Ordered_table.keys f.slots)) (-1)
        m.functions
  in
  let slot = ref slot in
  List.map
    (fun f ->
      let n = List.fold_left (fun acc b -> acc + pair_block f b !slot) 0 (blocks f) in
      if n > 0 then begin
        Ordered_table.replace f.slots !slot { size = 8; align = 8; name = "sincos" };
        if not (List.mem_assoc sincos m.fsig) then
          m.fsig <- m.fsig @ [ (sincos, ([ true; false ], true)) ];
        incr slot
      end;
      (f.name, n))
    m.functions
