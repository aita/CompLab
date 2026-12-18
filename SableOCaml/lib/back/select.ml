(* Instruction selection: Quad IR to RISC-V instructions over temps.

   Python counterpart: Sable/sable/select.py.
   Book: Sable/doc/07-select.md (reals: Sable/doc/23-real.md §4).
   Algorithm: maximal munch over Quad, one quad at a time (Appel, ch. 9). *)

open Sable_ir
open Quad
open Assem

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

(** Where each argument goes, on every target: (false, k) the k-th argument
    register of its class, (true, k) the stack at sp + 8k (doc/23-real.md §4). *)
let arg_places (reals : bool list) : (bool * int) list =
  let used = [| 0; 0 |] (* registers taken: integer, real *) in
  let stack = ref 0 in
  List.map
    (fun real ->
      let c = if real then 1 else 0 in
      if used.(c) < 8 then begin
        let k = used.(c) in
        used.(c) <- k + 1;
        (false, k)
      end
      else begin
        let k = !stack in
        incr stack;
        (true, k)
      end)
    reals

(** Whether a routine touches the floating-point registers: a real temp, a
    real parameter or result, or a call of a routine that has one. *)
let uses_reals (f : function_) fsig =
  let calls_real = function
    | Call { fn; _ } -> List.mem_assoc fn fsig
    | _ -> false in
  f.fregs
  && (Hashtbl.length f.freal > 0
      || List.mem_assoc f.name fsig
      || List.exists (fun b -> List.exists calls_real b.body) (blocks f))

(** The argument classes of a call of [fn] with [n] arguments, and whether the result is a real. *)
let sig_of fsig fn n =
  match List.assoc_opt fn fsig with
  | Some (a, r) -> (a, r)
  | None -> (List.init n (fun _ -> false), false)

let rec zip3 a b c =
  match a, b, c with
  | x :: a, y :: b, z :: c -> (x, y, z) :: zip3 a b c
  | _ -> []

let fits12 v = Int64.compare v (-2048L) >= 0 && Int64.compare v 2048L < 0
let fits12l v = Int64.compare (-2048L) v <= 0 && Int64.compare v 2048L < 0
let block_label (f : function_) b = Printf.sprintf ".L%s.B%d" f.name b
let i64 = Int64.to_string

type selector = {
  f : function_;
  mutable out : instr list;  (* reversed *)
  mutable count : int;
  callee_saved : int list;
  mutable saves : (int * int) list;
  long : bool;
  tune : Target.tuning option;
  mutable flip : Layout.IS.t;
  mutable homes : (block_id, block_id) Hashtbl.t;  (** loop block -> preheader (-O) *)
  mutable room : (block_id, int option) Hashtbl.t;  (** preheader -> how many constants *)
  mutable cur : block_id;  (** the block being selected *)
  mutable framed : bool;  (** false before a shrink-wrapped frame *)
  consts : (block_id * int64, int) Hashtbl.t;  (** (preheader, value) -> temp *)
  pending : (block_id, (int64 * int) list) Hashtbl.t;  (** preheader -> [(value, temp)], reversed *)
  fsig : (string * fsig) list;
  fpu : bool;  (** the routine touches the floating-point registers *)
  fconsts : (block_id * int64, int) Hashtbl.t;  (** the same as consts, for real constants *)
}

let emit s i = s.out <- i :: s.out; s.count <- s.count + 1
let shrink_wrap s = match s.tune with Some t -> t.Target.wrap | None -> None
let op s ?jumps ?slot asm dst src = emit s (oper ?jumps ?slot asm dst src)
let tmp s = new_temp s.f
(* A fresh temp for a real: it goes in a floating-point register. *)
let ftmp s =
  let t = new_temp s.f in
  Hashtbl.replace s.f.freal t ();
  t

(** Whether temp t is in a floating-point register. *)
let isf s t = Hashtbl.mem s.f.freal t || (s.f.fregs && 32 <= t && t < 64)

let mv s d src =
  if d <> src then begin
    let asm = if s.f.fregs && isf s d then "fmv.d `d0, `s0" else "mv `d0, `s0" in
    emit s (Move { asm; dst = d; src })
  end

