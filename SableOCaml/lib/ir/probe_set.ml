(* A set of non-negative ints that iterates in the order CPython's [set]
   does (Objects/setobject.c: open addressing, linear probes of 9, then
   perturbed probing; resized at 3/5 full).  A small int hashes to itself,
   so the order is a deterministic function of the sequence of insertions.

   Python's SSA construction and loop code iterate over sets of block ids
   and temps (dominance frontiers, definition sites, loop bodies), and that
   order decides the order of φs and the choice of exit test; to produce the
   same assembly, the port iterates over the same order.  Only what those
   passes do is supported: [add], [mem], iteration, [copy] and [union]
   (no removal: removal would leave dummies, which the passes never make). *)

let empty = -1
let linear_probes = 9
let perturb_shift = 5

type t = { mutable table : int array; mutable mask : int; mutable fill : int; mutable used : int }

let create () = { table = Array.make 8 empty; mask = 7; fill = 0; used = 0 }
let length s = s.used

let mem s k =
  let mask = s.mask in
  let rec probe i perturb =
    let probes = if i + linear_probes <= mask then linear_probes else 0 in
    let rec lin e n =
      let x = s.table.(e) in
      if x = empty then false
      else if x = k then true
      else if n = 0 then
        let perturb = perturb lsr perturb_shift in
        probe ((i * 5 + 1 + perturb) land mask) perturb
      else lin (e + 1) (n - 1)
    in
    lin i probes
  in
  probe (k land mask) k

let insert_clean table mask k =
  let rec probe i perturb =
    if table.(i) = empty then table.(i) <- k
    else begin
      let placed = ref false in
      if i + linear_probes <= mask then begin
        let j = ref 0 in
        while not !placed && !j < linear_probes do
          incr j;
          if table.(i + !j) = empty then (table.(i + !j) <- k; placed := true)
        done
      end;
      if not !placed then
        let perturb = perturb lsr perturb_shift in
        probe ((i * 5 + 1 + perturb) land mask) perturb
    end
  in
  probe (k land mask) k

let resize s minused =
  let newsize = ref 8 in
  while !newsize <= minused do newsize := !newsize lsl 1 done;
  let old = s.table in
  let table = Array.make !newsize empty in
  let mask = !newsize - 1 in
  Array.iter (fun k -> if k <> empty then insert_clean table mask k) old;
  s.table <- table;
  s.mask <- mask;
  s.fill <- s.used

let add s k =
  if k < 0 then invalid_arg "Probe_set.add: negative";
  if not (mem s k) then begin
    (* the first empty slot on the probe sequence *)
    let mask = s.mask in
    let rec probe i perturb =
      let probes = if i + linear_probes <= mask then linear_probes else 0 in
      let rec lin e n =
        if s.table.(e) = empty then e
        else if n = 0 then
          let perturb = perturb lsr perturb_shift in
          probe ((i * 5 + 1 + perturb) land mask) perturb
        else lin (e + 1) (n - 1)
      in
      lin i probes
    in
    let e = probe (k land mask) k in
    s.table.(e) <- k;
    s.fill <- s.fill + 1;
    s.used <- s.used + 1;
    if not (s.fill * 5 < mask * 3) then resize s (if s.used > 50000 then s.used * 2 else s.used * 4)
  end

let iter f s = Array.iter (fun k -> if k <> empty then f k) s.table
let fold f s acc = Array.fold_left (fun acc k -> if k <> empty then f k acc else acc) acc s.table
let elements s = List.rev (fold (fun k acc -> k :: acc) s [])
let exists p s = Array.exists (fun k -> k <> empty && p k) s.table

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

(** [s.copy()] *)
let copy s = let r = create () in merge r s; r

(** [a | b] *)
let union a b = let r = copy a in merge r b; r

(** [a |= b] *)
let update a b = merge a b
