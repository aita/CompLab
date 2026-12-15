(* Strings and sets in memory updated in place at -O (port of
   Sable/sable/opt/inplace.py; doc/21-backopt.md §9, F): a character appended
   to a string, a set operation written to its destination, a set constructor
   built in its destination, elements added to or removed from a set in
   memory, and single-element set_range, set_in and small aligned memzero
   calls as quads. *)

open Sable_ir
open Quad

type place = PAddr of string | PSlot of int

(* How to have a value at an earlier point: the temp itself, or a copy of its
   definition into a fresh temp. *)
type how = Same of operand | Redo of quad

let setops = [ "__rt_set_union"; "__rt_set_inter"; "__rt_set_diff" ]

type pass = {
  f : function_;
  refs : (int, int) Hashtbl.t;
  aligned : string list;
  mutable count : int;
}

let tmp p = new_temp p.f

let uses p t =
  List.fold_left
    (fun n b ->
      let n = List.fold_left (fun n q -> n + List.length (List.filter (( = ) t) (Quad.uses q))) n (List.map (fun ph -> Phi ph) b.phis) in
      let n = List.fold_left (fun n q -> n + List.length (List.filter (( = ) t) (Quad.uses q))) n b.body in
      n + List.length (List.filter (( = ) t) (term_uses b.term)))
    0 (blocks p.f)

let def_before (body : quad array) t i =
  let rec go k = if k < 0 then None else if List.mem t (defs body.(k)) then Some (k, body.(k)) else go (k - 1) in
  go (i - 1)

let defined_in (body : quad array) t i j =
  let rec go k = k < j && (List.mem t (defs body.(k)) || go (k + 1)) in
  go (max i 0)

(** What address temp [t] holds at [body.(i)], if it was made in this block. *)
let place body t i =
  match def_before body t i with
  | Some (_, Addr { sym; _ }) -> Some (PAddr sym)
  | Some (_, FrameAddr { base = None; slot = Some s; _ }) -> Some (PSlot s)
  | _ -> None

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
  | Temp t -> (
    match def_before body t i with
    | Some (_, FrameAddr { base = None; slot = Some s; _ }) when (try Hashtbl.find p.refs s with Not_found -> 0) = 1 -> (
      match Ordered_table.find_opt p.f.slots s with
      | Some sl when sl.name = name && sl.size = size ->
        let n =
          List.fold_left (fun n b -> n + List.length (List.filter (fun x -> List.mem t (defs x)) b.body)) 0 (blocks p.f)
        in
        if n = 1 then Some s else None
      | _ -> None)
    | _ -> None)

let available body t i j =
  match t with
  | Imm _ -> Some (Same t)
  | Temp x ->
    if not (defined_in body x i j) then Some (Same t)
    else (
      match def_before body x j with
      | Some (_, (Addr _ as q)) | Some (_, (FrameAddr { base = None; _ } as q)) -> Some (Redo q)
      | _ -> None)

let materialise p = function
  | Same (Temp t) -> ([], t)
  | Same (Imm _) -> assert false
  | Redo (Addr { sym; _ }) -> let n = tmp p in ([ Addr { dst = n; sym } ], n)
  | Redo (FrameAddr { slot; _ }) -> let n = tmp p in ([ FrameAddr { dst = n; slot; base = None } ], n)
  | Redo _ -> assert false

let quiet ?allow body i j dest =
  let rec go k =
    k >= j
    ||
    match body.(k) with
    | Call { fn = "__rt_set_range"; args = a0 :: _; _ } when allow <> None && Some a0 = allow -> go (k + 1)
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

(* The byte of element [x] of the set at [s]: (quads, address, byte, x and 7,
   x <u 256); with [known], x is in 0..255 and the test and mask are left out. *)
let bit p s x known =
  if known then begin
    let hi = tmp p in
    let pa = tmp p in
    let b = tmp p in
    let lo = tmp p in
    ( [ bin hi SHR x (Imm 3L); bin pa ADD (Temp s) (Temp hi); Load { dst = b; base = pa; off = 0L; width = 1 };
        bin lo AND x (Imm 7L) ],
      pa, b, lo, Imm 1L )
  end
  else begin
    let inr = tmp p in
    let hi = tmp p in
    let idx = tmp p in
    let pa = tmp p in
    let b = tmp p in
    let lo = tmp p in
    ( [ bin inr LTU x (Imm 256L); bin hi SHR x (Imm 3L); bin idx AND (Temp hi) (Imm 31L);
        bin pa ADD (Temp s) (Temp idx); Load { dst = b; base = pa; off = 0L; width = 1 }; bin lo AND x (Imm 7L) ],
      pa, b, lo, Temp inr )
  end