(* The prefix of the literal pool's labels, and the label of real constant v
   (its bits) in the module's literal pool (target/common.py literal). *)
let pool_prefix = "__sable_real_"
let literal (v : int64) = Printf.sprintf "%s%016Lx" pool_prefix v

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
  else (Printf.sprintf "la t6, %s\n    fld `d0, 0(t6)" (literal v), [])

(** (advanced: -O only; doc/21-backopt.md §2) The preheader in which to
    build constant [v] for the current block, or None to build it in place:
    outside a loop, or when the preheader has no room left for another
    ([built] has the constants it already has). *)
let hoist_to s built v =
  match Hashtbl.find_opt s.homes s.cur with
  | Some pre when not (Hashtbl.mem built (pre, v)) -> (
    match Hashtbl.find s.room pre with
    | Some room when List.length (Tbl.list s.pending pre) >= room -> None
    | _ -> Some pre)
  | x -> x

(** An operand in a register: zero for 0, otherwise li into a fresh temp
    (at -O, in the loop's preheader). *)
let const s v =
  match hoist_to s s.consts v with
  | None ->
    let t = tmp s in
    op s ("li `d0, " ^ i64 v) [ t ] [];
    t
  | Some pre ->
    (match Hashtbl.find_opt s.consts (pre, v) with
     | Some t -> t
     | None ->
       let t = tmp s in
       Hashtbl.replace s.consts (pre, v) t;
       Tbl.push s.pending pre (v, t);
       t)

(** A floating-point register that holds the real whose bits are v: like
    [const], built before the loop at -O. *)
let fconst s v =
  match hoist_to s s.fconsts v with
  | None ->
    let t = ftmp s in
    let asm, src = fconst_asm v in
    op s asm [ t ] src;
    t
  | Some pre ->
    (match Hashtbl.find_opt s.fconsts (pre, v) with
     | Some t -> t
     | None ->
       let t = ftmp s in
       Hashtbl.replace s.fconsts (pre, v) t;
       Tbl.push s.pending pre (v, t);
       t)

let reg s = function
  | Temp t when s.f.fregs && isf s t ->
    (* a real's bits, moved across *)
    let x = tmp s in
    op s "fmv.x.d `d0, `s0" [ x ] [ t ];
    x
  | Temp t -> t
  | Imm 0L -> zero
  | Imm v -> const s v

let to_ s d = function Imm v -> op s ("li `d0, " ^ i64 v) [ d ] [] | Temp t -> mv s d t

(** An operand in a floating-point register. *)
let freg s = function
  | Imm v -> fconst s v
  | Temp t when isf s t -> t
  | Temp t ->
    let x = ftmp s in
    op s "fmv.d.x `d0, `s0" [ x ] [ t ];
    x

(** [make r] writes a register of the class [real]; d gets its value, moved
    across if d is of the other class. *)
let into s d real make =
  if isf s d = real then make d
  else begin
    let r = if real then ftmp s else tmp s in
    make r;
    op s (if real then "fmv.x.d `d0, `s0" else "fmv.d.x `d0, `s0") [ d ] [ r ]
  end

(** d := o, whatever the classes of d and o. *)
let move_to s d o =
  if not s.f.fregs then to_ s d o
  else if isf s d then (
    match o with
    | Imm v ->
      let asm, src = fconst_asm v in
      op s asm [ d ] src
    | Temp t when isf s t ->
      if d <> t then emit s (Move { asm = "fmv.d `d0, `s0"; dst = d; src = t })
    | Temp t -> op s "fmv.d.x `d0, `s0" [ d ] [ t ])
  else
    match o with
    | Temp t when isf s t -> op s "fmv.x.d `d0, `s0" [ d ] [ t ]
    | _ -> to_ s d o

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

let rec quad s q =
  match q with
  | Bin { dst; op = op_; a; b } when real_result op_ || real_operands op_ -> fbinop s dst op_ a b
  | Bin { dst; op = op_; a; b } ->
    if s.f.fregs && isf s dst then
      into s dst false (fun r -> quad s (Bin { dst = r; op = op_; a; b }))
    else binop s dst op_ a b
  | Copy { dst; src } -> move_to s dst src
  | Load { dst; base; off; width = 8 } when s.f.fregs && isf s dst -> load s "fld" dst base off
  | Store { base; off; src = Temp t; width = _ } when s.f.fregs && isf s t ->
    store s "fsd" t base off
  | Load { dst; base; off; width } when s.f.fregs && isf s dst ->
    into s dst false (fun r -> quad s (Load { dst = r; base; off; width }))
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
  | Call { dst; fn; args = xs; link } -> call s dst fn xs link
  | Check { code; rel; a; b } ->
    let ra = reg s a in
    let rb = reg s b in
    (* [call], not [j]: the runtime is after all the text, maybe past the ±1 MiB of [j];
       [__rt_error] never returns, so [ra] may go *)
    op s (Printf.sprintf "%s `s0, `s1, 1f\n    call __rt_error%d\n1:" (branch rel) code)
      [] [ ra; rb ]
  | Phi _ -> failwith "φ reached instruction selection"

(* d := fn(args), with the static link [link] for a nested routine.  A call
   is one instruction that reads the argument registers it uses and defines
   every caller-saved register. *)
and call s dst fn xs link =
  let reals, real_res = sig_of s.fsig fn (List.length xs) in
  let places = arg_places reals in
  (* past the eighth of a class: at sp, sp+8, ..., before the registers are filled *)
  List.iter2
    (fun a (stack, k) ->
      if stack then quad s (Store { base = sp; off = Int64.of_int (8 * k); src = a; width = 8 }))
    xs places;
  let regs =
    List.filter_map
      (fun (a, r, (stack, k)) ->
        if stack then None
        else begin
          let reg = List.nth (if r then fargs else args) k in
          move_to s reg a;
          Some reg
        end)
      (zip3 xs reals places)
  in
  let used = regs @ (match link with Some lk -> to_ s t2 lk; [ t2 ] | None -> []) in
  (* -O: jal (±1 MiB) to a routine of this module that is not exported *)
  let near = match s.tune with Some t -> List.mem fn t.near | None -> false in
  let clobbered = caller @ (if s.fpu then ftemps @ fargs else []) in
  op s ((if near then "jal " else "call ") ^ fn) clobbered used;
  let ret = if List.mem_assoc fn s.fsig && real_res then List.hd fargs else List.hd args in
  Option.iter (fun d -> move_to s d (Temp ret)) dst

let term s t nxt here =
  let f = s.f in
  match t with
  | Jump { target } ->
    if Some target <> nxt then
      let l = block_label f target in
      op s ~jumps:[ l ] ("j " ^ l) [] []
  | Branch { rel; a; b; then_; else_ } ->
    let rel, th, el =
      (* fall into then, or (-O) jump to the colder then: branch on the negation *)
      if Some then_ = nxt || (Some else_ <> nxt && Layout.IS.mem here s.flip) then
        (negate rel, else_, then_)
      else (rel, then_, else_)
    in
    let ra = reg s a in
    let rb = reg s b in
    let lt = block_label f th and le = block_label f el in
    let fall = if Some el = nxt then le else lt ^ ".f" ^ string_of_int s.count in
    if s.long then
      op s ~jumps:[ lt; fall ]
        (Printf.sprintf "%s `s0, `s1, 1f\n    j %s\n1:" (branch (negate rel)) lt) [] [ ra; rb ]
    else op s ~jumps:[ lt; fall ] (Printf.sprintf "%s `s0, `s1, %s" (branch rel) lt) [] [ ra; rb ];
    if Some el <> nxt then begin
      emit s (Label { asm = fall ^ ":"; label = fall });
      op s ~jumps:[ le ] ("j " ^ le) [] []
    end
  | Ret { value } ->
    let ret =
      match List.assoc_opt f.name s.fsig with Some (_, true) -> List.hd fargs | _ -> List.hd args
    in
    Option.iter (fun v -> move_to s ret v) value;
    if s.framed then List.iter (fun (r, t) -> mv s r t) s.saves;
    let src = (if value <> None then [ ret ] else []) @ List.map fst s.saves in
    op s ~jumps:[] "ret" [] src

(* The order of the blocks: Cfg.layout, or at -O the rotated layout with
   the branches it flips; shrink-wrapped (doc/21-backopt.md §3), the entry,
   the frameless return, then the rest. *)
let block_order s =
  let f = s.f in
  let order =
    match s.tune with
    | None -> Cfg.layout f
    | Some tune ->
      let order, flip = Layout.rotated_layout f in
      s.flip <- flip;
      if tune.hoist then begin
        let homes, room = Layout.hoist_homes f tune.saved in
        s.homes <- homes;
        s.room <- room
      end;
      order
  in
  match shrink_wrap s with
  | None -> order
  | Some w ->
    let x =
      match (block f f.entry).term with
      | Branch r -> if r.else_ = w then r.then_ else r.else_
      | _ -> assert false
    in
    f.entry :: x :: List.filter (fun b -> b <> f.entry && b <> x) order

(* The entry: callee-saved registers into temps (not before a shrink-wrapped
   frame), then the parameters and the static link. *)
let entry s =
  let f = s.f in
  emit s (Label { asm = f.name ^ ":"; label = f.name });
  List.iter
    (fun r ->
      let t = if r >= 32 then ftmp s else tmp s in
      s.saves <- s.saves @ [ (r, t) ];
      if shrink_wrap s = None then mv s t r)
    s.callee_saved;
  let reals, _ = sig_of s.fsig f.name (List.length f.params) in
  let places = zip3 f.params reals (arg_places reals) in
  (* the first eight of each class arrive in registers *)
  List.iter
    (fun (p, real, (stack, k)) ->
      if not stack then move_to s p (Temp (List.nth (if real then fargs else args) k)))
    places;
  (* the caller stored the ones past the eighth of a class at its sp: our fp *)
  List.iter
    (fun (p, _, (stack, k)) ->
      if stack then quad s (Load { dst = p; base = fp; off = Int64.of_int (8 * k); width = 8 }))
    places;
  Option.iter (fun l -> mv s l t2) f.link

(* The blocks in [order].  The result maps the position of each preheader's
   jump to the preheader, for the hoisted constants. *)
let select_blocks s order =
  let f = s.f in
  let pres = Hashtbl.fold (fun _ p acc -> Layout.IS.add p acc) s.homes Layout.IS.empty in
  let at = Hashtbl.create 8 in
  let rec go = function
    | [] -> ()
    | b :: rest ->
      let nxt = match rest with n :: _ -> Some n | [] -> None in
      let blk = block f b in
      let lab = block_label f b in
      emit s (Label { asm = lab ^ ":"; label = lab });
      if Some b = shrink_wrap s then begin
        (* the frame is set up here (emit) *)
        let fl = Layout.frame_label f in
        emit s (Label { asm = fl ^ ":"; label = fl });
        s.framed <- true;
        List.iter (fun (r, x) -> mv s x r) s.saves
      end;
      s.cur <- b;
      List.iter (quad s) blk.body;
      if Layout.IS.mem b pres then Hashtbl.replace at s.count b;
      term s blk.term nxt b;
      go rest
  in
  go order;
  at

(* The routine's instructions: its entry, then its blocks in layout order,
   with the hoisted constants before each preheader's jump. *)
let run s =
  let f = s.f in
  let order = block_order s in
  entry s;
  let at = select_blocks s order in
  let out = List.rev s.out in
  let hoisted k =
    match Hashtbl.find_opt at k with
    | Some p ->
      List.rev_map
        (fun (v, t) ->
          if Hashtbl.mem f.freal t then begin
            let asm, src = fconst_asm v in
            oper asm [ t ] src
          end
          else oper ("li `d0, " ^ i64 v) [ t ] [])
        (Tbl.list s.pending p)
    | None -> []
  in
  List.concat (List.mapi (fun k i -> hoisted k @ [ i ]) out) @ hoisted (List.length out)

let selector ~long (f : function_) callee_saved tune fsig =
  f.freal <- (if f.fregs then Fclass.real_temps f fsig else Hashtbl.create 1);
  let fpu = uses_reals f fsig in
  let callee_saved = if fpu then callee_saved else List.filter (fun r -> r < 32) callee_saved in
  { f; out = []; count = 0; callee_saved; saves = []; long; tune; flip = Layout.IS.empty;
    homes = Hashtbl.create 1; room = Hashtbl.create 1; cur = -1;
    framed = (match tune with Some t -> t.Target.wrap = None | None -> true);
    consts = Hashtbl.create 8; pending = Hashtbl.create 8; fsig; fpu; fconsts = Hashtbl.create 8 }

(** Short conditional branches, unless that gives more than 900 instructions. *)
let select ?(fsig = []) (f : function_) (callee_saved : int list) tune : instr list =
  let out = run (selector ~long:false f callee_saved tune fsig) in
  if List.length out > 900 then run (selector ~long:true f callee_saved tune fsig) else out

(** With every conditional branch long (target/riscv64.py:
    [Selector(f, callee_saved, True).run()]). *)
let select_long ?(fsig = []) (f : function_) (callee_saved : int list) tune : instr list =
  run (selector ~long:true f callee_saved tune fsig)
