(* Strings and sets in memory updated in place at -O (doc/21-backopt.md §6, F): a character
   appended to a string, a set operation written to its destination, a set constructor
   built in its destination, elements added to or removed from a set in
   memory, and single-element set_range, set_in and small aligned memzero
   calls as quads.

   Python counterpart: Sable/sable/opt/inplace.py.
   Book: Sable/doc/21-backopt.md §6.

   Each block is read once, from the front: after a rewrite the scan goes on
   at the first quad the rewrite changed, after an append in the block made
   by the split. The numbers of uses and of definitions of every temp, which
   most tests ask for, are counted once per routine and kept up to date by
   the rewrites, and the search for the earlier uses of a temp stops once all
   of them are found. *)

open Sable_ir
open Quad

type place = PAddr of string | PSlot of int

(* How to have a value at an earlier point: the temp itself, or a copy of its
   definition into a fresh temp. *)
type how = Same of operand | Redo of quad

(* Whether a call's label names this run-time routine. *)
let calls routine fn = Runtime.of_label fn = Some routine

(* Whether a call's label names a set operation (union, intersection, difference). *)
let is_set_op fn =
  match Runtime.of_label fn with
  | Some (Set_union | Set_inter | Set_diff) -> true
  | _ -> false

(* One in-place pass over a routine: made by [rewrite_function], mutated as quads are replaced. *)
type pass = {
  f : function_;
  refs : (int, int) Hashtbl.t;  (** slot -> how many FrameAddrs name it, in the whole module *)
  aligned : string list;  (** the data labels aligned for 8-byte accesses *)
  mutable count : int;  (** the rewrites made *)
  nuses : (temp, int) Hashtbl.t;  (* occurrences as an operand *)
  ndefs : (temp, int) Hashtbl.t;  (* quads of the bodies that define it *)
}

let tmp p = new_temp p.f

let bump tbl k by = Hashtbl.replace tbl k (Tbl.count tbl k + by)

let count_quads ?(by = 1) p qs =
  List.iter
    (fun q ->
      List.iter (fun u -> bump p.nuses u by) (Quad.uses q);
      match q with Phi _ -> () | _ -> List.iter (fun d -> bump p.ndefs d by) (defs q))
    qs

let count_term ?(by = 1) p t = List.iter (fun u -> bump p.nuses u by) (term_uses t)
let drop_quads p qs = count_quads ~by:(-1) p qs
let uses p t = Tbl.count p.nuses t
let occurrences t q = List.length (List.filter (( = ) t) (Quad.uses q))

(** The indices of the quads before [body.(j)] that use [t], in order; the
    search stops once every use of [t] in the routine is found. *)
let sites_before p (body : quad array) t j =
  let rec go i left acc =
    if i < 0 || left <= 0 then acc
    else
      let n = occurrences t body.(i) in
      if n > 0 then go (i - 1) (left - n) (i :: acc) else go (i - 1) left acc
  in
  go (j - 1) (uses p t - occurrences t body.(j)) []

(* The last definition of [t] before [body.(i)], and its index. *)
let def_before (body : quad array) t i =
  let rec go k =
    if k < 0 then None
    else if List.mem t (defs body.(k)) then Some (k, body.(k))
    else go (k - 1)
  in
  go (i - 1)

(* Whether [t] is defined in [body.(i..j-1)]. *)
let defined_in (body : quad array) t i j =
  let rec go k = k < j && (List.mem t (defs body.(k)) || go (k + 1)) in
  go (max i 0)

(** What address temp [t] holds at [body.(i)], if it was made in this block. *)
let place body t i =
  match def_before body t i with
  | Some (_, Addr { sym; _ }) -> Some (PAddr sym)
  | Some (_, FrameAddr { base = None; slot = Some s; _ }) -> Some (PSlot s)
  | _ -> None

(* Whether [a] at [body.(i)] and [b] at [body.(j)] surely hold the same address. *)
let same_place body a i b j =
  match a, b with
  | Temp a, Temp b ->
    (a = b && not (defined_in body a i j))
    || (match place body a i, place body b j with Some pa, Some pb -> pa = pb | _ -> false)
  | _ -> false

(** The slot of a lowering temporary [t] used at [body.(i)]: its own
    FrameAddr in this block, of a slot [name] of [size] bytes nothing else names. *)
let private_ p body t i name size =
  match t with
  | Imm _ -> None
  | Temp t when Tbl.count p.ndefs t <> 1 -> None
  | Temp t -> (
    match def_before body t i with
    | Some (_, FrameAddr { base = None; slot = Some s; _ }) when Tbl.count p.refs s = 1 -> (
      match Ordered_table.find_opt p.f.slots s with
      | Some sl when sl.name = name && sl.size = size -> Some s
      | _ -> None)
    | _ -> None)

(* How to have at [body.(i)] the value [t] has at [body.(j)]: itself if it
   is not redefined in between, else the address it is made from. *)
let available body t i j =
  match t with
  | Imm _ -> Some (Same t)
  | Temp x ->
    if not (defined_in body x i j) then Some (Same t)
    else (
      match def_before body x j with
      | Some (_, (Addr _ as q)) | Some (_, (FrameAddr { base = None; _ } as q)) -> Some (Redo q)
      | _ -> None)

(* The quads that bring the value back, and the temp that then holds it. *)
let materialise p = function
  | Same (Temp t) -> ([], t)
  | Same (Imm _) -> assert false
  | Redo (Addr { sym; _ }) ->
    let n = tmp p in
    ([ Addr { dst = n; sym } ], n)
  | Redo (FrameAddr { slot; _ }) ->
    let n = tmp p in
    ([ FrameAddr { dst = n; slot; base = None } ], n)
  | Redo _ -> assert false

(* Whether nothing in [body.(i..j-1)] may read or write the memory a
   rewrite moves: no call (but set_range on [allow]), no store, and only
   loads from another known place than [dest]. *)
let quiet ?allow body i j dest =
  let rec go k =
    k >= j
    ||
    match body.(k) with
     | Call { fn; args = a0 :: _; _ } when calls Set_range fn && allow <> None && Some a0 = allow ->
       go (k + 1)
    | Call _ | Store _ -> false
    | Load { base; _ } -> (
      match dest, place body base k with
      | Some d, Some pl when pl <> d -> go (k + 1)
      | _ -> false)
    | _ -> go (k + 1)
  in
  go i

let bin dst op a b = Bin { dst; op; a; b }

(** Whether [x] at [body.(i)] is surely in 0..255: a constant, a byte loaded
    in this block, or [y and c] with [c] in 0..255. *)
let byte body x i =
  match x with
  | Imm v -> 0L <= v && v <= 255L
  | Temp t -> (
    match def_before body t i with
    | Some (_, Load { width; _ }) -> width = 1
    | Some (_, Bin { op = AND; b = Imm c; _ }) -> 0L <= c && c <= 255L
    | _ -> false)

(* The quads that load the byte of an element of a set, and where they leave
   its parts. *)
type element_bit = {
  quads : quad list;
  byte_addr : temp;  (** the address of the byte *)
  byte_value : temp;  (** the byte *)
  bit_index : temp;  (** x and 7 *)
  in_range : operand;  (** x <u 256, or 1 when x is known to be in 0..255 *)
}

(* The byte of element [x] of the set at [s]; with [known], x is in 0..255
   and the test and mask are left out. *)
let bit p s x known =
  if known then begin
    let hi = tmp p in
    let pa = tmp p in
    let b = tmp p in
    let lo = tmp p in
    { quads =
        [ bin hi SHR x (Imm 3L); bin pa ADD (Temp s) (Temp hi);
          Load { dst = b; base = pa; off = 0L; width = 1 }; bin lo AND x (Imm 7L) ];
      byte_addr = pa; byte_value = b; bit_index = lo; in_range = Imm 1L }
  end
  else begin
    let inr = tmp p in
    let hi = tmp p in
    let idx = tmp p in
    let pa = tmp p in
    let b = tmp p in
    let lo = tmp p in
    { quads =
        [ bin inr LTU x (Imm 256L); bin hi SHR x (Imm 3L); bin idx AND (Temp hi) (Imm 31L);
          bin pa ADD (Temp s) (Temp idx); Load { dst = b; base = pa; off = 0L; width = 1 };
          bin lo AND x (Imm 7L) ];
      byte_addr = pa; byte_value = b; bit_index = lo; in_range = Temp inr }
  end

(* The quads that set ([on]) or clear bit [x] of the set at [s]. *)
let set_bit p s x on known =
  let e = bit p s x known in
  let m = tmp p in
  let nb = tmp p in
  let qs = e.quads @ [ bin m SHL e.in_range (Temp e.bit_index) ] in
  let qs =
    if on then qs @ [ bin nb OR (Temp e.byte_value) (Temp m) ]
    else
      let nm = tmp p in
      qs @ [ bin nm XOR (Temp m) (Imm (-1L)); bin nb AND (Temp e.byte_value) (Temp nm) ]
  in
  qs @ [ Store { base = e.byte_addr; off = 0L; src = Temp nb; width = 1 } ]

(* Whether the address [t] is surely 8-byte aligned. *)
let known_aligned p body t i =
  match t with
  | Imm _ -> false
  | Temp t -> (
    match place body t i with
    | Some (PAddr s) -> List.mem s p.aligned
     | Some (PSlot s) ->
       (match Ordered_table.find_opt p.f.slots s with Some sl -> sl.align >= 8 | None -> false)
    | None -> false)

let splice (body : quad array) i n (qs : quad list) =
  Array.concat
    [ Array.sub body 0 i; Array.of_list qs; Array.sub body (i + n) (Array.length body - i - n) ]

(** [body] with [body.(j)] replaced by [qs], the counts kept up to date. *)
let replace p body j qs =
  drop_quads p [ body.(j) ];
  count_quads p qs;
  splice body j 1 qs

let zero_stores b n =
  List.init (n / 8) (fun k ->
      Store { base = b; off = Int64.of_int (8 * k); src = Imm 0L; width = 8 })

(* The rewrites of whole statements: an append, a set operation written to
   its destination, a constructor built in place, elements added. *)

(* What a rewrite of a whole statement leaves: the block's new body and the
   index to go on at, or the block made by a split. *)
type shaped = Rewritten of quad array * int | Split of block

(* The pieces of [s := s + c] before its str_assign: the concat of [source]
   and a one-character string, and the two stores that make that string. *)
type append_site = {
  concat_at : int;
  length_at : int;  (** the store of the length, 1 *)
  char_at : int;  (** the store of the character *)
  char : operand;
  source : operand;
}

(* The concat call before [body.(j)] into the temporary [rr], from a string
   of one character that only it uses. *)
let concat_of_char p (body : quad array) j rr =
  let rec last_call i =
    if i < 0 then None else match body.(i) with Call _ -> Some i | _ -> last_call (i - 1)
  in
  match last_call (j - 1) with
  | None -> None
  | Some k -> (
    match body.(k) with
    | Call { fn; args = [ r'; source; (Temp d as dd) ]; _ } when calls Str_concat fn && r' = rr -> (
      if private_ p body dd k "char" 2 = None || uses p d <> 3 then None
      else
        let stores_to_d i = match body.(i) with Store { base; _ } -> base = d | _ -> false in
        match List.filter stores_to_d (sites_before p body d k) with
        | [ i0; i1 ] -> (
          match (body.(i0), body.(i1)) with
          | Store { off = 0L; src = Imm 1L; _ }, Store { off = 1L; src = char; _ } ->
            Some { concat_at = k; length_at = i0; char_at = i1; char; source }
          | _ -> None)
        | _ -> None)
    | _ -> None)

(* Whether the append may write [dst] in place: the character is not
   redefined, the concat reads [dst] itself, and nothing in between touches
   memory. *)
let appends_in_place (body : quad array) j dst site =
  let redefined =
    match site.char with Temp c -> defined_in body c site.char_at j | Imm _ -> false
  in
  (not redefined)
  && same_place body site.source site.concat_at (Temp dst) j
  && quiet body (site.concat_at + 1) j None

(* The block becomes "if length >= max then length := max else append the
   character", in blocks split off here; the block after them. *)
let split_append p (blk : block) (body : quad array) j dst mx site =
  let f = p.f in
  let app = new_block f in
  let full = new_block f in
  let after = new_block f in
  after.body <- Array.to_list (Array.sub body (j + 1) (Array.length body - j - 1));
  after.term <- blk.term;
  let n = tmp p in
  let pa = tmp p in
  let n1 = tmp p in
  let { concat_at = k; length_at = i0; char_at = i1; char = c; _ } = site in
  drop_quads p [ body.(k); body.(i0); body.(i1); body.(j) ];
  let before = Array.to_list (Array.sub body 0 j) in
  let keep = List.filteri (fun i _ -> i <> k && i <> i0 && i <> i1) before in
  let load = Load { dst = n; base = dst; off = 0L; width = 1 } in
  blk.body <- keep @ [ load ];
  blk.term <- Branch { rel = GEU; a = Temp n; b = mx; then_ = full.id; else_ = app.id };
  app.body <-
    [ bin pa ADD (Temp dst) (Temp n); Store { base = pa; off = 1L; src = c; width = 1 };
      bin n1 ADD (Temp n) (Imm 1L); Store { base = dst; off = 0L; src = Temp n1; width = 1 } ];
  app.term <- Jump { target = after.id };
  full.body <- [ Store { base = dst; off = 0L; src = mx; width = 1 } ];
  full.term <- Jump { target = after.id };
  count_quads p ((load :: app.body) @ full.body);
  count_term p blk.term;
  after

(* s := s + c, lowered as concat into a temporary then str_assign: becomes
   "if length < max then append c in place", in blocks split off here. *)
let append p (blk : block) (body : quad array) j args : shaped option =
  match args with
  | [ Temp dst; (Imm _ as mx); (Temp r as rr) ]
    when private_ p body rr j "concat" 256 <> None && uses p r = 2 -> (
    match concat_of_char p body j rr with
    | Some site when appends_in_place body j dst site ->
      Some (Split (split_append p blk body j dst mx site))
    | _ -> None)
  | _ -> None

(* d := a op b, a set operation into a temporary then a copy: the
   operation writes d directly. *)
let direct p (body : quad array) j args : shaped option =
  match args with
  | [ dst; (Temp r as rr); _ ] when private_ p body rr j "set" 32 <> None && uses p r = 2 -> (
    match List.rev (sites_before p body r j) with
    | k :: _ -> (
      match body.(k) with
      | Call ({ args = a0 :: rest; _ } as op) when is_set_op op.fn && a0 = rr ->
        if not (quiet body (k + 1) j None) then None
        else (
          match available body dst k j with
          | None | Some (Same (Imm _)) -> None
          | Some how ->
            let pend, b = materialise p how in
            drop_quads p [ body.(k); body.(j) ];
            op.args <- Temp b :: rest;
            count_quads p (body.(k) :: pend);
            let body = splice body j 1 [] in
            Some (Rewritten (splice body k 0 pend, k)))
      | _ -> None)
    | [] -> None)
  | _ -> None

(* Whether [body.(i)] is [memzero(tt, 32)]: the start of a set built in [tt]. *)
let zeroes_set (body : quad array) i tt =
  match body.(i) with
  | Call { fn; args = [ a; Imm 32L ]; _ } when calls Memzero fn -> a = tt
  | _ -> false

(* The set_range calls at [sites] build their sets in [b] instead. *)
let retarget_ranges p (body : quad array) sites b =
  List.iter
    (fun i ->
      match body.(i) with
      | Call c as x ->
        drop_quads p [ x ];
        c.args <- Temp b :: List.tl c.args;
        count_quads p [ x ]
      | _ -> ())
    sites

(* d := [a, b..c], built in a temporary then copied: built in d. *)
let build p (body : quad array) j args : shaped option =
  match args with
  | [ dst; (Temp r as rr); _ ] when private_ p body rr j "set" 32 <> None -> (
    let sites = sites_before p body r j in
    match sites with
    | [] -> None
    | i0 :: rest ->
      let a_range i =
        match body.(i) with
        | Call { fn; args = a0 :: more; _ } when calls Set_range fn ->
          a0 = rr && not (List.mem rr more)
        | _ -> false
      in
      if 1 + List.length sites <> uses p r then None
      else if not (zeroes_set body i0 rr && List.for_all a_range rest) then None
      else (
        match (available body dst i0 j, dst) with
        | (None | Some (Same (Imm _))), _ | _, Imm _ -> None
        | Some how, Temp d ->
          if not (quiet ~allow:rr body (i0 + 1) j (place body d j)) then None
          else begin
            let pend, b = materialise p how in
            retarget_ranges p body rest b;
            drop_quads p [ body.(j) ];
            let body = splice body j 1 [] in
            Some (Rewritten (replace p body i0 (pend @ zero_stores b 32), i0))
          end))
  | _ -> None

(* [body.(i0 + 1 .. j - 1)] with each set_range of [ranges] made to set (or
   clear) its bit in the set at [b], and [pend] where the first one was. *)
let rewrite_ranges p (body : quad array) ~i0 ~j ~ranges ~first_range ~pend b on =
  let rec go i acc =
    if i >= j then List.rev acc
    else
      let acc = if i = first_range then List.rev_append pend acc else acc in
      let x = body.(i) in
      if List.mem i ranges then begin
        drop_quads p [ x ];
        let fresh =
          match x with
          | Call c when on ->
            c.args <- Temp b :: List.tl c.args;
            [ x ]
          | Call { args = [ _; e; _ ]; _ } -> set_bit p b e false (byte body e i)
          | _ -> assert false
        in
        count_quads p fresh;
        go (i + 1) (List.rev_append fresh acc)
      end
      else go (i + 1) (x :: acc)
  in
  go (i0 + 1) []

(* s := s + [x] or s - [x]: the bits set or cleared in s itself. *)
let add p (body : quad array) j (routine : Runtime.t) args : shaped option =
  match args with
  | [ dst; (Temp _ as a); (Temp t as tt) ]
    when private_ p body tt j "set" 32 <> None && same_place body a j dst j -> (
    let sites = sites_before p body t j in
    let a_range i =
      match body.(i) with
      | Call { fn; args = [ a0; lo; hi ]; _ } when calls Set_range fn ->
        a0 = tt && lo <> tt && hi <> tt && (routine <> Set_diff || lo = hi)
      | _ -> false
    in
    match sites with
    | i0 :: (first_range :: _ as ranges)
      when 1 + List.length sites = uses p t && zeroes_set body i0 tt && List.for_all a_range ranges
      -> (
      match (available body a first_range j, a) with
      | (None | Some (Same (Imm _))), _ -> None
      | Some how, Temp av ->
        if not (quiet ~allow:tt body first_range j (place body av j)) then None
        else begin
          let pend, b = materialise p how in
          drop_quads p [ body.(i0); body.(j) ];
          count_quads p pend;
          let on = routine = Set_union in
          let out = rewrite_ranges p body ~i0 ~j ~ranges ~first_range ~pend b on in
          Some (Rewritten (splice body i0 (j + 1 - i0) out, i0))
        end
      | _ -> None)
    | _ -> None)
  | _ -> None

(** A rewrite of a whole statement at [body.(j)], tried before [local]. *)
let shape p blk body j = function
  | Call { fn; args; _ } -> (
    match Runtime.of_label fn, args with
    | Some Str_assign, _ -> append p blk body j args
    | Some Memcpy, [ _; _; Imm 32L ] -> (
      match direct p body j args with
      | Some r -> Some r
      | None -> build p body j args)
    | Some ((Set_union | Set_diff) as routine), _ -> add p body j routine args
    | _ -> None)
  | _ -> None

(** One run-time call at [body.(j)] replaced by quads: the new body and
    their number. *)
let local p body j = function
  | Call { fn; dst; args; _ } -> (
    match Runtime.of_label fn, dst, args with
    | Some Set_range, _, [ Temp s; x; y ] when x = y ->
      (* [x..x]: set one bit *)
      let qs = set_bit p s x true (byte body x j) in
      Some (replace p body j qs, List.length qs)
    | Some Set_in, Some d, [ x; Temp s ] ->
      (* x in s: load the byte, shift and mask *)
      let e = bit p s x (byte body x j) in
      let v = tmp p in
      let qs =
        e.quads
        @ [ bin v SHR (Temp e.byte_value) (Temp e.bit_index); bin d AND (Temp v) e.in_range ]
      in
      Some (replace p body j qs, List.length qs)
    | Some Memzero, _, [ (Temp t as a); Imm n ] ->
      (* up to 32 aligned bytes: stores of zero *)
      let n = Int64.to_int n in
      if 0 < n && n <= 32 && n mod 8 = 0 && known_aligned p body a j then begin
        let qs = zero_stores t n in
        Some (replace p body j qs, List.length qs)
      end
      else None
    | _ -> None)
  | _ -> None

(** The rewrites of [blk]: the whole statements first, then the single calls.
    The block made by a split, to go on with, or None when [blk] is done. *)
type scanned = Done of quad array | Went_on of block

let rewrite_block p (blk : block) : block option =
  let rec shapes body j =
    if j >= Array.length body then Done body
    else
      match body.(j) with
      | Call _ as q -> (
        match shape p blk body j q with
        | Some (Split after) ->
          p.count <- p.count + 1;
          Went_on after
        | Some (Rewritten (body, resume)) ->
          p.count <- p.count + 1;
          shapes body resume
        | None -> shapes body (j + 1))
      | _ -> shapes body (j + 1)
  in
  let rec locals body j =
    if j >= Array.length body then body
    else
      match body.(j) with
      | Call _ as q -> (
        match local p body j q with
        | Some (body, n) ->
          p.count <- p.count + 1;
          locals body (j + n)
        | None -> locals body (j + 1))
      | _ -> locals body (j + 1)
  in
  match shapes (Array.of_list blk.body) 0 with
  | Went_on after -> Some after
  | Done body ->
    blk.body <- Array.to_list (locals body 0);
    None

(* How many FrameAddrs name each slot, in the whole module. *)
let slot_refs (m : module_) =
  let refs = Hashtbl.create 64 in
  let note = function FrameAddr { slot = Some s; _ } -> Tbl.incr refs s | _ -> () in
  List.iter (fun f -> List.iter (fun b -> List.iter note b.body) (blocks f)) m.functions;
  refs

(* Rewrite one routine; how many rewrites. *)
let rewrite_function refs aligned (f : function_) =
  let p = { f; refs; aligned; count = 0; nuses = Hashtbl.create 256; ndefs = Hashtbl.create 256 } in
  List.iter
    (fun b ->
      count_quads p (List.map (fun phi -> Phi phi) b.phis);
      count_quads p b.body;
      count_term p b.term)
    (blocks f);
  (* a rewrite that splits a block leaves the rest in a new block, which is
     rewritten next *)
  let rec work = function
    | [] -> ()
    | b :: rest -> (
      match rewrite_block p b with Some after -> work (after :: rest) | None -> work rest)
  in
  work (blocks f);
  p.count

(* Drop the FrameAddrs of [f] that nothing uses any more. *)
let drop_dead_frame_addresses (f : function_) =
  let live = Hashtbl.create 64 in
  let note u = Hashtbl.replace live u () in
  List.iter
    (fun b ->
      List.iter (fun q -> List.iter note (Quad.uses q)) b.body;
      List.iter note (term_uses b.term))
    (blocks f);
  let used = function FrameAddr { dst; _ } -> Hashtbl.mem live dst | _ -> true in
  List.iter (fun b -> b.body <- List.filter used b.body) (blocks f)

(* In the routines that [changed], drop the FrameAddrs no longer used, then
   the slots no FrameAddr of the module names. *)
let drop_dead_slots (m : module_) changed =
  List.iter (fun f -> if changed f then drop_dead_frame_addresses f) m.functions;
  let used = Hashtbl.create 64 in
  let note_slot = function
    | FrameAddr { slot = Some s; _ } -> Hashtbl.replace used s ()
    | _ -> ()
  in
  List.iter (fun f -> List.iter (fun b -> List.iter note_slot b.body) (blocks f)) m.functions;
  let drop_unused f =
    List.iter
      (fun s -> if not (Hashtbl.mem used s) then Ordered_table.remove f.slots s)
      (Ordered_table.keys f.slots)
  in
  List.iter (fun f -> if changed f then drop_unused f) m.functions

(** Rewrite every routine of [m] (at -O, before inlining); the number of
    rewrites in each. *)
let inplace_module (m : module_) : (string * int) list =
  let refs = slot_refs m in
  let aligned = List.filter_map (fun d -> if d.align >= 8 then Some d.label else None) m.data in
  let out = List.map (fun f -> (f.name, rewrite_function refs aligned f)) m.functions in
  drop_dead_slots m (fun f -> List.assoc f.name out > 0);
  out
