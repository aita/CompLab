(* Instruction selection: Quad IR to RISC-V instructions over temps.
   The shape of a routine and the register classes are [Common]'s; this module is RISC-V's
   own part of it: the patterns of every quad and the branches.

   Python counterpart: Sable/sable/select.py.
   Book: Sable/doc/07-select.md (reals: Sable/doc/23-real.md §4).
   Algorithm: maximal munch over Quad, one quad at a time (Appel, ch. 9). *)

open Sable_ir
open Quad
open Assem
module C = Common

let branch = function
  | EQ -> "beq" | NE -> "bne" | LT -> "blt" | GE -> "bge" | LE -> "ble" | GT -> "bgt"
  | LTU -> "bltu" | GEU -> "bgeu" | LEU -> "bleu" | GTU -> "bgtu"
  | o -> invalid_arg ("branch " ^ spelling o)

let alu = function
  | ADD -> "add" | SUB -> "sub" | MUL -> "mul" | DIV -> "div" | REM -> "rem" | AND -> "and"
  | OR -> "or"
  | XOR -> "xor" | SHL -> "sll" | SHR -> "srl" | SAR -> "sra"
  | o -> invalid_arg ("alu " ^ spelling o)

let alu_imm = function
  | ADD -> Some "addi" | AND -> Some "andi" | OR -> Some "ori" | XOR -> Some "xori"
  | SHL -> Some "slli"
  | SHR -> Some "srli" | SAR -> Some "srai" | _ -> None

