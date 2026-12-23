type loc = { file : string; line : int; col : int }

let none = { file = "<tayra>"; line = 0; col = 0 }

type t = { loc : loc; msg : string; hint : string option }

exception Error of t

let error loc fmt = Printf.ksprintf (fun msg -> raise (Error { loc; msg; hint = None })) fmt

let error_hint loc hint fmt =
  Printf.ksprintf (fun msg -> raise (Error { loc; msg; hint = Some hint })) fmt

let to_string d =
  let head = Printf.sprintf "%s:%d:%d: error: %s" d.loc.file d.loc.line d.loc.col d.msg in
  match d.hint with None -> head | Some h -> head ^ "\n  hint: " ^ h

let warn loc fmt =
  Printf.ksprintf
    (fun msg -> Printf.eprintf "%s:%d:%d: warning: %s\n%!" loc.file loc.line loc.col msg)
    fmt
