(* Decoding: a 32-bit word back to the instruction it encodes.

   Python counterpart: (none: OCaml tests only; sable/asm/isa.py has the encodings).
   Book: Sable/doc/13-asm.md, Sable/doc/16-props.md.

   Used by the property tests (encode -> decode round trip, the little RV64
   model that checks li_sequence) and to print words for debugging. *)

type instr =
  | R of string * int * int * int        (* op rd, rs1, rs2 *)
  | I of string * int * int * int        (* op rd, rs1, imm  (addi ... addiw) *)
  | Shift of string * int * int * int    (* op rd, rs1, shamt *)
  | Load of string * int * int * int     (* op rd, off(rs1) *)
  | Store of string * int * int * int    (* op rs2, off(rs1) *)
  | Branch of string * int * int * int   (* op rs1, rs2, off *)
  | Lui of int * int
  | Auipc of int * int
  | Jal of int * int
  | Jalr of int * int * int              (* rd, rs1, off *)
  | Ecall
  | Ebreak

let encode = function
  | R (name, rd, rs1, rs2) ->
      let op, f3, f7 = List.assoc name Isa.r_ops in
      Isa.r_type ~op ~f3 ~f7 ~rd ~rs1 ~rs2
  | I (name, rd, rs1, imm) ->
      let op, f3 = List.assoc name Isa.i_ops in
      Isa.i_type ~op ~f3 ~rd ~rs1 imm
  | Shift (name, rd, rs1, sh) -> Isa.shift name ~rd ~rs1 sh
  | Load (name, rd, rs1, off) ->
    Isa.i_type ~op:Isa.op_load ~f3:(List.assoc name Isa.loads) ~rd ~rs1 off
  | Store (name, rs2, rs1, off) ->
    Isa.s_type ~op:Isa.op_store ~f3:(List.assoc name Isa.stores) ~rs1 ~rs2 off
  | Branch (name, rs1, rs2, off) ->
    Isa.b_type ~op:Isa.op_branch ~f3:(List.assoc name Isa.branches) ~rs1 ~rs2 off
  | Lui (rd, imm) -> Isa.u_type ~op:Isa.op_lui ~rd imm
  | Auipc (rd, imm) -> Isa.u_type ~op:Isa.op_auipc ~rd imm
  | Jal (rd, off) -> Isa.j_type ~op:Isa.op_jal ~rd off
  | Jalr (rd, rs1, off) -> Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd ~rs1 off
  | Ecall -> Isa.ecall
  | Ebreak -> Isa.ebreak

let find_rev tbl v = List.find_map (fun (k, x) -> if x = v then Some k else None) tbl

let decode (w : int) : instr option =
  let op = w land 0x7F and rd = (w lsr 7) land 0x1F and f3 = (w lsr 12) land 7
  and rs1 = (w lsr 15) land 0x1F and rs2 = (w lsr 20) land 0x1F and f7 = (w lsr 25) land 0x7F in
  let imm_i = Isa.sext (w lsr 20) 12 in
  let imm_s = Isa.sext (((w lsr 25) lsl 5) lor ((w lsr 7) land 0x1F)) 12 in
  let imm_b = Isa.sext ((((w lsr 31) land 1) lsl 12) lor (((w lsr 7) land 1) lsl 11)
                        lor (((w lsr 25) land 0x3F) lsl 5) lor (((w lsr 8) land 0xF) lsl 1)) 13 in
  let imm_j = Isa.sext ((((w lsr 31) land 1) lsl 20) lor (((w lsr 12) land 0xFF) lsl 12)
                        lor (((w lsr 20) land 1) lsl 11) lor (((w lsr 21) land 0x3FF) lsl 1)) 21 in
  match op with
  | 0x33 | 0x3B -> Option.map (fun n -> R (n, rd, rs1, rs2)) (find_rev Isa.r_ops (op, f3, f7))
  | 0x13 | 0x1B when f3 = 1 || f3 = 5 ->
      let width = if op = 0x13 then 6 else 5 in
      let hi = if width = 6 then (w lsr 26) land 0x3F else (w lsr 25) land 0x7F in
      let sh = (w lsr 20) land ((1 lsl width) - 1) in
      Option.map (fun n -> Shift (n, rd, rs1, sh))
        (List.find_map (fun (n, (o, f, h, wd)) ->
             if o = op && f = f3 && h = hi && wd = width then Some n else None) Isa.shifts)
  | 0x13 | 0x1B -> Option.map (fun n -> I (n, rd, rs1, imm_i)) (find_rev Isa.i_ops (op, f3))
  | 0x03 -> Option.map (fun n -> Load (n, rd, rs1, imm_i)) (find_rev Isa.loads f3)
  | 0x23 -> Option.map (fun n -> Store (n, rs2, rs1, imm_s)) (find_rev Isa.stores f3)
  | 0x63 -> Option.map (fun n -> Branch (n, rs1, rs2, imm_b)) (find_rev Isa.branches f3)
  | 0x37 -> Some (Lui (rd, w lsr 12))
  | 0x17 -> Some (Auipc (rd, w lsr 12))
  | 0x6F -> Some (Jal (rd, imm_j))
  | 0x67 when f3 = 0 -> Some (Jalr (rd, rs1, imm_i))
  | 0x73 when w = Isa.ecall -> Some Ecall
  | 0x73 when w = Isa.ebreak -> Some Ebreak
  | _ -> None

