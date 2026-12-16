(* x86-64 (Linux), Intel syntax: registers, instruction selection, frames
   (port of Sable/sable/target/x86_64.py).

   Temp n is the hardware's register n-1 (rax=1 .. r15=16); temp 0 is not a
   register. Arguments rdi, rsi, rdx, rcx, r8, r9, r10, r11; the result and
   the static link in rax; rbx, r12..r15 callee-saved; rbp the frame
   pointer. 14 colours, K = 9..14. Two-address: d = a op b is mov t, a ; op
   t, b ; mov d, t. Shifts by a register read cl; idiv divides rdx:rax. *)

open Sable_ir
open Quad
open Assem
module C = Common

let hw = [ "rax"; "rcx"; "rdx"; "rbx"; "rsp"; "rbp"; "rsi"; "rdi" ] @ List.init 8 (fun n -> Printf.sprintf "r%d" (n + 8))
let spare = List.init 15 (fun n -> Printf.sprintf "-%d" (n + 17))
let regs = Array.of_list (("-" :: hw) @ spare)

let byte =
  Array.of_list
    (([ "-"; "al"; "cl"; "dl"; "bl"; "spl"; "bpl"; "sil"; "dil" ] @ List.init 8 (fun n -> Printf.sprintf "r%db" (n + 8))) @ spare)

let dword =
  Array.of_list
    (([ "-"; "eax"; "ecx"; "edx"; "ebx"; "esp"; "ebp"; "esi"; "edi" ] @ List.init 8 (fun n -> Printf.sprintf "r%dd" (n + 8)))
     @ spare)

let num n =
  let rec go i = if regs.(i) = n then i else go (i + 1) in
  go 0

let rsp = num "rsp"
let rax = num "rax" and rcx = num "rcx" and rdx = num "rdx" and rbx = num "rbx" and rbp = num "rbp"

let cc = function
  | EQ -> "e" | NE -> "ne" | LT -> "l" | GE -> "ge" | LE -> "le" | GT -> "g"
  | LTU -> "b" | GEU -> "ae" | LEU -> "be" | GTU -> "a"
  | o -> invalid_arg ("cc " ^ spelling o)

let alu = function
  | ADD -> "add" | SUB -> "sub" | MUL -> "imul" | AND -> "and" | OR -> "or" | XOR -> "xor"
  | SHL -> "shl" | SHR -> "shr" | SAR -> "sar"
  | o -> invalid_arg ("alu " ^ spelling o)

let is_shift o = o = SHL || o = SHR || o = SAR

(* A divisor in a register, after mov rax, a ; cqo. Every path reads `s2
   before it writes rax or rdx, so `s2 may share a register with neither. *)
let div_text =
  "cmp `s2, -1\n    je 1f\n    test `s2, `s2\n    je 2f\n    idiv `s2\n    jmp 3f\n1:  neg rax\n    jmp 3f\n2:  mov rax, -1\n3:"

let rem_text =
  "cmp `s2, -1\n    je 1f\n    test `s2, `s2\n    je 2f\n    idiv `s2\n    jmp 3f\n1:  xor edx, edx\n    jmp 3f\n2:  mov rdx, rax\n3:"

let fits32 v = Int64.compare v (-2147483648L) >= 0 && Int64.compare v 2147483648L < 0
let fits32l v = Int64.compare (-2147483648L) v <= 0 && Int64.compare v 2147483648L < 0
let disp o = if o = 0 then "" else Printf.sprintf "%+d" o

let li (s : C.sel) d v =
  if v = 0L then C.op s "xor `d0.d, `d0.d" [ d ] []
  else if fits32 v then C.op s (Printf.sprintf "mov `d0, %Ld" v) [ d ] []
  else if Int64.compare v 0L >= 0 && Int64.compare v 4294967296L < 0 then
    C.op s (Printf.sprintf "mov `d0.d, %Ld" v) [ d ] []  (* writing the low half clears the high half *)
  else C.op s (Printf.sprintf "movabs `d0, %Ld" v) [ d ] []

