(** RV64IM instruction encodings: the six formats and the base instructions.
    Words are [int]s holding an unsigned 32-bit value. An immediate that does
    not fit raises [Encode_error] with GNU-like text. *)

(** An immediate out of range: GNU-like text. *)
exception Encode_error of string

(** The ABI names, by number. *)
val regs : string array

(** An ABI name, [x0]..[x31] or [fp]. *)
val reg_of_name : string -> int option

(** The D extension's registers: ABI names or [f0]..[f31]. *)
val freg_of_name : string -> int option

(** {1 Opcodes} *)

(** LOAD, 0x03. *)
val op_load : int

(** OP-IMM, 0x13. *)
val op_imm : int

(** AUIPC, 0x17. *)
val op_auipc : int

(** STORE, 0x23. *)
val op_store : int

(** OP, 0x33. *)
val op_reg : int

(** LUI, 0x37. *)
val op_lui : int

(** BRANCH, 0x63. *)
val op_branch : int

(** JALR, 0x67. *)
val op_jalr : int

(** JAL, 0x6F. *)
val op_jal : int

(** The word of ecall. *)
val ecall : int

(** The word of ebreak. *)
val ebreak : int

(** The word of nop (addi x0, x0, 0). *)
val nop : int

(** A number too large for an OCaml int, clamped by the assembler, and how
    Python prints it: [Encode_error] messages show that text for that value. *)
val big_shown : (int * string) option ref

(** {1 The six formats} *)

(** R-type: three registers. *)
val r_type : op:int -> f3:int -> f7:int -> rd:int -> rs1:int -> rs2:int -> int

(** I-type: a signed 12-bit immediate. *)
val i_type : op:int -> f3:int -> rd:int -> rs1:int -> int -> int

(** S-type: a store's signed 12-bit offset. *)
val s_type : op:int -> f3:int -> rs1:int -> rs2:int -> int -> int

(** B-type: a branch's even 13-bit offset. *)
val b_type : op:int -> f3:int -> rs1:int -> rs2:int -> int -> int

(** U-type: the upper 20 bits. *)
val u_type : op:int -> rd:int -> int -> int

(** J-type: jal's even 21-bit offset. *)
val j_type : op:int -> rd:int -> int -> int

(** [addi rd, rs1, imm]. *)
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

(** funct3 of each load *)
val loads : (string * int) list

(** funct3 of each store *)
val stores : (string * int) list

(** funct3 of each branch *)
val branches : (string * int) list

(** OP-FP, the opcode of the D extension's arithmetic. *)
val op_fp : int

(** funct7, funct3 of the instructions on two doubles *)
val fp_ops : (string * (int * int)) list

(** funct3 of the compares (funct7 0x51) *)
val fp_cmps : (string * int) list

(** funct3 of fmv.d, fneg.d, fabs.d (fsgnj*.d rd, rs, rs) *)
val fp_sign : (string * int) list

(** The rounding modes *)
val rounding : (string * int) list

(** The D extension's other instructions *)
val fp_others : string list

(** Those of [fp_others] that round: a rounding mode may follow their two operands. *)
val fp_rounding : string list

(** {1 Numbers} *)

(** Sign-extends the low [bits] bits (bits <= 62). *)
val sext : int -> int -> int

(** The words of [li rd, v] for any 64-bit [v] (GNU as's expansion). *)
val li_sequence : int -> int64 -> int list

(** Splits a 32-bit PC-relative offset for auipc and a signed 12-bit part. *)
val hi_lo : int -> int * int
