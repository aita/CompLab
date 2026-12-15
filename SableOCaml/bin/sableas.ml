(* sableas a.s [b.s ...] [lib.so ...] [-o a.out] — the same as python3 -m sable.asm:
   assemble each .s, link them (statically, or with --dynamic / --shared
   against the .so files named). The command line is argparse's, as Python's
   (Pyargparse): the same arguments accepted, the same messages and exit codes. *)

open Sable_asm

let usage =
  "usage: sableas [-h] [-o OUTPUT] [-e ENTRY] [--dynamic | --shared]\n\
  \               [--dynamic-linker PATH] [-rpath DIR] [--no-origin]\n\
  \               [--soname SONAME]\n\
  \               sources [sources ...]"

let help =
  usage ^ "\n\nAssemble and link RV64IM assembly into an ELF file.\n\n\
  positional arguments:\n\
  \  sources               .s files to assemble; .so files to link against\n\n\
  options:\n\
  \  -h, --help            show this help message and exit\n\
  \  -o OUTPUT\n\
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

type opt = Help | Output | Entry | Dynamic_ | Shared | Interp | Rpath | No_origin | Soname

(* in argparse's order *)
let table =
  [| Help, [ "-h"; "--help" ], false; Output, [ "-o" ], true; Entry, [ "-e" ], true;
     Dynamic_, [ "--dynamic" ], false; Shared, [ "--shared" ], false;
     Interp, [ "--dynamic-linker" ], true; Rpath, [ "-rpath" ], true;
     No_origin, [ "--no-origin" ], false; Soname, [ "--soname" ], true |]

let options = Array.map (fun (_, names, takes_arg) -> { Pyargparse.names; takes_arg }) table
let index o = Option.get (Seq.find_map (fun (i, (o', _, _)) -> if o' = o then Some i else None) (Array.to_seqi table))

let main () =
  let srcs = ref [] and out = ref "a.out" and entry = ref "_start" in
  let dynamic = ref false and shared = ref false and interp = ref Dynamic.default_interp in
  let rpath = ref [] (* newest first *) and no_origin = ref false and soname = ref "" in
  let take i v =
    let v = Option.value v ~default:"" in
    let opt, _, _ = table.(i) in
    match opt with
    | Help -> print_string help; exit 0
    | Output -> out := v
    | Entry -> entry := v
    | Dynamic_ -> dynamic := true
    | Shared -> shared := true
    | Interp -> interp := v
    | Rpath -> rpath := v :: !rpath
    | No_origin -> no_origin := true
    | Soname -> soname := v in
  (match Pyargparse.parse ~options ~groups:[ [ index Dynamic_; index Shared ] ] ~positional:(One_or_more, "sources")
           ~take ~take_positional:(fun s -> srcs := s) (List.tl (Array.to_list Sys.argv)) with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  (* each source in order: a .so to link against, or assembly *)
  let read (objs, libs) s =
    let data = Toolchain.read_bytes s in
    if Filename.check_suffix s ".so" then (objs, Dynamic.read_shared data s :: libs)
    else begin
      (* Path.read_text: UTF-8, or an uncaught UnicodeDecodeError *)
      Option.iter (fun m -> prerr_endline m; exit 1) (Toolchain.utf8_error data);
      (Assembler.assemble data :: objs, libs)
    end in
  let objs, libs =
    List.fold_left (fun acc s ->
        try read acc s with
        | Assembler.Asm_error (l, m) -> Printf.eprintf "%s: line %d: %s\n" s l m; exit 1
        | Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1) ([], []) !srcs in
  let objs = List.rev objs and libs = List.rev libs in
  let dyn =
    if !dynamic || !shared then
      Some { Dynamic.shared = !shared; needed = libs; interp = !interp;
             runpath = (if !no_origin then [] else [ "$ORIGIN" ]) @ List.rev !rpath;
             dsoname = Some (if !soname <> "" then !soname else Filename.basename !out) }
    else if libs <> [] then error "a .so can only be linked with --dynamic or --shared"
    else None in
  match Dynamic.link ~entry:!entry ?dyn objs with
  | exe ->
      Toolchain.write_file !out exe;
      Toolchain.chmod !out 0o755
  | exception Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1

(* What Python does not catch ends in a traceback and exit code 1: its last line *)
let () =
  try main () with
  | Toolchain.Os_error (e, text) -> Printf.eprintf "%s: %s\n" (Toolchain.os_error_class e) text; exit 1
  | Sys_error m -> Printf.eprintf "OSError: %s\n" m; exit 1
  | Out_of_memory -> prerr_endline "MemoryError"; exit 1
