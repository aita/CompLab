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

let options : Pyargparse.option_spec array =
  Array.map (fun (names, takes_arg) -> { Pyargparse.names; takes_arg })
    [| [ "-h"; "--help" ], false; [ "-o" ], true; [ "-e" ], true; [ "--dynamic" ], false; [ "--shared" ], false;
       [ "--dynamic-linker" ], true; [ "-rpath" ], true; [ "--no-origin" ], false; [ "--soname" ], true |]

let main () =
  let srcs = ref [] and out = ref "a.out" and entry = ref "_start" in
  let dynamic = ref false and shared = ref false and interp = ref Dynamic.default_interp in
  let rpath = ref [] and no_origin = ref false and soname = ref "" in
  let take i v =
    let v = Option.value v ~default:"" in
    match i with
    | 0 -> print_string help; exit 0
    | 1 -> out := v
    | 2 -> entry := v
    | 3 -> dynamic := true
    | 4 -> shared := true
    | 5 -> interp := v
    | 6 -> rpath := !rpath @ [ v ]
    | 7 -> no_origin := true
    | _ -> soname := v in
  (match Pyargparse.parse ~options ~groups:[ [ 3; 4 ] ] ~positional:(One_or_more, "sources") ~take
           ~take_positional:(fun s -> srcs := s) (List.tl (Array.to_list Sys.argv)) with
   | [] -> ()
   | extras -> error ("unrecognized arguments: " ^ String.concat " " extras)
   | exception Pyargparse.Arg_error msg -> error msg);
  let read = Toolchain.read_bytes in
  let objs = ref [] and libs = ref [] in
  List.iter (fun s ->
      try
        if Filename.check_suffix s ".so" then libs := !libs @ [ Dynamic.read_shared (read s) s ]
        else begin
          let t = read s in
          (* Path.read_text: UTF-8, or an uncaught UnicodeDecodeError *)
          (match Toolchain.utf8_error t with Some m -> prerr_endline m; exit 1 | None -> ());
          objs := !objs @ [ Assembler.assemble t ]
        end
      with
      | Assembler.Asm_error (l, m) -> Printf.eprintf "%s: line %d: %s\n" s l m; exit 1
      | Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1) !srcs;
  let dyn =
    if !dynamic || !shared then
      Some { Dynamic.shared = !shared; needed = !libs; interp = !interp;
             runpath = (if !no_origin then [] else [ "$ORIGIN" ]) @ !rpath;
             dsoname = Some (if !soname <> "" then !soname else Filename.basename !out) }
    else if !libs <> [] then error "a .so can only be linked with --dynamic or --shared"
    else None in
  match Dynamic.link ~entry:!entry ?dyn !objs with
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