let set_bit p s x on known =
  let qs, pa, b, lo, inr = bit p s x known in
  let m = tmp p in
  let nb = tmp p in
  let qs = qs @ [ bin m SHL inr (Temp lo) ] in
  let qs =
    if on then qs @ [ bin nb OR (Temp b) (Temp m) ]
    else
      let nm = tmp p in
      qs @ [ bin nm XOR (Temp m) (Imm (-1L)); bin nb AND (Temp b) (Temp nm) ]
  in
  qs @ [ Store { base = pa; off = 0L; src = Temp nb; width = 1 } ]

let known_aligned p body t i =
  match t with
  | Imm _ -> false
  | Temp t -> (
    match place body t i with
    | Some (PAddr s) -> List.mem s p.aligned
    | Some (PSlot s) -> (match Ordered_table.find_opt p.f.slots s with Some sl -> sl.align >= 8 | None -> false)
    | None -> false)

let splice (body : quad array) i n (qs : quad list) =
  Array.concat [ Array.sub body 0 i; Array.of_list qs; Array.sub body (i + n) (Array.length body - i - n) ]

let zero_stores b n = List.init (n / 8) (fun k -> Store { base = b; off = Int64.of_int (8 * k); src = Imm 0L; width = 8 })

(* ------------------------------------------------------------ rewrites *)

