(* AArch64 (ARMv8-A, Linux): registers, instruction selection, frames (port
   of Sable/sable/target/aarch64.py).

   Temp 0 is xzr and temp n is x(n-1). Arguments x0..x7, the result in x0,
   the static link in x18; x8..x15 and x18 are caller-saved temps, x19..x28
   callee-saved; x16 builds large frame offsets and is never a colour; x29
   is the frame pointer, x30 the link register. 27 colours, K = 9..27. *)

open Sable_ir
open Quad
open Assem
module C = Common

let x n = n + 1
let regs = Array.of_list ("xzr" :: List.init 31 (Printf.sprintf "x%d"))
let wregs = Array.of_list ("wzr" :: List.init 31 (Printf.sprintf "w%d"))
let fp = x 29

let cond = function
  | EQ -> "eq" | NE -> "ne" | LT -> "lt" | GE -> "ge" | LE -> "le" | GT -> "gt"
  | LTU -> "lo" | GEU -> "hs" | LEU -> "ls" | GTU -> "hi"
  | o -> invalid_arg ("cond " ^ spelling o)

let alu = function
  | ADD -> "add" | SUB -> "sub" | MUL -> "mul" | AND -> "and" | OR -> "orr" | XOR -> "eor"
  | SHL -> "lsl" | SHR -> "lsr" | SAR -> "asr"
  | o -> invalid_arg ("alu " ^ spelling o)

let is_logical o = o = AND || o = OR || o = XOR
let is_shift o = o = SHL || o = SHR || o = SAR

(** An add/sub/cmp immediate: 12 bits, unsigned. *)
let fits_arith v = Int64.compare v 0L >= 0 && Int64.compare v 4096L < 0

let fits_arith_i v = 0 <= v && v < 4096

let ( >>> ) = Int64.shift_right_logical
let ( <<< ) a n = if n >= 64 then 0L else Int64.shift_left a n
let ( &&& ) = Int64.logand
let ( ||| ) = Int64.logor

(** Whether [v] is a bitmask immediate: a pattern of 2, 4, ..., 64 bits
    repeated across the register, each a rotated run of ones. *)
let logical_imm v =
  let u = v in
  if u = 0L || u = -1L then false
  else
    let rec sizes size =
      if size > 64 then false
      else
        let m = if size = 64 then -1L else Int64.sub (1L <<< size) 1L in
        let e = u &&& m in
        let rec all i = i >= 64 || ((u >>> i) &&& m = e && all (i + size)) in
        if all 0 then begin
          let rec rots r =
            if r >= size then false
            else
              let rot = ((e >>> r) ||| (e <<< (size - r))) &&& m in
              if rot &&& Int64.add rot 1L = 0L then true else rots (r + 1)
          in
          rots 0
        end
        else sizes (size * 2)
    in
    sizes 2

(** [v] into register [d]: one mov if one instruction does it, else movz (or
    movn when most of the 16-bit halves are all ones) and movk for the rest. *)
let mov_imm ?(d = "`d0") (v : int64) =
  let halves = List.init 4 (fun i -> Int64.to_int ((v >>> (16 * i)) &&& 0xFFFFL)) in
  let h i = List.nth halves i in
  let nz = List.filter (fun i -> h i <> 0) [ 0; 1; 2; 3 ] in
  let nf = List.filter (fun i -> h i <> 0xFFFF) [ 0; 1; 2; 3 ] in
  let small_pos = Int64.compare v 0L >= 0 && Int64.compare v 65536L < 0 in
  let small_neg = Int64.compare v (-65536L) >= 0 && Int64.compare v 0L < 0 in
  if (List.length nz <= 1 && small_pos) || (List.length nf <= 1 && small_neg) then
    [ Printf.sprintf "mov %s, #%Ld" d v ]
  else
    let shift i = if i <> 0 then Printf.sprintf ", lsl #%d" (16 * i) else "" in
    let first, rest =
      if List.length nf < List.length nz then
        let first = List.hd nf in
        (Printf.sprintf "movn %s, #%d%s" d (lnot (h first) land 0xFFFF) (shift first), List.tl nf)
      else
        let first = List.hd nz in
        (Printf.sprintf "movz %s, #%d%s" d (h first) (shift first), List.tl nz)
    in
    first :: List.map (fun i -> Printf.sprintf "movk %s, #%d%s" d (h i) (shift i)) rest

