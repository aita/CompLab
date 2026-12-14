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

(* Python's options, in the order its argparse knows them: prefix matching
   and "ambiguous option" depend on all of them, so the ones sablec does not
   implement (--viz, --cert, --verify, --serve) are here too. *)
let options : Pyargparse.option_spec array =
  Array.map (fun (names, takes_arg) -> { Pyargparse.names; takes_arg })
    [| [ "-h"; "--help" ], false; [ "-o" ], true; [ "-c" ], false; [ "-I" ], true; [ "-O" ], false;
       [ "-O0" ], false; [ "--regalloc" ], true; [ "--target" ], true; [ "--k" ], true; [ "--dump" ], true;
       [ "--stats" ], false; [ "--viz" ], true; [ "--cert" ], true; [ "--verify" ], false; [ "--run" ], false;
       [ "--exe" ], true; [ "--toolchain" ], true; [ "--dynamic" ], false; [ "--dynamic-linker" ], true;
       [ "-rpath" ], true; [ "--interp" ], false; [ "--emit-quad" ], true; [ "--serve" ], false;
       [ "--port" ], true |]

let parse_args argv =
  let a = { source = None; output = None; compile_only = false; include_ = []; optimize = true;
            regalloc = "irc"; k = None; target = "riscv64"; dump = ""; stats = false; run = false; exe = None; toolchain = None;
            dynamic = false; dynamic_linker = None; rpath = []; interp = false; emit_quad = None } in
  let unsupported = ref [] in
  let choice = Pyargparse.choice ~options and int_value = Pyargparse.int_value ~options in
  let take i v =
    let v' () = Option.get v in
    match options.(i).names with
    | "-h" :: _ -> print_string help; exit 0
    | [ "-o" ] -> a.output <- v
    | [ "-c" ] -> a.compile_only <- true
    | [ "-I" ] -> a.include_ <- a.include_ @ [ v' () ]
    | [ "-O" ] -> a.optimize <- true
    | [ "-O0" ] -> a.optimize <- false
    | [ "--regalloc" ] -> choice i (v' ()) [ "irc"; "naive" ]; a.regalloc <- v' ()
    | [ "--target" ] -> choice i (v' ()) Sable_back.Targets.names; a.target <- v' ()
    | [ "--k" ] -> a.k <- Some (int_value i (v' ()))
    | [ "--dump" ] -> a.dump <- v' ()
    | [ "--stats" ] -> a.stats <- true
    | [ "--run" ] -> a.run <- true
    | [ "--exe" ] -> a.exe <- v
    | [ "--toolchain" ] -> choice i (v' ()) [ "sable"; "gnu" ]; a.toolchain <- v
    | [ "--dynamic" ] -> a.dynamic <- true
    | [ "--dynamic-linker" ] -> a.dynamic_linker <- v
    | [ "-rpath" ] -> a.rpath <- a.rpath @ [ v' () ]
    | [ "--interp" ] -> a.interp <- true
    | [ "--emit-quad" ] -> a.emit_quad <- v
    | [ "--port" ] -> ignore (int_value i (v' ()))       (* Python's --serve port: without --serve, nothing *)
    | o :: _ -> unsupported := !unsupported @ [ o ]
    | [] -> () in
  (match Pyargparse.parse ~options ~groups:[ [ 4; 5 ] ] ~positional:(Optional, "source") ~take
           ~take_positional:(function [ s ] -> a.source <- Some s | _ -> ()) argv with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  (match !unsupported with
   | o :: _ -> error (Printf.sprintf "%s is Python Sable's only (python3 -m sable %s)" o o)
   | [] -> ());
  (* Python tests these for truth: an empty string is no file *)
  let nonempty = function Some "" -> None | x -> x in
  a.output <- nonempty a.output; a.exe <- nonempty a.exe; a.emit_quad <- nonempty a.emit_quad;
  a

(* ---------------------------------------------------------------- helpers *)

let read_file = Toolchain.read_file
let write_file = Toolchain.write_file

(* An exception Python would not catch: its traceback ends with this line, exit code 1 *)
exception Uncaught of string

(* pathlib's PurePosixPath: "" is ".", repeated slashes and "." components
   go, so does a trailing slash; a leading "//" (exactly two) stays. *)
let pure_path p =
  let root =
    if String.length p >= 2 && String.sub p 0 2 = "//" && not (String.length p >= 3 && p.[2] = '/') then "//"
    else if String.length p >= 1 && p.[0] = '/' then "/" else "" in
  let parts = List.filter (fun c -> c <> "" && c <> ".") (String.split_on_char '/' p) in
  match root ^ String.concat "/" parts with "" -> "." | q -> q

(* the last component, and the rest *)
let split_name p =
  match String.rindex_opt p '/' with
  | Some i -> (String.sub p 0 (i + 1), String.sub p (i + 1) (String.length p - i - 1))
  | None -> ("", p)

(* Python 3.13's suffix: from the last dot, unless that dot is the first or the last character *)
let split_suffix name =
  match String.rindex_opt name '.' with
  | Some i when i > 0 && i < String.length name - 1 -> (String.sub name 0 i, String.sub name i (String.length name - i))
  | _ -> (name, "")

let suffix path = snd (split_suffix (snd (split_name (pure_path path))))

(* with_suffix on a pure path (an empty name is Python's ValueError) *)
let with_suffix path suf =
  let path = pure_path path in
  let dir, name = split_name path in
  if name = "" || name = "." then raise (Uncaught (Printf.sprintf "ValueError: PosixPath('%s') has an empty name" path));
  dir ^ fst (split_suffix name) ^ suf

let read_stdin () =
  if Unix.isatty Unix.stdin then "" else In_channel.input_all stdin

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
  (* Path(a.source): messages name the source as pathlib prints it *)
  let src = match a.source with Some s -> pure_path s | None -> error "a source file is required" in
  if a.compile_only && (a.run || a.exe <> None || a.interp) then error "-c compiles to assembly only";
  if a.dynamic && toolchain = "gnu" then error "--dynamic needs Sable's own linker (--toolchain sable)";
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
  (* after reading the source, as Python *)
  let dumps = List.filter (fun s -> s <> "") (String.split_on_char ',' a.dump) in
  let bad = List.sort_uniq compare (List.filter (fun s -> not (List.mem s Sable_back.Back.stages)) dumps) in
  if bad <> [] then error ("unknown stage(s) " ^ String.concat ", " bad);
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
          Toolchain.gnu_link_riscv (full_asm :: List.map (fun (o : Sable_back.Back.output) -> o.program) (List.tl outs)) exe
        else if List.length outs > 1 then
          write_file exe (Toolchain.link_units (List.map (fun (o : Sable_back.Back.output) -> o.program) outs))
        else if toolchain = "gnu" then Toolchain.gnu_link_riscv [ full_asm ] exe
        else write_file exe (Toolchain.link_own out.program);
        Toolchain.chmod exe 0o755
      with
      (* what Python catches here: AsmError, LinkError, CalledProcessError, FileNotFoundError *)
      | Assembler.Asm_error (l, msg) -> Printf.eprintf "sable: line %d: %s\n" l msg; exit 4
      | Linker.Link_error msg -> Printf.eprintf "sable: %s\n" msg; exit 4
      | Toolchain.Called_process_error msg | Toolchain.Os_error (ENOENT, msg) -> Printf.eprintf "sable: %s\n" msg; exit 4
      | Failure msg -> Printf.eprintf "sable: %s\n" msg; exit 4) exe_path;
  if a.run then begin
    let exe = Option.get exe_path in
    let stdin = read_stdin () in
    match if riscv then Toolchain.run_exe ~stdin exe else Toolchain.run_target ~stdin a.target exe with
    | stdout_s, code -> print_string stdout_s; exit code
    | exception Toolchain.Timeout (out, err, t) ->
        (* what the program wrote before the limit, then why it stopped *)
        print_string out; flush stdout;
        prerr_string err;
        Printf.eprintf "sable: the program did not finish in %g s\n" t;
        exit 124
  end;
  exit 0

(* What Python does not catch ends in a traceback and exit code 1; we print
   its last line only (the frames above it are Python's). *)
let () =
  try main () with
  | Uncaught line -> flush stdout; prerr_endline line; exit 1
  | Toolchain.Os_error (e, text) -> flush stdout; Printf.eprintf "%s: %s\n" (Toolchain.os_error_class e) text; exit 1
  | Toolchain.Called_process_error text -> flush stdout; Printf.eprintf "subprocess.CalledProcessError: %s\n" text; exit 1
  | Sys_error m -> flush stdout; Printf.eprintf "OSError: %s\n" m; exit 1
  | Stack_overflow -> flush stdout; prerr_endline "RecursionError: maximum recursion depth exceeded"; exit 1
  | Out_of_memory -> flush stdout; prerr_endline "MemoryError"; exit 1
