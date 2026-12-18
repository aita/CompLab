(* RV64IM instruction encodings: the six formats and the base instructions.

   Python counterpart: Sable/sable/asm/isa.py.
   Book: Sable/doc/13-asm.md.
   Algorithm: the RISC-V ISA manual, vol. I (RV64IM, D).

   Every RISC-V instruction is 32 bits in one of six formats, which differ
   only in where the immediate's bits go:

     R  funct7 | rs2 | rs1 | funct3 | rd | opcode
     I  imm[11:0]    | rs1 | funct3 | rd | opcode
     S  imm[11:5] | rs2 | rs1 | funct3 | imm[4:0] | opcode
     B  imm[12|10:5] | rs2 | rs1 | funct3 | imm[4:1|11] | opcode
     U  imm[31:12]                    | rd | opcode
     J  imm[20|10:1|11|19:12]         | rd | opcode

   Words are OCaml [int]s holding an unsigned 32-bit value. *)

exception Encode_error of string

let regs =
  [| "zero"; "ra"; "sp"; "gp"; "tp"; "t0"; "t1"; "t2"; "s0"; "s1";
     "a0"; "a1"; "a2"; "a3"; "a4"; "a5"; "a6"; "a7";
     "s2"; "s3"; "s4"; "s5"; "s6"; "s7"; "s8"; "s9"; "s10"; "s11";
     "t3"; "t4"; "t5"; "t6" |]

let reg_table =
  let h = Hashtbl.create 80 in
  Array.iteri (fun i n -> Hashtbl.replace h n i) regs;
  for i = 0 to 31 do Hashtbl.replace h (Printf.sprintf "x%d" i) i done;
  Hashtbl.replace h "fp" 8;
  h

let reg_of_name = Hashtbl.find_opt reg_table