(* The D extension's mnemonics: arithmetic, comparisons, one-operand operators. *)
let falu = function
  | FADD -> "fadd.d"
  | FSUB -> "fsub.d"
  | FMUL -> "fmul.d"
  | _ -> "fdiv.d"

let fcmp = function
  | FEQ -> "feq.d"
  | FLT -> "flt.d"
  | _ -> "fle.d"

let fun_ = function
  | FNEG -> "fneg.d"
  | FABS -> "fabs.d"
  | _ -> "fsqrt.d"

let fits12 v = Int64.compare v (-2048L) >= 0 && Int64.compare v 2048L < 0
let fits12l v = Int64.compare (-2048L) v <= 0 && Int64.compare v 2048L < 0
let i64 = Int64.to_string

(* Whether li of the 64 bits v is at most two instructions (lui and addiw, or
   addi and slli, as the assembler expands it): a real constant is then li t6
   and fmv.d.x; any other is read from the literal pool with la t6 and fld,
   three instructions where li takes up to eight (select.py short_li). *)
let short_li v =
  if Int64.compare v (-2147483648L) >= 0 && Int64.compare v 2147483648L < 0 then true
  else
    let rec tz v n =
      if Int64.logand v 1L = 1L then n else tz (Int64.shift_right_logical v 1) (n + 1)
    in
    let s = tz v 0 in
    let c = Int64.shift_right v s in
    s >= 12 && Int64.compare c (-2048L) >= 0 && Int64.compare c 2048L < 0

(* A real constant into `d0: zero from x0, the short ones through t6, the
   others from the literal pool (doc/23-real.md §6). *)
let fconst_asm v =
  if v = 0L then ("fmv.d.x `d0, `s0", [ zero ])
  else if short_li v then (Printf.sprintf "li t6, %Ld\n    fmv.d.x `d0, t6" v, [])
  else (Printf.sprintf "la t6, %s\n    fld `d0, 0(t6)" (C.literal v), [])

let op = C.op
let reg = C.reg
let tmp = C.tmp
let const = C.const
let freg = C.freg
let into = C.into
let move_to = C.move_to

(** An operator on reals, or between reals and integers. *)
let fbinop s d op_ a b =
  match op_ with
  | FADD | FSUB | FMUL | FDIV ->
    into s d true (fun r ->
        let ra = freg s a in
        let rb = freg s b in
        op s (falu op_ ^ " `d0, `s0, `s1") [ r ] [ ra; rb ])
  | FEQ | FLT | FLE ->
    into s d false (fun r ->
        let ra = freg s a in
        let rb = freg s b in
        op s (fcmp op_ ^ " `d0, `s0, `s1") [ r ] [ ra; rb ])
  | FNEG | FABS | FSQRT ->
    into s d true (fun r ->
        let ra = freg s a in
        op s (fun_ op_ ^ " `d0, `s0") [ r ] [ ra ])
  | I2F ->
    into s d true (fun r ->
        let ra = reg s a in
        op s "fcvt.d.l `d0, `s0" [ r ] [ ra ])
  | F2I ->
    (* rtz: truncated, as Pascal's Trunc *)
    into s d false (fun r ->
        let ra = freg s a in
        op s "fcvt.l.d `d0, `s0, rtz" [ r ] [ ra ])
  | F2B | B2F -> move_to s d a
  | _ -> invalid_arg "fbinop"

let compare_ s d op_ a b =
  let op_, a, b = match op_ with GT | GTU | LE | LEU -> (swap op_, b, a) | _ -> (op_, a, b) in
  match op_ with
  | EQ | NE ->
    let ra = reg s a in
    let x =
      match b with
      | Imm 0L -> ra
      | _ ->
        let x = tmp s in
        (match b with
         | Imm v when fits12 v -> op s ("xori `d0, `s0, " ^ i64 v) [ x ] [ ra ]
         | _ ->
           let rb = reg s b in
           op s "xor `d0, `s0, `s1" [ x ] [ ra; rb ]);
        x
    in
    op s (if op_ = EQ then "seqz `d0, `s0" else "snez `d0, `s0") [ d ] [ x ]
  | _ ->
    let unsigned = op_ = LTU || op_ = GEU in
    let ins = if unsigned then "sltu" else "slt" in
    let target = if op_ = LT || op_ = LTU then d else tmp s in
    (match b with
     | Imm v when fits12 v ->
       let ra = reg s a in
       op s ((if unsigned then "sltiu" else "slti") ^ " `d0, `s0, " ^ i64 v) [ target ] [ ra ]
     | _ ->
       let ra = reg s a in
       let rb = reg s b in
       op s (ins ^ " `d0, `s0, `s1") [ target ] [ ra; rb ]);
    if target <> d then op s "xori `d0, `s0, 1" [ d ] [ target ]

let binop s d op_ a b =
  let a, b =
    match a, b with
    | Imm _, Temp _ when List.mem op_ [ ADD; AND; OR; XOR; MUL; EQ; NE ] -> (b, a)
    | _ -> (a, b)
  in
  if is_rel op_ then compare_ s d op_ a b
  else
    let done_ =
      match b with
      | Imm v ->
        if op_ = SUB && fits12 (Int64.neg v) && v <> Int64.min_int then begin
          let ra = reg s a in
          op s ("addi `d0, `s0, " ^ i64 (Int64.neg v)) [ d ] [ ra ];
          true
        end else (
          match alu_imm op_ with
          | Some ins when op_ = SHL || op_ = SHR || op_ = SAR || fits12 v ->
            let v = if op_ = SHL || op_ = SHR || op_ = SAR then Int64.logand v 63L else v in
            let ra = reg s a in
            op s (ins ^ " `d0, `s0, " ^ i64 v) [ d ] [ ra ];
            true
          | _ -> false)
      | Temp _ -> false
    in
    if not done_ then begin
      let ra = reg s a in
      let rb = reg s b in
      op s (alu op_ ^ " `d0, `s0, `s1") [ d ] [ ra; rb ]
    end

(* Loads with [ins] at base + off: off in the instruction if it fits 12 bits. *)
let load s ins dst base off =
  if fits12l off then op s (Printf.sprintf "%s `d0, %Ld(`s0)" ins off) [ dst ] [ base ]
  else if s.tune <> None then begin
    (* the offset may be a hoisted constant *)
    let c = const s off in
    let t = tmp s in
    op s "add `d0, `s0, `s1" [ t ] [ base; c ];
    op s (ins ^ " `d0, 0(`s0)") [ dst ] [ t ]
  end
  else begin
    let t = tmp s in
    op s (Printf.sprintf "li `d0, %Ld" off) [ t ] [];
    op s "add `d0, `s0, `s1" [ t ] [ base; t ];
    op s (ins ^ " `d0, 0(`s0)") [ dst ] [ t ]
  end

(* Stores with [ins] at base + off: off in the instruction if it fits 12 bits. *)
let store s ins sr base off =
  if fits12l off then op s (Printf.sprintf "%s `s0, %Ld(`s1)" ins off) [] [ sr; base ]
  else if s.tune <> None then begin
    let c = const s off in
    let t = tmp s in
    op s "add `d0, `s0, `s1" [ t ] [ base; c ];
    op s (ins ^ " `s0, 0(`s1)") [] [ sr; t ]
  end
  else begin
    let t = tmp s in
    op s (Printf.sprintf "li `d0, %Ld" off) [ t ] [];
    op s "add `d0, `s0, `s1" [ t ] [ base; t ];
    op s (ins ^ " `s0, 0(`s1)") [] [ sr; t ]
  end

(* The quads that the register classes do not change (RISC-V's patterns). *)
let quad s q =
  match q with
  | Bin { dst; op = op_; a; b; _ } -> binop s dst op_ a b
  | Load { dst; base; off; width } -> load s (if width = 1 then "lbu" else "ld") dst base off
  | Store { base; off; src; width } ->
    let sr = reg s src in
    store s (if width = 1 then "sb" else "sd") sr base off
  | FrameAddr { dst; slot; base } -> (
    let base = match base with None -> fp | Some b -> b in
    match slot with
    | None -> op s "addi `d0, `s0, 0" [ dst ] [ base ]
    | Some sl -> op s ~slot:sl "addi `d0, `s0, {off}" [ dst ] [ base ])
  | Addr { dst; sym } -> op s ("la `d0, " ^ sym) [ dst ] []
  | Call { dst; fn; args; link } -> C.call s dst fn args link
  | Check { code; rel; a; b } ->
    let ra = reg s a in
    let rb = reg s b in
    (* [call], not [j]: the runtime is after all the text, maybe past the ±1 MiB of [j];
       [__rt_error] never returns, so [ra] may go *)
    op s (Printf.sprintf "%s `s0, `s1, 1f\n    call __rt_error%d\n1:" (branch rel) code)
      [] [ ra; rb ]
  | Copy { dst; src } -> move_to s dst src
  | Phi _ -> failwith "φ reached instruction selection"

(* A conditional branch to [lt] when a rel b; [jumps]: both successors, [Common.ops]. *)
let cond_branch ~long s rel a b lt jumps =
  let ra = reg s a in
  let rb = reg s b in
  let jumps = Lazy.force jumps in  (* after the operands: the label holds the count *)
  if long then
    op s ~jumps (Printf.sprintf "%s `s0, `s1, 1f\n    j %s\n1:" (branch (negate rel)) lt)
      [] [ ra; rb ]
  else op s ~jumps (Printf.sprintf "%s `s0, `s1, %s" (branch rel) lt) [] [ ra; rb ]

(* RISC-V's parts of the shared selector; [long]: every conditional branch reaches by a jump. *)
let ops ~long (tune : Target.tuning option) : C.ops =
  { li = (fun s r v -> op s ("li `d0, " ^ i64 v) [ r ] []);
    store_arg =
      (fun s k a -> C.quad s (Store { base = sp; off = Int64.of_int k; src = a; width = 8 }));
    (* -O: jal (±1 MiB) to a routine of this module that is not exported *)
    call_asm =
      (fun fn ->
        let near = match tune with Some t -> List.mem fn t.near | None -> false in
        (if near then "jal " else "call ") ^ fn);
    jump_asm = (fun l -> "j " ^ l);
    quad;
    branch = cond_branch ~long;
    fconst_asm;
    cross = (fun into_real -> if into_real then "fmv.d.x `d0, `s0" else "fmv.x.d `d0, `s0");
    fbinop;
    fload = (fun s d base off -> load s "fld" d base off);
    fstore = (fun s src base off -> store s "fsd" src base off);
    start_block = (fun _ _ -> ()) }

let selector ~long target (f : function_) callee_saved tune fsig =
  let fpu, callee_saved = C.prepare f callee_saved fsig in
  C.make target f ~callee_saved ~tune ~fsig ~fpu (ops ~long tune)

(** Short conditional branches, unless that gives more than 900 instructions. *)
let select ?(fsig = []) target (f : function_) (callee_saved : int list) tune : instr list =
  let out = C.run (selector ~long:false target f callee_saved tune fsig) in
  if List.length out > 900 then C.run (selector ~long:true target f callee_saved tune fsig)
  else out

(** With every conditional branch long (target/riscv64.py:
    [Selector(f, callee_saved, True).run()]). *)
let select_long ?(fsig = []) target (f : function_) (callee_saved : int list) tune : instr list =
  C.run (selector ~long:true target f callee_saved tune fsig)
