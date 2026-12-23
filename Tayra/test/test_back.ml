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

let run () = List.iter simulate (Harness.examples ())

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
