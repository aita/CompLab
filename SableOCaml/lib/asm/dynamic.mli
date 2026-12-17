(** Dynamic linking: executables that ld-sable.so loads, and the shared
    libraries they need (Sable doc/B-units-dynlink.md §2), byte for byte as
    Sable/sable/asm/dynamic.py writes them. *)

(** PT_INTERP's default *)
val default_interp : string

(** Sets of symbol names. *)
module Sset : Set.S with type elt = string

(** What linking against a shared library needs from it: its name and what it defines. *)
type shared_lib = { soname : string; defines : Sset.t }

(** How to link dynamically: an executable or a shared library, and its
    dynamic section's entries. *)
type dynamic = {
  shared : bool;                  (** a shared library (ET_DYN), else an executable *)
  needed : shared_lib list;       (** DT_NEEDED, in this order *)
  interp : string;                (** PT_INTERP (executables) *)
  runpath : string list;          (** DT_RUNPATH, joined with ':' *)
  dsoname : string option;        (** DT_SONAME (shared libraries) *)
}

(** An executable that needs these libraries (runpath: [$ORIGIN]). *)
val executable : ?interp:string -> ?runpath:string list -> shared_lib list -> dynamic

(** A shared library with this SONAME (runpath: [$ORIGIN]). *)
val shared_library : ?runpath:string list -> ?needed:shared_lib list -> string -> dynamic

(** The SysV ELF hash. *)
val elf_hash : string -> int

(** The SONAME (or else the file's name) and the defined dynamic symbols of
    the shared library [data] read from [filename]; [Linker.Link_error] when
    it is not one. *)
val read_shared : string -> string -> shared_lib

(** Links the objects: statically without [dyn]. [entry] defaults to _start. *)
val link : ?entry:string -> ?dyn:dynamic -> Assembler.obj list -> string
