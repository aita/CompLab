open Cdfg

type result = { steps : int; list_units : (string * int) list; fds_units : (string * int) list }

let kinds = [ "add"; "cmp"; "mul" ]

let kind (i : instr) = match Cost.resource i.op with
  | Some (Cost.R_add | Cost.R_cmp | Cost.R_mul as r) -> Some (Cost.res_name r) | _ -> None

(* Dependence distances without chaining: a unit operation's result is
   ready after max(1, latency) steps; other operations are wires. *)
let edges f (b : block) instrs =
  List.concat (Array.to_list (Array.mapi (fun j l ->
      List.map (fun (i, d, chained) ->
          let d = if chained && kind instrs.(i) <> None then max d 1 else d in (i, j, d)) l)
      (Sched.deps f b)))

let asap n es fixed =
  let a = Array.make n 0 in
  for _ = 0 to n do
    List.iter (fun (i, j, d) -> a.(j) <- max a.(j) (a.(i) + d)) es;
    Array.iteri (fun k f -> match f with Some s -> a.(k) <- s | None -> ()) fixed
  done;
  a

let alap n es fixed len =
  let a = Array.make n (len - 1) in
  for _ = 0 to n do
    List.iter (fun (i, j, d) -> a.(i) <- min a.(i) (a.(j) - d)) es;
    Array.iteri (fun k f -> match f with Some s -> a.(k) <- s | None -> ()) fixed
  done;
  a

let usage instrs steps len =
  List.map (fun k ->
      let c = Array.make (max len 1) 0 in
      Array.iteri (fun j i -> if kind i = Some k then c.(steps.(j)) <- c.(steps.(j)) + 1) instrs;
      (k, Array.fold_left max 0 c)) kinds

(* The distribution graph of a kind: the expected operations per step. *)
let dg instrs lo hi k len =
  let g = Array.make len 0. in
  Array.iteri (fun j i -> if kind i = Some k then
                  for s = lo.(j) to hi.(j) do
                    g.(s) <- g.(s) +. (1. /. float_of_int (hi.(j) - lo.(j) + 1)) done) instrs;
  g

let force instrs lo hi len j s =
  match kind instrs.(j) with
  | None -> 0.
  | Some k ->
      let g = dg instrs lo hi k len in
      let p = 1. /. float_of_int (hi.(j) - lo.(j) + 1) in
      let f = ref 0. in
      for x = lo.(j) to hi.(j) do f := !f +. (g.(x) *. ((if x = s then 1. else 0.) -. p)) done;
      !f

let fds_block f (b : block) =
  let instrs = Array.of_list b.instrs |> Array.map (fun i -> i) in
  let n = Array.length instrs in
  let es = edges f b instrs in
  let none = Array.make n None in
  let a0 = asap n es none in
  let len = 1 + Array.fold_left max 0 (Array.mapi (fun j a ->
      a + (if kind instrs.(j) <> None then max 0 (Cost.latency instrs.(j) - 1) else 0)) a0) in
  let fixed = Array.make n None in
  let rec loop () =
    let lo = asap n es fixed and hi = alap n es fixed len in
    let best = ref None in
    Array.iteri (fun j (i : instr) ->
        if fixed.(j) = None && kind i <> None then
          for s = lo.(j) to hi.(j) do
            (* The successors and predecessors are pushed by the choice too. *)
            let fx = Array.copy fixed in
            fx.(j) <- Some s;
            let lo' = asap n es fx and hi' = alap n es fx len in
            let total = ref (force instrs lo hi len j s) in
            Array.iteri (fun k _ -> if k <> j && fixed.(k) = None && kind instrs.(k) <> None
                                       && (lo'.(k) <> lo.(k) || hi'.(k) <> hi.(k)) then
                            total := !total +. force instrs lo' hi' len k lo'.(k)) instrs;
            match !best with
            | Some (_, _, b) when b <= !total -> ()
            | _ -> best := Some (j, s, !total)
          done) instrs;
    match !best with
    | Some (j, s, _) -> fixed.(j) <- Some s; loop ()
    | None -> asap n es fixed
  in
  let steps = loop () in
  List.iter (fun (i, j, d) -> if steps.(j) < steps.(i) + d || steps.(j) >= len then
                failwith "Fds: the schedule breaks a dependence") es;
  (len, usage instrs a0 len, usage instrs steps len)

let compare (f : func) =
  List.fold_left (fun acc (b : block) ->
      if b.loop <> None && (match b.loop with Some { pipeline = Some _; _ } -> true | _ ->
          false) then acc
      else
        let len, l, d = fds_block f b in
        let mx a b = List.map (fun k -> (k, max (List.assoc k a) (List.assoc k b))) kinds in
        { steps = acc.steps + len; list_units = mx acc.list_units l; fds_units =
            mx acc.fds_units d })
    { steps = 0; list_units = List.map (fun k -> (k, 0)) kinds; fds_units = List.map (fun k -> (k,
        0)) kinds }
    (Array.to_list f.blocks)