let li (s : C.sel) d v = C.op s (String.concat "\n    " (mov_imm v)) [ d ] []

(** An operand as the first register of an immediate form, where register 31
    means sp, not xzr: so never the zero register. *)
let rn s = function Imm v -> C.const s v | Temp t -> t

(** An argument past the eighth into the outgoing area: sp is not a temp, so
    it is written into the template. *)
let store_arg (s : C.sel) off a =
  let r = C.reg s a in
  if off < 32768 then C.op s (Printf.sprintf "str `s0, [sp, #%d]" off) [] [ r ]
  else
    C.op s (String.concat "\n    " (mov_imm ~d:"x16" (Int64.of_int off)) ^ "\n    add x16, sp, x16\n    str `s0, [x16]") [] [ r ]

(** The load and store mnemonics that take offset [o] as an immediate. *)
let address o w =
  if 0 <= o && o < 4096 * w && o mod w = 0 then Some ("ldr", "str")
  else if -256 <= o && o < 256 then Some ("ldur", "stur")
  else None

(* a quad's offset, which may be past 63 bits *)
let address_l o w =
  if Int64.compare (-256L) o <= 0 && Int64.compare o (Int64.of_int (4096 * w)) < 0 then address (Int64.to_int o) w
  else None

(** cmp a, b, with an immediate on the right when there is one. *)
let cmp s r a b =
  let r, a, b = match a, b with Imm _, Temp _ -> (swap r, b, a) | _ -> (r, a, b) in
  let ra =
    match b with
    | Imm v when fits_arith v || fits_arith (Int64.neg v) -> rn s a
    | _ -> C.reg s a
  in
  match b with
  | Imm v when fits_arith v -> (Printf.sprintf "cmp `s0, #%Ld" v, [ ra ], r)
  | Imm v when fits_arith (Int64.neg v) -> (Printf.sprintf "cmn `s0, #%Ld" (Int64.neg v), [ ra ], r)
  | _ ->
    let rb = C.reg s b in
    ("cmp `s0, `s1", [ ra; rb ], r)

(* The conditions of the real comparisons on fcmp's flags, and their
   negations, true when the operands are unordered: not (a < b) is pl. *)
let fcond = function FEQ -> "eq" | FLT -> "mi" | FLE -> "ls" | o -> invalid_arg ("fcond " ^ spelling o)
let not_fcond = function FEQ -> "ne" | FLT -> "pl" | FLE -> "hi" | o -> invalid_arg ("not_fcond " ^ spelling o)

(* How often each temp of the routine is read, the real comparisons of the
   block that are selected with their test, and those of them seen so far
   (aarch64.py Selector.counts, fusable, fused). *)
let counts : (int, int) Hashtbl.t = Hashtbl.create 64
let fusable : (int, unit) Hashtbl.t = Hashtbl.create 8
let fused : (int, op * operand * operand) Hashtbl.t = Hashtbl.create 8

(* The real comparisons of blk whose one use is a test against 0 right after
   them: by the check that follows, or by the block's branch when the
   comparison is its last quad. Each is selected with its test, fcmp and
   b.cond on the flags, without cset and cmp. *)
let fused_compares (s : C.sel) (blk : block) =
  Hashtbl.reset fusable;
  let tests d = function
    | `Q (Check { rel = EQ | NE; a = Temp t; b = Imm 0L; _ }) | `T (Branch { rel = EQ | NE; a = Temp t; b = Imm 0L; _ }) -> t = d
    | _ -> false
  in
  let rec go = function
    | [] -> ()
    | q :: rest ->
      (match q with
       | Bin { dst; op = FEQ | FLT | FLE; _ }
         when Option.value (Hashtbl.find_opt counts dst) ~default:0 = 1
              && tests dst (match rest with n :: _ -> `Q n | [] -> `T blk.term)
              && s.C.f.fregs && not (C.isf s dst) ->
         Hashtbl.replace fusable dst ()
       | _ -> ());
      go rest
  in
  go blk.body

(* For a r b that tests a fused comparison against 0: fcmp and the condition
   under which a r b holds. *)
let test s r a b =
  match (r, a, b) with
  | (EQ | NE), Temp t, Imm 0L when Hashtbl.mem fused t ->
    let op_, x, y = Hashtbl.find fused t in
    Hashtbl.remove fused t;
    let c = if r = NE then fcond op_ else not_fcond op_ in
    let rx = C.freg s x in
    let ry = C.freg s y in
    Some ("fcmp `s0, `s1\n    b." ^ c, [ rx; ry ])
  | _ -> None

let branch s r a b target jumps =
  match test s r a b with
  | Some (text, src) -> C.op s ~jumps (Printf.sprintf "%s %s" text target) [] src
  | None ->
  let text, src, r = cmp s r a b in
  C.op s ~jumps (Printf.sprintf "%s\n    b.%s %s" text (cond r) target) [] src

(** RV64's division: x div 0 = -1, INT_MIN div -1 = INT_MIN (sdiv's own). *)
let div s d a b =
  match b with
  | Imm 0L -> li s d (-1L)
  | Imm _ ->
    let ra = C.reg s a in
    let rb = C.reg s b in
    C.op s "sdiv `d0, `s0, `s1" [ d ] [ ra; rb ]
  | Temp bt ->
    (* cmp first: d0 may share a register with s1, which sdiv overwrites *)
    let ra = C.reg s a in
    C.op s "cmp `s1, #0\n    sdiv `d0, `s0, `s1\n    csinv `d0, `d0, xzr, ne" [ d ] [ ra; bt ]

