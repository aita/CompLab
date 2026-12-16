(** From assembly text to files that run: the runtime objects, static and
    dynamic linking of a program with its units, GNU as/ld for the other
    targets, and running under qemu -- with Python's subprocess and pathlib
    errors (Sable/sable/compiler.py). *)

(** {1 Python's errors} *)

(** An OSError: the errno and str(e), "[Errno n] strerror: 'name'". *)
exception Os_error of Unix.error * string

(** subprocess.CalledProcessError: str(e). *)
exception Called_process_error of string

(** subprocess.TimeoutExpired: what the program wrote to stdout and stderr, the timeout. *)
exception Timeout of string * string * float

(** The class Python raises for an errno (FileNotFoundError, ...). *)
val os_error_class : Unix.error -> string

(** Python's repr of a str. *)
val py_repr : string -> string

(** Python's UnicodeDecodeError text for bytes that are not UTF-8. *)
val utf8_error : string -> string option

(** {1 Files} (failures are [Os_error]) *)

(** Sets a file's permission bits. *)
val chmod : string -> int -> unit

(** Path.write_bytes; [~exec] then makes it executable (0o755). *)
val write_file : ?exec:bool -> string -> string -> unit

(** Path.read_bytes *)
val read_bytes : string -> string

(** The whole file (the OCaml exception on failure). *)
val read_file : string -> string

(** {1 Our assembler and linkers} *)

(** Assembly text of [target] (default riscv64) to an object. *)
val assemble : ?target:Sable_ir.Machine.t -> string -> Assembler.obj

(** The program, crt0.s and rt.s of [target]: a static executable. *)
val link_own : ?target:Sable_ir.Machine.t -> string -> string

(** Each module (the program, then its units) on its own, then crt0.s and rt.s
    of [target]. *)
val link_units : ?target:Sable_ir.Machine.t -> string list -> string

(** "libsablert.so" or "ld-sable.so", linked once per process. *)
val shared_runtime : string -> string

(** Dynamically (appendix B §2). [units] are (name, assembly, the units it
    uses), each after the units it uses; the program uses [uses]. Writes into
    exe's directory: exe, libsablert.so, lib<unit>.so for each unit, and
    ld-sable.so unless [interp] names another loader. Without [interp],
    PT_INTERP is the absolute path of that ld-sable.so. Returns the files
    written, in order. *)
val link_dynamic :
  ?interp:string -> ?rpath:string list -> program:string -> exe:string -> uses:string list ->
  units:(string * string * string list) list -> unit -> string list

(** $SABLE_QEMU, else qemu-riscv64 *)
val qemu : unit -> string

(** Runs [exe] under qemu with [stdin]: its standard output and exit code
    (minus the signal that killed it). Raises [Timeout] after 60 s. *)
val run_exe : ?stdin:string -> string -> string * int

(** {1 GNU as and ld (--toolchain gnu)} *)

(** riscv64 with --toolchain gnu: $SABLE_CROSS as/ld on the files, into exe. *)
val gnu_link_riscv : string list -> string -> unit

(** The runtime of a target: crt0.s and rt.s together. *)
val target_runtime : Sable_ir.Machine.t -> string

(** GNU as on each file, ld on the objects, for aarch64 or x86_64. *)
val link_target : Sable_ir.Machine.t -> string list -> string -> unit

(** Runs an executable of the target with [stdin], under qemu unless the host
    is that machine. *)
val run_target : ?stdin:string -> Sable_ir.Machine.t -> string -> string * int
