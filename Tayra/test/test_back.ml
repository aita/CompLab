(* The back end: every example simulated with iverilog against the
   reference interpreter. *)
open Tayra

let simulate path =
  let prog, _, tests = Harness.load_example path in
  let hw = Compile.hardware prog in
  let dir = Harness.scratch ("sim_" ^ Filename.remove_extension (Filename.basename path)) in
  let want = Harness.interp_text prog tests in
  let fsmd = List.map (Fsmd_interp.run hw.fsmd) tests in
  let ftext = String.concat "" (List.mapi (fun k (o, _) ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output o)) fsmd) in
  Harness.check_detail ("fsmd = interp: " ^ Filename.basename path) (ftext = want)
    (Printf.sprintf "interp:\n%sfsmd:\n%s" want ftext);
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r ->
      Harness.check_detail
        (Printf.sprintf "iverilog = interp: %s (cycles %s)" (Filename.basename path)
           (String.concat " " (List.map string_of_int r.cycles)))
        (r.text = want) (Printf.sprintf "interp:\n%siverilog:\n%s" want r.text);
      if hw.g.streams = [] then
        Harness.check ("fsmd cycles = iverilog cycles: " ^ Filename.basename path)
          (List.map snd fsmd = r.cycles)
  | Error e -> Harness.check_detail ("iverilog " ^ Filename.basename path) false e

(* The checker passes the real schedules, and catches a broken one: an
   instruction moved one step before its operand is ready. *)
let checker path =
  let prog, _, _ = Harness.load_example path in
  let g = Compile.cdfg prog in
  let cfg = Sched.default_config g in
  let s = Sched.schedule cfg g in
  let bd = Bind.share cfg g s in
  let name = Filename.basename path in
  Harness.check_detail ("schedule check: " ^ name) (Schedcheck.check cfg g s bd = [])
    (String.concat "\n" (Schedcheck.check cfg g s bd));
  let broken = ref false in
  Array.iter (fun (b : Cdfg.block) ->
      let deps = Sched.deps g b in
      Array.iteri (fun j l -> match l with
          | (i, d, _) :: _ when (not !broken) && d > 0 ->
              let sl = s.blocks.(b.bid).slots in
              sl.(j) <- { (sl.(j)) with step = sl.(i).step + d - 1 };
              broken := true
          | _ -> ()) deps) g.blocks;
  if !broken then
    Harness.check ("schedule check catches a broken schedule: " ^ name)
      (Schedcheck.check cfg g s bd <> [])

let run () =
  List.iter checker (Harness.examples ());
  List.iter simulate (Harness.examples ())

(* The pipelined examples under each requested II, with the II expected. *)
let variants = [ ("dot", "pipeline II=1", 1); ("dot", "pipeline II=2", 2); ("fir", "pipeline II=1",
    1);
                 ("fir", "pipeline II=2", 2); ("matmul", "pipeline II=1", 1);
                 ("matmul", "pipeline II=2", 2); ("prefix_sum", "pipeline II=1", 2) ]

let variant (name, loop, want_ii) =
  let path = Printf.sprintf "../examples/%s.c" name in
  let prog, _, tests = Harness.load_example path in
  let prog = Directives.apply (Directives.add Directives.none ("loop=" ^ loop)) prog in
  let hw = Compile.hardware prog in
  let iis = Array.to_list hw.sched.blocks |> List.filter_map (fun (b : Sched.block) ->
      Option.map (fun (p : Sched.pipe) -> p.ii) b.pipe) in
  let dir = Harness.scratch ("var_" ^ name) in
  let want = Harness.interp_text prog tests in
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r ->
      Harness.check_detail
        (Printf.sprintf "%s, %s: II %s, cycles %s" name loop
           (String.concat "," (List.map string_of_int iis))
           (String.concat " " (List.map string_of_int r.cycles)))
        (r.text = want && iis = [ want_ii ]) (Printf.sprintf "interp:\n%siverilog:\n%s" want r.text)
  | Error e -> Harness.check_detail (name ^ " " ^ loop) false e

