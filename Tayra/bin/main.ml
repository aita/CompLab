(* The command line: tayra (check|run|clang) FILE.c [--top F]. *)
open Tayra

let usage () =
  prerr_endline
    "usage: tayra COMMAND FILE.c [--top NAME]\n\
     commands:\n\
    \  check   parse and check only\n\
    \  run     run the tests (//! test lines) on the reference interpreter\n\
    \  clang   run the tests on the program compiled by clang\n\
    \  cdfg    print the CDFG\n\
    \  run-cdfg  run the tests on the CDFG interpreter\n\
    \  fsmd    print the state machine\n\
    \  build   print the Verilog\n\
    \  sim     run the tests on the Verilog with iverilog";
  exit 2

let rec options args top =
  match args with
  | "--top" :: t :: rest -> options rest (Some t)
  | [] -> top
  | a :: _ -> Printf.eprintf "tayra: unknown option '%s'\n" a; usage ()

let tests prog file =
  let f = Tast.find_func prog prog.Tast.top in
  let specs = Vectors.parse (Frontend.read_file file) in
  (f, List.mapi (fun k s -> Vectors.inputs f ~seed:k s) specs)

let run_interp prog file =
  let _, tests = tests prog file in
  List.iteri (fun k inputs ->
      Printf.printf "== test %d\n%s%!" k (Interp.show_output (Interp.run prog inputs))) tests

let include_dir () =
  let exe = Sys.executable_name in
  let candidates = [ Filename.concat (Filename.dirname exe) "../include";
                     Filename.concat (Filename.dirname exe) "../../../include"; "include" ] in
  match List.find_opt (fun d -> Sys.file_exists (Filename.concat d "tayra.h")) candidates with
  | Some d -> d
  | None -> "include"

let run_clang prog file =
  let f, tests = tests prog file in
  let workdir = Filename.get_temp_dir_name () in
  let source = if Filename.is_relative file then Filename.concat (Sys.getcwd ()) file else file in
  match Cref.run ~include_dir:(include_dir ()) ~workdir ~source f tests with
  | Ok out -> print_string out
  | Error e -> prerr_string e; exit 1

let simulate prog file =
  let hw = Compile.hardware prog in
  let _, tests = tests prog file in
  let dir = Filename.concat (Filename.get_temp_dir_name ()) ("tayra_" ^ prog.Tast.top) in
  ignore (Sys.command ("mkdir -p " ^ Filename.quote dir));
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r ->
      print_string r.text;
      Printf.printf "cycles: %s\n" (String.concat " " (List.map string_of_int r.cycles))
  | Error e -> prerr_string e; exit 1

let () =
  match Array.to_list Sys.argv with
  | [ _; "--version" ] -> print_endline ("tayra " ^ Version.string)
  | _ :: cmd :: file :: rest -> (
      let top = options rest None in
      try
        let prog = Frontend.load ?top file in
        match cmd with
        | "check" -> ()
        | "run" -> run_interp prog file
        | "clang" -> run_clang prog file
        | "cdfg" -> print_string (Cdfg.to_string (Compile.cdfg prog))
        | "fsmd" -> print_string (Fsmd.to_string (Compile.hardware prog).fsmd)
        | "build" -> print_string (Verilog.design (Compile.hardware prog).fsmd)
        | "sim" -> simulate prog file
        | "run-cdfg" ->
            let g = Compile.cdfg prog in
            let _, tests = tests prog file in
            List.iteri (fun k inputs ->
                Printf.printf "== test %d\n%s%!" k
                  (Interp.show_output (Cdfg_interp.run g inputs))) tests
        | _ -> usage ()
      with
      | Diag.Error d -> prerr_endline (Diag.to_string d); exit 1
      | Interp.Error (l, msg) ->
          prerr_endline (Diag.to_string { Diag.loc = l; msg; hint = None }); exit 1)
  | _ -> usage ()
