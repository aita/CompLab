(* Each key has a sequence number, given when it is inserted; [order] maps
   sequence numbers to the bindings, so iterating over it in increasing order
   is iterating in insertion order.  [tbl] finds a key's number and value in
   constant time.  The list of bindings is kept until the next change, since
   the passes ask for it far more often than they change the table.

   Python counterpart: (Python's dict).
   Book: Sable/doc/03-quad.md. *)

module IntMap = Map.Make (Int)

type ('k, 'v) t = {
  tbl : ('k, int * 'v) Hashtbl.t;  (** key -> (its sequence number, its value) *)
  mutable order : ('k * 'v) IntMap.t;  (** sequence number -> binding *)
  mutable next : int;  (** the next sequence number *)
  mutable cache : ('k * 'v) list option;  (** [bindings], until the next change *)
}

let create () = { tbl = Hashtbl.create 16; order = IntMap.empty; next = 0; cache = None }
let length d = Hashtbl.length d.tbl
let mem d k = Hashtbl.mem d.tbl k
let find d k = snd (Hashtbl.find d.tbl k)
let find_opt d k = Option.map snd (Hashtbl.find_opt d.tbl k)

let replace d k v =
  d.cache <- None;
  let seq =
    match Hashtbl.find_opt d.tbl k with
    | Some (seq, _) -> seq
    | None ->
      let seq = d.next in
      d.next <- seq + 1;
      seq
  in
  Hashtbl.replace d.tbl k (seq, v);
  d.order <- IntMap.add seq (k, v) d.order

let remove d k =
  match Hashtbl.find_opt d.tbl k with
  | Some (seq, _) ->
    d.cache <- None;
    Hashtbl.remove d.tbl k;
    d.order <- IntMap.remove seq d.order
  | None -> ()

let clear d =
  d.cache <- None;
  Hashtbl.reset d.tbl;
  d.order <- IntMap.empty

let copy d = { d with tbl = Hashtbl.copy d.tbl }

let bindings d =
  match d.cache with
  | Some l -> l
  | None ->
    let l = Seq.fold_left (fun acc (_, kv) -> kv :: acc) [] (IntMap.to_rev_seq d.order) in
    d.cache <- Some l;
    l

let keys d = List.map fst (bindings d)
let values d = List.map snd (bindings d)
let iter f d = List.iter (fun (k, v) -> f k v) (bindings d)
