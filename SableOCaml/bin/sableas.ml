(* sableas [--target T] a.s [b.s ...] [lib.so ...] [-o a.out] — the same as
   python3 -m sable.asm: assemble each .s, link them (statically, or with --dynamic / --shared
   against the .so files named). The command line is argparse's, as Python's
   (Pyargparse): the same arguments accepted, the same messages and exit codes.

   Python counterpart: Sable/sable/asm/__main__.py.
   Book: Sable/doc/13-asm.md. *)

open Sable_asm
module Machine = Sable_ir.Machine

let usage =
  "usage: sableas [-h] [-o OUTPUT] [--target {riscv64,aarch64,x86_64}]\n\
  \               [-e ENTRY] [--dynamic | --shared] [--dynamic-linker PATH]\n\
  \               [-rpath DIR] [--no-origin] [--soname SONAME]\n\
  \               sources [sources ...]"

let help =
  usage ^ "\n\nAssemble and link RV64IM, AArch64 or x86-64 assembly into an ELF file.\n\n\
  positional arguments:\n\
  \  sources               .s files to assemble; .so files to link against\n\n\
  options:\n\
  \  -h, --help            show this help message and exit\n\
  \  -o OUTPUT\n\
  \  --target {riscv64,aarch64,x86_64}\n\
  \                        the machine (default riscv64; --dynamic and --shared\n\
  \                        are riscv64 only)\n\
  \  -e ENTRY              entry symbol (default _start)\n\
  \  --dynamic             a dynamically linked executable\n\
  \  --shared              a shared library (ET_DYN)\n\
  \  --dynamic-linker PATH\n\
  \                        PT_INTERP of a dynamic executable (default\n\
  \                        " ^ Dynamic.default_interp ^ ")\n\
  \  -rpath DIR            add DIR to DT_RUNPATH (after $ORIGIN)\n\
  \  --no-origin           leave $ORIGIN out of DT_RUNPATH\n\
  \  --soname SONAME       DT_SONAME of a shared library (default: the output's\n\
  \                        file name)\n"

