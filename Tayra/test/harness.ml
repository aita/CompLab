open Tayra

let failed = ref 0

let check_detail name ok detail =
  if ok then Printf.printf "ok    %s\n%!" name
  else (incr failed; Printf.printf "FAIL  %s\n%s\n%!" name detail)

let check name ok = check_detail name ok ""
let failures () = !failed

let examples () =
  Sys.readdir "../examples" |> Array.to_list
  |> List.filter (fun f -> Filename.check_suffix f ".c")
  |> List.sort compare |> List.map (Filename.concat "../examples")

let load_example path =
  let prog = Frontend.load path in
  let f = Tast.find_func prog prog.top in
  let specs = Vectors.parse (Frontend.read_file path) in
  (prog, f, List.mapi (fun k s -> Vectors.inputs f ~seed:k s) specs)

let scratch name =
  let d = Filename.concat (Sys.getcwd ()) ("scratch/" ^ name) in
  ignore (Sys.command ("mkdir -p " ^ Filename.quote d));
  d

let interp_text prog tests =
  String.concat "" (List.mapi (fun k inputs ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output (Interp.run prog inputs))) tests)
