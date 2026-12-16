(** Decoding: a 32-bit word back to the instruction it encodes.

    Used by the property tests (encode -> decode round trip, the little RV64
    model that checks [Isa.li_sequence]) and to print words for debugging.
    The names are those of [Isa]'s tables. *)

(** An instruction: its mnemonic and fields. *)
type instr =
  | R of string * int * int * int        (** op rd, rs1, rs2 *)
  | I of string * int * int * int        (** op rd, rs1, imm  (addi ... addiw) *)
  | Shift of string * int * int * int    (** op rd, rs1, shamt *)
  | Load of string * int * int * int     (** op rd, off(rs1) *)
  | Store of string * int * int * int    (** op rs2, off(rs1) *)
  | Branch of string * int * int * int   (** op rs1, rs2, off *)
  | Lui of int * int
  | Auipc of int * int
  | Jal of int * int
  | Jalr of int * int * int              (** rd, rs1, off *)
  | Ecall
  | Ebreak

(** The 32-bit word of an instruction. *)
val encode : instr -> int

(** The instruction a word encodes, if it is one of [instr]'s. *)
val decode : int -> instr option

(** GNU-style text, without pseudo-instructions; branch and jump offsets are
    numbers. *)
val to_string : instr -> string

(** Runs the words (only those that need no memory) from all-zero registers:
    the value of register [rd]. *)
val run_words : int list -> int -> int64
