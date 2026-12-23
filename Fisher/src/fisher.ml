(* コマンド行。使い方は README にある。 *)

open Lambda

let usage =
  "usage: fisher <command> [options] (FILE | -e TERM)\n\
   commands:\n\
  \  run       reduce each term, printing every step\n\
  \  index     print each term with de Bruijn indices\n\
  \  graph     print every term reachable by beta reduction\n\
  \  develop   contract every visible redex at once, repeatedly\n\
  \  capture   compare naive and capture-avoiding substitution on a redex\n\
   options:\n\
  \  -s STRATEGY   normal (default), applicative, name, value\n\
  \  -n LIMIT      steps (default 100), or nodes for graph\n\
  \  -q            print only the last term"

let plural n what = Printf.sprintf "%d %s%s" n what (if n = 1 then "" else "s")

let die msg = prerr_endline ("fisher: " ^ msg); exit 2

type options = {
  mutable strategy : string;
  mutable limit : int;
  mutable quiet : bool;
  mutable source : (string * string) option; (* 名前と中身 *)
}

let read_file path =
  try
    let ic = open_in_bin path in
    Fun.protect
      ~finally:(fun () -> close_in ic)
      (fun () -> really_input_string ic (in_channel_length ic))
  with Sys_error msg -> die msg

let parse_args args =
  let o = { strategy = "normal"; limit = 100; quiet = false; source = None } in
  let rec go = function
    | [] -> o
    | "-s" :: s :: rest when List.mem_assoc s Reduce.strategies -> o.strategy <- s; go rest
    | "-n" :: n :: rest when Option.fold ~none:false ~some:(fun n -> n > 0) (int_of_string_opt n) ->
      o.limit <- int_of_string n;
      go rest
    | "-q" :: rest -> o.quiet <- true; go rest
    | "-e" :: t :: rest when o.source = None -> o.source <- Some ("-e", t); go rest
    | f :: rest when o.source = None && f <> "" && f.[0] <> '-' ->
      o.source <- Some (f, read_file f);
      go rest
    | a :: _ -> die ("bad argument " ^ a ^ "\n" ^ usage)
  in
  go args

(* 定義は、それより後ろの項へ代入で展開する。定義どうしの再帰はない。 *)
let terms (name, src) =
  let fail line msg = die (Printf.sprintf "%s:%d: %s" name line msg) in
  let items = try Parse.file src with Parse.Error (line, msg) -> fail line msg in
  let expand defs t = List.fold_left (fun t (x, d) -> Named.subst x d t) t defs in
  let step (defs, out) (line, item) =
    match item with
    | Parse.Eval t -> (defs, (t, expand defs t) :: out)
    | Parse.Define (x, t) ->
      let t = expand defs t in
      (match Named.S.choose_opt (Named.free t) with
       | Some y -> fail line (Printf.sprintf "%s is not defined, in the definition of %s" y x)
       | None -> ((x, t) :: List.remove_assoc x defs, out))
  in
  List.rev (snd (List.fold_left step ([], []) items))

let run o ctx t =
  let show t = Named.to_string (Debruijn.to_named ctx t) in
  let n = ref (-1) in
  let each t =
    incr n;
    if not o.quiet then print_endline ((if !n = 0 then "    " else "  → ") ^ show t)
  in
  let last = Reduce.run ~each ~limit:o.limit (List.assoc o.strategy Reduce.strategies) t in
  match last with
  | Stopped t ->
    if o.quiet then print_endline ("    " ^ show t);
    let normal = Reduce.steps t = [] in
    Printf.printf "  %s, %s\n" (plural !n "step")
      (if normal then "normal form" else "stopped, but not a normal form")
  | Out_of_fuel t ->
    if o.quiet then print_endline ("    " ^ show t);
    Printf.printf "  gave up after %s\n" (plural !n "step")

let develop o ctx t =
  let step t = if Reduce.steps t = [] then None else Some (Reduce.develop t) in
  let n = ref (-1) in
  let each t =
    incr n;
    print_endline ((if !n = 0 then "    " else "  ⇒ ") ^ Named.to_string (Debruijn.to_named ctx t))
  in
  match Reduce.run ~each ~limit:o.limit step t with
  | Stopped _ -> Printf.printf "  %s, normal form\n" (plural !n "development")
  | Out_of_fuel _ -> Printf.printf "  gave up after %s\n" (plural !n "development")

let graph o ctx t =
  let nodes, cut = Reduce.graph ~limit:o.limit t in
  List.iter
    (fun (i, t, next, dropped) ->
      let normal = Reduce.steps t = [] in
      Printf.printf "  %d: %s   %s\n" i
        (Named.to_string (Debruijn.to_named ctx t))
        (if normal then "(normal form)"
         else "→ " ^ String.concat ", " (List.map string_of_int next @ if dropped then [ "..." ] else [])))
    nodes;
  if cut then Printf.printf "  gave up after %s\n" (plural (List.length nodes) "term")

let capture t =
  match t with
  | Named.App (Lam (x, b), s) ->
    Printf.printf "    naive:   %s\n" (Named.to_string (Named.subst_naive x s b));
    Printf.printf "    correct: %s\n" (Named.to_string (Named.subst x s b))
  | _ -> print_endline "    not a redex"

let () =
  match Array.to_list Sys.argv |> List.tl with
  | ("-h" | "--help") :: _ -> print_endline usage
  | cmd :: args when List.mem cmd [ "run"; "index"; "graph"; "develop"; "capture" ] ->
    let o = parse_args args in
    let source = match o.source with Some s -> s | None -> die usage in
    List.iter
      (fun (written, t) ->
        print_endline (Named.to_string written);
        (* 自由変数は、名前順に外側の束縛として扱う。 *)
        let ctx = Named.S.elements (Named.free t) in
        let d = Debruijn.of_named ctx t in
        match cmd with
        | "run" -> run o ctx d
        | "develop" -> develop o ctx d
        | "graph" -> graph o ctx d
        | "capture" -> capture t
        | _ ->
          Printf.printf "    %s%s\n" (Debruijn.to_string d)
            (if ctx = [] then ""
             else
               "   with "
               ^ String.concat ", " (List.mapi (fun i x -> Printf.sprintf "%d = %s" i x) ctx)))
      (terms source)
  | _ -> die usage
