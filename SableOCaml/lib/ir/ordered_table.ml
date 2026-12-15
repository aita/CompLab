(* An insertion-ordered dictionary, with the semantics of a Python dict:
   iteration follows the order of first insertion; replacing the value of a
   present key keeps its position; removing a key and inserting it again puts
   it at the end.  The ports of the Python passes iterate over [Ordered_table]s where
   Python iterates over dicts, so that the output follows the same order. *)

type ('k, 'v) t = {
  tbl : ('k, int * 'v) Hashtbl.t;
  mutable next : int;
  mutable cache : ('k * 'v) list option;
}

let create () = { tbl = Hashtbl.create 16; next = 0; cache = None }
let length d = Hashtbl.length d.tbl
let mem d k = Hashtbl.mem d.tbl k
let find d k = snd (Hashtbl.find d.tbl k)
let find_opt d k = Option.map snd (Hashtbl.find_opt d.tbl k)

let replace d k v =
  d.cache <- None;
  match Hashtbl.find_opt d.tbl k with
  | Some (s, _) -> Hashtbl.replace d.tbl k (s, v)
  | None ->
    Hashtbl.replace d.tbl k (d.next, v);
    d.next <- d.next + 1

let remove d k =
  if Hashtbl.mem d.tbl k then begin
    d.cache <- None;
    Hashtbl.remove d.tbl k
  end

let clear d = d.cache <- None; Hashtbl.reset d.tbl

(** The bindings in order. *)
let bindings d =
  match d.cache with
  | Some l -> l
  | None ->
    let l = Hashtbl.fold (fun k (s, v) acc -> (s, k, v) :: acc) d.tbl [] in
    let l = List.sort (fun (a, _, _) (b, _, _) -> compare a b) l in
    let l = List.map (fun (_, k, v) -> (k, v)) l in
    d.cache <- Some l;
    l

let keys d = List.map fst (bindings d)
let values d = List.map snd (bindings d)
let iter f d = List.iter (fun (k, v) -> f k v) (bindings d)
let fold f d acc = List.fold_left (fun acc (k, v) -> f k v acc) acc (bindings d)

let of_list l =
  let d = create () in
  List.iter (fun (k, v) -> replace d k v) l;
  d

let copy d = { tbl = Hashtbl.copy d.tbl; next = d.next; cache = d.cache }
