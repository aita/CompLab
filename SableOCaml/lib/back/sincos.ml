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

(* A call of Sin or Cos of one argument with a result: (routine, argument, result). *)
let trig = function
  | Call { dst = Some d; fn; args = [ x ]; _ } when other fn <> None -> Some (fn, x, d)
  | _ -> None

(* Rewrite the pairs in block b, with frame slot [slot]; returns how many. *)
let pair_block f (b : block) slot =
  let body = ref (Array.of_list b.body) in
  let n = ref 0 in
  (* (routine, argument) -> the index of an earlier unpaired call still valid *)
  let open_ = ref [] in
  let free_between i j d =
    let ok = ref true in
    for k = i to j - 1 do
      let q = !body.(k) in
      if List.mem d (uses q) || List.mem d (defs q) then ok := false
    done;
    !ok
  in
  let call_dst k = match !body.(k) with Call { dst; _ } -> dst | _ -> None in
  let j = ref 0 in
  while !j < Array.length !body do
    let q = !body.(!j) in
    let paired =
      match trig q with
      | Some (fn, x, d) -> (
        let key = (Option.get (other fn), x) in
        match List.assoc_opt key !open_ with
        | Some i when free_between i !j d ->
          let first_fn, first_d =
            match trig !body.(i) with Some (ffn, _, fd) -> (ffn, fd) | None -> assert false
          in
          let s, c = if first_fn = sin_ then (first_d, d) else (d, first_d) in
          let a = new_temp f in
          let l = Array.to_list !body in
          let l = List.filteri (fun k _ -> k <> !j) l in
          let l =
            List.concat
              (List.mapi
                 (fun k q ->
                   if k = i then
                     [ FrameAddr { dst = a; slot = Some slot; base = None };
                       Call { dst = Some s; fn = sincos; args = [ x; Temp a ]; link = None };
                       Load { dst = c; base = a; off = 0L; width = 8 } ]
                   else [ q ])
                 l)
          in
          body := Array.of_list l;
          (* the removed call defined d: calls whose argument it is are no longer open *)
          open_ := List.filter_map (fun (k, v) ->
              if k = key || snd k = Temp d then None else Some (k, if v > i then v + 2 else v)) !open_;
          incr n;
          j := !j + 2;
          true
        | _ -> false)
      | None -> false
    in
    if not paired then begin
      List.iter
        (fun t -> open_ := List.filter (fun ((_, x), v) -> x <> Temp t && call_dst v <> Some t) !open_)
        (defs q);
      (match trig q with
       | Some (fn, x, d) when x <> Temp d ->
         if not (List.mem_assoc (fn, x) !open_) then open_ := !open_ @ [ ((fn, x), !j) ]
       | _ -> ());
      incr j
    end
  done;
  b.body <- Array.to_list !body;
  !n

(* Pair the Sin and Cos calls of every routine of m; returns how many pairs each had. *)
let sincos_module (m : module_) : (string * int) list =
  let slot =
    1 + List.fold_left (fun acc f -> List.fold_left max acc (Ordered_table.keys f.slots)) (-1) m.functions
  in
  let slot = ref slot in
  List.map
    (fun f ->
      let n = List.fold_left (fun acc b -> acc + pair_block f b !slot) 0 (blocks f) in
      if n > 0 then begin
        Ordered_table.replace f.slots !slot { size = 8; align = 8; name = "sincos" };
        if not (List.mem_assoc sincos m.fsig) then m.fsig <- m.fsig @ [ (sincos, ([ true; false ], true)) ];
        incr slot
      end;
      (f.name, n))
    m.functions
