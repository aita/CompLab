(* sablec prog.pas [-o prog.s] [options] — the compiler's command line.

   The same options and the same behaviour as Python's `python3 -m sable`
   (Sable/sable/__main__.py): a program that uses units is compiled with
   every unit it uses, one .s per unit next to the program's, and linked
   statically by --exe and --run, or dynamically with --dynamic. -c compiles
   the file alone, a unit or a program, to one .s. *)

open Sable_ir
open Sable_asm

let prog = "sablec"

let usage =
  "usage: sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--regalloc {irc,naive}]\n\
  \              [--target {riscv64,aarch64,x86_64}] [--k K] [--dump DUMP] [--stats]\n\
  \              [--run] [--exe FILE] [--toolchain {sable,gnu}]\n\
  \              [--dynamic] [--dynamic-linker PATH] [-rpath DIR] [--interp] [--emit-quad JSON]\n\
  \              [source]"

let help =
  usage ^ "\n\nA Turbo-Pascal-like language to RISC-V (RV64IM), AArch64 and x86-64.\n\n\
  positional arguments:\n\
  \  source                a .pas program, or Quad IR as .json (from --emit-quad)\n\n\
  options:\n\
  \  -h, --help            show this help message and exit\n\
  \  -o OUTPUT             write assembly here (default: next to the source, .s)\n\
  \  -c                    compile this file alone (a unit, or a program without its units) to assembly\n\
  \  -I DIR                look for units here too, after the source's directory\n\
  \  -O                    SSA optimisations (default)\n\
  \  -O0                   no SSA, no optimisation\n\
  \  --regalloc {irc,naive}\n\
  \  --target {riscv64,aarch64,x86_64}\n\
  \                        the machine to compile for (default riscv64); aarch64 and x86_64 are assembled\n\
  \                        and linked with GNU as and ld\n\
  \  --k K                 number of registers the allocator may use (9..25 on riscv64, 9..27 on aarch64,\n\
  \                        9..14 on x86_64; default: all of them)\n\
  \  --dump DUMP           comma-separated stages to print: " ^ String.concat "," Sable_back.Back.stages ^ "\n\
  \  --stats               print what the passes did\n\
  \  --run                 assemble, link and run (under qemu-riscv64, qemu-aarch64, or directly on an x86-64 host)\n\
  \  --exe FILE            write an executable (with Sable's own assembler and linker)\n\
  \  --toolchain {sable,gnu}\n\
  \                        assembler and linker for --run: Sable's own (default) or GNU as/ld;\n\
  \                        riscv64 only (the other targets always use GNU as/ld)\n\
  \  --dynamic             link dynamically: lib<unit>.so per unit, libsablert.so and ld-sable.so beside the executable\n\
  \  --dynamic-linker PATH\n\
  \                        PT_INTERP with --dynamic (default: the ld-sable.so written beside the executable)\n\
  \  -rpath DIR            with --dynamic, add DIR to DT_RUNPATH (after $ORIGIN)\n\
  \  --interp              run the Quad IR in the interpreter instead\n\
  \  --emit-quad JSON      write the Quad IR, as lowered, as JSON\n"

