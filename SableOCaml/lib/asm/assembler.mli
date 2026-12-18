(** The assembler: RISC-V assembly text to a relocatable object.

    Nothing that refers to a symbol is resolved here: each such reference
    becomes a relocation that the linker fills in. *)

(** A line number and Python's message for it. *)
exception Asm_error of int * string

(** {1 Sections}
    The four sections are numbered; an object's arrays are indexed by them. *)

(** .text, section 0. *)
val text : int

(** .rodata, section 1. *)
val rodata : int

(** .data, section 2. *)
val data : int

(** .bss, section 3. *)
val bss : int

(** [".text"; ".rodata"; ".data"; ".bss"] *)
val section_names : string array

(** {1 Objects} *)

(** What a relocation fills in. *)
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
  | Ldst64_lo12
      (** AArch64 ldr, str of 8 bytes at [base, :lo12:sym]: the low 12 bits, scaled by 8 *)

(** A reference to [sym] + [addend] at offset [roff] of section [rsec]. *)
type reloc = {
  rsec : int;
  roff : int;
  kind : kind;
  sym : string;
  addend : int;
  rd : int;          (** for Call and Pcrel: the register of the pair *)
}

(** A label: its name, section and offset in that section. *)
type symbol = { sname : string; ssec : int; soff : int }

(** A relocatable object. *)
type obj = {
  machine : Sable_ir.Machine.t;
  sections : Bytes.t array;          (** by section; .bss's holds no bytes from .zero *)
  bss_size : int;
  align : int array;                 (** by section *)
  symbols : symbol array;            (** in definition order *)
  symtab : (string, symbol) Hashtbl.t;
  globals : string list;             (** in .globl order, without duplicates *)
  relocs : reloc array;              (** in the order they were made *)
}

(** RISC-V assembly text to an object; [Asm_error] on a bad line. *)
val assemble : string -> obj

(** The size of a section (.bss: its size, not its bytes). *)
val size : obj -> int -> int

(** Whether .globl exports the name. *)
val is_global : obj -> string -> bool

(** The label of that name, if the object defines it. *)
val find_symbol : obj -> string -> symbol option

(** {1 For Twopass (the AArch64 and x86-64 assembler)}
    The parts of the RISC-V assembler's reading of lines that it shares. *)

(** A line that cannot be read: Python's message. *)
exception Bad_line of string

(** Python's str.strip: without leading and trailing whitespace. *)
val strip : string -> string

(** Python's str.splitlines. *)
val split_lines : string -> string list

(** A label (identifier or digits, then a colon) at the start of the line,
    and the index where the rest of the line begins. *)
val match_label : string -> (string * int) option

(** Whether the text is a decimal or 0x number, with an optional sign. *)
val is_num : string -> bool

(** A number as Python's int(s, 0) reads it; one that does not fit an OCaml
    int is clamped. [Bad_line] if it is not a number. *)
val number : string -> int

(** A number wrapped to 64 bits, and whether it fits an OCaml int. *)
val number64 : string -> Int64.t * bool

(** A double-quoted string literal, its escapes decoded. *)
val parse_string : string -> string

(** The number of a section by its name (".text", ...). *)
val section_index : string -> int option

(** The largest .p2align: 2^16. *)
val max_p2align : int

(** The largest .zero in .bss: 1 TiB (only a size). *)
val max_bss : int

(** The largest .zero elsewhere: 256 MiB (bytes). *)
val max_zero : int
