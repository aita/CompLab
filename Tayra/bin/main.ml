(* The command line: tayra (check|run|clang) FILE.c [--top F]. *)
open Tayra

let usage () =
  prerr_endline
    "usage: tayra COMMAND FILE.c [--top NAME] [--set loop=WORDS|func=WORDS|nopartition]... \
      [--no-narrow]\n\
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

let sets = ref Directives.none

let rec options args top =
  match args with
  | "--top" :: t :: rest -> options rest (Some t)
  | "--set" :: s :: rest -> sets := Directives.add !sets s; options rest top
  | "--no-narrow" :: rest -> Compile.narrowing := false; options rest top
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

let print_schedule prog =
  let g = Compile.cdfg prog in
  let cfg = Sched.default_config g in
  let s = Modulo.apply cfg g (Sched.schedule cfg g) in
  Array.iteri (fun k (bs : Sched.block) ->
      let b = g.blocks.(k) in
      (match bs.pipe with
       | Some p -> Printf.printf "B%d: pipelined, II=%d (requested %d, ResMII %d, RecMII %d), %d \
         stage(s)\n"
                     k p.ii p.requested p.res_mii p.rec_mii p.stages
       | None -> Printf.printf "B%d: %d step(s)\n" k bs.n_steps);
      List.iteri (fun j (i : Cdfg.instr) ->
          if not (Sched.unscheduled i) then
            let sl = bs.slots.(j) in
            Printf.printf "  %3d  %5.2f-%5.2f ns  %s\n" sl.step sl.start sl.finish
              (match i.dst with Some d -> Printf.sprintf "%%%d" d.id | None ->
                  "(effect)")) b.instrs)
    s.blocks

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

let report_row file =
  let prog = Frontend.load file in
  let hw = Compile.hardware prog in
  let _, tests = tests prog file in
  let name = Filename.remove_extension (Filename.basename file) in
  let row = Report.measure ~example:name ~directives:"" hw in
  let dir = Filename.concat (Filename.get_temp_dir_name ()) ("tayra_report_" ^ name) in
  ignore (Sys.command ("mkdir -p " ^ Filename.quote dir));
  let want = String.concat "" (List.mapi (fun k inputs ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output (Interp.run prog inputs))) tests) in
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r -> { row with cycles = r.cycles; ok = r.text = want }
  | Error _ -> row

(* ---------- the results tables (design §8) ---------- *)

let scratch name =
  let d = Filename.concat (Filename.get_temp_dir_name ()) ("tayra_tables_" ^ name) in
  ignore (Sys.command ("mkdir -p " ^ Filename.quote d));
  d

let main_table dir =
  print_endline "### 主な結果\n";
  print_endline Report.header;
  List.iter (fun (e, sets, label) ->
      let path = Filename.concat dir (e ^ ".c") in
      print_endline (Report.line
          (Report.row ~dir:(scratch e) ~cells:true ~example:e ~label ~sets path)))
    (Report.variants (Filename.concat dir "variants.txt"))

let first = function c :: _ -> c | [] -> 0

let clock_table dir =
  print_endline "\n### クロック周期と状態数\n";
  print_endline "| 例 | 周期（ns） | 状態 | サイクル | 実時間（ns） | 一致 |\n|---|---|---|---|---|---|";
  List.iter (fun e ->
      List.iter (fun ns ->
          let r = Report.row ~dir:(scratch e) ~cells:false ~example:e ~label:""
              ~sets:[ Printf.sprintf "func=clock ns=%d" ns ] (Filename.concat dir (e ^ ".c")) in
          Printf.printf "| %s | %d | %d | %d | %d | %s |\n%!" e ns r.states (first r.cycles)
            (ns * first r.cycles) (if r.ok then "○" else "×")) [ 5; 10; 20 ])
    [ "popcount"; "crc32"; "sort8"; "isqrt"; "diffeq" ]

let narrow_table dir =
  print_endline "\n### 幅の縮小\n";
  print_endline "| 例 | レジスタ（ビット）なし → あり | 演算器（ビット）なし → あり | セル なし → あり | 一致 |\n\
    |---|---|---|---|---|";
  List.iter (fun e ->
      let path = Filename.concat dir (e ^ ".c") in
      let measure on =
        Compile.narrowing := on;
        let r = Report.row ~dir:(scratch e) ~cells:true ~example:e ~label:"" ~sets:[] path in
        let prog = Frontend.load path in
        (r, Report.op_bits (Compile.hardware prog)) in
      let (off, ob0), (on, ob1) = (measure false, measure true) in
      let c = function Some n -> string_of_int n | None -> "-" in
      Printf.printf "| %s | %d → %d | %d → %d | %s → %s | %s |\n\
        %!" e off.reg_bits on.reg_bits ob0 ob1
        (c off.cells) (c on.cells) (if off.ok && on.ok then "○" else "×"))
    [ "gcd"; "gcd_sub"; "dot"; "fir"; "matmul"; "popcount"; "crc32"; "sort8"; "prefix_sum";
        "isqrt"; "diffeq" ]

let fds_table dir =
  print_endline "\n### リストスケジューリングと force-directed\n";
  print_endline "| 例 | ステップ | リスト（加算・比較・乗算） | force-directed（加算・比較・乗算） |\n|---|---|---|---|";
  List.iter (fun e ->
      let r = Fds.compare (Compile.cdfg (Frontend.load (Filename.concat dir (e ^ ".c")))) in
      let show l = String.concat " / " (List.map (fun k -> string_of_int (List.assoc k l)) [ "add";
          "cmp"; "mul" ]) in
      Printf.printf "| %s | %d | %s | %s |\n%!" e r.steps (show r.list_units) (show r.fds_units))
    [ "popcount"; "crc32"; "sort8"; "isqrt"; "gcd_sub"; "diffeq" ]

let () =
  match Array.to_list Sys.argv with
  | [ _; "tables"; dir ] ->
      main_table dir; clock_table dir; narrow_table dir; fds_table dir
  | _ :: "report" :: files ->
      print_endline Report.header;
      List.iter (fun f ->
          try print_endline (Report.line (report_row f))
          with Diag.Error d -> prerr_endline (Diag.to_string d)) files
  | [ _; "--version" ] -> print_endline ("tayra " ^ Version.string)
  | _ :: cmd :: file :: rest -> (
      let top = options rest None in
      try
        let prog = Directives.apply !sets (Frontend.load ?top file) in
        match cmd with
        | "check" -> ()
        | "run" -> run_interp prog file
        | "clang" -> run_clang prog file
        | "cdfg" -> print_string (Cdfg.to_string (Compile.cdfg prog))
        | "sched" -> print_schedule prog
        | "fds" ->
            let r = Fds.compare (Compile.cdfg prog) in
            let show l = String.concat " " (List.map (fun (k, n) ->
                Printf.sprintf "%s=%d" k n) l) in
            Printf.printf "steps %d\nlist: %s\nfds:  %s\n" r.steps (show r.list_units)
                (show r.fds_units)
        | "fsmd" -> print_string (Fsmd.to_string (Compile.hardware prog).fsmd)
        | "build" -> print_string (Verilog.design (Compile.hardware prog).fsmd)
        | "sim" -> simulate prog file
        | "run-fsmd" ->
            let hw = Compile.hardware prog in
            let _, tests = tests prog file in
            List.iteri (fun k inputs ->
                let o, c = Fsmd_interp.run hw.fsmd inputs in
                Printf.printf "== test %d\n%s#cycles %d\n%!" k (Interp.show_output o) c) tests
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