let append p (blk : block) (body : quad array) j args : block option =
  match args with
  | [ Temp dst; (Imm _ as mx); r ] -> (
    if private_ p body r j "concat" 256 = None || (match r with Temp r -> uses p r <> 2 | _ -> true) then None
    else
      let rec last_call i = if i < 0 then None else match body.(i) with Call _ -> Some i | _ -> last_call (i - 1) in
      match last_call (j - 1) with
      | None -> None
      | Some k -> (
        match body.(k) with
        | Call { fn = "__rt_str_concat"; args = [ r'; a; d ]; _ } when r' = r -> (
          if private_ p body d k "char" 2 = None || (match d with Temp d -> uses p d <> 3 | _ -> true) then None
          else
            let stores = List.filter (fun i -> match body.(i) with Store { base; _ } -> Temp base = d | _ -> false) (List.init k Fun.id) in
            match stores with
            | [ i0; i1 ] -> (
              match body.(i0), body.(i1) with
              | Store { off = 0L; src = Imm 1L; _ }, Store { off = 1L; src = c; _ } ->
                let redefined = match c with Temp c -> defined_in body c i1 j | Imm _ -> false in
                if redefined || not (same_place body a k (Temp dst) j) || not (quiet body (k + 1) j None) then None
                else begin
                  let f = p.f in
                  let app = new_block f in
                  let full = new_block f in
                  let after = new_block f in
                  after.body <- Array.to_list (Array.sub body (j + 1) (Array.length body - j - 1));
                  after.term <- blk.term;
                  let n = tmp p in
                  let pa = tmp p in
                  let n1 = tmp p in
                  let keep = List.filteri (fun i _ -> i < j && i <> k && i <> i0 && i <> i1) (Array.to_list body) in
                  blk.body <- keep @ [ Load { dst = n; base = dst; off = 0L; width = 1 } ];
                  blk.term <- Branch { rel = GEU; a = Temp n; b = mx; then_ = full.id; else_ = app.id };
                  app.body <-
                    [ bin pa ADD (Temp dst) (Temp n); Store { base = pa; off = 1L; src = c; width = 1 };
                      bin n1 ADD (Temp n) (Imm 1L); Store { base = dst; off = 0L; src = Temp n1; width = 1 } ];
                  app.term <- Jump { target = after.id };
                  full.body <- [ Store { base = dst; off = 0L; src = mx; width = 1 } ];
                  full.term <- Jump { target = after.id };
                  Some after
                end
              | _ -> None)
            | _ -> None)
        | _ -> None))
  | _ -> None

let direct p (body : quad array) j args : quad array option =
  match args with
  | [ dst; (Temp r as rr); _ ] when private_ p body rr j "set" 32 <> None && uses p r = 2 -> (
    let rec last_use i = if i < 0 then None else if List.mem r (Quad.uses body.(i)) then Some i else last_use (i - 1) in
    match last_use (j - 1) with
    | Some k -> (
      match body.(k) with
      | Call ({ args = a0 :: rest; _ } as op) when List.mem op.fn setops && a0 = rr ->
        if not (quiet body (k + 1) j None) then None
        else (
          match available body dst k j with
          | None | Some (Same (Imm _)) -> None
          | Some how ->
            let pend, b = materialise p how in
            op.args <- Temp b :: rest;
            let body = splice body j 1 [] in
            Some (splice body k 0 pend))
      | _ -> None)
    | None -> None)
  | _ -> None

let build p (body : quad array) j args : quad array option =
  match args with
  | [ dst; (Temp r as rr); _ ] when private_ p body rr j "set" 32 <> None -> (
    let sites = List.filter (fun i -> List.mem r (Quad.uses body.(i))) (List.init j Fun.id) in
    match sites with
    | [] -> None
    | i0 :: rest ->
      if 1 + List.length sites <> uses p r then None
      else
        let zero_ok = match body.(i0) with Call { fn = "__rt_memzero"; args = [ a; Imm 32L ]; _ } -> a = rr | _ -> false in
        let ranges_ok =
          List.for_all
            (fun i ->
              match body.(i) with
              | Call { fn = "__rt_set_range"; args = a0 :: more; _ } -> a0 = rr && not (List.mem rr more)
              | _ -> false)
            rest
        in
        if not (zero_ok && ranges_ok) then None
        else (
          match available body dst i0 j, dst with
          | (None | Some (Same (Imm _))), _ | _, Imm _ -> None
          | Some how, Temp d ->
            if not (quiet ~allow:rr body (i0 + 1) j (place body d j)) then None
            else begin
              let pend, b = materialise p how in
              List.iter
                (fun i -> match body.(i) with Call c -> c.args <- Temp b :: List.tl c.args | _ -> ())
                rest;
              let body = splice body j 1 [] in
              Some (splice body i0 1 (pend @ zero_stores b 32))
            end))
  | _ -> None

let add p (body : quad array) j fn args : quad array option =
  match args with
  | [ dst; a; (Temp t as tt) ] when private_ p body tt j "set" 32 <> None -> (
    match a with
    | Imm _ -> None
    | Temp _ when not (same_place body a j dst j) -> None
    | Temp _ -> (
      let sites = List.filter (fun i -> List.mem t (Quad.uses body.(i))) (List.init j Fun.id) in
      match sites with
      | i0 :: (s1 :: _ as rest) ->
        if 1 + List.length sites <> uses p t then None
        else
          let zero_ok = match body.(i0) with Call { fn = "__rt_memzero"; args = [ x; Imm 32L ]; _ } -> x = tt | _ -> false in
          let ranges_ok =
            List.for_all
              (fun i ->
                match body.(i) with
                | Call { fn = "__rt_set_range"; args = [ a0; lo; hi ]; _ } ->
                  a0 = tt && lo <> tt && hi <> tt && (fn <> "__rt_set_diff" || lo = hi)
                | _ -> false)
              rest
          in
          if not (zero_ok && ranges_ok) then None
          else (
            match available body a s1 j, a with
            | (None | Some (Same (Imm _))), _ -> None
            | Some how, Temp av ->
              if not (quiet ~allow:tt body s1 j (place body av j)) then None
              else begin
                let pend, b = materialise p how in
                let on = fn = "__rt_set_union" in
                let out = ref [] in
                Array.iteri
                  (fun i x ->
                    if i = i0 || i = j then ()
                    else begin
                      if i = s1 then out := List.rev_append pend !out;
                      if List.mem i rest then
                        match x with
                        | Call c ->
                          if on then begin
                            c.args <- Temp b :: List.tl c.args;
                            out := x :: !out
                          end
                          else
                            let x = List.nth c.args 1 in
                            out := List.rev_append (set_bit p b x false (byte body x i)) !out
                        | _ -> assert false
                      else out := x :: !out
                    end)
                  body;
                Some (Array.of_list (List.rev !out))
              end
            | _ -> None)
      | _ -> None))
  | _ -> None

(** One rewrite of a whole statement at [body.(j)]: Some (new body, the
    block to go on with) or None. *)
let shape p blk body j = function
  | Call { fn = "__rt_str_assign"; args; _ } -> Option.map (fun b -> (None, b)) (append p blk body j args)
  | Call { fn = "__rt_memcpy"; args = [ _; _; Imm 32L ] as args; _ } -> (
    match direct p body j args with
    | Some b -> Some (Some b, blk)
    | None -> Option.map (fun b -> (Some b, blk)) (build p body j args))
  | Call { fn = ("__rt_set_union" | "__rt_set_diff") as fn; args; _ } ->
    Option.map (fun b -> (Some b, blk)) (add p body j fn args)
  | _ -> None

let local p body j = function
  | Call { fn = "__rt_set_range"; args = [ Temp s; x; y ]; _ } when x = y -> Some (splice body j 1 (set_bit p s x true (byte body x j)))
  | Call { fn = "__rt_set_in"; dst = Some d; args = [ x; Temp s ]; _ } ->
    let qs, _, b, lo, inr = bit p s x (byte body x j) in
    let v = tmp p in
    Some (splice body j 1 (qs @ [ bin v SHR (Temp b) (Temp lo); bin d AND (Temp v) inr ]))
  | Call { fn = "__rt_memzero"; args = [ (Temp t as a); Imm n ]; _ } ->
    let n = Int64.to_int n in
    if 0 < n && n <= 32 && n mod 8 = 0 && known_aligned p body a j then Some (splice body j 1 (zero_stores t n))
    else None
  | _ -> None

(** One rewrite in [blk]: the block to go on with, or None when nothing applies. *)
let rewrite_block p (blk : block) : block option =
  let body = Array.of_list blk.body in
  let n = Array.length body in
  let rec try_shape j =
    if j >= n then None
    else
      match body.(j) with
      | Call _ as q -> (
        match shape p blk body j q with
        | Some (nb, next) -> (match nb with Some b -> blk.body <- Array.to_list b | None -> ()); Some next
        | None -> try_shape (j + 1))
      | _ -> try_shape (j + 1)
  in
  let rec try_local j =
    if j >= n then None
    else
      match body.(j) with
      | Call _ as q -> (
        match local p body j q with
        | Some b -> blk.body <- Array.to_list b; Some blk
        | None -> try_local (j + 1))
      | _ -> try_local (j + 1)
  in
  let r = match try_shape 0 with Some b -> Some b | None -> try_local 0 in
  if r <> None then p.count <- p.count + 1;
  r

(** Rewrite every routine of [m] (at -O, before inlining); the number of
    rewrites in each. *)
let inplace_module (m : module_) : (string * int) list =
  let refs = Hashtbl.create 64 in
  List.iter
    (fun f ->
      List.iter
        (fun b ->
          List.iter
            (function
              | FrameAddr { slot = Some s; _ } -> Hashtbl.replace refs s (1 + try Hashtbl.find refs s with Not_found -> 0)
              | _ -> ())
            b.body)
        (blocks f))
    m.functions;
  let aligned = List.filter_map (fun d -> if d.dalign >= 8 then Some d.label else None) m.data in
  let out =
    List.map
      (fun f ->
        let p = { f; refs; aligned; count = 0 } in
        let work = ref (Ordered_table.keys f.blocks) in
        while !work <> [] do
          let id = List.hd !work in
          work := List.tl !work;
          let blk = ref (Some (block f id)) in
          while !blk <> None do
            let b = Option.get !blk in
            match rewrite_block p b with
            | Some nxt when nxt != b -> work := nxt.id :: !work; blk := None
            | nxt -> blk := nxt
          done
        done;
        (f.name, p.count))
      m.functions
  in
  List.iter
    (fun f ->
      if List.assoc f.name out > 0 then begin
        let live = Hashtbl.create 64 in
        List.iter
          (fun b ->
            List.iter (fun q -> List.iter (fun u -> Hashtbl.replace live u ()) (Quad.uses q)) b.body;
            List.iter (fun u -> Hashtbl.replace live u ()) (term_uses b.term))
          (blocks f);
        List.iter
          (fun b -> b.body <- List.filter (function FrameAddr { dst; _ } -> Hashtbl.mem live dst | _ -> true) b.body)
          (blocks f)
      end)
    m.functions;
  let used = Hashtbl.create 64 in
  List.iter
    (fun f -> List.iter (fun b -> List.iter (function FrameAddr { slot = Some s; _ } -> Hashtbl.replace used s () | _ -> ()) b.body) (blocks f))
    m.functions;
  List.iter
    (fun f ->
      if List.assoc f.name out > 0 then
        List.iter (fun s -> if not (Hashtbl.mem used s) then Ordered_table.remove f.slots s) (Ordered_table.keys f.slots))
    m.functions;
  out
