(* sableas [--target T] a.s [b.s ...] [lib.so ...] [-o a.out] — the same as python3 -m sable.asm:
   assemble each .s, link them (statically, or with --dynamic / --shared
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

(* in argparse's order *)
let table =
  [| Help, [ "-h"; "--help" ], false; Output, [ "-o" ], true; Target, [ "--target" ], true;
     Entry, [ "-e" ], true;
     Dynamic_, [ "--dynamic" ], false; Shared, [ "--shared" ], false;
     Interp, [ "--dynamic-linker" ], true; Rpath, [ "-rpath" ], true;
     No_origin, [ "--no-origin" ], false; Soname, [ "--soname" ], true |]

let options = Array.map (fun (_, names, takes_arg) -> { Pyargparse.names; takes_arg }) table
let index o = Option.get (Seq.find_map (fun (i, (o', _, _)) -> if o' = o then Some i else None) (Array.to_seqi table))

(* The command line, as argparse leaves it. *)
type args = {
  srcs : string list;
  out : string;
  target : Machine.t;
  entry : string;
  dynamic : bool;
  shared : bool;
  interp : string;
  rpath : string list;
  no_origin : bool;
  soname : string;
}

let defaults =
  { srcs = []; out = "a.out"; target = Riscv64; entry = "_start"; dynamic = false; shared = false; interp = Dynamic.default_interp;
    rpath = []; no_origin = false; soname = "" }

(* What one option on the command line does (-h exits there and then, as argparse). *)
let setting i v : args -> args =
  let v = Option.value v ~default:"" in
  let opt, _, _ = table.(i) in
  match opt with
  | Help -> print_string help; exit 0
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
  (match Pyargparse.parse ~options ~groups:[ [ index Dynamic_; index Shared ] ] ~positional:(One_or_more, "sources")
           ~take:(fun i v -> settings := setting i v :: !settings) ~take_positional:(fun s -> srcs := s) argv with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  { (List.fold_left (fun a f -> f a) defaults (List.rev !settings)) with srcs = !srcs }

let main () =
  let a = parse_args (List.tl (Array.to_list Sys.argv)) in
  (* each source in order: a .so to link against, or assembly *)
  let read (objs, libs) s =
    let data = Toolchain.read_bytes s in
    if Filename.check_suffix s ".so" then (objs, Dynamic.read_shared data s :: libs)
    else begin
      (* Path.read_text: UTF-8, or an uncaught UnicodeDecodeError *)
      Option.iter (fun m -> prerr_endline m; exit 1) (Toolchain.utf8_error data);
      (Toolchain.assemble ~target:a.target data :: objs, libs)
    end in
  let objs, libs =
    List.fold_left (fun acc s ->
        try read acc s with
        | Assembler.Asm_error (l, m) -> Printf.eprintf "%s: line %d: %s\n" s l m; exit 1
        | Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1) ([], []) a.srcs in
  let objs = List.rev objs and libs = List.rev libs in
  if (a.dynamic || a.shared) && a.target <> Riscv64 then error "--dynamic and --shared are riscv64 only";
  let dyn =
    if a.dynamic || a.shared then
      Some { Dynamic.shared = a.shared; needed = libs; interp = a.interp;
             runpath = (if a.no_origin then [] else [ "$ORIGIN" ]) @ a.rpath;
             dsoname = Some (if a.soname <> "" then a.soname else Filename.basename a.out) }
    else if libs <> [] then error "a .so can only be linked with --dynamic or --shared"
    else None in
  match Dynamic.link ~entry:a.entry ?dyn objs with
  | exe ->
      Toolchain.write_file a.out exe;
      Toolchain.chmod a.out 0o755
  | exception Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1

(* What Python does not catch ends in a traceback and exit code 1: its last
   line where we know it, otherwise the exception *)
let () =
  try main () with
  | Toolchain.Os_error (e, text) -> Printf.eprintf "%s: %s\n" (Toolchain.os_error_class e) text; exit 1
  | Sys_error m -> Printf.eprintf "OSError: %s\n" m; exit 1
  | Out_of_memory -> prerr_endline "MemoryError"; exit 1
  | e -> prerr_endline (Printexc.to_string e); exit 1
