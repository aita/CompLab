(* The middle: the CDFG interpreter against the reference interpreter, on
   the examples and on random programs (QCheck). *)
open Tayra

let save name src =
  let d = Harness.scratch "regress" in
  let path = Filename.concat d name in
  Out_channel.with_open_bin path (fun oc -> output_string oc src);
  path

let outputs_of src =
  let prog = try Frontend.load_string ~file:"random.c" src
    with Diag.Error d ->
      QCheck.Test.fail_reportf "rejected: %s\nsaved as %s" (Diag.to_string d)
        (save (Printf.sprintf "rejected_%d.c" (Hashtbl.hash src)) src) in
  let f = Tast.find_func prog prog.top in
  let tests = List.mapi (fun k s -> Vectors.inputs f ~seed:k s) (Vectors.parse src) in
  (prog, f, tests)

let cdfg_text g tests =
  String.concat "" (List.mapi (fun k inputs ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output (Cdfg_interp.run g inputs))) tests)

(* AST = CDFG on one random program; the program is saved when they differ. *)
let ast_cdfg src =
  let prog, _, tests = outputs_of src in
  let a = Harness.interp_text prog tests in
  let b = cdfg_text (Compile.cdfg prog) tests in
  if a <> b then
    QCheck.Test.fail_reportf "saved as %s\nreference:\n%scdfg:\n%s"
      (save (Printf.sprintf "cdfg_%d.c" (Hashtbl.hash src)) src) a b;
  true

let ast_clang src =
  let prog, f, tests = outputs_of src in
  let path = save (Printf.sprintf "clang_%d.c" (Hashtbl.hash src)) src in
  match Cref.run ~include_dir:(Filename.concat (Sys.getcwd ()) "../include")
          ~workdir:(Harness.scratch "clang") ~source:path f tests with
  | Ok c -> let a = Harness.interp_text prog tests in
      if a <> c then QCheck.Test.fail_reportf "%s\nreference:\n%sclang:\n%s" path a c; true
  | Error e -> QCheck.Test.fail_reportf "%s: %s" path e

let print_src s = s

let examples () =
  List.iter (fun path ->
      let prog, _, tests = Harness.load_example path in
      let a = Harness.interp_text prog tests and b = cdfg_text (Compile.cdfg prog) tests in
      Harness.check_detail ("cdfg = interp: " ^ Filename.basename path) (a = b)
        (Printf.sprintf "interp:\n%scdfg:\n%s" a b)) (Harness.examples ())

let qcheck name count feats prop =
  let t = QCheck.Test.make ~name ~count (QCheck.make ~print:print_src (Progen.gen feats)) prop in
  let r = QCheck_base_runner.run_tests ~verbose:false ~rand:(Random.State.make [| 42 |]) [ t ] in
  Harness.check name (r = 0)

let run () =
  examples ();
  let all = { Progen.arrays = true; loops = true; directives = true } in
  qcheck "random programs: interp = clang" 100 all ast_clang;
  qcheck "random programs: interp = cdfg" 1000 all ast_cdfg
