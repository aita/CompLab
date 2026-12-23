type spec = (string * string) list

let starts_with p s = String.length s >= String.length p && String.sub s 0 (String.length p) = p

let parse src =
  String.split_on_char '\n' src
  |> List.filter_map (fun line ->
         let line = String.trim line in
         if starts_with "//! test" line then
           let words = String.split_on_char ' ' (String.sub line 8 (String.length line - 8)) in
           Some (List.filter_map (fun w ->
               match String.index_opt w '=' with
               | Some i -> Some (String.sub w 0 i, String.sub w (i + 1) (String.length w - i - 1))
               | None -> None) words)
         else None)

let bad fmt = Printf.ksprintf failwith fmt

(* [rand], [rand(lo,hi)], [iota], [[...]] or an integer; [*n] split off. *)
let split_count v =
  match String.rindex_opt v '*' with
  | Some i -> (String.sub v 0 i, int_of_string (String.sub v (i + 1) (String.length v - i - 1)))
  | None -> (v, -1)

let uniform rng (ty : Ty.t) =
  if ty.width <= 30 then
    let lo, hi = Ty.range ty in
    lo + Random.State.int rng (hi - lo + 1)
  else Ty.convert ty (Int64.to_int (Random.State.int64 rng Int64.max_int))

let gen rng (ty : Ty.t) v =
  if v = "rand" then fun _ -> uniform rng ty
  else if starts_with "rand(" v then
    match String.split_on_char ',' (String.sub v 5 (String.length v - 6)) with
    | [ a; b ] ->
        let lo = int_of_string a and hi = int_of_string b in
        fun _ -> Ty.convert ty (lo + Random.State.int rng (hi - lo + 1))
    | _ -> bad "malformed %s" v
  else if v = "iota" then fun i -> Ty.convert ty i
  else
    match int_of_string_opt v with
    | Some n -> fun _ -> Ty.convert ty n
    | None -> bad "bad test value '%s'" v

let list_of v =
  if String.length v >= 2 && v.[0] = '[' then
    Some (String.sub v 1 (String.length v - 2) |> String.split_on_char ','
          |> List.filter (fun s -> s <> "") |> List.map (fun s -> int_of_string (String.trim s)))
  else None

let input rng (p : Tast.param) v =
  match p with
  | Tast.P_scalar x -> Interp.Scalar (gen rng x.vty (Option.value v ~default:"0") 0)
  | Tast.P_array a -> (
      let n = Tast.size a in
      match Option.map (fun v -> (v, list_of v)) v with
      | None -> Interp.Array (Array.make n 0)
      | Some (_, Some l) -> Interp.Array (Array.init n (fun i ->
          if i < List.length l then Ty.convert a.elt (List.nth l i) else 0))
      | Some (v, None) -> let g = gen rng a.elt v in Interp.Array (Array.init n g))
  | Tast.P_stream s -> (
      match Option.map (fun v -> (v, list_of v)) v with
      | None -> Interp.Stream []
      | Some (_, Some l) -> Interp.Stream (List.map (Ty.convert s.selt) l)
      | Some (v, None) ->
          let v, n = split_count v in
          let g = gen rng s.selt v in
          Interp.Stream (List.init (max n 0) g))

let pname = function
  | Tast.P_scalar v -> v.name | Tast.P_array a -> a.aname | Tast.P_stream s -> s.sname

let inputs (f : Tast.func) ~seed spec =
  let rng = Random.State.make [| seed |] in
  List.iter (fun (k, _) ->
      if not (List.exists (fun p -> pname p = k) f.params) then
        bad "test names '%s', which is not a parameter of '%s'" k f.fname) spec;
  List.map (fun p -> input rng p (List.assoc_opt (pname p) spec)) f.params
