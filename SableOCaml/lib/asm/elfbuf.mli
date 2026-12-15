(** Little-endian byte buffers for writing ELF64 files. *)

type t = Buffer.t

val create : unit -> t

(** {1 Appending} *)

val u32 : t -> int -> unit
val u64 : t -> int -> unit
val bytes : t -> string -> unit
val zeros : t -> int -> unit

(** [align b a] pads [b] with zeros to a multiple of [a]. *)
val align : t -> int -> unit

val length : t -> int

(** {1 In place} *)

val put_u32 : Bytes.t -> int -> int -> unit
val get_u32 : Bytes.t -> int -> int
val put_u64 : Bytes.t -> int -> int -> unit
val blit_string : Bytes.t -> int -> string -> unit

(** {1 ELF records} *)

(** EM_RISCV, the machine of the dynamic linker's files *)
val em_riscv : int

(** A symbol (Elf64_Sym, 24 bytes). *)
val sym : t -> name:int -> info:int -> other:int -> shndx:int -> value:int -> size:int -> unit

(** A section header (64 bytes). *)
val shdr :
  t -> name:int -> typ:int -> flags:int -> addr:int -> offset:int -> size:int ->
  ?link:int -> ?info:int -> ?align:int -> ?entsize:int -> unit -> unit

(** A program header (56 bytes); its physical address is [vaddr]. *)
val phdr :
  t -> typ:int -> flags:int -> offset:int -> vaddr:int -> filesz:int -> memsz:int -> align:int -> unit

(** The ELF header (64 bytes) of a file for [em] (default EM_RISCV). *)
val ehdr :
  ?em:int -> t -> typ:int -> entry:int -> phoff:int -> shoff:int -> phnum:int -> shnum:int -> shstrndx:int -> unit

(** {1 String tables} *)

(** A string table that hands out offsets; it starts with the empty string. *)
type strtab

val strtab : unit -> strtab

(** Appends the string, even if it is there already (as the Python writer does). *)
val add_str : strtab -> string -> int

(** Appends the string once: the offset of its first copy. *)
val intern : strtab -> string -> int

val contents : strtab -> string
