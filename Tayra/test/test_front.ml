(* The front end: diagnostics, and the interpreter against clang. *)
open Tayra

let expected src =
  String.split_on_char '\n' src
  |> List.find_map (fun l ->
         let p = "// expect: " in
         let n = String.length p in
         if String.length l > n && String.sub l 0 n = p then Some (String.sub l n
             (String.length l - n))
         else None)

let diag_case path =
  let src = Frontend.read_file path in
  let want = Option.get (expected src) in
  let got =
    try ignore (Frontend.load_string ~file:"t.c" src); "no error"
    with Diag.Error d -> Printf.sprintf "%d:%d: %s" d.loc.line d.loc.col d.msg
  in
  Harness.check_detail ("diagnostic " ^ Filename.basename path) (got = want)
    (Printf.sprintf "  want: %s\n  got:  %s" want got)

let diagnostics () =
  Sys.readdir "diag" |> Array.to_list |> List.sort compare
  |> List.iter (fun f -> diag_case (Filename.concat "diag" f))

let clang_case path =
  let prog, f, tests = Harness.load_example path in
  let mine = Harness.interp_text prog tests in
  let source = Filename.concat (Sys.getcwd ()) path in
  let workdir = Harness.scratch "clang" in
  match Cref.run ~include_dir:(Filename.concat (Sys.getcwd ()) "../include") ~workdir ~source f
          tests with
  | Ok theirs ->
      Harness.check_detail ("interp = clang: " ^ Filename.basename path) (mine = theirs)
        (Printf.sprintf "interp:\n%sclang:\n%s" mine theirs)
  | Error e -> Harness.check_detail ("clang " ^ Filename.basename path) false e

let unroll_case path =
  let prog, _, tests = Harness.load_example path in
  let before = Harness.interp_text prog tests in
  let after = Harness.interp_text (Unroll.program prog) tests in
  Harness.check_detail ("unroll keeps the meaning: " ^ Filename.basename path) (before = after)
    (Printf.sprintf "before:\n%safter:\n%s" before after)

let run () =
  diagnostics ();
  List.iter clang_case (Harness.examples ());
  List.iter unroll_case (Harness.examples ())
