(* backc [--target T] FILE.json [-O|-O0] [irc|naive] K OUT.s [OUT.dump] [--interp]
   The OCaml back end on a Quad JSON file: the assembly (without the runtime)
   and every dump with the stats, in the format of test/back/oracle.py. *)
open Sable_ir

let read file = In_channel.with_open_bin file In_channel.input_all
let write file s = Out_channel.with_open_bin file (fun oc -> output_string oc s)

let () =
  let target, args =
    match Array.to_list Sys.argv |> List.tl with
    | "--target" :: t :: rest -> (Sable_back.Targets.get t, rest)
    | rest -> (Sable_back.Riscv64.target, rest)
  in
  match args with
  | [ json; "--interp" ] ->
    let m = Quadjson.of_string (read json) in
    let r = Quadinterp.run ~stdin:(In_channel.input_all stdin) m in
    print_string r.output;
    (match r.ending with Out_of_fuel -> failwith "out of fuel" | e -> exit (Quadinterp.exit_code e))
  | json :: o :: ra :: k :: out :: rest ->
    let m = Quadjson.of_string (read json) in
    let r =
      Sable_back.Back.compile ~target ~optimize:(o = "-O") ~regalloc:(if ra = "irc" then Irc else Naive)
        ~k:(int_of_string k) m
    in
    write out r.program;
    (match rest with
     | [ d ] -> write d (Sable_back.Back.show_dumps [ r ] Sable_back.Back.stages ^ "==== stats ====\n" ^ Sable_back.Back.show_stats r)
     | _ -> ())
  | _ -> prerr_endline "usage: backc [--target T] FILE.json -O|-O0 irc|naive K OUT.s [OUT.dump]"; exit 2
