(* sablec prog.pas [-o prog.s] [options] — the compiler's command line.

   Python counterpart: Sable/sable/__main__.py.
   Book: Sable/doc/00-pipeline.md, Sable/doc/17-sablec.md.

   The same options and the same behaviour as Python's `python3 -m sable`: a
   program that uses units is compiled with every unit it uses, one .s per
   unit next to the program's, and linked statically by --exe and --run, or
   dynamically with --dynamic. -c compiles the file alone, a unit or a
   program, to one .s. *)

open Sable_ir
open Sable_asm
module Front = Sable_front.Front
module Back = Sable_back.Back

let prog = "sablec"

let usage =
  "usage: sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--regalloc {irc,naive}]\n\
  \              [--target {riscv64,aarch64,x86_64}] [--k K] [--dump DUMP] [--stats]\n\
  \              [--run] [--exe FILE] [--toolchain {sable,gnu}]\n\
  \              [--dynamic] [--dynamic-linker PATH] [-rpath DIR] [--interp] [--emit-quad JSON]\n\
  \              [--skip PASSES] [--list-passes] [source]"

let help =
  String.concat "\n"
    [ usage;
      "";
      "A Turbo-Pascal-like language to RISC-V (RV64IM), AArch64 and x86-64.";
      "";
      "positional arguments:";
      "  source                a .pas program, or Quad IR as .json (from --emit-quad)";
      "";
      "options:";
      "  -h, --help            show this help message and exit";
      "  -o OUTPUT             write assembly here (default: next to the source, .s)";
      "  -c                    compile this file alone (a unit, or a program without its units)"
      ^ " to assembly";
      "  -I DIR                look for units here too, after the source's directory";
      "  -O                    SSA optimisations (default)";
      "  -O0                   no SSA, no optimisation";
      "  --regalloc {irc,naive}";
      "  --target {riscv64,aarch64,x86_64}";
      "                        the machine to compile for (default riscv64)";
      "  --k K                 number of registers the allocator may use"
      ^ " (9..25 on riscv64, 9..27 on aarch64,";
      "                        9..14 on x86_64; default: all of them)";
      "  --dump DUMP           comma-separated stages to print: "
      ^ String.concat "," (List.map Back.Stage.name Back.Stage.all);
      "  --stats               print what the passes did";
      "  --run                 assemble, link and run"
      ^ " (under qemu-riscv64, qemu-aarch64, or directly on an x86-64 host)";
      "  --exe FILE            write an executable (with Sable's own assembler and linker)";
      "  --toolchain {sable,gnu}";
      "                        assembler and linker for --exe and --run:"
      ^ " Sable's own (default) or GNU as/ld";
      "  --dynamic             link dynamically: lib<unit>.so per unit,"
      ^ " libsablert.so and ld-sable.so beside the executable";
      "  --dynamic-linker PATH";
      "                        PT_INTERP with --dynamic"
      ^ " (default: the ld-sable.so written beside the executable)";
      "  -rpath DIR            with --dynamic, add DIR to DT_RUNPATH (after $ORIGIN)";
      "  --interp              run the Quad IR in the interpreter instead";
      "  --emit-quad JSON      write the Quad IR, as lowered, as JSON";
      "  --skip PASSES         leave these -O passes out (see --list-passes)";
      "  --list-passes         list the -O passes, in the order they run";
      "" ]