(** RV64's remainder: x rem 0 = x, INT_MIN rem -1 = 0: sdiv and msub. *)
let rem s d a b =
  match b with
  | Imm 0L -> C.to_ s d a
  | _ ->
    let ra = C.reg s a in
    let rb = C.reg s b in
    let q = C.tmp s in
    C.op s "sdiv `d0, `s0, `s1" [ q ] [ ra; rb ];
    C.op s "msub `d0, `s0, `s1, `s2" [ d ] [ q; rb; ra ]

let binop s d op_ a b =
  let a, b =
    match a, b with
    | Imm _, Temp _ when List.mem op_ [ ADD; AND; OR; XOR; MUL; EQ; NE ] -> (b, a)
    | _ -> (a, b)
  in
  if is_rel op_ then begin
    let text, src, r = cmp s op_ a b in
    C.op s (Printf.sprintf "%s\n    cset `d0, %s" text (cond r)) [ d ] src
  end
  else if op_ = DIV then div s d a b
  else if op_ = REM then rem s d a b
  else
    let generic () = let ra = C.reg s a in let rb = C.reg s b in C.op s (alu op_ ^ " `d0, `s0, `s1") [ d ] [ ra; rb ] in
    match b with
    | Imm v ->
      let arith () =
        let v = if op_ = SUB then Int64.neg v else v in
        if fits_arith v then (C.op s (Printf.sprintf "add `d0, `s0, #%Ld" v) [ d ] [ rn s a ]; true)
        else if fits_arith (Int64.neg v) then (C.op s (Printf.sprintf "sub `d0, `s0, #%Ld" (Int64.neg v)) [ d ] [ rn s a ]; true)
        else false
      in
      if (op_ = ADD || op_ = SUB) && arith () then ()
      else if is_shift op_ then C.op s (Printf.sprintf "%s `d0, `s0, #%Ld" (alu op_) (v &&& 63L)) [ d ] [ C.reg s a ]
      else if is_logical op_ && logical_imm v then C.op s (Printf.sprintf "%s `d0, `s0, #0x%Lx" (alu op_) v) [ d ] [ C.reg s a ]
      else generic ()
    | Temp _ -> generic ()

(* Reals (doc/23-real.md): the double registers d0..d31. *)

(* The temp of register dn. *)
let dreg n = 32 + n

(* A real constant into `d0: zero from xzr, the others from the literal pool. *)
let fconst_asm v =
  if v = 0L then ("fmov `d0, xzr", [])
  else begin
    let n = C.literal v in
    (Printf.sprintf "adrp x16, %s\n    ldr `d0, [x16, :lo12:%s]" n n, [])
  end

(* 64 bits between the register files: fmov either way. *)
let cross _ = "fmov `d0, `s0"

(* A real operator into d. *)
let fbinop (s : C.sel) d op_ a b =
  match op_ with
  | FADD | FSUB | FMUL | FDIV ->
    let ins = match op_ with FADD -> "fadd" | FSUB -> "fsub" | FMUL -> "fmul" | _ -> "fdiv" in
    C.into s d true (fun r ->
        let ra = C.freg s a in
        let rb = C.freg s b in
        C.op s (ins ^ " `d0, `s0, `s1") [ r ] [ ra; rb ])
  | FEQ | FLT | FLE when Hashtbl.mem fusable d ->
    Hashtbl.replace fused d (op_, a, b) (* selected with the test that follows (test) *)
  | FEQ | FLT | FLE ->
    C.into s d false (fun r ->
        let ra = C.freg s a in
        let rb = C.freg s b in
        C.op s ("fcmp `s0, `s1\n    cset `d0, " ^ fcond op_) [ r ] [ ra; rb ])
  | FNEG | FABS | FSQRT ->
    let ins = match op_ with FNEG -> "fneg" | FABS -> "fabs" | _ -> "fsqrt" in
    C.into s d true (fun r ->
        let ra = C.freg s a in
        C.op s (ins ^ " `d0, `s0") [ r ] [ ra ])
  | I2F ->
    C.into s d true (fun r ->
        let ra = C.reg s a in
        C.op s "scvtf `d0, `s0" [ r ] [ ra ])
  | F2I ->
    C.into s d false (fun r ->
        let ra = C.freg s a in
        C.op s "fcvtzs `d0, `s0" [ r ] [ ra ])
  | _ -> invalid_arg "fbinop"

(* A real from b + o into d. *)
let fload (s : C.sel) d b o =
  match address_l o 8 with
  | Some (l, _) -> C.op s (Printf.sprintf "%s `d0, [`s0, #%Ld]" l o) [ d ] [ b ]
  | None ->
    let t = C.reg s (Imm o) in
    C.op s "ldr `d0, [`s0, `s1]" [ d ] [ b; t ]

(* The real in sr to b + o. *)
let fstore (s : C.sel) sr b o =
  match address_l o 8 with
  | Some (_, st) -> C.op s (Printf.sprintf "%s `s0, [`s1, #%Ld]" st o) [] [ sr; b ]
  | None ->
    let t = C.reg s (Imm o) in
    C.op s "str `s0, [`s1, `s2]" [] [ sr; b; t ]

let quad (s : C.sel) q =
  match q with
  | Bin { dst; op = op_; a; b } -> binop s dst op_ a b
  | Copy { dst; src } -> C.to_ s dst src
  | Load { dst; base; off; width } -> (
    let ins, r = if width = 1 then ("ldrb", "`d0.w") else ("ldr", "`d0") in
    match address_l off width with
    | Some (l, _) -> C.op s (Printf.sprintf "%s %s, [`s0, #%Ld]" (Target.replace_all ins "ldr" l) r off) [ dst ] [ base ]
    | None ->
      let t = C.reg s (Imm off) in
      C.op s (Printf.sprintf "%s %s, [`s0, `s1]" ins r) [ dst ] [ base; t ])
  | Store { base; off; src; width } -> (
    let ins, r = if width = 1 then ("strb", "`s0.w") else ("str", "`s0") in
    let sr = C.reg s src in
    match address_l off width with
    | Some (_, st) -> C.op s (Printf.sprintf "%s %s, [`s1, #%Ld]" (Target.replace_all ins "str" st) r off) [] [ sr; base ]
    | None ->
      let t = C.reg s (Imm off) in
      C.op s (Printf.sprintf "%s %s, [`s1, `s2]" ins r) [] [ sr; base; t ])
  | FrameAddr { dst; slot; base } -> (
    let base = match base with None -> fp | Some b -> b in
    match slot with
    | None -> C.op s "add `d0, `s0, #0" [ dst ] [ base ]
    | Some sl -> C.op s ~slot:sl "add `d0, `s0, {off}" [ dst ] [ base ])
  | Addr { dst; sym } -> C.op s (Printf.sprintf "adrp `d0, %s\n    add `d0, `d0, :lo12:%s" sym sym) [ dst ] []
  | Call { dst; fn; args; link } -> C.call s dst fn args link
  | Check { code; rel; a; b } ->
    (* the check holds: over the [b]; it fails: to the runtime, never to return.
       [b] (±128 MiB), not [b.cond] (±1 MiB): the runtime is after all the text *)
    (match test s rel a b with
     | Some (text, src) -> C.op s (Printf.sprintf "%s 1f\n    b __rt_error%d\n1:" text code) [] src
     | None ->
       let text, src, r = cmp s rel a b in
       C.op s (Printf.sprintf "%s\n    b.%s 1f\n    b __rt_error%d\n1:" text (cond r) code) [] src)
  | Phi _ -> failwith "φ reached instruction selection"

(** Fill in a frame slot's offset (negative: slots are below fp). *)
let frame_offset text off =
  let movx16 () = String.concat "\n    " (mov_imm ~d:"x16" (Int64.of_int off)) in
  if String.length text >= 4 && String.sub text 0 4 = "add " then begin
    assert (text = "add `d0, `s0, {off}");
    if fits_arith_i off then Printf.sprintf "add `d0, `s0, #%d" off
    else if fits_arith_i (-off) then Printf.sprintf "sub `d0, `s0, #%d" (-off)
    else movx16 () ^ "\n    add `d0, `s0, x16"
  end
  else
    let ins = match String.index_opt text ' ' with Some i -> String.sub text 0 i | None -> text in
    if 0 <= off && (if ins = "ldrb" || ins = "strb" then off < 4096 else off < 32768 && off mod 8 = 0) then
      Target.replace_all text "{off}" ("#" ^ string_of_int off)
    else if -256 <= off && off < 256 then
      let ins' = Target.replace_all (Target.replace_all ins "ldr" "ldur") "str" "stur" in
      Target.replace_all (Target.replace_first text ins ins') "{off}" ("#" ^ string_of_int off)
    else movx16 () ^ "\n    " ^ Target.replace_all text "{off}" "x16"

let rec target : Target.t =
  { machine = Aarch64;
    regs;
    wide = [ ('w', wregs) ];
    zero = Some 0;
    fp;
    args = List.init 8 x;
    ret = x 0;
    link = x 18;
    temps = List.init 8 (fun i -> x (i + 8)) @ [ x 18 ];
    callee = List.init 10 (fun i -> x (i + 19));
    kmin = 9;
    k_reason = "x0..x7 are needed for every call";
    naive_scratch = [ x 9; x 10; x 11 ];
    move_asm = "mov `d0, `s0";
    fnames = Array.init 32 (Printf.sprintf "d%d");
    fargs = List.init 8 dreg;
    ftemps = List.init 16 (fun i -> dreg (i + 16));
    fcallee = List.init 8 (fun i -> dreg (i + 8));
    fmove_asm = "fmov `d0, `s0";
    fnaive_scratch = [ dreg 16; dreg 17; dreg 18 ];
    prelude = [ "    .text" ];
    format = (fun phys colour i -> Target.generic_format target phys colour i);
    select =
      (fun fsig f callee_saved _long tune ->
        let fpu, callee_saved = C.prepare f callee_saved fsig in
        Hashtbl.reset counts;
        Hashtbl.reset fused;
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
                call_asm = (fun fn -> "bl " ^ fn); jump_asm = (fun l -> "b " ^ l); quad; branch;
                fsig; fpu; fconsts = Hashtbl.create 8; fconst_asm; cross; fbinop; fload; fstore;
                start_block = fused_compares });
    out_of_reach = (fun _ _ _ -> false);
    remat = Target.remat_with ~fp:fp ~remat_ops:[ "mov"; "movz"; "movn"; "adrp" ] ~frame_ops:[ "add" ];
    remat_size = Target.lines_size;
    spill_load = (fun r slot _ -> oper ~slot "ldr `d0, [`s0, {off}]" [ r ] [ fp ]);
    spill_store = (fun r slot _ -> oper ~slot "str `s0, [`s1, {off}]" [] [ r; fp ]);
    emit_function =
      (fun globl _light f code colour offsets ->
        (* x29 is the stack pointer at entry, the return address at fp-8, the
           caller's fp at fp-16, the slots below *)
        let prologue size =
          [ "    stp x29, x30, [sp, #-16]!"; "    add x29, sp, #16" ]
          @
          if size > 16 then
            if fits_arith_i (size - 16) then [ Printf.sprintf "    sub sp, sp, #%d" (size - 16) ]
            else List.map (fun l -> "    " ^ l) (mov_imm ~d:"x16" (Int64.of_int (size - 16))) @ [ "    sub sp, sp, x16" ]
          else []
        in
        Common.emit_function target ~p2align:2 ~call:"bl " ~prologue
          ~epilogue:[ "    sub sp, x29, #16"; "    ldp x29, x30, [sp], #16" ] ~frame_offset globl f code colour offsets) }