let r n = Isa.regs.(n)

(* GNU-style text, without pseudo-instructions; branch and jump offsets are
   written as numbers (". + off" in GNU as). *)
let to_string = function
  | R (op, rd, rs1, rs2) -> Printf.sprintf "%s %s, %s, %s" op (r rd) (r rs1) (r rs2)
  | I (op, rd, rs1, imm) -> Printf.sprintf "%s %s, %s, %d" op (r rd) (r rs1) imm
  | Shift (op, rd, rs1, sh) -> Printf.sprintf "%s %s, %s, %d" op (r rd) (r rs1) sh
  | Load (op, rd, rs1, off) -> Printf.sprintf "%s %s, %d(%s)" op (r rd) off (r rs1)
  | Store (op, rs2, rs1, off) -> Printf.sprintf "%s %s, %d(%s)" op (r rs2) off (r rs1)
  | Branch (op, rs1, rs2, off) -> Printf.sprintf "%s %s, %s, %d" op (r rs1) (r rs2) off
  | Lui (rd, imm) -> Printf.sprintf "lui %s, %d" (r rd) imm
  | Auipc (rd, imm) -> Printf.sprintf "auipc %s, %d" (r rd) imm
  | Jal (rd, off) -> Printf.sprintf "jal %s, %d" (r rd) off
  | Jalr (rd, rs1, off) -> Printf.sprintf "jalr %s, %d(%s)" (r rd) off (r rs1)
  | Ecall -> "ecall"
  | Ebreak -> "ebreak"

(* A tiny RV64 model of the instructions that need no memory: enough to run
   an li sequence. Registers are int64; x0 stays 0. *)
let step (regs : int64 array) (i : instr) =
  let show = to_string in
  let open Int64 in
  let set rd v = if rd <> 0 then regs.(rd) <- v in
  let w32 v = of_int32 (to_int32 v) in
  match i with
  | Lui (rd, imm) -> set rd (w32 (shift_left (of_int imm) 12))
  | I ("addi", rd, rs1, imm) -> set rd (add regs.(rs1) (of_int imm))
  | I ("addiw", rd, rs1, imm) -> set rd (w32 (add regs.(rs1) (of_int imm)))
  | I ("xori", rd, rs1, imm) -> set rd (logxor regs.(rs1) (of_int imm))
  | I ("ori", rd, rs1, imm) -> set rd (logor regs.(rs1) (of_int imm))
  | I ("andi", rd, rs1, imm) -> set rd (logand regs.(rs1) (of_int imm))
  | Shift ("slli", rd, rs1, sh) -> set rd (shift_left regs.(rs1) sh)
  | Shift ("srli", rd, rs1, sh) -> set rd (shift_right_logical regs.(rs1) sh)
  | Shift ("srai", rd, rs1, sh) -> set rd (shift_right regs.(rs1) sh)
  | R ("add", rd, rs1, rs2) -> set rd (add regs.(rs1) regs.(rs2))
  | R ("sub", rd, rs1, rs2) -> set rd (sub regs.(rs1) regs.(rs2))
  | _ -> invalid_arg ("Decode.step: not modelled: " ^ show i)

(* run a list of words from all-zero registers; the value of register rd *)
let run_words words rd =
  let regs = Array.make 32 0L in
  List.iter (fun w ->
      match decode w with
      | Some i -> step regs i
      | None -> invalid_arg (Printf.sprintf "Decode.run_words: bad word %08x" w))
    words;
  regs.(rd)