let cmp s r a b =
  let r, a, b = match a, b with Imm _, Temp _ -> (swap r, b, a) | _ -> (r, a, b) in
  let ra = C.reg s a in
  match b with
  | Imm v when fits32 v -> (Printf.sprintf "cmp `s0, %Ld" v, [ ra ], r)
  | _ ->
    let rb = C.reg s b in
    ("cmp `s0, `s1", [ ra; rb ], r)

let branch s r a b target jumps =
  let text, src, r = cmp s r a b in
  C.op s ~jumps (Printf.sprintf "%s\n    j%s %s" text (cc r) target) [] src

(* -O: x div c and x mod c by a multiplication by the reciprocal of c
   (Arith.magic, doc/21-backopt.md §11): mov rax, M ; imul x leaves the high
   half of x * M in rdx; a correction and two shifts make the quotient, and
   the remainder is x - q * c. *)
let reciprocal s d op_ a c =
  let m, sh, corr = Arith.magic c in
  let x = C.reg s a in
  li s rax m;
  C.op s "imul `s1" [ rax; rdx ] [ rax; x ];
  let q = C.tmp s in
  C.mv s q rdx;
  if corr <> 0 then C.op s ((if corr > 0 then "add" else "sub") ^ " `d0, `s1") [ q ] [ q; x ];
  if sh <> 0 then C.op s (Printf.sprintf "sar `d0, %d" sh) [ q ] [ q ];
  let t = C.tmp s in
  C.mv s t q;
  C.op s "shr `d0, 63" [ t ] [ t ];
  C.op s "add `d0, `s1" [ q ] [ q; t ];
  if op_ = DIV then C.mv s d q
  else begin
    let p = C.tmp s in
    if fits32 c then C.op s (Printf.sprintf "imul `d0, `s0, %Ld" c) [ p ] [ q ]
    else begin
      li s p c;
      C.op s "imul `d0, `s1" [ p ] [ p; q ]
    end;
    let r = C.tmp s in
    C.mv s r x;
    C.op s "sub `d0, `s1" [ r ] [ r; p ];
    C.mv s d r
  end

let divide s d op_ a b =
  let out = if op_ = DIV then rax else rdx in
  match b with
  | Imm c when s.C.tune <> None && c <> Int64.min_int
               && (let ac = Int64.abs c in Int64.logand ac (Int64.pred ac) <> 0L) ->
    reciprocal s d op_ a c
  | Imm 0L -> if op_ = DIV then li s d (-1L) else C.to_ s d a  (* RV64: x div 0 = -1, x rem 0 = x *)
  | Imm (-1L) ->
    (* no idiv: INT_MIN / -1 traps *)
    if op_ = DIV then begin
      C.to_ s d a;
      C.op s "neg `d0" [ d ] [ d ]
    end
    else li s d 0L
  | Imm _ ->
    let rb = C.reg s b in
    C.to_ s rax a;
    C.op s "cqo" [ rdx ] [ rax ];
    C.op s "idiv `s2" [ rax; rdx ] [ rax; rdx; rb ];
    C.mv s d out
  | Temp bt ->
    C.to_ s rax a;
    C.op s "cqo" [ rdx ] [ rax ];
    C.op s (if op_ = DIV then div_text else rem_text) [ rax; rdx ] [ rax; rdx; bt ];
    C.mv s d out

