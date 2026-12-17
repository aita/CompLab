(* Which temps hold reals: the register class of every temp (fclass.py,
   doc/23-real.md §4). The evidence is an operator whose result or operands
   are reals, and a call, parameter or return that [fsig] says is a real;
   copies and φs put their temps in one group (union-find), and a group is
   real when any of its temps has such evidence.

   Python counterpart: Sable/sable/fclass.py.
   Book: Sable/doc/23-real.md §4.
   Algorithm: union-find over copies and φs. *)

open Quad

let real_temps (f : function_) (fsig : (string * fsig) list) : (temp, unit) Hashtbl.t =
  let parent = Hashtbl.create 64 in
  let rec find t = match Hashtbl.find_opt parent t with Some p when p <> t -> find p | _ -> t in
  let union a b =
    let ra = find a and rb = find b in
    if ra <> rb then if ra < rb then Hashtbl.replace parent rb ra else Hashtbl.replace parent ra rb
  in
  let real = Hashtbl.create 64 in
  let add t = Hashtbl.replace real t () in
  let sg = List.assoc_opt f.name fsig in
  let rec zip a b = match a, b with x :: a, y :: b -> (x, y) :: zip a b | _ -> [] in
  (match sg with Some (a, _) -> List.iter (fun (p, r) -> if r then add p) (zip f.params a) | None -> ());
  let blocks = blocks f in
  List.iter
    (fun b ->
      List.iter (fun p -> List.iter (function _, Temp v -> union p.pdst v | _ -> ()) p.pargs) b.phis;
      List.iter
        (function
          | Copy { dst; src = Temp s } -> union dst s
          | Bin { dst; op; a; b } ->
            if real_result op then add dst;
            if real_operands op then List.iter (function Temp x -> add x | Imm _ -> ()) [ a; b ]
          | Call { dst; fn; args; _ } -> (
              match List.assoc_opt fn fsig with
              | Some (cs, r) ->
                List.iter (function Temp a, true -> add a | _ -> ()) (zip args cs);
                (match dst with Some d when r -> add d | _ -> ())
              | None -> ())
          | _ -> ())
        b.body;
      match b.term, sg with
      | Ret { value = Some (Temp v) }, Some (_, true) -> add v
      | _ -> ())
    blocks;
  let groups = Hashtbl.create 64 in
  Hashtbl.iter (fun t () -> Hashtbl.replace groups (find t) ()) real;
  let out = Hashtbl.create 64 in
  let consider t = if Hashtbl.mem groups (find t) then Hashtbl.replace out t () in
  List.iter
    (fun b ->
      List.iter (fun p -> List.iter consider (uses (Phi p)); List.iter consider (defs (Phi p))) b.phis;
      List.iter (fun q -> List.iter consider (uses q); List.iter consider (defs q)) b.body;
      List.iter consider (term_uses b.term))
    blocks;
  List.iter consider f.params;
  out

(* Quad.show_function with the module's fsig: a routine of a module with
   reals shows its real constants as reals. *)
let show_function ?fsig f =
  match fsig with
  | Some fs when f.fregs ->
    let reals = real_temps f fs in
    let real_ret = match List.assoc_opt f.name fs with Some (_, r) -> r | None -> false in
    show_function ~reals:(Hashtbl.mem reals) ~fsig:fs ~real_ret f
  | _ -> Quad.show_function f