(* argparse's way out: usage and message on stderr, exit code 2 *)
let error msg =
  prerr_endline usage;
  Printf.eprintf "%s: error: %s\n" prog msg;
  exit 2

(* Python's options, in the order its argparse knows them: prefix matching
   and "ambiguous option" depend on all of them, so the ones sablec does not
   implement (--viz, --cert, --verify, --serve) are here too. *)
type opt =
  | Help | Output | Compile_only | Include | O | O0 | Regalloc | Target_ | K | Dump | Stats
  | Viz | Cert | Verify | Run | Exe | Toolchain_ | Dynamic | Dynamic_linker | Rpath | Interp
  | Emit_quad | Serve | Port | Skip | List_passes

(* An option, its spellings, and whether it takes a value. *)
type entry = { opt : opt; names : string list; takes_arg : bool }

let table =
  let flag opt names = { opt; names; takes_arg = false } in
  let valued opt names = { opt; names; takes_arg = true } in
  [| flag Help [ "-h"; "--help" ]; valued Output [ "-o" ]; flag Compile_only [ "-c" ];
     valued Include [ "-I" ]; flag O [ "-O" ]; flag O0 [ "-O0" ]; valued Regalloc [ "--regalloc" ];
     valued Target_ [ "--target" ]; valued K [ "--k" ]; valued Dump [ "--dump" ];
     flag Stats [ "--stats" ]; valued Viz [ "--viz" ]; valued Cert [ "--cert" ];
     flag Verify [ "--verify" ]; flag Run [ "--run" ]; valued Exe [ "--exe" ];
     valued Toolchain_ [ "--toolchain" ]; flag Dynamic [ "--dynamic" ];
     valued Dynamic_linker [ "--dynamic-linker" ]; valued Rpath [ "-rpath" ];
     flag Interp [ "--interp" ]; valued Emit_quad [ "--emit-quad" ]; flag Serve [ "--serve" ];
     valued Port [ "--port" ]; valued Skip [ "--skip" ]; flag List_passes [ "--list-passes" ] |]

let options : Pyargparse.option_spec array =
  Array.map (fun e -> { Pyargparse.names = e.names; takes_arg = e.takes_arg }) table

(* The position of an option in [table]. *)
let index o =
  let at (i, e) = if e.opt = o then Some i else None in
  Option.get (Seq.find_map at (Array.to_seqi table))

type toolchain = Sable | Gnu

(* The command line, as argparse leaves it: [defaults] with each option's
   setting applied in turn ([parse_args]). Read by [main] and the steps it calls. *)
type args = {
  source : string option;           (* the positional argument: a .pas or .json file *)
  output : string option;           (* -o: the assembly file *)
  compile_only : bool;              (* -c *)
  include_ : string list;           (* -I, in order: where units are looked for *)
  optimize : bool;                  (* -O (the default) or -O0 *)
  regalloc : Back.regalloc;
  k : int option;                   (* --k; None: all the target's registers *)
  target : Machine.t;
  dump : string;                    (* --dump: comma-separated stage names *)
  stats : bool;
  run : bool;                       (* --run: link and run *)
  exe : string option;              (* --exe: where to write the executable *)
  toolchain : toolchain option;     (* --toolchain; None: Sable's own *)
  dynamic : bool;
  dynamic_linker : string option;   (* PT_INTERP with --dynamic *)
  rpath : string list;              (* -rpath, in order *)
  interp : bool;                    (* --interp: run the Quad IR instead *)
  emit_quad : string option;        (* --emit-quad: the file for the Quad IR as JSON *)
  skip : string;                    (* --skip: comma-separated -O passes to leave out *)
  list_passes : bool;               (* --list-passes *)
}

let defaults =
  { source = None; output = None; compile_only = false; include_ = []; optimize = true;
    regalloc = Irc; k = None; target = Riscv64; dump = ""; stats = false; run = false; exe = None;
    toolchain = None; dynamic = false; dynamic_linker = None; rpath = []; interp = false;
    emit_quad = None; skip = ""; list_passes = false }

(* What one option on the command line does. Its value is checked as
   argparse checks it, while parsing (-h exits there and then). *)
type setting = Set of (args -> args) | Unsupported of string | Nothing

let setting i v : setting =
  let v' () = Option.get v in
  let choice = Pyargparse.choice ~options and int_value = Pyargparse.int_value ~options in
  match table.(i).opt with
  | Help ->
      print_string help;
      exit 0
  | Output -> Set (fun a -> { a with output = v })
  | Compile_only -> Set (fun a -> { a with compile_only = true })
  | Include -> Set (fun a -> { a with include_ = a.include_ @ [ v' () ] })
  | O -> Set (fun a -> { a with optimize = true })
  | O0 -> Set (fun a -> { a with optimize = false })
  | Regalloc ->
      let spellings = [ ("irc", Back.Irc); ("naive", Naive) ] in
      choice i (v' ()) (List.map fst spellings);
      let r = List.assoc (v' ()) spellings in
      Set (fun a -> { a with regalloc = r })
  | Target_ ->
      choice i (v' ()) (List.map Machine.name Machine.all);
      let t = Option.get (Machine.of_name (v' ())) in
      Set (fun a -> { a with target = t })
  | K ->
      let k = int_value i (v' ()) in
      Set (fun a -> { a with k = Some k })
  | Dump -> Set (fun a -> { a with dump = v' () })
  | Stats -> Set (fun a -> { a with stats = true })
  | Run -> Set (fun a -> { a with run = true })
  | Exe -> Set (fun a -> { a with exe = v })
  | Toolchain_ ->
      let spellings = [ ("sable", Sable); ("gnu", Gnu) ] in
      choice i (v' ()) (List.map fst spellings);
      let t = List.assoc (v' ()) spellings in
      Set (fun a -> { a with toolchain = Some t })
  | Dynamic -> Set (fun a -> { a with dynamic = true })
  | Dynamic_linker -> Set (fun a -> { a with dynamic_linker = v })
  | Rpath -> Set (fun a -> { a with rpath = a.rpath @ [ v' () ] })
  | Interp -> Set (fun a -> { a with interp = true })
  | Emit_quad -> Set (fun a -> { a with emit_quad = v })
  | Skip -> Set (fun a -> { a with skip = v' () })
  | List_passes -> Set (fun a -> { a with list_passes = true })
  | Port ->
      (* Python's --serve port: without --serve, nothing *)
      ignore (int_value i (v' ()));
      Nothing
  | Viz | Cert | Verify | Serve -> Unsupported (List.hd table.(i).names)

(* The settings in order, folded over the defaults. *)
let parse_args argv =
  let settings = ref [] (* newest first *) and source = ref None in
  let take i v = settings := setting i v :: !settings in
  let take_positional = function [ s ] -> source := Some s | _ -> () in
  (match
     Pyargparse.parse ~options ~groups:[ [ index O; index O0 ] ] ~positional:(Optional, "source")
       ~take ~take_positional argv
   with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  let settings = List.rev !settings in
  Option.iter
    (fun o -> error (Printf.sprintf "%s is Python Sable's only (python3 -m sable %s)" o o))
    (List.find_map (function Unsupported o -> Some o | _ -> None) settings);
  let apply a = function Set f -> f a | Unsupported _ | Nothing -> a in
  let a = List.fold_left apply defaults settings in
  (* Python tests these for truth: an empty string is no file *)
  let nonempty = function Some "" -> None | x -> x in
  { a with source = !source; output = nonempty a.output; exe = nonempty a.exe;
           emit_quad = nonempty a.emit_quad }

(* Paths as pathlib has them, and files. *)

let read_file = Toolchain.read_file
let write_file = Toolchain.write_file

(* An exception Python would not catch: its traceback ends with this line, exit code 1 *)
exception Uncaught of string

(* pathlib's PurePosixPath: "" is ".", repeated slashes and "." components
   go, so does a trailing slash; a leading "//" (exactly two) stays. *)
let pure_path p =
  let starts prefix = String.starts_with ~prefix p in
  let root =
    if starts "//" && not (starts "///") then "//" else if starts "/" then "/" else ""
  in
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
  | Some i when i > 0 && i < String.length name - 1 ->
      (String.sub name 0 i, String.sub name i (String.length name - i))
  | _ -> (name, "")

let suffix path = snd (split_suffix (snd (split_name (pure_path path))))

(* with_suffix on a pure path (an empty name is Python's ValueError) *)
let with_suffix path suf =
  let path = pure_path path in
  let dir, name = split_name path in
  if name = "" || name = "." then
    raise (Uncaught (Printf.sprintf "ValueError: PosixPath('%s') has an empty name" path));
  dir ^ fst (split_suffix name) ^ suf

let read_stdin () =
  if Unix.isatty Unix.stdin then "" else In_channel.input_all stdin

(* The compiler's steps, in the order Python takes them. *)

let programs (outs : Back.output list) =
  List.map (fun (o : Back.output) -> o.program) outs

(* The source file, which must be UTF-8 text. *)
let read_source src =
  match read_file src with
  | t when String.is_valid_utf_8 t -> t
  | _ ->
      Printf.eprintf "%s: cannot read %s: not a UTF-8 text file\n" prog src;
      exit 1
  | exception Sys_error m ->
      (* Sys_error is "<path>: <strerror>"; Python prints the strerror *)
      let pre = src ^ ": " in
      let n = String.length pre in
      let m =
        if String.length m >= n && String.sub m 0 n = pre then String.sub m n (String.length m - n)
        else m
      in
      Printf.eprintf "%s: cannot read %s: %s\n" prog src m;
      exit 1

(* The stages --dump names, comma-separated; an unknown name is an error. *)
let dump_stages dump =
  let names = List.filter (fun s -> s <> "") (String.split_on_char ',' dump) in
  let bad = List.sort_uniq compare (List.filter (fun s -> Back.Stage.of_name s = None) names) in
  if bad <> [] then error ("unknown stage(s) " ^ String.concat ", " bad);
  List.filter_map Back.Stage.of_name names

(* The -O passes --skip names, comma-separated; an unknown name is an error. *)
let skip_passes skip =
  let names = List.filter (fun s -> s <> "") (String.split_on_char ',' skip) in
  let bad = List.filter (fun s -> not (List.mem s Sable_back.Pipeline.names)) names in
  if bad <> [] then error ("unknown pass(es) " ^ String.concat ", " bad);
  names

(* --list-passes: each -O pass's name, level and description, in the order they run. *)
let list_passes () =
  let line (i : Sable_back.Passes.info) =
    Printf.printf "%-12s%-8s%s\n" i.name (Sable_back.Passes.level_name i.level) i.doc
  in
  List.iter line Sable_back.Pipeline.infos;
  exit 0

(* The Quad module of a part. *)
let quad (p : Front.part) = (Front.lowered p).quad

(* The modules to compile, whether the first is compiled alone (a unit, or
   -c: without the units it uses), and the one module for the interpreter. *)
let front_end a src text =
  if suffix src = ".json" then
    match Quadjson.of_string text with
    | m -> ([], false, Lazy.from_val m)
    | exception Json.Error msg ->
        Printf.eprintf "%s: %s\n" src msg;
        exit 1
    | exception e ->
        Printf.eprintf "%s: %s\n" src (Printexc.to_string e);
        exit 1
  else
    (* -c: the units used are read only up to "implementation" *)
    match Front.compile_program_ex ~full:(not a.compile_only) ~search:a.include_ src with
    | Error msg ->
        prerr_endline msg;
        exit 1
    | Ok ps ->
        let parts = ps in
        let root = List.hd parts in
        let alone = a.compile_only || root.is_unit in
        let parts = if alone then [ root ] else parts in
        if root.is_unit && (a.run || a.exe <> None || a.interp) then
          error (Printf.sprintf "%s is a unit: compile the program that uses it" src);
        (* one module for the interpreter; merge changes the modules it is given *)
        let merged =
          lazy
            (match parts with
             | [ p ] -> quad p
             | _ -> Front.merge (List.map quad parts))
        in
        (parts, alone, merged)

(* --interp: runs the module on all of stdin and exits with its code. *)
let interpret m =
  (* Python reads all of stdin here, from a terminal too *)
  set_binary_mode_in stdin true;
  let fuel = 50_000_000 in
  let r = Quadinterp.run ~fuel ~stdin:(In_channel.input_all stdin) m in
  print_string r.output;
  flush stdout;
  (match r.ending with
   | Exited _ -> ()
   | Fault e -> Printf.eprintf "sable: --interp: %s\n" e
   | Out_of_fuel -> Printf.eprintf "sable: --interp: stopped after %d steps\n" fuel);
  exit (Quadinterp.exit_code r.ending)

(* Merging changed the modules' slots: lower them again for the back end. *)
let relower a src parts merged =
  if List.length parts > 1 && Lazy.is_val merged then
    match Front.compile_program_ex ~search:a.include_ src with
    | Ok ps ->
        let first = List.filteri (fun i _ -> i < List.length parts) ps in
        first
    | Error msg ->
        prerr_endline msg;
        exit 1
  else parts

(* The executable that --exe or --run asks for, if any. *)
let exe_path a asm_path =
  match a.exe with
  | Some e -> Some e
  | None when a.run ->
      Some (if suffix asm_path <> "" then with_suffix asm_path "" else asm_path ^ ".exe")
  | None -> None

(* --dynamic: the program and one shared library per unit. *)
let link_dynamic a parts (outs : Back.output list) exe =
  let program = (List.hd outs).program in
  let units = List.filteri (fun i _ -> i > 0) (List.combine parts outs) in
  let unit_library ((p : Front.part), (o : Back.output)) = (p.name, o.program, p.uses) in
  let uses = match (parts : Front.part list) with p :: _ -> p.uses | [] -> [] in
  ignore
    (Toolchain.link_dynamic ?interp:a.dynamic_linker ~rpath:a.rpath ~program ~exe ~uses
       ~units:(List.map unit_library units) ())

(* Links the compiled modules into [exe] with the linker the options choose.
   [full_asm] is the program with the runtime appended. *)
let link a ~toolchain parts (outs : Back.output list) ~full_asm exe =
  let out = List.hd outs in
  let riscv = a.target = Riscv64 in
  let fail msg =
    Printf.eprintf "sable: %s\n" msg;
    exit 4
  in
  try
    if (not riscv) && toolchain = Sable then
      write_file exe (Toolchain.link_units ~target:a.target (programs outs))
    else if not riscv then
      Toolchain.link_target a.target (full_asm :: programs (List.tl outs)) exe
    else if a.dynamic then link_dynamic a parts outs exe
    else if List.length outs > 1 && toolchain = Gnu then
      Toolchain.gnu_link_riscv (full_asm :: programs (List.tl outs)) exe
    else if List.length outs > 1 then write_file exe (Toolchain.link_units (programs outs))
    else if toolchain = Gnu then Toolchain.gnu_link_riscv [ full_asm ] exe
    else write_file exe (Toolchain.link_own out.program);
    Toolchain.chmod exe 0o755
  with
  (* what Python catches here: AsmError, LinkError, CalledProcessError, FileNotFoundError *)
  | Assembler.Asm_error (l, msg) -> fail (Printf.sprintf "line %d: %s" l msg)
  | Linker.Link_error msg -> fail msg
  | Toolchain.Called_process_error msg | Toolchain.Os_error (ENOENT, msg) -> fail msg
  | Failure msg -> fail msg

(* --run: runs [exe] on stdin and exits with its code. *)
let run a exe =
  let stdin = read_stdin () in
  let run_on_target () =
    if a.target = Riscv64 then Toolchain.run_exe ~stdin exe
    else Toolchain.run_target ~stdin a.target exe
  in
  match run_on_target () with
  | stdout_s, code ->
      print_string stdout_s;
      exit code
  | exception Toolchain.Timeout (out, err, t) ->
      (* what the program wrote before the limit, then why it stopped *)
      print_string out;
      flush stdout;
      prerr_string err;
      Printf.eprintf "sable: the program did not finish in %g s\n" t;
      exit 124

(* What [check_options] settles once the options are known to go together. *)
type checked = {
  target : Sable_back.Target.t;     (* the back end's description of [args.target] *)
  k : int;                          (* registers the allocator may use, within the target's range *)
  toolchain : toolchain;
  src : string;                     (* the source's path, as pathlib spells it *)
}

let check_options (a : args) =
  let target = Sable_back.Targets.of_machine a.target in
  let k = match a.k with Some k -> k | None -> Sable_back.Target.kmax target in
  if k < target.kmin || k > Sable_back.Target.kmax target then
    error (Sable_back.Target.k_error target);
  if a.target <> Riscv64 && a.dynamic then
    error "--dynamic is RISC-V only (ld-sable.so is RISC-V code)";
  let toolchain = Option.value a.toolchain ~default:Sable in
  if a.list_passes then list_passes ();
  (* Path(a.source): messages name the source as pathlib prints it *)
  let src = match a.source with Some s -> pure_path s | None -> error "a source file is required" in
  if a.compile_only && (a.run || a.exe <> None || a.interp) then
    error "-c compiles to assembly only";
  if a.dynamic && toolchain = Gnu then
    error "--dynamic needs Sable's own linker (--toolchain sable)";
  { target; k; toolchain; src }

(* The program's .s (with the runtime unless compiled alone), then one .s
   per unit next to it. *)
let write_assembly asm_path ~alone ~full_asm parts (outs : Back.output list) =
  write_file asm_path (if alone then (List.hd outs).program else full_asm);
  let write_unit i ((p : Front.part), (o : Back.output)) =
    let name = String.lowercase_ascii p.name ^ ".s" in
    if i > 0 then write_file (Filename.concat (Filename.dirname asm_path) name) o.program
  in
  if parts <> [] then List.iteri write_unit (List.combine parts outs)

let main () =
  let a = parse_args (List.tl (Array.to_list Sys.argv)) in
  let { target; k; toolchain; src } = check_options a in

  (* the front end; --dump is checked after reading the source, as Python *)
  let text = read_source src in
  let dumps = dump_stages a.dump in
  let skip = skip_passes a.skip in
  let parts, alone, merged = front_end a src text in
  Option.iter (fun j -> write_file j (Quadjson.to_string (Lazy.force merged))) a.emit_quad;
  if a.interp then interpret (Lazy.force merged);

  (* the back end: one output per module *)
  let parts = relower a src parts merged in
  let compile m = Back.compile ~target ~skip ~optimize:a.optimize ~regalloc:a.regalloc ~k m in
  let outs =
    if parts <> [] then List.map (fun p -> compile (quad p)) parts
    else [ compile (Lazy.force merged) ]
  in
  print_string (Back.show_dumps outs dumps);
  if a.stats then List.iter (fun o -> prerr_string (Back.show_stats o)) outs;

  let asm_path = match a.output with Some o -> o | None -> with_suffix src ".s" in
  let full_asm = (List.hd outs).program ^ Toolchain.target_runtime a.target in
  write_assembly asm_path ~alone ~full_asm parts outs;

  (* the executable, and running it *)
  let exe = exe_path a asm_path in
  Option.iter (link a ~toolchain parts outs ~full_asm) exe;
  if a.run then run a (Option.get exe);
  exit 0

(* What Python does not catch ends in a traceback and exit code 1; we print
   its last line only (the frames above it are Python's) where we know it,
   and otherwise the exception (malformed Quad JSON, say: Python's KeyError
   is our Not_found). *)
let () =
  let traceback line =
    flush stdout;
    prerr_endline line;
    exit 1
  in
  try main () with
  | Uncaught line -> traceback line
  | Toolchain.Os_error (e, text) ->
      traceback (Printf.sprintf "%s: %s" (Toolchain.os_error_class e) text)
  | Toolchain.Called_process_error text ->
      traceback ("subprocess.CalledProcessError: " ^ text)
  | Sys_error m -> traceback ("OSError: " ^ m)
  | Stack_overflow -> traceback "RecursionError: maximum recursion depth exceeded"
  | Out_of_memory -> traceback "MemoryError"
  | e ->
      flush stdout;
      Printexc.print_backtrace stderr;
      prerr_endline (Printexc.to_string e);
      exit 1
