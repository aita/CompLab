(* From assembly text to files that run: the runtime objects, static and
   dynamic linking of a program with its units (dynamic: RISC-V only), and
   running under qemu.
   The same steps as Sable/sable/compiler.py (link_own, link_units,
   shared_runtime, link_dynamic, run_exe).

   Python counterpart: Sable/sable/compiler.py (link_own, link_units, shared_runtime, link_dynamic,
   run_exe).
   Book: Sable/doc/13-asm.md, Sable/doc/14-units.md, Sable/doc/15-dynlink.md. *)

module Machine = Sable_ir.Machine

(* Our assembler for a target: RISC-V's (Assembler) or AArch64's and x86-64's (Twopass) *)
let assemble ?(target = Machine.Riscv64) text =
  match target with
  | Riscv64 -> Assembler.assemble text
  | Aarch64 | X86_64 -> Twopass.assemble text target

(* runtime/*.s, assembled once per process (the linker does not change objects) *)
let crt0 = lazy (Assembler.assemble Runtime_files.crt0)
let rt = lazy (Assembler.assemble Runtime_files.rt)
let ldsable = lazy (Assembler.assemble Runtime_files.ldsable)
let a64_crt0 = lazy (Twopass.assemble Runtime_files.aarch64_crt0 Aarch64)
let a64_rt = lazy (Twopass.assemble Runtime_files.aarch64_rt Aarch64)
let x64_crt0 = lazy (Twopass.assemble Runtime_files.x86_64_crt0 X86_64)
let x64_rt = lazy (Twopass.assemble Runtime_files.x86_64_rt X86_64)

let runtime_objects : Machine.t -> Assembler.obj list = function
  | Riscv64 -> [ Lazy.force crt0; Lazy.force rt ]
  | Aarch64 -> [ Lazy.force a64_crt0; Lazy.force a64_rt ]
  | X86_64 -> [ Lazy.force x64_crt0; Lazy.force x64_rt ]

(* Statically: each module (the program and its units) on its own, then crt0.s and rt.s. *)
let link_units ?(target = Machine.Riscv64) programs =
  Dynamic.link (List.map (assemble ~target) programs @ runtime_objects target)

(* Our assembler and linker: the program, crt0.s and rt.s as three objects. *)
let link_own ?target program = link_units ?target [ program ]

(* libsablert.so (from rt.s) and ld-sable.so (from ldsable.s), linked once per process *)
let libsablert = lazy (Dynamic.link ~dyn:(Dynamic.shared_library "libsablert.so") [ Lazy.force rt ])
let ld_sable =
  lazy (Dynamic.link ~dyn:(Dynamic.shared_library ~runpath:[] "ld-sable.so") [ Lazy.force ldsable ])

let shared_runtime = function
  | "libsablert.so" -> Lazy.force libsablert
  | "ld-sable.so" -> Lazy.force ld_sable
  | name -> invalid_arg ("Toolchain.shared_runtime: " ^ name)

(* Python's repr of a str (the common cases: printable ASCII and UTF-8) *)
let py_repr s =
  let q = if String.contains s '\'' && not (String.contains s '"') then '"' else '\'' in
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b q;
  String.iter (fun c ->
      match c with
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when c = q -> Buffer.add_char b '\\'; Buffer.add_char b c
      | c when Char.code c < 32 || Char.code c = 127 ->
          Buffer.add_string b (Printf.sprintf "\\x%02x" (Char.code c))
      | c -> Buffer.add_char b c) s;
  Buffer.add_char b q;
  Buffer.contents b

(* Linux's number for an OCaml signal (Unix.WSIGNALED gives OCaml's own) *)
let signal_number s =
  if s > 0 then s
  else
    let table =
      [ Sys.sighup, 1; Sys.sigint, 2; Sys.sigquit, 3; Sys.sigill, 4; Sys.sigtrap, 5;
        Sys.sigabrt, 6; Sys.sigbus, 7; Sys.sigfpe, 8; Sys.sigkill, 9; Sys.sigusr1, 10;
        Sys.sigsegv, 11; Sys.sigusr2, 12; Sys.sigpipe, 13; Sys.sigalrm, 14; Sys.sigterm, 15;
        Sys.sigchld, 17; Sys.sigcont, 18; Sys.sigstop, 19; Sys.sigtstp, 20; Sys.sigttin, 21;
        Sys.sigttou, 22; Sys.sigurg, 23; Sys.sigxcpu, 24; Sys.sigxfsz, 25; Sys.sigvtalrm, 26;
        Sys.sigprof, 27; Sys.sigpoll, 29; Sys.sigsys, 31 ] in
    match List.assoc_opt s table with Some n -> n | None -> -s

let signal_names =
  [ 1, "SIGHUP"; 2, "SIGINT"; 3, "SIGQUIT"; 4, "SIGILL"; 5, "SIGTRAP"; 6, "SIGABRT"; 7, "SIGBUS";
    8, "SIGFPE"; 9, "SIGKILL"; 10, "SIGUSR1"; 11, "SIGSEGV"; 12, "SIGUSR2"; 13, "SIGPIPE";
    14, "SIGALRM"; 15, "SIGTERM"; 16, "SIGSTKFLT"; 17, "SIGCHLD"; 18, "SIGCONT"; 19, "SIGSTOP";
    20, "SIGTSTP"; 21, "SIGTTIN"; 22, "SIGTTOU"; 23, "SIGURG"; 24, "SIGXCPU"; 25, "SIGXFSZ";
    26, "SIGVTALRM"; 27, "SIGPROF"; 28, "SIGWINCH"; 29, "SIGIO"; 30, "SIGPWR"; 31, "SIGSYS" ]

(* subprocess's returncode: the exit status, or minus the signal *)
let returncode = function
  | Unix.WEXITED c -> c
  | Unix.WSIGNALED s | Unix.WSTOPPED s -> - signal_number s

(* Python's OSError text: [Errno n] strerror: 'name' *)
let errno_number (e : Unix.error) =
  match e with
  | EPERM -> 1 | ENOENT -> 2 | EINTR -> 4 | EIO -> 5 | E2BIG -> 7 | ENOEXEC -> 8 | EBADF -> 9
  | ENOMEM -> 12 | EACCES -> 13 | EBUSY -> 16 | EEXIST -> 17 | EXDEV -> 18 | ENOTDIR -> 20
  | EISDIR -> 21 | EINVAL -> 22 | ENFILE -> 23 | EMFILE -> 24 | EFBIG -> 27 | ENOSPC -> 28
  | ESPIPE -> 29 | EROFS -> 30 | EMLINK -> 31 | EPIPE -> 32 | ENAMETOOLONG -> 36
  | ENOTEMPTY -> 39 | ELOOP -> 40 | EUNKNOWNERR n -> n
  | _ -> 0

let os_error_text (e : Unix.error) name =
  Printf.sprintf "[Errno %d] %s: %s" (errno_number e) (Unix.error_message e) (py_repr name)

(* the class Python raises for an errno *)
let os_error_class (e : Unix.error) =
  match e with
  | ENOENT -> "FileNotFoundError" | EACCES | EPERM -> "PermissionError"
  | EEXIST -> "FileExistsError" | EISDIR -> "IsADirectoryError"
  | ENOTDIR -> "NotADirectoryError" | _ -> "OSError"

(* What subprocess raises, as Python prints it: FileNotFoundError and the
   like for a program that cannot be started, CalledProcessError for one
   that fails (check=True). Both carry str(e). *)
exception Os_error of Unix.error * string
exception Called_process_error of string

(* Python's UnicodeDecodeError text for bytes that are not UTF-8, or None *)
let utf8_error (t : string) : string option =
  let n = String.length t in
  let rec go i =
    if i >= n then None
    else
      let d = String.get_utf_8_uchar t i in
      if Uchar.utf_decode_is_valid d then go (i + Uchar.utf_decode_length d)
      else begin
        let b = Char.code t.[i] in
        let need = if b >= 0xc2 && b <= 0xdf then 2 else if b >= 0xe0 && b <= 0xef then 3
          else if b >= 0xf0 && b <= 0xf4 then 4 else 0 in
        let why =
          if need = 0 then
            Printf.sprintf "can't decode byte 0x%02x in position %d: invalid start byte" b i
          else
            (* the bytes present that could still continue the sequence *)
            let cont k c =
              let c = Char.code c in
              if k = 1 then
                (match b with
                 | 0xe0 -> c >= 0xa0 && c <= 0xbf | 0xed -> c >= 0x80 && c <= 0x9f
                 | 0xf0 -> c >= 0x90 && c <= 0xbf | 0xf4 -> c >= 0x80 && c <= 0x8f
                 | _ -> c >= 0x80 && c <= 0xbf)
              else c >= 0x80 && c <= 0xbf in
            let rec ok k = if k < need && i + k < n && cont k t.[i + k] then ok (k + 1) else k in
            let k = ok 1 in
            if k < need && i + k >= n then
              (if k = 1 then
                 Printf.sprintf "can't decode byte 0x%02x in position %d: unexpected end of data"
                   b i
               else
                 Printf.sprintf "can't decode bytes in position %d-%d: unexpected end of data" i
                   (i + k - 1))
            else
              Printf.sprintf "can't decode byte 0x%02x in position %d: invalid continuation byte"
                b i in
        Some ("UnicodeDecodeError: 'utf-8' codec " ^ why)
      end in
  go 0

(* A failing system call on [path], as Python raises it *)
let os_call path f =
  try f () with Unix.Unix_error (e, _, _) -> raise (Os_error (e, os_error_text e path))

let chmod path perm = os_call path (fun () -> Unix.chmod path perm)

(* Path.write_bytes: Os_error as FileNotFoundError, PermissionError, ... *)
let write_file ?(exec = false) path data =
  let fd =
    os_call path (fun () -> Unix.openfile path [ O_WRONLY; O_CREAT; O_TRUNC; O_CLOEXEC ] 0o666)
  in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let n = String.length data in
      let write o = os_call path (fun () -> Unix.write_substring fd data o (n - o)) in
      let rec go o = if o < n then go (o + write o) in
      go 0);
  if exec then chmod path 0o755

let read_file path = In_channel.with_open_bin path In_channel.input_all

(* Path.read_bytes: Os_error as FileNotFoundError, IsADirectoryError, ... *)
let read_bytes path =
  let fd = os_call path (fun () -> Unix.openfile path [ O_RDONLY; O_CLOEXEC ] 0) in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let b = Buffer.create 65536 and chunk = Bytes.create 65536 in
      let rec go () =
        match os_call path (fun () -> Unix.read fd chunk 0 65536) with
        | 0 -> Buffer.contents b
        | k -> Buffer.add_subbytes b chunk 0 k; go () in
      go ())

let realpath p =
  let p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
  (* normalise . and .. without touching the file system, then resolve links of the directory *)
  let parts = String.split_on_char '/' p in
  let stack = List.fold_left (fun acc s ->
      match s with
      | "" | "." -> acc
      | ".." -> (match acc with _ :: r -> r | [] -> [])
      | s -> s :: acc) [] parts in
  let p = "/" ^ String.concat "/" (List.rev stack) in
  let dir = Filename.dirname p and base = Filename.basename p in
  let dir = match Unix.realpath dir with d -> d | exception _ -> dir in
  Filename.concat dir base

(* Dynamically (appendix B §2). [units] are (name, assembly, the units it uses),
   each after the units it uses; the program uses [uses]. Writes into exe's
   directory: exe, libsablert.so, lib<unit>.so for each unit, and ld-sable.so
   unless [interp] names another loader. Without [interp], PT_INTERP is the
   absolute path of that ld-sable.so. Returns the files written. *)
let link_dynamic ?interp ?(rpath = []) ~program ~exe ~(uses : string list)
    ~(units : (string * string * string list) list) () : string list =
  (* libsablert.so is the run-time library's *)
  List.iter (fun (name, _, _) ->
      if String.lowercase_ascii name = "sablert" then
        raise (Linker.Link_error (Printf.sprintf
          "unit %s would be libsablert.so, the run-time library: rename the unit" name)))
    units;
  let out = Filename.dirname exe in
  let written = ref [] in       (* newest first *)
  let write path data = write_file ~exec:true path data; written := path :: !written in
  let rt_bytes = shared_runtime "libsablert.so" in
  write (Filename.concat out "libsablert.so") rt_bytes;
  let rt = Dynamic.read_shared rt_bytes "libsablert.so" in
  let runpath = "$ORIGIN" :: rpath in
  (* each unit's library, by its lower-case name; [units] come after the units they use *)
  let libs = Hashtbl.create 8 in
  let needed used =
    List.map (fun u -> Hashtbl.find libs (String.lowercase_ascii u)) used @ [ rt ] in
  List.iter (fun (name, asm, used) ->
      let soname = "lib" ^ String.lowercase_ascii name ^ ".so" in
      let dyn = Dynamic.shared_library ~runpath ~needed:(needed used) soname in
      let data = Dynamic.link ~dyn [ Assembler.assemble asm ] in
      write (Filename.concat out soname) data;
      Hashtbl.replace libs (String.lowercase_ascii name) (Dynamic.read_shared data soname)) units;
  let loader = Filename.concat out "ld-sable.so" in
  (match interp with
   | Some i when realpath i <> realpath loader -> ()
   | _ -> write loader (shared_runtime "ld-sable.so"));
  let dyn = Dynamic.executable ~runpath
      ~interp:(match interp with Some i when i <> "" -> i | _ -> realpath loader) (needed uses) in
  write exe (Dynamic.link ~dyn [ Assembler.assemble program; Lazy.force crt0 ]);
  List.rev !written

(* Running programs: the GNU tools, the emulators, the compiled program. *)

(* Child processes as Python's subprocess runs them: argv without a shell,
   a signal as a negative return code, Python's messages for failures. *)


let spawn argv inp out err =
  try Unix.create_process argv.(0) argv inp out err
  with Unix.Unix_error (e, _, _) -> raise (Os_error (e, os_error_text e argv.(0)))

let rec wait pid = try snd (Unix.waitpid [] pid) with Unix.Unix_error (EINTR, _, _) -> wait pid

(* subprocess.run(argv, check=True): standard streams inherited *)
let check_call (argv : string list) =
  let a = Array.of_list argv in
  let st = wait (spawn a Unix.stdin Unix.stdout Unix.stderr) in
  match returncode st with
  | 0 -> ()
  | rc ->
      let cmd = "[" ^ String.concat ", " (List.map py_repr argv) ^ "]" in
      raise (Called_process_error
               (if rc < 0 then
                  Printf.sprintf "Command '%s' died with <Signals.%s: %d>." cmd
                    (Option.value (List.assoc_opt (-rc) signal_names)
                       ~default:("SIG" ^ string_of_int (-rc)))
                    (-rc)
                else Printf.sprintf "Command '%s' returned non-zero exit status %d." cmd rc))

(* tempfile.TemporaryDirectory: $TMPDIR/tmpXXXXXXXX, removed afterwards *)
let temp_names = lazy (Random.State.make_self_init ())

let with_temp_dir f =
  let chars = "abcdefghijklmnopqrstuvwxyz0123456789_" in
  let rec make n =
    let random_char _ = chars.[Random.State.int (Lazy.force temp_names) (String.length chars)] in
    let name = "tmp" ^ String.init 8 random_char in
    let d = Filename.concat (Filename.get_temp_dir_name ()) name in
    match Unix.mkdir d 0o700 with
    | () -> d
    | exception Unix.Unix_error (EEXIST, _, _) when n > 0 -> make (n - 1) in
  let d = make 100 in
  let rec rm p =
    match (Unix.lstat p).st_kind with
    | S_DIR -> Array.iter (fun e -> rm (Filename.concat p e)) (Sys.readdir p); Unix.rmdir p
    | _ -> Sys.remove p
    | exception Unix.Unix_error _ -> () in
  Fun.protect ~finally:(fun () -> rm d) (fun () -> f d)

(* The program did not finish in time: what it wrote to stdout and stderr. *)
exception Timeout of string * string * float

let run_timeout = 60.0

(* subprocess.run(argv, input=stdin, capture_output=True, timeout=60): the
   child's stdout and returncode; its stderr is dropped, except on a timeout. *)
let run_captured ?(stdin = "") ?(timeout = run_timeout) (argv : string list) : string * int =
  let a = Array.of_list argv in
  with_temp_dir (fun d ->
      let fin = Filename.concat d "in" and fout = Filename.concat d "out"
      and ferr = Filename.concat d "err" in
      write_file fin stdin;
      let open_ f flags = Unix.openfile f (flags @ [ Unix.O_CLOEXEC ]) 0o600 in
      let i = open_ fin [ O_RDONLY ] and o = open_ fout [ O_WRONLY; O_CREAT; O_TRUNC ]
      and e = open_ ferr [ O_WRONLY; O_CREAT; O_TRUNC ] in
      let pid =
        Fun.protect ~finally:(fun () -> Unix.close i; Unix.close o; Unix.close e)
          (fun () -> spawn a i o e) in
      let t0 = Unix.gettimeofday () in
      let rec poll delay =
        match Unix.waitpid [ WNOHANG ] pid with
        | 0, _ ->
            if Unix.gettimeofday () -. t0 >= timeout then begin
              (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
              ignore (wait pid);
              raise (Timeout (read_file fout, read_file ferr, timeout))
            end;
            Unix.sleepf delay;
            poll (Float.min 0.05 (delay *. 2.))
        | _, st -> st
        | exception Unix.Unix_error (EINTR, _, _) -> poll delay in
      let st = poll 0.0005 in
      (read_file fout, returncode st))

let qemu () = Option.value (Sys.getenv_opt "SABLE_QEMU") ~default:"qemu-riscv64"

(* Run [exe] under qemu with [stdin]; its standard output and exit code
   (minus the signal that killed it). Raises [Timeout] after 60 s. *)
let run_exe ?(stdin = "") exe : string * int = run_captured ~stdin [ qemu (); exe ]

(* AArch64 and x86-64 with GNU as and ld. *)

(* The runtime of [target], crt0.s and rt.s together (Target.runtime_source). *)
let target_runtime : Machine.t -> string = function
  | Riscv64 -> Runtime_files.crt0 ^ Runtime_files.rt
  | Aarch64 -> Runtime_files.aarch64_crt0 ^ Runtime_files.aarch64_rt
  | X86_64 -> Runtime_files.x86_64_crt0 ^ Runtime_files.x86_64_rt

let host_machine =
  lazy
    (match Unix.open_process_in "uname -m" with
     | ic ->
         let m = String.trim (In_channel.input_all ic) in
         ignore (Unix.close_process_in ic);
         m
     | exception _ -> "")

(* Run directly on a [machine] host, under [qemu] elsewhere. *)
let host_runs machine qemu = if Lazy.force host_machine = Machine.name machine then [] else [ qemu ]

(* The assembler, the linker, and the command that runs an executable (empty: directly). *)
let target_tools : Machine.t -> string * string * string list = function
  | Aarch64 -> ("aarch64-linux-gnu-as", "aarch64-linux-gnu-ld", host_runs Aarch64 "qemu-aarch64")
  | X86_64 ->
    if Lazy.force host_machine = "x86_64" then ("as", "ld", [])
    else ("x86_64-linux-gnu-as", "x86_64-linux-gnu-ld", [ "qemu-x86_64" ])
  | Riscv64 -> invalid_arg "Toolchain.target_tools: riscv64"

(* GNU as on each file, ld on the objects; the first file holds the runtime.
   The temporaries are m<k>.s, or prog.s for Python's link() of one file
   (riscv64 with --toolchain gnu): the name is the FILE symbol. *)
let gnu_link ?(single = false) ~as_ ~ld ~ld_flags asms exe =
  with_temp_dir (fun tmp ->
      let objs = List.mapi (fun k asm ->
          let name = if single then "prog" else Printf.sprintf "m%d" k in
          let s = Filename.concat tmp (name ^ ".s") and o = Filename.concat tmp (name ^ ".o") in
          write_file s asm;
          check_call [ as_; "-o"; o; s ];
          o) asms in
      check_call ((ld :: ld_flags) @ [ "-o"; exe ] @ objs))

(* riscv64 with --toolchain gnu: $SABLE_CROSS as/ld, --no-relax (the runtime never sets gp) *)
let gnu_link_riscv asms exe =
  let prefix = Option.value (Sys.getenv_opt "SABLE_CROSS") ~default:"riscv64-linux-gnu-" in
  gnu_link ~single:(List.length asms = 1) ~as_:(prefix ^ "as") ~ld:(prefix ^ "ld")
    ~ld_flags:[ "--no-relax" ] asms exe

let link_target target asms exe =
  let as_, ld, _ = target_tools target in
  gnu_link ~as_ ~ld ~ld_flags:[] asms exe

(* Run [exe] of [target] with [stdin]: under qemu unless the host is that
   machine; the absolute path, as Python's exe.resolve(). *)
let run_target ?(stdin = "") target exe : string * int =
  let _, _, run = target_tools target in
  run_captured ~stdin (run @ [ realpath exe ])