let pipelined = ref 0

let random_sim src =
  let prog, _, tests = Test_mid.outputs_of src in
  let hw = try Compile.hardware prog with e ->
    QCheck.Test.fail_reportf "saved as %s\n%s"
      (Test_mid.save (Printf.sprintf "crash_%d.c" (Hashtbl.hash src)) src) (Printexc.to_string e) in
  if Array.exists (fun (b : Sched.block) -> b.pipe <> None) hw.sched.blocks then incr pipelined;
  let dir = Harness.scratch "sim_random" in
  let want = Harness.interp_text prog tests in
  let cdfg = String.concat "" (List.mapi (fun k i ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output (Cdfg_interp.run hw.g i))) tests) in
  let fsmd = List.map (Fsmd_interp.run hw.fsmd) tests in
  let ftext = String.concat "" (List.mapi (fun k (o, _) ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output o)) fsmd) in
  if cdfg <> want || ftext <> want then
    QCheck.Test.fail_reportf "saved as %s\ninterp:\n%scdfg:\n%sfsmd:\n%s"
      (Test_mid.save (Printf.sprintf "fsmd_%d.c" (Hashtbl.hash src)) src) want cdfg ftext;
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r when r.text = want && r.cycles = List.map snd fsmd -> true
  | Ok r when r.text = want ->
      QCheck.Test.fail_reportf "saved as %s\ncycles: fsmd %s, iverilog %s"
        (Test_mid.save (Printf.sprintf "cycles_%d.c" (Hashtbl.hash src)) src)
        (String.concat " " (List.map (fun (_, c) -> string_of_int c) fsmd))
        (String.concat " " (List.map string_of_int r.cycles))
  | Ok r ->
      QCheck.Test.fail_reportf "saved as %s\ninterp:\n%siverilog:\n%s"
        (Test_mid.save (Printf.sprintf "sim_%d.c" (Hashtbl.hash src)) src) want r.text
  | Error e -> QCheck.Test.fail_reportf "saved as %s\n%s"
                 (Test_mid.save (Printf.sprintf "sim_%d.c" (Hashtbl.hash src)) src) e

(* Every example also agrees without bit-width reduction. *)
let without_narrowing path =
  Compile.narrowing := false;
  Fun.protect ~finally:(fun () -> Compile.narrowing := true) (fun () ->
      let prog, _, tests = Harness.load_example path in
      let hw = Compile.hardware prog in
      let dir = Harness.scratch "wide" in
      let want = Harness.interp_text prog tests in
      match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
      | Ok r -> Harness.check ("without narrowing, iverilog = interp: " ^ Filename.basename path)
                  (r.text = want)
      | Error e -> Harness.check_detail ("without narrowing: " ^ path) false e)

(* Verilator finds nothing to warn about in any example. *)
let lint path =
  let prog, _, _ = Harness.load_example path in
  let hw = Compile.hardware prog in
  let top = Verilog.ident hw.fsmd.name in
  match Tools.lint ~dir:(Harness.scratch "lint") ~top (Verilog.design hw.fsmd) with
  | Ok () -> Harness.check ("verilator -Wall: " ^ Filename.basename path) true
  | Error e -> Harness.check_detail ("verilator -Wall: " ^ Filename.basename path) false e

let run () =
  run ();
  List.iter lint (Harness.examples ());
  List.iter without_narrowing (Harness.examples ());
  List.iter variant variants;
  let all = { Progen.arrays = true; loops = true; directives = true } in
  Test_mid.qcheck "random programs: interp = cdfg = fsmd = iverilog (and \
    cycles)" 200 all random_sim;
  Harness.check (Printf.sprintf "random programs with a pipelined loop: %d of 200" !pipelined)
    (!pipelined >= 20)
