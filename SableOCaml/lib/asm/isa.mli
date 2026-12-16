(** RV64IM instruction encodings: the six formats and the base instructions.
    Words are [int]s holding an unsigned 32-bit value. An immediate that does
    not fit raises [Encode_error] with GNU-like text. *)

exception Encode_error of string

(** The ABI names, by number. *)
val regs : string array

(** An ABI name, [x0]..[x31] or [fp]. *)
val reg_of_name : string -> int option

(** The D extension's registers: ABI names or [f0]..[f31]. *)
val freg_of_name : string -> int option

(** {1 Opcodes} *)

val op_load : int
val op_imm : int
val op_auipc : int
val op_store : int
val op_reg : int
val op_lui : int
val op_branch : int
val op_jalr : int
val op_jal : int

val ecall : int
val ebreak : int
val nop : int

(** A number too large for an OCaml int, clamped by the assembler, and how
    Python prints it: [Encode_error] messages show that text for that value. *)
val big_shown : (int * string) option ref

(** {1 The six formats} *)

val r_type : op:int -> f3:int -> f7:int -> rd:int -> rs1:int -> rs2:int -> int
val i_type : op:int -> f3:int -> rd:int -> rs1:int -> int -> int
val s_type : op:int -> f3:int -> rs1:int -> rs2:int -> int -> int
val b_type : op:int -> f3:int -> rs1:int -> rs2:int -> int -> int
val u_type : op:int -> rd:int -> int -> int
val j_type : op:int -> rd:int -> int -> int

val addi : rd:int -> rs1:int -> int -> int

(** [shift name ~rd ~rs1 shamt] for a name of [shifts]. *)
val shift : string -> rd:int -> rs1:int -> int -> int

(** {1 The instruction tables, by name} *)

(** opcode, funct3, funct7 of the R-type instructions (OP and OP-32) *)
val r_ops : (string * (int * int * int)) list

(** opcode, funct3 of the I-type arithmetic instructions *)
val i_ops : (string * (int * int)) list

(** opcode, funct3, the high bits of the immediate, the shift-amount width *)
val shifts : (string * (int * int * int * int)) list

(** funct3 of each *)
val loads : (string * int) list
val stores : (string * int) list
val branches : (string * int) list

(** The D extension (OP-FP): funct7, funct3 of the instructions on two doubles *)
val op_fp : int
val fp_ops : (string * (int * int)) list

(** funct3 of the compares (funct7 0x51) and of fmv.d, fneg.d, fabs.d (fsgnj*.d rd, rs, rs) *)
val fp_cmps : (string * int) list
val fp_sign : (string * int) list

(** The rounding modes *)
val rounding : (string * int) list

(** The D extension's other instructions *)
val fp_others : string list

(** {1 Numbers} *)

(** Sign-extends the low [bits] bits (bits <= 62). *)
val sext : int -> int -> int

(** The words of [li rd, v] for any 64-bit [v] (GNU as's expansion). *)
val li_sequence : int -> int64 -> int list

(** Splits a 32-bit PC-relative offset for auipc and a signed 12-bit part. *)
val hi_lo : int -> int * int