let binop s d op_ a b =
  let a, b =
    match a, b with
    | Imm _, Temp _ when List.mem op_ [ ADD; AND; OR; XOR; MUL; EQ; NE ] -> (b, a)
    | _ -> (a, b)
  in
  if is_rel op_ then begin
    let text, src, r = cmp s op_ a b in
    (* setcc writes only the low byte; movzx clears the rest. The cmp comes
       first, so `d0 may share a register with a source. *)
    C.op s (Printf.sprintf "%s\n    set%s `d0.b\n    movzx `d0.d, `d0.b" text (cc r)) [ d ] src
  end
  else if op_ = DIV || op_ = REM then divide s d op_ a b
  else
    match b with
    | Imm v when op_ = MUL && fits32 v ->
      C.op s (Printf.sprintf "imul `d0, `s0, %Ld" v) [ d ] [ C.reg s a ]  (* three operands *)
    | _ ->
      let t = if b = Temp d then C.tmp s else d in  (* mov t, a must not overwrite b *)
      (if is_shift op_ then
         match b with
         | Imm v ->
           C.to_ s t a;
           C.op s (Printf.sprintf "%s `d0, %Ld" (alu op_) (Int64.logand v 63L)) [ t ] [ t ]
         | Temp bt ->
           C.to_ s t a;
           C.mv s rcx bt;
           C.op s (alu op_ ^ " `d0, cl") [ t ] [ t; rcx ]
       else
         match b with
         | Imm v when fits32 v ->
           C.to_ s t a;
           C.op s (Printf.sprintf "%s `d0, %Ld" (alu op_) v) [ t ] [ t ]
         | _ ->
           let rb = C.reg s b in
           C.to_ s t a;
           C.op s (alu op_ ^ " `d0, `s1") [ t ] [ t; rb ]);
      C.mv s d t

(* Reals (doc/23-real.md): SSE2 scalar doubles in xmm0..xmm15. *)

(* The names of the floating-point registers, 32..63; only 16 exist. *)
let xmm = Array.of_list (List.init 16 (Printf.sprintf "xmm%d") @ List.init 16 (fun n -> Printf.sprintf "-x%d" (n + 16)))

(* A real constant into `d0: zero by xorpd, the others from the literal pool. *)
let fconst_asm v =
  if v = 0L then ("xorpd `d0, `d0", [])
  else (Printf.sprintf "movsd `d0, qword ptr [rip + %s]" (C.literal v), [])

(* 64 bits between the register files: movq either way. *)
let cross _ = "movq `d0, `s0"

(* The state of the routine being selected that only x86-64's selector has:
   the temps only tested against 0 (truth_temps), how often each temp is read,
   and the current block's loads that an SSE2 instruction reads from memory
   itself (foldable), with their base and offset. *)
let truths : (int, unit) Hashtbl.t = Hashtbl.create 16
let counts : (int, int) Hashtbl.t = Hashtbl.create 64
let folded : (int, int * int64) Hashtbl.t = Hashtbl.create 16

let is_falu = function FADD | FSUB | FMUL | FDIV -> true | _ -> false
let is_fcmp = function FEQ | FLT | FLE -> true | _ -> false

(* The temps that are only ever compared with 0 for (in)equality, by a branch
   or a check: a real comparison into one may leave all ones for true, as
   cmpltsd does, rather than 1. *)
let truth_temps (f : function_) =
  let tested = Hashtbl.create 16 and other = Hashtbl.create 64 in
  let note us = List.iter (fun u -> Hashtbl.replace other u ()) us in
  let test rel a b us =
    match (rel, a, b) with
    | (EQ | NE), Temp t, Imm 0L when List.length (List.filter (( = ) t) us) = 1 ->
      Hashtbl.replace tested t ();
      note (List.filter (( <> ) t) us)
    | _ -> note us
  in
  List.iter
    (fun (blk : block) ->
      List.iter (fun (p : phi) -> note (List.filter_map (function _, Temp t -> Some t | _ -> None) p.pargs)) blk.phis;
      List.iter (fun q -> match q with Check { rel; a; b; _ } -> test rel a b (Quad.uses q) | _ -> note (Quad.uses q)) blk.body;
      match blk.term with
      | Branch { rel; a; b; _ } -> test rel a b (Quad.term_uses blk.term)
      | t -> note (Quad.term_uses t))
    (blocks f);
  Hashtbl.reset truths;
  Hashtbl.iter (fun t () -> if not (Hashtbl.mem other t) then Hashtbl.replace truths t ()) tested

(* The real loads of blk that an SSE2 instruction later in the block can read
   as its memory operand instead: x := load8 [b + o] whose x is read once in
   the routine, as the right operand of a real arithmetic or comparison quad,
   with nothing between them that stores, calls, or assigns b. *)
let foldable (s : C.sel) (blk : block) =
  Hashtbl.reset folded;
  let pending = ref [] in
  List.iter
    (fun q ->
      (match q with
       | Bin { op; a; b = Temp x; _ } when (is_falu op || is_fcmp op) && List.mem_assoc x !pending && a <> Temp x ->
         Hashtbl.replace folded x (List.assoc x !pending)
       | _ -> ());
      (match q with Store _ | Call _ -> pending := [] | _ -> ());
      List.iter (fun t -> pending := List.filter (fun (x, (b, _)) -> b <> t && x <> t) !pending) (Quad.defs q);
      match q with
      | Load { dst; base; off; width = 8 }
        when C.isf s dst && Option.value (Hashtbl.find_opt counts dst) ~default:0 = 1 && fits32l off && base <> dst ->
        pending := (dst, (base, off)) :: List.remove_assoc dst !pending
      | _ -> ())
    blk.body

(* Is o a constant NaN? *)
let is_nan = function
  | Imm v ->
    Int64.logand (Int64.shift_right_logical v 52) 0x7FFL = 0x7FFL && Int64.logand v 0xFFFFFFFFFFFFFL <> 0L
  | Temp _ -> false

(* Is o a real constant that an SSE2 instruction reads from the literal pool
   as its memory operand: not 0.0 (xorpd), and not one that -O builds in a
   register before the loop? *)
let pooled (s : C.sel) = function Imm v -> v <> 0L && C.fhoist_to s v = None | Temp _ -> false

(* The second operand of an SSE2 instruction, as `s1 and what follows it: a
   register, a constant in the literal pool, or a folded load. *)
let operand (s : C.sel) b =
  match b with
  | Imm v when pooled s b -> (Printf.sprintf "qword ptr [rip + %s]" (C.literal v), [])
  | Temp x when Hashtbl.mem folded x ->
    let base, o = Hashtbl.find folded x in
    (Printf.sprintf "qword ptr [`s1%s]" (disp (Int64.to_int o)), [ base ])
  | _ -> ("`s1", [ C.freg s b ])

(* A real operator into d. *)

let fbinop (s : C.sel) d op_ a b =
  match op_ with
  | FADD | FSUB | FMUL | FDIV ->
    let ins = match op_ with FADD -> "addsd" | FSUB -> "subsd" | FMUL -> "mulsd" | _ -> "divsd" in
    (* c + x is x + c, to the bit (doc/23-real.md §6) *)
    let a, b =
      match b with
      | Temp x when (op_ = FADD || op_ = FMUL) && pooled s a && not (Hashtbl.mem folded x) && not (is_nan a) -> (b, a)
      | _ -> (a, b)
    in
    C.into s d true (fun r ->
        let text, src = operand s b in
        let t = match src with x :: _ when x = r -> C.ftmp s | _ -> r in  (* movapd t, a must not overwrite b *)
        C.move_to s t a;
        C.op s (ins ^ " `d0, " ^ text) [ t ] (t :: src);
        C.mv s r t)
  | FEQ | FLT | FLE ->
    let ins = match op_ with FEQ -> "cmpeqsd" | FLT -> "cmpltsd" | _ -> "cmplesd" in
    let t = C.ftmp s in
    let text, src = operand s b in
    C.move_to s t a;
    C.op s (ins ^ " `d0, " ^ text) [ t ] (t :: src);
    (* all ones or all zeros; masked to 1 or 0 unless only tested against 0 *)
    let mask = if Hashtbl.mem truths d then "" else "\n    and `d0, 1" in
    C.into s d false (fun r -> C.op s ("movq `d0, `s0" ^ mask) [ r ] [ t ])
  | FNEG | FABS ->
    let mask = C.literal (if op_ = FNEG then Int64.min_int else Int64.max_int) in
    let ins = if op_ = FNEG then "xorpd" else "andpd" in
    C.into s d true (fun r ->
        C.move_to s r a;
        C.op s (Printf.sprintf "%s `d0, xmmword ptr [rip + %s]" ins mask) [ r ] [ r ])
  | FSQRT ->
    C.into s d true (fun r ->
        let ra = C.freg s a in
        C.op s "sqrtsd `d0, `s0" [ r ] [ ra ])
  | I2F ->
    C.into s d true (fun r ->
        let ra = C.reg s a in
        C.op s "cvtsi2sd `d0, `s0" [ r ] [ ra ])
  | F2I ->
    C.into s d false (fun r ->
        let ra = C.freg s a in
        C.op s "cvttsd2si `d0, `s0" [ r ] [ ra ])
  | _ -> invalid_arg "fbinop"

(* A real from b + o into d; nothing for a load that its one user reads from
   memory itself. *)
let fload (s : C.sel) d b o =
  if Hashtbl.mem folded d then ()
  else if fits32l o then C.op s (Printf.sprintf "movsd `d0, qword ptr [`s0%s]" (disp (Int64.to_int o))) [ d ] [ b ]
  else begin
    let t = C.reg s (Imm o) in
    C.op s "movsd `d0, qword ptr [`s0 + `s1]" [ d ] [ b; t ]
  end

(* The real in sr to b + o. *)
let fstore (s : C.sel) sr b o =
  let b, o =
    if not (fits32l o) then begin
      let t = C.tmp s in
      li s t o;
      C.op s "add `d0, `s1" [ t ] [ t; b ];
      (t, 0)
    end
    else (b, Int64.to_int o)
  in
  C.op s (Printf.sprintf "movsd qword ptr [`s1%s], `s0" (disp o)) [] [ sr; b ]

let quad (s : C.sel) q =
  match q with
  | Bin { dst; op = op_; a; b } -> binop s dst op_ a b
  | Copy { dst; src } -> C.to_ s dst src
  | Load { dst; base; off; width } ->
    let ins = if width = 1 then "movzx `d0.d, byte ptr" else "mov `d0, qword ptr" in
    if fits32l off then C.op s (Printf.sprintf "%s [`s0%s]" ins (disp (Int64.to_int off))) [ dst ] [ base ]
    else
      let t = C.reg s (Imm off) in
      C.op s (ins ^ " [`s0 + `s1]") [ dst ] [ base; t ]
  | Store { base; off; src; width } -> (
    let size = if width = 1 then "byte" else "qword" in
    let base, off =
      if not (fits32l off) then begin
        let t = C.tmp s in
        li s t off;
        C.op s "add `d0, `s1" [ t ] [ t; base ];
        (t, 0)
      end
      else (base, Int64.to_int off)
    in
    match src with
    | Imm v when width = 1 || fits32 v ->
      let v = if width = 1 then Int64.logand v 0xFFL else v in
      C.op s (Printf.sprintf "mov %s ptr [`s0%s], %Ld" size (disp off) v) [] [ base ]
    | _ ->
      let r = if width = 1 then "`s0.b" else "`s0" in
      let rs = C.reg s src in
      C.op s (Printf.sprintf "mov %s ptr [`s1%s], %s" size (disp off) r) [] [ rs; base ])
  | FrameAddr { dst; slot; base } -> (
    let base = match base with None -> rbp | Some b -> b in
    match slot with
    | None -> C.op s "lea `d0, [`s0]" [ dst ] [ base ]
    | Some sl -> C.op s ~slot:sl "lea `d0, [`s0{off}]" [ dst ] [ base ])
  | Addr { dst; sym } -> C.op s (Printf.sprintf "lea `d0, [rip + %s]" sym) [ dst ] []
  | Call { dst; fn; args; link } -> C.call s dst fn args link
  | Check { code; rel; a; b } ->
    let text, src, r = cmp s rel a b in
    C.op s (Printf.sprintf "%s\n    j%s __rt_error%d" text (cc (negate r)) code) [] src
  | Phi _ -> failwith "φ reached instruction selection"

(** An argument past the eighth into the outgoing area: rsp is a temp here, so an
    ordinary store. Through [C.quad], not this file's [quad], so that a real temp
    takes [C.real_quad] (movsd) as in Python's [Selector.store_arg]. *)
let store_arg (s : C.sel) off a = C.quad s (Store { base = rsp; off = Int64.of_int off; src = a; width = 8 })

let rec target : Target.t =
  { machine = X86_64;
    regs;
    wide = [ ('b', byte); ('d', dword) ];
    zero = None;
    fp = rbp;
    args = List.map num [ "rdi"; "rsi"; "rdx"; "rcx"; "r8"; "r9"; "r10"; "r11" ];
    ret = rax;
    link = rax;
    temps = [ rax ];
    callee = List.map num [ "rbx"; "r12"; "r13"; "r14"; "r15" ];
    kmin = 9;
    k_reason = "the eight argument registers and rax are needed for every call, and there are 14 in all";
    (* callee-saved: the naive allocator saves them itself *)
    naive_scratch = [ rbx; num "r12"; num "r13" ];
    move_asm = "mov `d0, `s0";
    fnames = xmm;
    fargs = List.init 8 (fun i -> 32 + i);
    ftemps = List.init 8 (fun i -> 40 + i);
    fcallee = [];
    fmove_asm = "movapd `d0, `s0";
    fnaive_scratch = [ 45; 46; 47 ];
    prelude = [ "    .intel_syntax noprefix"; "    .text" ];
    format = (fun phys colour i -> Target.generic_format target phys colour i);
    select =
      (fun fsig f callee_saved _long tune ->
        let fpu, callee_saved = C.prepare f callee_saved fsig in
        truth_temps f;
        Hashtbl.reset counts;
        Hashtbl.reset folded;
        let count t = Hashtbl.replace counts t (1 + Option.value (Hashtbl.find_opt counts t) ~default:0) in
        List.iter
          (fun (blk : block) ->
            List.iter (fun (p : phi) -> List.iter (function _, Temp t -> count t | _ -> ()) p.pargs) blk.phis;
            List.iter (fun q -> List.iter count (Quad.uses q)) blk.body;
            List.iter count (Quad.term_uses blk.term))
          (blocks f);
        C.run { C.t = target; f; out = []; count = 0; callee_saved; saves = []; tune; flip = Layout.IS.empty;
                homes = Hashtbl.create 1; room = Hashtbl.create 1; cur = -1; framed = (match tune with Some t -> t.Target.wrap = None | None -> true); consts = Hashtbl.create 8;
                pending = Hashtbl.create 8; li; store_arg;
                call_asm = (fun fn -> "call " ^ fn); jump_asm = (fun l -> "jmp " ^ l); quad; branch;
                fsig; fpu; fconsts = Hashtbl.create 8; fconst_asm; cross; fbinop; fload; fstore;
                start_block = foldable });
    out_of_reach = (fun _ _ _ -> false);
    (* xor r32, r32 (a zero) writes the flags: safe while every flags reader is in
       the same Oper as its cmp or test (x86_64.py remat_ops, test_targets.py) *)
    remat =
      (fun phys i ->
        (match i with
         | Oper { asm; dst = [ d ]; src = []; jumps = None; _ } ->
           d >= phys && String.starts_with ~prefix:("movsd `d0, qword ptr [rip + " ^ C.pool_prefix) asm
         | _ -> false)
        || Target.remat_with ~fp:rbp ~remat_ops:[ "mov"; "xor"; "movabs"; "lea"; "xorpd" ] ~frame_ops:[ "lea" ] phys i);
    remat_size = Target.lines_size;
    spill_load =
      (fun r slot real -> oper ~slot ((if real then "movsd" else "mov") ^ " `d0, qword ptr [`s0{off}]") [ r ] [ rbp ]);
    spill_store =
      (fun r slot real -> oper ~slot ((if real then "movsd" else "mov") ^ " qword ptr [`s1{off}], `s0") [] [ r; rbp ]);
    emit_function =
      (fun globl _light f code colour offsets ->
        (* RISC-V's frame shape: rbp is the stack pointer at entry plus 8, the
           return address at fp-8, the caller's rbp at fp-16, the slots below *)
        let prologue size =
          [ "    push rbp"; "    lea rbp, [rsp+16]" ] @ if size > 16 then [ Printf.sprintf "    sub rsp, %d" (size - 16) ] else []
        in
        Common.emit_function target ~p2align:4 ~call:"call " ~prologue ~epilogue:[ "    lea rsp, [rbp-16]"; "    pop rbp" ]
          ~frame_offset:(fun text off -> Target.replace_all text "{off}" (disp off))
          globl f code colour offsets) }
