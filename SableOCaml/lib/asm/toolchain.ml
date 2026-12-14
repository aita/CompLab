(* From assembly text to files that run: the runtime objects, static and
   dynamic linking of a program with its units, and running under qemu.
   The same steps as Sable/sable/compiler.py (link_own, link_units,
   shared_runtime, link_dynamic, run_exe). *)

let runtime_source = function
  | "crt0.s" -> Runtime_files.crt0
  | "rt.s" -> Runtime_files.rt
  | "ldsable.s" -> Runtime_files.ldsable
  | n -> invalid_arg ("Toolchain.runtime_source: " ^ n)

(* crt0.s and rt.s together: the one file GNU as is given *)
let runtime_all () = Runtime_files.crt0 ^ Runtime_files.rt

(* runtime/<name>, assembled once per process (the linker does not change objects) *)
let runtime_objects : (string, Assembler.obj) Hashtbl.t = Hashtbl.create 3

let runtime_object name =
  match Hashtbl.find_opt runtime_objects name with
  | Some o -> o
  | None ->
      let o = Assembler.assemble (runtime_source name) in
      Hashtbl.replace runtime_objects name o; o

(* Our assembler and linker: the program, crt0.s and rt.s as three objects. *)
let link_own program =
  Dynamic.link [ Assembler.assemble program; runtime_object "crt0.s"; runtime_object "rt.s" ]

(* Statically: each module (the program and its units) on its own, then crt0.s and rt.s. *)
let link_units programs =
  Dynamic.link (List.map Assembler.assemble programs @ [ runtime_object "crt0.s"; runtime_object "rt.s" ])

let runtime_libs : (string, string) Hashtbl.t = Hashtbl.create 2

(* libsablert.so (from rt.s) or ld-sable.so (from ldsable.s), linked once per process. *)
let shared_runtime name =
  match Hashtbl.find_opt runtime_libs name with
  | Some b -> b
  | None ->
      let b =
        match name with
        | "libsablert.so" -> Dynamic.link ~dyn:(Dynamic.shared_library name) [ runtime_object "rt.s" ]
        | "ld-sable.so" -> Dynamic.link ~dyn:(Dynamic.shared_library ~runpath:[] name) [ runtime_object "ldsable.s" ]
        | _ -> invalid_arg ("Toolchain.shared_runtime: " ^ name)
      in
      Hashtbl.replace runtime_libs name b; b

let write_file ?(exec = false) path data =
  Out_channel.with_open_bin path (fun oc -> output_string oc data);
  if exec then Unix.chmod path 0o755

let read_file path = In_channel.with_open_bin path In_channel.input_all

let realpath p =
  let p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
  (* normalise . and .. without touching the file system, then resolve links of the directory *)
  let parts = String.split_on_char '/' p in
  let stack = List.fold_left (fun acc s ->
      match s with "" | "." -> acc | ".." -> (match acc with _ :: r -> r | [] -> []) | s -> s :: acc) [] parts in
  let p = "/" ^ String.concat "/" (List.rev stack) in
  let dir = Filename.dirname p and base = Filename.basename p in
  let dir = try Unix.realpath dir with _ -> dir in
  Filename.concat dir base

(* Dynamically (appendix B §2). [units] are (name, assembly, the units it uses),
   each after the units it uses; the program uses [uses]. Writes into exe's
   directory: exe, libsablert.so, lib<unit>.so for each unit, and ld-sable.so
   unless [interp] names another loader. Without [interp], PT_INTERP is the
   absolute path of that ld-sable.so. Returns the files written. *)
let link_dynamic ?interp ?(rpath = []) ~program ~exe ~(uses : string list)
    ~(units : (string * string * string list) list) () : string list =
  let out = Filename.dirname exe in
  let written = ref [] in
  let write path data = write_file ~exec:true path data; written := !written @ [ path ] in
  let rt_bytes = shared_runtime "libsablert.so" in
  write (Filename.concat out "libsablert.so") rt_bytes;
  let rt = Dynamic.read_shared rt_bytes "libsablert.so" in
  let runpath = "$ORIGIN" :: rpath in
  let libs = Hashtbl.create 8 in
  List.iter (fun (name, asm, used) ->
      let soname = "lib" ^ String.lowercase_ascii name ^ ".so" in
      let dyn = Dynamic.shared_library ~runpath
          ~needed:(List.map (fun u -> Hashtbl.find libs (String.lowercase_ascii u)) used @ [ rt ]) soname in
      let data = Dynamic.link ~dyn [ Assembler.assemble asm ] in
      write (Filename.concat out soname) data;
      Hashtbl.replace libs (String.lowercase_ascii name) (Dynamic.read_shared data soname)) units;
  let loader = Filename.concat out "ld-sable.so" in
  (match interp with
   | Some i when realpath i <> realpath loader -> ()
   | _ -> write loader (shared_runtime "ld-sable.so"));
  let dyn = Dynamic.executable ~runpath
      ~interp:(match interp with Some i -> i | None -> realpath loader)
      (List.map (fun u -> Hashtbl.find libs (String.lowercase_ascii u)) uses @ [ rt ]) in
  write exe (Dynamic.link ~dyn [ Assembler.assemble program; runtime_object "crt0.s" ]);
  !written

