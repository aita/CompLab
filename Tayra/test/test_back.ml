(* The back end: every example simulated with iverilog against the
   reference interpreter. *)
open Tayra

let simulate path =
  let prog, _, tests = Harness.load_example path in
  let hw = Compile.hardware prog in
  let dir = Harness.scratch ("sim_" ^ Filename.remove_extension (Filename.basename path)) in
  let want = Harness.interp_text prog tests in
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r ->
      Harness.check_detail
        (Printf.sprintf "iverilog = interp: %s (cycles %s)" (Filename.basename path)
           (String.concat " " (List.map string_of_int r.cycles)))
        (r.text = want) (Printf.sprintf "interp:\n%siverilog:\n%s" want r.text)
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

let random_sim src =
  let prog, _, tests = Test_mid.outputs_of src in
  let hw = Compile.hardware prog in
  let dir = Harness.scratch "sim_random" in
  let want = Harness.interp_text prog tests in
  match Sim.run ~dir ~design:(Verilog.design hw.fsmd) ~tb:(Testbench.text hw.fsmd tests) with
  | Ok r when r.text = want -> true
  | Ok r ->
      QCheck.Test.fail_reportf "saved as %s\ninterp:\n%siverilog:\n%s"
        (Test_mid.save (Printf.sprintf "sim_%d.c" (Hashtbl.hash src)) src) want r.text
  | Error e -> QCheck.Test.fail_reportf "saved as %s\n%s"
                 (Test_mid.save (Printf.sprintf "sim_%d.c" (Hashtbl.hash src)) src) e

let run () =
  run ();
  let all = { Progen.arrays = true; loops = true; directives = true } in
  Test_mid.qcheck "random programs: interp = iverilog" 100 all random_sim