(* the D extension's registers, by their ABI names or f0..f31 *)
let fregs =
  [| "ft0"; "ft1"; "ft2"; "ft3"; "ft4"; "ft5"; "ft6"; "ft7"; "fs0"; "fs1";
     "fa0"; "fa1"; "fa2"; "fa3"; "fa4"; "fa5"; "fa6"; "fa7";
     "fs2"; "fs3"; "fs4"; "fs5"; "fs6"; "fs7"; "fs8"; "fs9"; "fs10"; "fs11";
     "ft8"; "ft9"; "ft10"; "ft11" |]

let freg_table =
  let h = Hashtbl.create 80 in
  Array.iteri (fun i n -> Hashtbl.replace h n i) fregs;
  for i = 0 to 31 do Hashtbl.replace h (Printf.sprintf "f%d" i) i done;
  h

let freg_of_name = Hashtbl.find_opt freg_table

(* The D extension (OP-FP, 0x53): funct7 and funct3 of the instructions on two
   doubles. A funct3 of 7 is a rounding mode (fadd.d rd, rs1, rs2, rtz): with
   none written it stays 7 (dynamic), as GNU as has it. *)
let op_fp = 0x53
let fp_ops = [ "fadd.d", (0x01, 7); "fsub.d", (0x05, 7); "fmul.d", (0x09, 7); "fdiv.d", (0x0D, 7);
               "fsgnj.d", (0x11, 0); "fsgnjn.d", (0x11, 1); "fsgnjx.d", (0x11, 2) ]
let fp_cmps = [ "feq.d", 2; "flt.d", 1; "fle.d", 0 ]  (* funct7 0x51: x[rd] = f[rs1] op f[rs2] *)
let fp_sign = [ "fmv.d", 0; "fneg.d", 1; "fabs.d", 2 ]  (* fsgnj*.d rd, rs, rs *)
let rounding = [ "rne", 0; "rtz", 1; "rdn", 2; "rup", 3; "rmm", 4; "dyn", 7 ]
let fp_others = [ "fld"; "fsd"; "fsqrt.d"; "fcvt.d.l"; "fcvt.l.d"; "fmv.x.d"; "fmv.d.x" ]
(* those of fp_others that round, and take a rounding mode after their two operands *)
let fp_rounding = [ "fsqrt.d"; "fcvt.d.l"; "fcvt.l.d" ]

(* the major opcodes *)
let op_load = 0x03 and op_imm = 0x13 and op_auipc = 0x17 and op_imm32 = 0x1B and op_store = 0x23
and op_reg = 0x33 and op_lui = 0x37 and op_branch = 0x63 and op_jalr = 0x67
and op_jal = 0x6F

let ecall = 0x00000073
let ebreak = 0x00100073

let big_shown = ref None

let check ~bits ~signed what v =
  let lo, hi =
    if signed then (-(1 lsl (bits - 1)), (1 lsl (bits - 1)) - 1)
    else (0, (1 lsl bits) - 1)
  in
  if v < lo || v > hi then
    let shown = match !big_shown with Some (c, t) when c = v -> t | _ -> string_of_int v in
    raise (Encode_error (Printf.sprintf "%s %s does not fit in %d bits" what shown bits))

let r_type ~op ~f3 ~f7 ~rd ~rs1 ~rs2 =
  (f7 lsl 25) lor (rs2 lsl 20) lor (rs1 lsl 15) lor (f3 lsl 12) lor (rd lsl 7) lor op

let i_type ~op ~f3 ~rd ~rs1 imm =
  check ~bits:12 ~signed:true "immediate" imm;
  ((imm land 0xFFF) lsl 20) lor (rs1 lsl 15) lor (f3 lsl 12) lor (rd lsl 7) lor op

let s_type ~op ~f3 ~rs1 ~rs2 imm =
  check ~bits:12 ~signed:true "offset" imm;
  let imm = imm land 0xFFF in
  ((imm lsr 5) lsl 25) lor (rs2 lsl 20) lor (rs1 lsl 15) lor (f3 lsl 12)
  lor ((imm land 0x1F) lsl 7) lor op

let b_type ~op ~f3 ~rs1 ~rs2 off =
  check ~bits:13 ~signed:true "branch offset" off;
  if off land 1 <> 0 then raise (Encode_error "branch offset is odd");
  let o = off land 0x1FFF in
  (((o lsr 12) land 1) lsl 31) lor (((o lsr 5) land 0x3F) lsl 25) lor (rs2 lsl 20)
  lor (rs1 lsl 15) lor (f3 lsl 12) lor (((o lsr 1) land 0xF) lsl 8)
  lor (((o lsr 11) land 1) lsl 7) lor op

let u_type ~op ~rd imm20 =
  check ~bits:20 ~signed:false "upper immediate" imm20;
  (imm20 lsl 12) lor (rd lsl 7) lor op

let j_type ~op ~rd off =
  check ~bits:21 ~signed:true "jump offset" off;
  if off land 1 <> 0 then raise (Encode_error "jump offset is odd");
  let o = off land 0x1FFFFF in
  (((o lsr 20) land 1) lsl 31) lor (((o lsr 1) land 0x3FF) lsl 21)
  lor (((o lsr 11) land 1) lsl 20) lor (((o lsr 12) land 0xFF) lsl 12) lor (rd lsl 7) lor op

let addi ~rd ~rs1 imm = i_type ~op:op_imm ~f3:0 ~rd ~rs1 imm
let nop = addi ~rd:0 ~rs1:0 0

let r_ops = [
  "add", (0x33, 0, 0x00); "sub", (0x33, 0, 0x20); "sll", (0x33, 1, 0x00); "slt", (0x33, 2, 0x00);
  "sltu", (0x33, 3, 0x00); "xor", (0x33, 4, 0x00); "srl", (0x33, 5, 0x00); "sra", (0x33, 5, 0x20);
  "or", (0x33, 6, 0x00); "and", (0x33, 7, 0x00);
  "mul", (0x33, 0, 0x01); "mulh", (0x33, 1, 0x01); "mulhsu", (0x33, 2, 0x01);
  "mulhu", (0x33, 3, 0x01);
  "div", (0x33, 4, 0x01); "divu", (0x33, 5, 0x01); "rem", (0x33, 6, 0x01); "remu", (0x33, 7, 0x01);
  "addw", (0x3B, 0, 0x00); "subw", (0x3B, 0, 0x20); "sllw", (0x3B, 1, 0x00);
  "srlw", (0x3B, 5, 0x00); "sraw", (0x3B, 5, 0x20); "mulw", (0x3B, 0, 0x01);
  "divw", (0x3B, 4, 0x01); "divuw", (0x3B, 5, 0x01);
  "remw", (0x3B, 6, 0x01); "remuw", (0x3B, 7, 0x01);
]

let i_ops = [ "addi", (0x13, 0); "slti", (0x13, 2); "sltiu", (0x13, 3); "xori", (0x13, 4);
              "ori", (0x13, 6); "andi", (0x13, 7); "addiw", (0x1B, 0) ]

let shifts =
  [ "slli", (0x13, 1, 0x00, 6); "srli", (0x13, 5, 0x00, 6); "srai", (0x13, 5, 0x10, 6);
    "slliw", (0x1B, 1, 0x00, 5); "srliw", (0x1B, 5, 0x00, 5); "sraiw", (0x1B, 5, 0x20, 5) ]

let loads = [ "lb", 0; "lh", 1; "lw", 2; "ld", 3; "lbu", 4; "lhu", 5; "lwu", 6 ]
let stores = [ "sb", 0; "sh", 1; "sw", 2; "sd", 3 ]
let branches = [ "beq", 0; "bne", 1; "blt", 4; "bge", 5; "bltu", 6; "bgeu", 7 ]

let shift name ~rd ~rs1 sh =
  let op, f3, hi, width = List.assoc name shifts in
  check ~bits:width ~signed:false "shift amount" sh;
  (if width = 6 then hi lsl 26 else hi lsl 25)
  lor (sh lsl 20) lor (rs1 lsl 15) lor (f3 lsl 12) lor (rd lsl 7) lor op

let sext v bits =
  let v = v land ((1 lsl bits) - 1) in
  if (v lsr (bits - 1)) land 1 = 1 then v - (1 lsl bits) else v

(* [li rd, v] for any 64-bit v: the usual recursive expansion.

   12 bits: addi. 32 bits: lui then addiw (addiw because the sum must wrap
   at 32 bits, as when v is just below 2^31). Otherwise: load the upper part
   shifted right, shift it back, add the low 12 bits. Inside such a sequence
   the first instruction is addiw, not addi: the value is the same, and it is
   what GNU as emits, so the bytes match. *)
let rec li_sequence ?(top = true) rd (v : int64) =
  let open Int64 in
  if compare v (-2048L) >= 0 && compare v 2048L < 0 then
    [ i_type ~op:(if top then op_imm else op_imm32) ~f3:0 ~rd ~rs1:0 (to_int v) ]
  else if compare v (neg 0x8000_0000L) >= 0 && compare v 0x8000_0000L < 0 then begin
    let vi = to_int v in
    let hi = ((vi + 0x800) asr 12) land 0xFFFFF in
    let lo = sext vi 12 in
    u_type ~op:op_lui ~rd hi
    :: (if lo <> 0 then [ i_type ~op:op_imm32 ~f3:0 ~rd ~rs1:rd lo ] else [])
  end else begin
    let lo = sext (to_int (logand v 0xFFFL)) 12 in
    (* (v - lo) wrapped to 64 bits, then >> 12: GNU as's value near 2^63;
       then the trailing zeros go into the shift *)
    let rec strip_zeros hi s =
      if logand hi 1L = 0L then strip_zeros (shift_right hi 1) (s + 1) else (hi, s)
    in
    let hi, s = strip_zeros (shift_right (sub v (of_int lo)) 12) 0 in
    li_sequence ~top:false rd hi
    @ [ shift "slli" ~rd ~rs1:rd (12 + s) ]
    @ (if lo <> 0 then [ addi ~rd ~rs1:rd lo ] else [])
  end

let li_sequence rd v = li_sequence rd v

let hi_lo off =
  check ~bits:32 ~signed:true "PC-relative offset" off;
  let hi = ((off + 0x800) asr 12) land 0xFFFFF in
  (hi, sext off 12)