(* argparse's way out: usage and message on stderr, exit code 2 *)
let error msg =
  prerr_endline usage;
  Printf.eprintf "sableas: error: %s\n" msg;
  exit 2

type opt = Help | Output | Target | Entry | Dynamic_ | Shared | Interp | Rpath | No_origin | Soname

(* An option, its spellings, and whether it takes a value. *)
type entry = { opt : opt; names : string list; takes_arg : bool }

(* in argparse's order *)
let table =
  let flag opt names = { opt; names; takes_arg = false } in
  let valued opt names = { opt; names; takes_arg = true } in
  [| flag Help [ "-h"; "--help" ]; valued Output [ "-o" ]; valued Target [ "--target" ];
     valued Entry [ "-e" ]; flag Dynamic_ [ "--dynamic" ]; flag Shared [ "--shared" ];
     valued Interp [ "--dynamic-linker" ]; valued Rpath [ "-rpath" ];
     flag No_origin [ "--no-origin" ]; valued Soname [ "--soname" ] |]

let options = Array.map (fun e -> { Pyargparse.names = e.names; takes_arg = e.takes_arg }) table

(* The position of an option in [table]. *)
let index o =
  let at (i, e) = if e.opt = o then Some i else None in
  Option.get (Seq.find_map at (Array.to_seqi table))

(* The command line, as argparse leaves it: [defaults] with each option's
   setting applied in turn ([parse_args]). *)
type args = {
  srcs : string list;               (* assembly files, and .so files to link against *)
  out : string;                     (* -o *)
  target : Machine.t;
  entry : string;                   (* -e: the entry symbol *)
  dynamic : bool;
  shared : bool;
  interp : string;                  (* --dynamic-linker: PT_INTERP with --dynamic *)
  rpath : string list;              (* -rpath, in order *)
  no_origin : bool;
  soname : string;                  (* --soname, with --shared *)
}

let defaults =
  { srcs = []; out = "a.out"; target = Riscv64; entry = "_start"; dynamic = false;
    shared = false; interp = Dynamic.default_interp; rpath = []; no_origin = false; soname = "" }

(* What one option on the command line does (-h exits there and then, as argparse). *)
let setting i v : args -> args =
  let v = Option.value v ~default:"" in
  match table.(i).opt with
  | Help ->
      print_string help;
      exit 0
  | Output -> fun a -> { a with out = v }
  | Target ->
      Pyargparse.choice ~options i v (List.map Machine.name Machine.all);
      let target = Option.get (Machine.of_name v) in
      fun a -> { a with target }
  | Entry -> fun a -> { a with entry = v }
  | Dynamic_ -> fun a -> { a with dynamic = true }
  | Shared -> fun a -> { a with shared = true }
  | Interp -> fun a -> { a with interp = v }
  | Rpath -> fun a -> { a with rpath = a.rpath @ [ v ] }
  | No_origin -> fun a -> { a with no_origin = true }
  | Soname -> fun a -> { a with soname = v }

(* The settings in order, folded over the defaults. *)
let parse_args argv =
  let settings = ref [] (* newest first *) and srcs = ref [] in
  let take i v = settings := setting i v :: !settings in
  let groups = [ [ index Dynamic_; index Shared ] ] in
  (match
     Pyargparse.parse ~options ~groups ~positional:(One_or_more, "sources") ~take
       ~take_positional:(fun s -> srcs := s) argv
   with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  { (List.fold_left (fun a f -> f a) defaults (List.rev !settings)) with srcs = !srcs }

(* Each source in order: a .so to link against, or assembly. *)
let read_source (a : args) (objs, libs) s =
  let data = Toolchain.read_bytes s in
  if Filename.check_suffix s ".so" then (objs, Dynamic.read_shared data s :: libs)
  else begin
    (* Path.read_text: UTF-8, or an uncaught UnicodeDecodeError *)
    Option.iter
      (fun m ->
        prerr_endline m;
        exit 1)
      (Toolchain.utf8_error data);
    (Toolchain.assemble ~target:a.target data :: objs, libs)
  end

(* The objects assembled and the shared libraries read, in order. *)
let read_sources (a : args) =
  let fail fmt =
    Printf.ksprintf
      (fun m ->
        prerr_endline m;
        exit 1)
      fmt
  in
  let read acc s =
    try read_source a acc s with
    | Assembler.Asm_error (l, m) -> fail "%s: line %d: %s" s l m
    | Linker.Link_error m -> fail "link: %s" m
  in
  let objs, libs = List.fold_left read ([], []) a.srcs in
  (List.rev objs, List.rev libs)

(* What --dynamic or --shared asks of the linker. *)
let dynamic_options (a : args) libs =
  if a.dynamic || a.shared then
    Some
      { Dynamic.shared = a.shared; needed = libs; interp = a.interp;
        runpath = (if a.no_origin then [] else [ "$ORIGIN" ]) @ a.rpath;
        dsoname = Some (if a.soname <> "" then a.soname else Filename.basename a.out) }
  else if libs <> [] then error "a .so can only be linked with --dynamic or --shared"
  else None

let main () =
  let a = parse_args (List.tl (Array.to_list Sys.argv)) in
  let objs, libs = read_sources a in
  if (a.dynamic || a.shared) && a.target <> Riscv64 then
    error "--dynamic and --shared are riscv64 only";
  let dyn = dynamic_options a libs in
  match Dynamic.link ~entry:a.entry ?dyn objs with
  | exe ->
      Toolchain.write_file a.out exe;
      Toolchain.chmod a.out 0o755
  | exception Linker.Link_error m ->
      Printf.eprintf "link: %s\n" m;
      exit 1

(* What Python does not catch ends in a traceback and exit code 1: its last
   line where we know it, otherwise the exception *)
let () =
  let traceback line =
    prerr_endline line;
    exit 1
  in
  try main () with
  | Toolchain.Os_error (e, text) ->
      traceback (Printf.sprintf "%s: %s" (Toolchain.os_error_class e) text)
  | Sys_error m -> traceback ("OSError: " ^ m)
  | Out_of_memory -> traceback "MemoryError"
  | e -> traceback (Printexc.to_string e)