(* argparse's way out: usage and message on stderr, exit code 2 *)
let error msg =
  prerr_endline usage;
  Printf.eprintf "%s: error: %s\n" prog msg;
  exit 2

type args = {
  mutable source : string option;
  mutable output : string option;
  mutable compile_only : bool;
  mutable include_ : string list;
  mutable optimize : bool;
  mutable opt_flag : string option;          (* -O or -O0, which exclude each other *)
  mutable regalloc : string;
  mutable k : int option;
  mutable target : string;
  mutable dump : string;
  mutable stats : bool;
  mutable run : bool;
  mutable exe : string option;
  mutable toolchain : string option;
  mutable dynamic : bool;
  mutable dynamic_linker : string option;
  mutable rpath : string list;
  mutable interp : bool;
  mutable emit_quad : string option;
}

let parse_args argv =
  let a = { source = None; output = None; compile_only = false; include_ = []; optimize = true; opt_flag = None;
            regalloc = "irc"; k = None; target = "riscv64"; dump = ""; stats = false; run = false; exe = None; toolchain = None;
            dynamic = false; dynamic_linker = None; rpath = []; interp = false; emit_quad = None } in
  let rec go = function
    | [] -> ()
    | arg :: rest ->
        (* --opt=value *)
        let arg, inline =
          if String.length arg > 2 && String.sub arg 0 2 = "--" then
            match String.index_opt arg '=' with
            | Some i -> (String.sub arg 0 i, Some (String.sub arg (i + 1) (String.length arg - i - 1)))
            | None -> (arg, None)
          else (arg, None) in
        let value rest =
          match inline, rest with
          | Some v, rest -> (v, rest)
          | None, v :: rest when v = "-" || String.length v = 0 || v.[0] <> '-' || (v.[0] = '-' && String.length v > 1
                                                                                      && v.[1] >= '0' && v.[1] <= '9') -> (v, rest)
          | None, _ -> error (Printf.sprintf "argument %s: expected one argument" arg) in
        let flag () = if inline <> None then error (Printf.sprintf "argument %s: ignored explicit argument '%s'" arg (Option.get inline)) in
        let opt_level f v =
          (match a.opt_flag with
           | Some g when g <> f -> error (Printf.sprintf "argument %s: not allowed with argument %s" f g)
           | _ -> ());
          a.opt_flag <- Some f; a.optimize <- v in
        match arg with
        | "-h" | "--help" -> print_string help; exit 0
        | "-o" -> let v, r = value rest in a.output <- Some v; go r
        | "-c" -> a.compile_only <- true; go rest
        | "-I" -> let v, r = value rest in a.include_ <- a.include_ @ [ v ]; go r
        | s when String.length s > 2 && String.sub s 0 2 = "-I" ->
            a.include_ <- a.include_ @ [ String.sub s 2 (String.length s - 2) ]; go rest
        | "-O" -> opt_level "-O" true; go rest
        | "-O0" -> opt_level "-O0" false; go rest
        | "--regalloc" ->
            let v, r = value rest in
            if v <> "irc" && v <> "naive" then
              error (Printf.sprintf "argument --regalloc: invalid choice: '%s' (choose from 'irc', 'naive')" v);
            a.regalloc <- v; go r
        | "--k" ->
            let v, r = value rest in
            (match int_of_string_opt (String.trim v) with
             | Some k when String.trim v <> "" && not (String.contains v 'x' || String.contains v 'o'
                                                      || String.contains v 'b' || String.contains v '_') ->
                 a.k <- Some k
             | _ -> error (Printf.sprintf "argument --k: invalid int value: '%s'" v));
            go r
        | "--target" ->
            let v, r = value rest in
            if not (List.mem v Sable_back.Targets.names) then
              error (Printf.sprintf "argument --target: invalid choice: '%s' (choose from 'riscv64', 'aarch64', 'x86_64')" v);
            a.target <- v; go r
        | "--dump" -> let v, r = value rest in a.dump <- v; go r
        | "--stats" -> flag (); a.stats <- true; go rest
        | "--run" -> flag (); a.run <- true; go rest
        | "--exe" -> let v, r = value rest in a.exe <- Some v; go r
        | "--toolchain" ->
            let v, r = value rest in
            if v <> "sable" && v <> "gnu" then
              error (Printf.sprintf "argument --toolchain: invalid choice: '%s' (choose from 'sable', 'gnu')" v);
            a.toolchain <- Some v; go r
        | "--dynamic" -> flag (); a.dynamic <- true; go rest
        | "--dynamic-linker" -> let v, r = value rest in a.dynamic_linker <- Some v; go r
        | "-rpath" -> let v, r = value rest in a.rpath <- a.rpath @ [ v ]; go r
        | "--interp" -> flag (); a.interp <- true; go rest
        | "--emit-quad" -> let v, r = value rest in a.emit_quad <- Some v; go r
        | s when String.length s > 1 && s.[0] = '-' -> error ("unrecognized arguments: " ^ s)
        | s ->
            if a.source <> None then error ("unrecognized arguments: " ^ s);
            a.source <- Some s; go rest
  in
  go argv;
  a

(* ---------------------------------------------------------------- helpers *)

let read_file = Toolchain.read_file
let write_file = Toolchain.write_file

(* pathlib's with_suffix: replace (or add) the extension of the last component *)
let with_suffix path suf =
  let dir = Filename.dirname path and base = Filename.basename path in
  let stem = match String.rindex_opt base '.' with Some i when i > 0 -> String.sub base 0 i | _ -> base in
  let p = stem ^ suf in
  if dir = "." && not (String.length path >= 2 && String.sub path 0 2 = "./") then p else Filename.concat dir p

let suffix path =
  let base = Filename.basename path in
  match String.rindex_opt base '.' with Some i when i > 0 -> String.sub base i (String.length base - i) | _ -> ""

let read_stdin () =
  if Unix.isatty Unix.stdin then "" else In_channel.input_all stdin

let gnu_link asms exe =
  let prefix = Option.value (Sys.getenv_opt "SABLE_CROSS") ~default:"riscv64-linux-gnu-" in
  let tmp = Filename.temp_file "sablec" "" in
  Sys.remove tmp; Sys.mkdir tmp 0o700;
  (* Python's link() names the one file prog.s, link_many() names them m<k>.s:
     the name is the FILE symbol in the executable *)
  let name k = match asms with [ _ ] -> "prog" | _ -> Printf.sprintf "m%d" k in
  let objs = List.mapi (fun k asm ->
      let s = Filename.concat tmp (name k ^ ".s") and o = Filename.concat tmp (name k ^ ".o") in
      write_file s asm;
      if Sys.command (Printf.sprintf "%sas -o %s %s" prefix (Filename.quote o) (Filename.quote s)) <> 0 then
        failwith "GNU as failed";
      Filename.quote o) asms in
  (* --no-relax: the runtime never sets gp, so the linker must not use it *)
  let rc = Sys.command (Printf.sprintf "%sld --no-relax -o %s %s" prefix (Filename.quote exe) (String.concat " " objs)) in
  ignore (Sys.command ("rm -rf " ^ Filename.quote tmp));
  if rc <> 0 then failwith "GNU ld failed"

(* ------------------------------------------------------------------- main *)

type part = { pname : string; is_unit : bool; uses : string list; m : Quad.module_ }

let main () =
  let a = parse_args (List.tl (Array.to_list Sys.argv)) in
  let tg = Sable_back.Targets.get a.target in
  let k = match a.k with Some k -> k | None -> Sable_back.Target.kmax tg in
  if k < tg.kmin || k > Sable_back.Target.kmax tg then error (Sable_back.Target.k_error tg);
  let riscv = a.target = "riscv64" in
  if not riscv then begin
    if a.toolchain = Some "sable" then
      error (Printf.sprintf "--toolchain sable assembles RISC-V only; %s uses GNU as and ld" a.target);
    if a.dynamic then error "--dynamic is RISC-V only (Sable's own linker and ld-sable.so)"
  end;
  let toolchain = match a.toolchain with Some t -> t | None -> if riscv then "sable" else "gnu" in
  let src = match a.source with Some s -> s | None -> error "a source file is required" in
  if a.compile_only && (a.run || a.exe <> None || a.interp) then error "-c compiles to assembly only";
  if a.dynamic && toolchain = "gnu" then error "--dynamic needs Sable's own linker (--toolchain sable)";
  let dumps = List.filter (fun s -> s <> "") (String.split_on_char ',' a.dump) in
  let bad = List.sort_uniq compare (List.filter (fun s -> not (List.mem s Sable_back.Back.stages)) dumps) in
  if bad <> [] then error ("unknown stage(s) " ^ String.concat ", " bad);
  let text =
    match read_file src with
    | t when String.is_valid_utf_8 t -> t
    | _ -> Printf.eprintf "%s: cannot read %s: not a UTF-8 text file\n" prog src; exit 1
    | exception Sys_error m ->
        (* Sys_error is "<path>: <strerror>"; Python prints the strerror *)
        let pre = src ^ ": " in
        let n = String.length pre in
        let m = if String.length m >= n && String.sub m 0 n = pre then String.sub m n (String.length m - n) else m in
        Printf.eprintf "%s: cannot read %s: %s\n" prog src m;
        exit 1
  in
  (* the program (or unit) and the units it uses *)
  let parts, alone, m =
    if suffix src = ".json" then
      match Quadjson.of_string text with
      | m -> ([], false, Lazy.from_val m)
      | exception e -> Printf.eprintf "%s: %s\n" src (Printexc.to_string e); exit 1
    else
      (* -c: the units used are read only up to "implementation" *)
      match Sable_front.Front.compile_program_ex ~full:(not a.compile_only) ~search:a.include_ src with
      | Error msg -> prerr_endline msg; exit 1
      | Ok ps ->
          let parts = List.map (fun (p : Sable_front.Front.part) ->
              { pname = p.name; is_unit = p.is_unit; uses = p.uses; m = (Sable_front.Front.lowered p).m }) ps in
          let root = List.hd parts in
          (* a unit, or -c: that one module alone, without the units it uses *)
          let alone = a.compile_only || root.is_unit in
          let parts = if alone then [ root ] else parts in
          if root.is_unit && (a.run || a.exe <> None || a.interp) then
            error (Printf.sprintf "%s is a unit: compile the program that uses it" src);
          (* one module for the interpreter; merge changes the modules it is given *)
          let m = lazy (match parts with [ p ] -> p.m | _ -> Sable_front.Front.merge (List.map (fun p -> p.m) parts)) in
          (parts, alone, m)
  in
  Option.iter (fun j -> write_file j (Quadjson.to_string (Lazy.force m))) a.emit_quad;
  if a.interp then begin
    (* Python reads all of stdin here, from a terminal too *)
    set_binary_mode_in stdin true;
    let fuel = 50_000_000 in
    match Quadinterp.run ~fuel ~stdin:(In_channel.input_all stdin) (Lazy.force m) with
    | r ->
        print_string r.output; flush stdout;
        if r.fault <> "" then Printf.eprintf "%s: --interp: %s\n" "sable" r.fault;
        exit r.code
    | exception Quadinterp.Out_of_fuel_after (out, _) ->
        print_string out; flush stdout;
        Printf.eprintf "sable: --interp: stopped after %d steps\n" fuel;
        exit 124
  end;
  (* merging changed the modules' slots: lower again for the back end *)
  let parts =
    if List.length parts > 1 && Lazy.is_val m then
      match Sable_front.Front.compile_program_ex ~search:a.include_ src with
      | Ok ps -> List.map2 (fun p (q : Sable_front.Front.part) -> { p with m = (Sable_front.Front.lowered q).m }) parts
                   (List.filteri (fun i _ -> i < List.length parts) ps)
      | Error msg -> prerr_endline msg; exit 1
    else parts in
  let regalloc = if a.regalloc = "naive" then `Naive else `Irc in
  let compile m = Sable_back.Back.compile ~target:tg ~optimize:a.optimize ~regalloc ~k m in
  let outs =
    if parts <> [] then
      List.map (fun p -> compile p.m) parts
    else [ compile (Lazy.force m) ] in
  let out = List.hd outs in
  List.iter (fun s ->
      let ds = List.filter_map (fun (o : Sable_back.Back.output) -> List.assoc_opt s o.dumps) outs in
      if List.mem s dumps && ds <> [] then Printf.printf "==== %s ====\n%s\n\n" s (String.concat "\n\n" ds))
    Sable_back.Back.stages;
  if a.stats then List.iter (fun o -> prerr_string (Sable_back.Back.show_stats o)) outs;
  let asm_path = match a.output with Some o -> o | None -> with_suffix src ".s" in
  let full_asm = out.program ^ Toolchain.target_runtime a.target in
  write_file asm_path (if alone then out.program else full_asm);
  List.iteri (fun i (p, (o : Sable_back.Back.output)) ->
      if i > 0 then write_file (Filename.concat (Filename.dirname asm_path) (String.lowercase_ascii p.pname ^ ".s")) o.program)
    (List.combine (if parts = [] then [] else parts) (if parts = [] then [] else outs));
  let exe_path =
    match a.exe with
    | Some e -> Some e
    | None when a.run -> Some (if suffix asm_path <> "" then with_suffix asm_path "" else asm_path ^ ".exe")
    | None -> None in
  Option.iter (fun exe ->
      try
        if not riscv then
          Toolchain.link_target a.target (full_asm :: List.map (fun (o : Sable_back.Back.output) -> o.program) (List.tl outs)) exe
        else if a.dynamic then begin
          let units = List.filteri (fun i _ -> i > 0) (List.combine parts outs) in
          ignore (Toolchain.link_dynamic ?interp:a.dynamic_linker ~rpath:a.rpath ~program:out.program ~exe
                    ~uses:(match parts with p :: _ -> p.uses | [] -> [])
                    ~units:(List.map (fun (p, (o : Sable_back.Back.output)) -> (p.pname, o.program, p.uses)) units) ())
        end else if List.length outs > 1 && toolchain = "gnu" then
          gnu_link (full_asm :: List.map (fun (o : Sable_back.Back.output) -> o.program) (List.tl outs)) exe
        else if List.length outs > 1 then
          write_file exe (Toolchain.link_units (List.map (fun (o : Sable_back.Back.output) -> o.program) outs))
        else if toolchain = "gnu" then gnu_link [ full_asm ] exe
        else write_file exe (Toolchain.link_own out.program);
        Unix.chmod exe 0o755
      with
      | Assembler.Asm_error (l, msg) -> Printf.eprintf "sable: line %d: %s\n" l msg; exit 4
      | Linker.Link_error msg -> Printf.eprintf "sable: %s\n" msg; exit 4
      | Failure msg -> Printf.eprintf "sable: %s\n" msg; exit 4) exe_path;
  if a.run then begin
    let exe = Option.get exe_path in
    let exe = if Filename.is_implicit exe then Filename.concat "." exe else exe in
    let stdin = read_stdin () in
    let stdout_s, code = if riscv then Toolchain.run_exe ~stdin exe else Toolchain.run_target ~stdin a.target exe in
    print_string stdout_s;
    exit code
  end;
  exit 0

let () = main ()
