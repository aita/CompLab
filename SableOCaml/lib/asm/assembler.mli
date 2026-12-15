(** The assembler: RISC-V assembly text to a relocatable object.

    Nothing that refers to a symbol is resolved here: each such reference
    becomes a relocation that the linker fills in. *)

(** A line number and Python's message for it. *)
exception Asm_error of int * string

(** {1 Sections}
    The four sections are numbered; an object's arrays are indexed by them. *)

val text : int
val rodata : int
val data : int
val bss : int

(** [".text"; ".rodata"; ".data"; ".bss"] *)
val section_names : string array

(** {1 Objects} *)

type kind =
  | Branch    (** B-type, 13-bit offset *)
  | Jal       (** J-type, 21-bit offset (jal, j) *)
  | Call      (** auipc + jalr (call, tail) *)
  | Pcrel     (** auipc + addi (la, lla) *)
  | Abs64     (** a 64-bit address (.dword, .quad) *)

type reloc = {
  rsec : int;
  roff : int;
  kind : kind;
  sym : string;
  addend : int;
  rd : int;          (** for Call and Pcrel: the register of the pair *)
}

type symbol = { sname : string; ssec : int; soff : int }

type obj = {
  sections : Bytes.t array;          (** by section; .bss's holds no bytes from .zero *)
  bss_size : int;
  align : int array;                 (** by section *)
  symbols : symbol array;            (** in definition order *)
  symtab : (string, symbol) Hashtbl.t;
  globals : string list;             (** in .globl order, without duplicates *)
  relocs : reloc array;              (** in the order they were made *)
}

val assemble : string -> obj

(** The size of a section (.bss: its size, not its bytes). *)
val size : obj -> int -> int

val is_global : obj -> string -> bool
val find_symbol : obj -> string -> symbol option
