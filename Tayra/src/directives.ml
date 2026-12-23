open Tast

type t = { loop : string list option; func : string list list; no_partition : bool }

let none = { loop = None; func = []; no_partition = false }
let words s = List.filter (( <> ) "") (String.split_on_char ' ' s)

let add t arg =
  match String.index_opt arg '=' with
  | _ when arg = "nopartition" -> { t with no_partition = true }
  | Some i -> (
      let k = String.sub arg 0 i and v = String.sub arg (i + 1) (String.length arg - i - 1) in
      match k with
      | "loop" -> { t with loop = Some (if v = "none" then [] else words v) }
      | "func" -> { t with func = t.func @ [ words v ] }
      | _ -> Diag.error Diag.none "unknown --set '%s' (loop=..., func=... or nopartition)" arg)
  | None -> Diag.error Diag.none "unknown --set '%s' (loop=..., func=... or nopartition)" arg

let loop_pragma l = function
  | [] -> no_loop_pragma
  | ws -> Check.loop_pragma_of_words l no_loop_pragma ws

let rec stmts t ss = List.map (stmt t) ss

and stmt t s =
  match s with
  | If (c, a, b) -> If (c, stmts t a, stmts t b)
  | While (c, b, p, l) -> While (c, stmts t b, p, l)
  | For f ->
      let fp = match t.loop with
        | Some ws when f.fp.pipeline <> None -> loop_pragma f.floc ws
        | _ -> f.fp in
      For { f with fp; body = stmts t f.body }
  | s -> s

let apply t prog =
  let top fn =
    let pragma = List.fold_left (Check.func_pragma_of_words fn.floc) fn.pragma t.func in
    let pragma = if t.no_partition then { pragma with partitions = [] } else pragma in
    { fn with pragma; body = stmts t fn.body } in
  { prog with funcs = List.map (fun fn -> if fn.fname = prog.top then top fn else fn) prog.funcs }

let label t =
  String.concat "; " (
    (match t.loop with Some [] -> [ "ループの指示子なし" ] | Some ws -> [ String.concat " " ws ] | None ->
        [])
    @ List.map (String.concat " ") t.func
    @ if t.no_partition then [ "partition なし" ] else [])
