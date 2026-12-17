(* sablec prog.pas [-o prog.s] [options] — the compiler's command line.

   Python counterpart: Sable/sable/__main__.py.
   Book: Sable/doc/00-pipeline.md, Sable/doc/17-sablec.md.

   The same options and the same behaviour as Python's `python3 -m sable`: a program that uses units is compiled with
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
  \                        the machine to compile for (default riscv64)\n\
  \  --k K                 number of registers the allocator may use (9..25 on riscv64, 9..27 on aarch64,\n\
  \                        9..14 on x86_64; default: all of them)\n\
  \  --dump DUMP           comma-separated stages to print: " ^ String.concat "," (List.map Sable_back.Back.Stage.name Sable_back.Back.Stage.all) ^ "\n\
  \  --stats               print what the passes did\n\
  \  --run                 assemble, link and run (under qemu-riscv64, qemu-aarch64, or directly on an x86-64 host)\n\
  \  --exe FILE            write an executable (with Sable's own assembler and linker)\n\
  \  --toolchain {sable,gnu}\n\
  \                        assembler and linker for --exe and --run: Sable's own (default) or GNU as/ld\n\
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

(* Python's options, in the order its argparse knows them: prefix matching
   and "ambiguous option" depend on all of them, so the ones sablec does not
   implement (--viz, --cert, --verify, --serve) are here too. *)
type opt =
  | Help | Output | Compile_only | Include | O | O0 | Regalloc | Target_ | K | Dump | Stats | Viz | Cert
  | Verify | Run | Exe | Toolchain_ | Dynamic | Dynamic_linker | Rpath | Interp | Emit_quad | Serve | Port

let table =
  [| Help, [ "-h"; "--help" ], false; Output, [ "-o" ], true; Compile_only, [ "-c" ], false;
     Include, [ "-I" ], true; O, [ "-O" ], false; O0, [ "-O0" ], false; Regalloc, [ "--regalloc" ], true;
     Target_, [ "--target" ], true; K, [ "--k" ], true; Dump, [ "--dump" ], true; Stats, [ "--stats" ], false;
     Viz, [ "--viz" ], true; Cert, [ "--cert" ], true; Verify, [ "--verify" ], false; Run, [ "--run" ], false;
     Exe, [ "--exe" ], true; Toolchain_, [ "--toolchain" ], true; Dynamic, [ "--dynamic" ], false;
     Dynamic_linker, [ "--dynamic-linker" ], true; Rpath, [ "-rpath" ], true; Interp, [ "--interp" ], false;
     Emit_quad, [ "--emit-quad" ], true; Serve, [ "--serve" ], false; Port, [ "--port" ], true |]

let options : Pyargparse.option_spec array =
  Array.map (fun (_, names, takes_arg) -> { Pyargparse.names; takes_arg }) table

let index o = Option.get (Seq.find_map (fun (i, (o', _, _)) -> if o' = o then Some i else None) (Array.to_seqi table))

type toolchain = Sable | Gnu

(* The command line, as argparse leaves it. *)
type args = {
  source : string option;
  output : string option;
  compile_only : bool;
  include_ : string list;
  optimize : bool;
  regalloc : Sable_back.Back.regalloc;
  k : int option;
  target : Machine.t;
  dump : string;
  stats : bool;
  run : bool;
  exe : string option;
  toolchain : toolchain option;
  dynamic : bool;
  dynamic_linker : string option;
  rpath : string list;
  interp : bool;
  emit_quad : string option;
}

let defaults =
  { source = None; output = None; compile_only = false; include_ = []; optimize = true; regalloc = Irc; k = None;
    target = Riscv64; dump = ""; stats = false; run = false; exe = None; toolchain = None; dynamic = false;
    dynamic_linker = None; rpath = []; interp = false; emit_quad = None }

(* What one option on the command line does. Its value is checked as
   argparse checks it, while parsing (-h exits there and then). *)
type setting = Set of (args -> args) | Unsupported of string | Nothing

let setting i v : setting =
  let v' () = Option.get v in
  let choice = Pyargparse.choice ~options and int_value = Pyargparse.int_value ~options in
  let opt, names, _ = table.(i) in
  match opt with
  | Help -> print_string help; exit 0
  | Output -> Set (fun a -> { a with output = v })
  | Compile_only -> Set (fun a -> { a with compile_only = true })
  | Include -> Set (fun a -> { a with include_ = a.include_ @ [ v' () ] })
  | O -> Set (fun a -> { a with optimize = true })
  | O0 -> Set (fun a -> { a with optimize = false })
  | Regalloc ->
      let spellings = [ ("irc", Sable_back.Back.Irc); ("naive", Naive) ] in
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
  | Port -> ignore (int_value i (v' ())); Nothing       (* Python's --serve port: without --serve, nothing *)
  | Viz | Cert | Verify | Serve -> Unsupported (List.hd names)

(* The settings in order, folded over the defaults. *)
let parse_args argv =
  let settings = ref [] (* newest first *) and source = ref None in
  (match Pyargparse.parse ~options ~groups:[ [ index O; index O0 ] ] ~positional:(Optional, "source")
           ~take:(fun i v -> settings := setting i v :: !settings)
           ~take_positional:(function [ s ] -> source := Some s | _ -> ()) argv with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  let settings = List.rev !settings in
  Option.iter
    (fun o -> error (Printf.sprintf "%s is Python Sable's only (python3 -m sable %s)" o o))
    (List.find_map (function Unsupported o -> Some o | _ -> None) settings);
  let a = List.fold_left (fun a -> function Set f -> f a | Unsupported _ | Nothing -> a) defaults settings in
  (* Python tests these for truth: an empty string is no file *)
  let nonempty = function Some "" -> None | x -> x in
  { a with source = !source; output = nonempty a.output; exe = nonempty a.exe; emit_quad = nonempty a.emit_quad }

(* Paths as pathlib has them, and files. *)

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

(* The compiler's steps, in the order Python takes them. *)

(* A module to compile: the program or one of its units. *)
type part = { pname : string; is_unit : bool; uses : string list; m : Quad.module_ }

let programs (outs : Sable_back.Back.output list) = List.map (fun (o : Sable_back.Back.output) -> o.program) outs

(* The source file, which must be UTF-8 text. *)
let read_source src =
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

(* The stages --dump names, comma-separated; an unknown name is an error. *)
let dump_stages dump =
  let names = List.filter (fun s -> s <> "") (String.split_on_char ',' dump) in
  let bad = List.sort_uniq compare (List.filter (fun s -> Sable_back.Back.Stage.of_name s = None) names) in
  if bad <> [] then error ("unknown stage(s) " ^ String.concat ", " bad);
  List.filter_map Sable_back.Back.Stage.of_name names

(* The modules to compile, whether the first is compiled alone (a unit, or
   -c: without the units it uses), and the one module for the interpreter. *)
let front_end a src text =
  if suffix src = ".json" then
    match Quadjson.of_string text with
    | m -> ([], false, Lazy.from_val m)
    | exception Json.Error msg -> Printf.eprintf "%s: %s\n" src msg; exit 1
    | exception e -> Printf.eprintf "%s: %s\n" src (Printexc.to_string e); exit 1
  else
    (* -c: the units used are read only up to "implementation" *)
    match Sable_front.Front.compile_program_ex ~full:(not a.compile_only) ~search:a.include_ src with
    | Error msg -> prerr_endline msg; exit 1
    | Ok ps ->
        let lower (p : Sable_front.Front.part) =
          { pname = p.name; is_unit = p.is_unit; uses = p.uses; m = (Sable_front.Front.lowered p).m } in
        let parts = List.map lower ps in
        let root = List.hd parts in
        let alone = a.compile_only || root.is_unit in
        let parts = if alone then [ root ] else parts in
        if root.is_unit && (a.run || a.exe <> None || a.interp) then
          error (Printf.sprintf "%s is a unit: compile the program that uses it" src);
        (* one module for the interpreter; merge changes the modules it is given *)
        let merged = lazy (match parts with
            | [ p ] -> p.m
            | _ -> Sable_front.Front.merge (List.map (fun p -> p.m) parts)) in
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
    match Sable_front.Front.compile_program_ex ~search:a.include_ src with
    | Ok ps ->
        let first = List.filteri (fun i _ -> i < List.length parts) ps in
        List.map2 (fun p (q : Sable_front.Front.part) -> { p with m = (Sable_front.Front.lowered q).m }) parts first
    | Error msg -> prerr_endline msg; exit 1
  else parts

(* The executable that --exe or --run asks for, if any. *)
let exe_path a asm_path =
  match a.exe with
  | Some e -> Some e
  | None when a.run -> Some (if suffix asm_path <> "" then with_suffix asm_path "" else asm_path ^ ".exe")
  | None -> None

(* Links the compiled modules into [exe] with the linker the options choose.
   [full_asm] is the program with the runtime appended. *)
let link a ~toolchain parts (outs : Sable_back.Back.output list) ~full_asm exe =
  let out = List.hd outs in
  let riscv = a.target = Riscv64 in
  try
    if (not riscv) && toolchain = Sable then
      write_file exe (Toolchain.link_units ~target:a.target (programs outs))
    else if not riscv then
      Toolchain.link_target a.target (full_asm :: programs (List.tl outs)) exe
    else if a.dynamic then begin
      let units = List.filteri (fun i _ -> i > 0) (List.combine parts outs) in
      ignore (Toolchain.link_dynamic ?interp:a.dynamic_linker ~rpath:a.rpath ~program:out.program ~exe
                ~uses:(match parts with p :: _ -> p.uses | [] -> [])
                ~units:(List.map (fun (p, (o : Sable_back.Back.output)) -> (p.pname, o.program, p.uses)) units) ())
    end
    else if List.length outs > 1 && toolchain = Gnu then
      Toolchain.gnu_link_riscv (full_asm :: programs (List.tl outs)) exe
    else if List.length outs > 1 then
      write_file exe (Toolchain.link_units (programs outs))
    else if toolchain = Gnu then
      Toolchain.gnu_link_riscv [ full_asm ] exe
    else
      write_file exe (Toolchain.link_own out.program);
    Toolchain.chmod exe 0o755
  with
  (* what Python catches here: AsmError, LinkError, CalledProcessError, FileNotFoundError *)
  | Assembler.Asm_error (l, msg) -> Printf.eprintf "sable: line %d: %s\n" l msg; exit 4
  | Linker.Link_error msg -> Printf.eprintf "sable: %s\n" msg; exit 4
  | Toolchain.Called_process_error msg | Toolchain.Os_error (ENOENT, msg) -> Printf.eprintf "sable: %s\n" msg; exit 4
  | Failure msg -> Printf.eprintf "sable: %s\n" msg; exit 4

(* --run: runs [exe] on stdin and exits with its code. *)
let run a exe =
  let stdin = read_stdin () in
  let run_on_target () =
    if a.target = Riscv64 then Toolchain.run_exe ~stdin exe
    else Toolchain.run_target ~stdin a.target exe in
  match run_on_target () with
  | stdout_s, code -> print_string stdout_s; exit code
  | exception Toolchain.Timeout (out, err, t) ->
      (* what the program wrote before the limit, then why it stopped *)
      print_string out;
      flush stdout;
      prerr_string err;
      Printf.eprintf "sable: the program did not finish in %g s\n" t;
      exit 124

let main () =
  let a = parse_args (List.tl (Array.to_list Sys.argv)) in

  (* the options that do not go together *)
  let tg = Sable_back.Targets.of_machine a.target in
  let k = match a.k with Some k -> k | None -> Sable_back.Target.kmax tg in
  if k < tg.kmin || k > Sable_back.Target.kmax tg then error (Sable_back.Target.k_error tg);
  if a.target <> Riscv64 && a.dynamic then error "--dynamic is RISC-V only (ld-sable.so is RISC-V code)";
  let toolchain = Option.value a.toolchain ~default:Sable in
  (* Path(a.source): messages name the source as pathlib prints it *)
  let src = match a.source with Some s -> pure_path s | None -> error "a source file is required" in
  if a.compile_only && (a.run || a.exe <> None || a.interp) then error "-c compiles to assembly only";
  if a.dynamic && toolchain = Gnu then error "--dynamic needs Sable's own linker (--toolchain sable)";

  (* the front end; --dump is checked after reading the source, as Python *)
  let text = read_source src in
  let dumps = dump_stages a.dump in
  let parts, alone, merged = front_end a src text in
  Option.iter (fun j -> write_file j (Quadjson.to_string (Lazy.force merged))) a.emit_quad;
  if a.interp then interpret (Lazy.force merged);

  (* the back end: one output per module *)
  let parts = relower a src parts merged in
  let compile m = Sable_back.Back.compile ~target:tg ~optimize:a.optimize ~regalloc:a.regalloc ~k m in
  let outs = if parts <> [] then List.map (fun p -> compile p.m) parts else [ compile (Lazy.force merged) ] in
  let out = List.hd outs in
  print_string (Sable_back.Back.show_dumps outs dumps);
  if a.stats then List.iter (fun o -> prerr_string (Sable_back.Back.show_stats o)) outs;

  (* the program's .s (with the runtime unless compiled alone), then one .s per unit next to it *)
  let asm_path = match a.output with Some o -> o | None -> with_suffix src ".s" in
  let full_asm = out.program ^ Toolchain.target_runtime a.target in
  write_file asm_path (if alone then out.program else full_asm);
  if parts <> [] then
    List.iteri (fun i (p, (o : Sable_back.Back.output)) ->
        if i > 0 then write_file (Filename.concat (Filename.dirname asm_path) (String.lowercase_ascii p.pname ^ ".s")) o.program)
      (List.combine parts outs);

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
  try main () with
  | Uncaught line -> flush stdout; prerr_endline line; exit 1
  | Toolchain.Os_error (e, text) -> flush stdout; Printf.eprintf "%s: %s\n" (Toolchain.os_error_class e) text; exit 1
  | Toolchain.Called_process_error text -> flush stdout; Printf.eprintf "subprocess.CalledProcessError: %s\n" text; exit 1
  | Sys_error m -> flush stdout; Printf.eprintf "OSError: %s\n" m; exit 1
  | Stack_overflow -> flush stdout; prerr_endline "RecursionError: maximum recursion depth exceeded"; exit 1
  | Out_of_memory -> flush stdout; prerr_endline "MemoryError"; exit 1
  | e -> flush stdout; Printexc.print_backtrace stderr; prerr_endline (Printexc.to_string e); exit 1
