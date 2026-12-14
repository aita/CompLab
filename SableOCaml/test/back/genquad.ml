(* genquad DIR N [SEED] [nested]: N random Quad modules (test/back/quadgen.ml)
   as JSON files DIR/qNNN.json, to compare the OCaml back end with Python's on
   code the front end would not write.  With [nested], modules with nested
   routines sharing frame slots (Quadgen.nested_gen), for register promotion. *)
open Sable_ir

let () =
  let dir = Sys.argv.(1) and n = int_of_string Sys.argv.(2) in
  let seed = if Array.length Sys.argv > 3 then int_of_string Sys.argv.(3) else 42 in
  let st = Random.State.make [| seed |] in
  (try Sys.mkdir dir 0o755 with Sys_error _ -> ());
  for i = 0 to n - 1 do
    let gen = if Array.length Sys.argv > 4 && Sys.argv.(4) = "nested" then Quadgen_copy.nested_gen else Quadgen_copy.module_gen in
    let m = QCheck.Gen.generate1 ~rand:st gen in
    Out_channel.with_open_bin (Printf.sprintf "%s/q%03d.json" dir i) (fun oc -> output_string oc (Quadjson.to_string m))
  done
