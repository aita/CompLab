(** Reading ELF64 files: enough for the tests and for linking against a
    shared library (its dynamic symbols). *)

type phdr = { p_type : int; p_flags : int; p_offset : int; p_vaddr : int; p_filesz : int;
              p_memsz : int; p_align : int }

type shdr = { sh_name : string; sh_type : int; sh_flags : int; sh_addr : int; sh_offset : int;
              sh_size : int; sh_link : int; sh_info : int; sh_align : int; sh_entsize : int }

type sym = { st_name : string; st_info : int; st_shndx : int; st_value : int; st_size : int }

type rela = { r_offset : int; r_type : int; r_sym : int; r_addend : int }

type t = {
  file : string;            (** the whole file *)
  e_type : int;
  e_machine : int;
  e_entry : int;
  phdrs : phdr list;
  shdrs : shdr list;
}

exception Bad_elf of string

(** The headers of an ELF64 little-endian file, or why they cannot be read
    (not ELF, or a table or a section name outside the file). *)
val of_string : string -> (t, string) result

(** [of_string] for files known to be good (the tests): raises [Bad_elf]. *)
val parse : string -> t

(** {1 Raw fields} *)

val u32 : string -> int -> int
val u64 : string -> int -> int

(** The NUL-terminated string at an offset (to the end of the file without a NUL). *)
val cstring : string -> int -> string

(** {1 Sections and segments} *)

val section : t -> string -> shdr option
val section_data : t -> shdr -> string
val symtab : t -> sym list
val dynsym : t -> sym list

(** The entries of the named SHT_RELA section ([] without it). *)
val relas : t -> string -> rela list

(** The file offset of a virtual address, through the PT_LOAD segments. *)
val offset_of_addr : t -> int -> int option

(** The 32-bit word at a virtual address; raises [Bad_elf] outside the file. *)
val read_word : t -> int -> int
