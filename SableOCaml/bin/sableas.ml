(* sableas a.s [b.s ...] [lib.so ...] [-o a.out] — the same as python3 -m sable.asm:
   assemble each .s, link them (statically, or with --dynamic / --shared
   against the .so files named). *)

open Sable_asm

let () =
  let srcs = ref [] and out = ref "a.out" and entry = ref "_start" in
  let dynamic = ref false and shared = ref false and interp = ref Dynamic.default_interp in
  let rpath = ref [] and no_origin = ref false and soname = ref "" in
  Arg.parse [
    "-o", Arg.Set_string out, "FILE output (default a.out)";
    "-e", Arg.Set_string entry, "SYM entry symbol (default _start)";
    "--dynamic", Arg.Set dynamic, " a dynamically linked executable";
    "--shared", Arg.Set shared, " a shared library (ET_DYN)";
    "--dynamic-linker", Arg.Set_string interp, "PATH PT_INTERP of a dynamic executable";
    "-rpath", Arg.String (fun d -> rpath := !rpath @ [ d ]), "DIR add DIR to DT_RUNPATH (after $ORIGIN)";
    "--no-origin", Arg.Set no_origin, " leave $ORIGIN out of DT_RUNPATH";
    "--soname", Arg.Set_string soname, "NAME DT_SONAME of a shared library (default: the output's name)";
  ] (fun s -> srcs := !srcs @ [ s ]) "sableas a.s [b.s ...] [lib.so ...] -o a.out";
  if !srcs = [] then (prerr_endline "sableas: no sources"; exit 2);
  if !dynamic && !shared then (prerr_endline "sableas: --dynamic and --shared exclude each other"; exit 2);
  let read f = In_channel.with_open_bin f In_channel.input_all in
  let objs = ref [] and libs = ref [] in
  List.iter (fun s ->
      try
        if Filename.check_suffix s ".so" then libs := !libs @ [ Dynamic.read_shared (read s) s ]
        else objs := !objs @ [ Assembler.assemble (read s) ]
      with
      | Assembler.Asm_error (l, m) -> Printf.eprintf "%s: line %d: %s\n" s l m; exit 1
      | Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1) !srcs;
  let dyn =
    if !dynamic || !shared then
      Some { Dynamic.shared = !shared; needed = !libs; interp = !interp;
             runpath = (if !no_origin then [] else [ "$ORIGIN" ]) @ !rpath;
             dsoname = Some (if !soname <> "" then !soname else Filename.basename !out) }
    else if !libs <> [] then (prerr_endline "sableas: a .so can only be linked with --dynamic or --shared"; exit 2)
    else None in
  match Dynamic.link ~entry:!entry ?dyn !objs with
  | exe ->
      Out_channel.with_open_bin !out (fun oc -> output_string oc exe);
      Unix.chmod !out 0o755
  | exception Linker.Link_error m -> Printf.eprintf "link: %s\n" m; exit 1
