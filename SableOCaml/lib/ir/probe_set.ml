(* The table of CPython's setobject.c for non-negative ints: [empty] marks
   a free entry.

   Python counterpart: (Python's set of ints, iteration order included).
   Book: Sable/doc/04-ssa.md. *)

let empty = -1
let linear_probes = 9
let perturb_shift = 5

type t = {
  mutable table : int array;  (** the slots: a key or [empty] *)
  mutable mask : int;  (** the table's size minus 1 (a power of two minus 1) *)
  mutable fill : int;  (** the slots in use: what triggers a resize *)
  mutable used : int;  (** the keys in the set *)
}

let create () = { table = Array.make 8 empty; mask = 7; fill = 0; used = 0 }
let length s = s.used

(* The first entry on the probe sequence of [k] that is free or holds [k]:
   the linear probes of 9 from each perturbed position, while they fit. *)
let probe table mask k =
  let rec from i perturb =
    let probes = if i + linear_probes <= mask then linear_probes else 0 in
    let rec lin e n =
      let x = table.(e) in
      if x = empty || x = k then e
      else if n = 0 then
        let perturb = perturb lsr perturb_shift in
        from ((i * 5 + 1 + perturb) land mask) perturb
      else lin (e + 1) (n - 1)
    in
    lin i probes
  in
  from (k land mask) k

(* set_insert_clean: [k] is known to be absent and there are no dummies *)
let insert_clean table mask k = table.(probe table mask k) <- k

let mem s k = k >= 0 && s.table.(probe s.table s.mask k) = k

let resize s minused =
  let rec size n = if n <= minused then size (n lsl 1) else n in
  let newsize = size 8 in
  let old = s.table in
  let table = Array.make newsize empty in
  let mask = newsize - 1 in
  Array.iter (fun k -> if k <> empty then insert_clean table mask k) old;
  s.table <- table;
  s.mask <- mask;
  s.fill <- s.used

let add s k =
  if k < 0 then invalid_arg "Probe_set.add: negative";
  if not (mem s k) then begin
    insert_clean s.table s.mask k;
    s.fill <- s.fill + 1;
    s.used <- s.used + 1;
    if not (s.fill * 5 < s.mask * 3) then
      resize s (if s.used > 50000 then s.used * 2 else s.used * 4)
  end

let iter f s = Array.iter (fun k -> if k <> empty then f k) s.table
let fold f s acc = Array.fold_left (fun acc k -> if k <> empty then f k acc else acc) acc s.table
let elements s = List.rev (fold (fun k acc -> k :: acc) s [])

let of_list l = let s = create () in List.iter (add s) l; s

(* set_merge(so, other) *)
let merge so other =
  if other.used > 0 then begin
    if (so.fill + other.used) * 5 >= so.mask * 3 then resize so ((so.used + other.used) * 2);
    if so.fill = 0 && so.mask = other.mask && other.fill = other.used then begin
      Array.blit other.table 0 so.table 0 (Array.length other.table);
      so.fill <- other.fill;
      so.used <- other.used
    end else if so.fill = 0 then begin
      so.fill <- other.used;
      so.used <- other.used;
      Array.iter (fun k -> if k <> empty then insert_clean so.table so.mask k) other.table
    end else Array.iter (fun k -> if k <> empty then add so k) other.table
  end

(* s.copy() *)
let copy s = let r = create () in merge r s; r

(* a | b *)
let union a b = let r = copy a in merge r b; r
