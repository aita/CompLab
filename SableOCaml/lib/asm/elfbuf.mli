(** Little-endian byte buffers for writing ELF64 files. *)

(** A growing buffer of bytes. *)
type t = Buffer.t

(** An empty buffer. *)
val create : unit -> t

(** {1 Appending} *)

(** Appends 4 bytes, little-endian. *)
val u32 : t -> int -> unit

(** Appends 8 bytes, little-endian. *)
val u64 : t -> int -> unit

(** Appends the string's bytes. *)
val bytes : t -> string -> unit

(** Appends [n] zero bytes. *)
val zeros : t -> int -> unit

(** [align b a] pads [b] with zeros to a multiple of [a]. *)
val align : t -> int -> unit

(** The number of bytes so far. *)
val length : t -> int

(** {1 In place} *)

(** [put_u32 b at v] writes [v] as 4 little-endian bytes at [at]. *)
val put_u32 : Bytes.t -> int -> int -> unit

(** The 4 little-endian bytes at [at]. *)
val get_u32 : Bytes.t -> int -> int

(** [put_u64 b at v] writes [v] as 8 little-endian bytes at [at]. *)
val put_u64 : Bytes.t -> int -> int -> unit

(** [blit_string b at s] copies [s] into [b] at [at]. *)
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
  t -> typ:int -> flags:int -> offset:int -> vaddr:int -> filesz:int -> memsz:int -> align:int ->
  unit

(** The ELF header (64 bytes) of a file for [em] (default EM_RISCV). *)
val ehdr :
  ?em:int -> t -> typ:int -> entry:int -> phoff:int -> shoff:int -> phnum:int -> shnum:int ->
  shstrndx:int -> unit

(** {1 String tables} *)

(** A string table that hands out offsets; it starts with the empty string. *)
type strtab

(** A new string table, holding only the empty string. *)
val strtab : unit -> strtab

(** Appends the string, even if it is there already (as the Python writer does). *)
val add_str : strtab -> string -> int

(** Appends the string once: the offset of its first copy. *)
val intern : strtab -> string -> int

(** The table's bytes. *)
val contents : strtab -> string
