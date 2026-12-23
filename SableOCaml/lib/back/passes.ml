(* What a pass is, and how a list of them runs.

   Python counterpart: Sable/sable/passes.py.
   Book: Sable/doc/05-scalar.md §6. *)

type level = Module | Quad | Ssa | Loops | Select | Code

let level_name = function
  | Module -> "module"
  | Quad -> "quad"
  | Ssa -> "ssa"
  | Loops -> "loops"
  | Select -> "select"
  | Code -> "code"

type counts = (string * int) list

type report =
  | Changed of bool
  | Counts of counts
  | By_routine of (string * counts) list
  | Nothing

type info = { name : string; level : level; doc : string; stats : string list }

type 'c pass = { info : info; run : 'c -> report }

type 'c step =
  | Pass : 'c pass -> 'c step
  | Fixpoint : int * 'c pass list -> 'c step
  | Nest : { info : info; enter : 'c -> 'd * counts; passes : 'd pass list } -> 'c step

type sink = { mutable counts : counts; mutable routines : (string * counts) list }

let sink () = { counts = []; routines = [] }

let make ?(stats = []) name level doc run = { info = { name; level; doc; stats }; run }
let pass ?stats name level doc run = Pass (make ?stats name level doc run)

(* [counts] with [more] added in: a known name added up, a new one at the end. *)
let add counts more =
  List.fold_left
    (fun acc (k, n) ->
      if List.mem_assoc k acc then List.map (fun (k', m) -> (k', if k = k' then m + n else m)) acc
      else acc @ [ (k, n) ])
    counts more

let zero names = List.map (fun k -> (k, 0)) names

let counters : type c. c step -> counts = function
  | Pass p -> zero p.info.stats
  | Fixpoint (_, ps) -> zero (List.concat_map (fun p -> p.info.stats) ps)
  | Nest n -> zero (n.info.stats @ List.concat_map (fun p -> p.info.stats) n.passes)

let zeros steps = List.fold_left (fun acc s -> add acc (counters s)) [] steps

let infos : type c. c step list -> info list = fun steps ->
  let one : c step -> info list = function
    | Pass p -> [ p.info ]
    | Fixpoint (_, ps) -> List.map (fun p -> p.info) ps
    | Nest n -> n.info :: List.map (fun p -> p.info) n.passes
  in
  let fresh acc i = if List.exists (fun j -> j.name = i.name) acc then acc else acc @ [ i ] in
  List.fold_left fresh [] (List.concat_map one steps)

type runner = { skip : string list }

(* What a pass reported, into [sink]; whether it changed something. *)
let record sink = function
  | Changed c -> c
  | Counts cs ->
    sink.counts <- add sink.counts cs;
    false
  | By_routine rs ->
    let add_routine (r, cs) =
      let old = Option.value ~default:[] (List.assoc_opt r sink.routines) in
      sink.routines <- (r, add old cs) :: List.remove_assoc r sink.routines
    in
    List.iter add_routine rs;
    false
  | Nothing -> false

(* One pass, unless it is skipped (then its counters are 0, except a module
   pass's, which are by routine). *)
let one runner sink (p : _ pass) ctx =
  if List.mem p.info.name runner.skip then begin
    if p.info.level <> Module then sink.counts <- add sink.counts (zero p.info.stats);
    false
  end
  else record sink (p.run ctx)

let rec run : type c. ?after:(string -> c -> unit) -> runner -> c step list -> c -> sink -> bool =
 fun ?after runner steps ctx sink ->
  let once (p : c pass) =
    let changed = one runner sink p ctx in
    Option.iter (fun f -> f p.info.name ctx) after;
    changed
  in
  let rec fixpoint n ps =
    if n = 0 then false
    else if List.fold_left (fun changed p -> once p || changed) false ps then begin
      ignore (fixpoint (n - 1) ps);
      true
    end
    else false
  in
  let step changed = function
    | Pass p -> once p || changed
    | Fixpoint (rounds, ps) -> fixpoint rounds ps || changed
    | Nest n ->
      if List.mem n.info.name runner.skip then sink.counts <- add sink.counts (counters (Nest n))
      else begin
        let inner, cs = n.enter ctx in
        sink.counts <- add sink.counts cs;
        ignore (run runner (List.map (fun p -> Pass p) n.passes) inner sink)
      end;
      Option.iter (fun f -> f n.info.name ctx) after;
      changed
  in
  List.fold_left step false steps

let counts ?after runner steps ctx =
  let s = sink () in
  ignore (run ?after runner steps ctx s);
  s.counts
