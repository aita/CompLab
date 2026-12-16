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
  | Pc8       (** x86-64: an 8-bit PC-relative field (short jump) *)
  | Pc32      (** x86-64: a 32-bit PC-relative field (jump, call, rip-relative) *)
  | Jump26    (** AArch64 b, bl: 26-bit word offset *)
  | Condbr19  (** AArch64 b.cond, cbz, cbnz: 19-bit word offset *)
  | Adr_page  (** AArch64 adrp: the 4 KiB page, 21 bits *)
  | Add_lo12  (** AArch64 add :lo12:: the low 12 bits of the address *)
  | Ldst64_lo12  (** AArch64 ldr, str of 8 bytes at [base, :lo12:sym]: the low 12 bits, scaled by 8 *)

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
  machine : string;                  (** riscv64, aarch64 or x86_64 *)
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

(** {1 For Twopass (the AArch64 and x86-64 assembler)}
    The parts of the RISC-V assembler's reading of lines that it shares. *)

exception Bad_line of string

val strip : string -> string
val split_lines : string -> string list
val match_label : string -> (string * int) option
val is_num : string -> bool
val number : string -> int
val number64 : string -> Int64.t * bool
val parse_string : string -> string
val section_index : string -> int option
val max_p2align : int
val max_bss : int
val max_zero : int