(* --------------------------------------------------------------- running *)

let qemu () = Option.value (Sys.getenv_opt "SABLE_QEMU") ~default:"qemu-riscv64"

(* Run [exe] under qemu with [stdin]; its standard output and exit code. *)
let run_exe ?(stdin = "") exe : string * int =
  let tmp_in = Filename.temp_file "sable_in" "" and tmp_out = Filename.temp_file "sable_out" "" in
  write_file tmp_in stdin;
  let cmd = Printf.sprintf "%s %s < %s > %s" (Filename.quote (qemu ())) (Filename.quote exe)
      (Filename.quote tmp_in) (Filename.quote tmp_out) in
  let code = Sys.command cmd in
  let out = read_file tmp_out in
  Sys.remove tmp_in; Sys.remove tmp_out;
  (out, code)

(* ------------------------------------------- AArch64 and x86-64: GNU as/ld *)

(* The runtime of [target], crt0.s and rt.s together (Target.runtime_source). *)
let target_runtime = function
  | "riscv64" -> runtime_all ()
  | "aarch64" -> Runtime_files.aarch64_crt0 ^ Runtime_files.aarch64_rt
  | "x86_64" -> Runtime_files.x86_64_crt0 ^ Runtime_files.x86_64_rt
  | n -> invalid_arg ("Toolchain.target_runtime: " ^ n)

let host_machine =
  lazy
    (try
       let ic = Unix.open_process_in "uname -m" in
       let m = String.trim (In_channel.input_all ic) in
       ignore (Unix.close_process_in ic);
       m
     with _ -> "")

(* Run directly on a [machine] host, under [qemu] elsewhere. *)
let host_runs machine qemu = if Lazy.force host_machine = machine then [] else [ qemu ]

(* The assembler, the linker, and the command that runs an executable (empty: directly). *)
let target_tools = function
  | "aarch64" -> ("aarch64-linux-gnu-as", "aarch64-linux-gnu-ld", host_runs "aarch64" "qemu-aarch64")
  | "x86_64" ->
    if Lazy.force host_machine = "x86_64" then ("as", "ld", [])
    else ("x86_64-linux-gnu-as", "x86_64-linux-gnu-ld", [ "qemu-x86_64" ])
  | n -> invalid_arg ("Toolchain.target_tools: " ^ n)

(* GNU as on each file, ld on the objects; the first file holds the runtime. *)
let link_target target asms exe =
  let as_, ld, _ = target_tools target in
  let tmp = Filename.temp_file "sablec" "" in
  Sys.remove tmp; Sys.mkdir tmp 0o700;
  let finally () = ignore (Sys.command ("rm -rf " ^ Filename.quote tmp)) in
  Fun.protect ~finally (fun () ->
      let objs = List.mapi (fun k asm ->
          let s = Filename.concat tmp (Printf.sprintf "m%d.s" k) and o = Filename.concat tmp (Printf.sprintf "m%d.o" k) in
          write_file s asm;
          if Sys.command (Printf.sprintf "%s -o %s %s" as_ (Filename.quote o) (Filename.quote s)) <> 0 then
            failwith (as_ ^ " failed");
          Filename.quote o) asms in
      if Sys.command (Printf.sprintf "%s -o %s %s" ld (Filename.quote exe) (String.concat " " objs)) <> 0 then
        failwith (ld ^ " failed"))

(* Run [exe] of [target] with [stdin]: under qemu unless the host is that machine. *)
let run_target ?(stdin = "") target exe : string * int =
  let _, _, run = target_tools target in
  let tmp_in = Filename.temp_file "sable_in" "" and tmp_out = Filename.temp_file "sable_out" "" in
  write_file tmp_in stdin;
  let cmd = Printf.sprintf "%s %s < %s > %s" (String.concat " " (List.map Filename.quote run)) (Filename.quote exe)
      (Filename.quote tmp_in) (Filename.quote tmp_out) in
  let code = Sys.command cmd in
  let out = read_file tmp_out in
  Sys.remove tmp_in; Sys.remove tmp_out;
  (out, code)
