(* Quad IR: three-address code in a control-flow graph of basic blocks.
   A port of Sable/sable/quad.py.

   Python counterpart: Sable/sable/quad.py.
   Book: Sable/doc/03-quad.md.

   Every operand is an atom, a temp or an immediate.  Every block ends in
   exactly one terminator, and a Branch names both of its targets.

   Immediates are [int64]: values are 64-bit two's complement, as on RV64.
   Load and store offsets are [int64] too: Python's are unbounded, and an
   array's lower bound times its element size can pass OCaml's 63 bits.
   Temps, block ids, slot ids and sizes are OCaml [int]s.

   Instructions are variants with inline records whose fields are mutable,
   since the Python passes update instructions in place.  Instructions are
   compared by physical identity (Python uses [eq=False] dataclasses). *)

type temp = int
type block_id = int
type slot_id = int

type operand = Temp of temp | Imm of int64

type op =
  | ADD | SUB | MUL | DIV | REM | AND | OR | XOR | SHL | SHR | SAR
  | EQ | NE | LT | LE | GT | GE | LTU | LEU | GTU | GEU
  (* reals: the operands and the result are bit patterns of doubles *)
  | FADD | FSUB | FMUL | FDIV | FEQ | FLT | FLE | FNEG | FABS | FSQRT | I2F | F2I | F2B | B2F

let all_ops =
  [ ADD; SUB; MUL; DIV; REM; AND; OR; XOR; SHL; SHR; SAR;
    EQ; NE; LT; LE; GT; GE; LTU; LEU; GTU; GEU;
    FADD; FSUB; FMUL; FDIV; FEQ; FLT; FLE; FNEG; FABS; FSQRT; I2F; F2I; F2B; B2F ]

(* How an op is written in dumps and in the JSON. *)
let spelling = function
  | ADD -> "+"
  | SUB -> "-"
  | MUL -> "*"
  | DIV -> "div"
  | REM -> "rem"
  | AND -> "and"
  | OR -> "or"
  | XOR -> "xor"
  | SHL -> "shl"
  | SHR -> "shr"
  | SAR -> "sar"
  | EQ -> "=="
  | NE -> "!="
  | LT -> "<"
  | LE -> "<="
  | GT -> ">"
  | GE -> ">="
  | LTU -> "<u"
  | LEU -> "<=u"
  | GTU -> ">u"
  | GEU -> ">=u"
  | FADD -> "f+"
  | FSUB -> "f-"
  | FMUL -> "f*"
  | FDIV -> "f/"
  | FEQ -> "f=="
  | FLT -> "f<"
  | FLE -> "f<="
  | FNEG -> "fneg"
  | FABS -> "fabs"
  | FSQRT -> "fsqrt"
  | I2F -> "i2f"
  | F2I -> "f2i"
  | F2B -> "fbits"
  | B2F -> "bitsf"

(* The operators that take one operand (the second is Imm 0). *)
let is_unary = function
  | FNEG | FABS | FSQRT | I2F | F2I | F2B | B2F -> true
  | _ -> false

(* The operators whose result is a real. *)
let real_result = function
  | FADD | FSUB | FMUL | FDIV | FNEG | FABS | FSQRT | I2F | B2F -> true
  | _ -> false

(* The operators whose operands are reals. *)
let real_operands = function
  | FADD | FSUB | FMUL | FDIV | FEQ | FLT | FLE | FNEG | FABS | FSQRT | F2I | F2B -> true
  | _ -> false

(* The bits of the one NaN every real operation gives (Python's float('nan')). *)
let nan_bits = 0x7FF8000000000000L

(* A real from its bits, and back; every NaN becomes [nan_bits]. *)
let to_real v = Int64.float_of_bits v
let real_bits x = if Float.is_nan x then nan_bits else Int64.bits_of_float x

(* f2i: x truncated; outside the 64-bit integers (or NaN), the smallest integer. *)
let real_to_int x =
  if not (-9223372036854775808.0 <= x && x < 9223372036854775808.0) then Int64.min_int
  else Int64.of_float (Float.trunc x)

(* A real operator on operand bits; a comparison gives 0 or 1. *)
let evaluate_real op a b =
  let x = to_real a and y = to_real b in
  let of_bool c = if c then 1L else 0L in
  match op with
  | FADD -> real_bits (x +. y)
  | FSUB -> real_bits (x -. y)
  | FMUL -> real_bits (x *. y)
  | FDIV -> real_bits (x /. y)
  | FEQ -> of_bool (x = y)
  | FLT -> of_bool (x < y)
  | FLE -> of_bool (x <= y)
  | FNEG -> real_bits (-. x)
  | FABS -> real_bits (Float.abs x)
  | FSQRT -> real_bits (Float.sqrt x)
  | I2F -> real_bits (Int64.to_float a)
  | F2I -> real_to_int x
  | F2B | B2F -> a
  | _ -> invalid_arg "Quad.evaluate_real"

(* A real operand in a dump: as Python's repr writes the double. *)
let show_real v = Pyfloat.repr (to_real v)

let op_of_spelling s = List.find_opt (fun o -> spelling o = s) all_ops

let rels = [ EQ; NE; LT; LE; GT; GE; LTU; LEU; GTU; GEU ]
let is_rel o = List.mem o rels

(* The comparison that is true exactly when [o] is false. *)
let negate = function
  | EQ -> NE
  | NE -> EQ
  | LT -> GE
  | GE -> LT
  | LE -> GT
  | GT -> LE
  | LTU -> GEU
  | GEU -> LTU
  | LEU -> GTU
  | GTU -> LEU
  | o -> invalid_arg ("Quad.negate " ^ spelling o)

(* The comparison with its operands exchanged. *)
let swap = function
  | EQ -> EQ
  | NE -> NE
  | LT -> GT
  | GT -> LT
  | LE -> GE
  | GE -> LE
  | LTU -> GTU
  | GTU -> LTU
  | LEU -> GEU
  | GEU -> LEU
  | o -> invalid_arg ("Quad.swap " ^ spelling o)

let of_bool b = if b then 1L else 0L

(** The meaning of every binary operator, as RV64 computes it. *)
let evaluate op (a : int64) (b : int64) : int64 =
  if real_result op || real_operands op then evaluate_real op a b else
  match op with
  | ADD -> Int64.add a b
  | SUB -> Int64.sub a b
  | MUL -> Int64.mul a b
  | DIV ->
    if b = 0L then -1L
    else if a = Int64.min_int && b = -1L then a
    else Int64.div a b
  | REM ->
    if b = 0L then a
    else if a = Int64.min_int && b = -1L then 0L
    else Int64.rem a b
  | AND -> Int64.logand a b
  | OR -> Int64.logor a b
  | XOR -> Int64.logxor a b
  | SHL -> Int64.shift_left a (Int64.to_int b land 63)
  | SHR -> Int64.shift_right_logical a (Int64.to_int b land 63)
  | SAR -> Int64.shift_right a (Int64.to_int b land 63)
  | EQ -> of_bool (a = b)
  | NE -> of_bool (a <> b)
  | LT -> of_bool (Int64.compare a b < 0)
  | LE -> of_bool (Int64.compare a b <= 0)
  | GT -> of_bool (Int64.compare a b > 0)
  | GE -> of_bool (Int64.compare a b >= 0)
  | LTU -> of_bool (Int64.unsigned_compare a b < 0)
  | LEU -> of_bool (Int64.unsigned_compare a b <= 0)
  | GTU -> of_bool (Int64.unsigned_compare a b > 0)
  | GEU -> of_bool (Int64.unsigned_compare a b >= 0)
  | _ -> invalid_arg "Quad.evaluate"

(* Instructions, blocks, functions and modules. *)

(** A φ: its arguments are ordered like a Python dict (predecessor -> value). *)
type phi = { mutable pdst : temp; mutable pargs : (block_id * operand) list }

type quad =
  | Bin of { mutable dst : temp; mutable op : op; mutable a : operand; mutable b : operand }
  | Copy of { mutable dst : temp; mutable src : operand }
  | Load of { mutable dst : temp; mutable base : temp; mutable off : int64; mutable width : int }
  | Store of {
      mutable base : temp;
      mutable off : int64;
      mutable src : operand;
      mutable width : int;
    }
  (** The address of a frame slot.  With [base] None, of the current frame;
      otherwise [base] holds the frame pointer of an enclosing routine.
      With [slot] None, the frame pointer itself. *)
  | FrameAddr of { mutable dst : temp; mutable slot : slot_id option; mutable base : temp option }
  | Addr of { mutable dst : temp; mutable sym : string }
  | Call of { mutable dst : temp option; mutable fn : string; mutable args : operand list;
              mutable link : operand option }
  (** Trap with run-time error [code] unless [a rel b]. *)
  | Check of { mutable code : int; mutable rel : op; mutable a : operand; mutable b : operand }
  | Phi of phi

type term =
  | Branch of { mutable rel : op; mutable a : operand; mutable b : operand;
                mutable then_ : block_id; mutable else_ : block_id }
  | Jump of { mutable target : block_id }
  | Ret of { mutable value : operand option }

type block = {
  id : block_id;
  mutable phis : phi list;
  mutable body : quad list;
  mutable term : term;
}

type slot = { size : int; align : int; name : string }

type function_ = {
  name : string;
  mutable params : temp list;
  mutable link : temp option;
  mutable entry : block_id;
  blocks : (block_id, block) Ordered_table.t;
  slots : (slot_id, slot) Ordered_table.t;
  mutable next_temp : int;
  mutable next_block : int;
  mutable has_calls : bool;
  loop_depth : (block_id, int) Hashtbl.t;
  (* the module uses reals: temps 32..63 are the floating-point registers, and
     virtual temps start at 64 (doc/23-real.md) *)
  mutable fregs : bool;
  (* the virtual temps that selection put in floating-point registers (fclass) *)
  mutable freal : (temp, unit) Hashtbl.t;
}

(* The temps below this are machine registers. *)
let phys f = if f.fregs then 64 else 32

(* Which arguments of a routine are reals, and whether its result is one. *)
type fsig = bool list * bool

type data = {
  label : string;
  dsize : int;
  dalign : int;
  init : string option;  (** None: zero-initialised (.bss) *)
  readonly : bool;
}

type module_ = {
  mutable functions : function_ list;
  data : data list;
  main : string;
  exports : string list;  (** labels made .globl (a unit's interface and its init), in order *)
  mutable fsig : (string * fsig) list;  (** the routines with a real parameter or result *)
}

(* Building functions and blocks. *)

let mk_block id = { id; phis = []; body = []; term = Ret { value = None } }

let mk_function ?(link = None) ?(has_calls = false) ?(fregs = false) ~name ~params ~entry
    ~next_temp ~next_block () =
  { name; params; link; entry; blocks = Ordered_table.create ();
    slots = Ordered_table.create (); next_temp; next_block; has_calls;
    loop_depth = Hashtbl.create 16; fregs; freal = Hashtbl.create 1 }

let new_temp f =
  let t = f.next_temp in
  f.next_temp <- t + 1;
  t

let new_block f =
  let b = mk_block f.next_block in
  f.next_block <- f.next_block + 1;
  Ordered_table.replace f.blocks b.id b;
  b

let block f id = Ordered_table.find f.blocks id
let blocks f = Ordered_table.values f.blocks

(* Questions about instructions: successors, uses, definitions. *)

let successors = function
  | Branch { then_; else_; _ } -> if then_ <> else_ then [ then_; else_ ] else [ then_ ]
  | Jump { target } -> [ target ]
  | Ret _ -> []

(** Predecessors of every block, in the order of [f.blocks]. *)
let predecessors f : (block_id, block_id list) Hashtbl.t =
  let preds = Hashtbl.create 16 in
  let bs = blocks f in
  List.iter (fun b -> Hashtbl.replace preds b.id []) bs;
  List.iter (fun b -> List.iter (fun s -> Tbl.push preds s b.id) (successors b.term)) bs;
  Hashtbl.filter_map_inplace (fun _ l -> Some (List.rev l)) preds;
  preds

let operands = function
  | Bin { a; b; _ } | Check { a; b; _ } -> [ a; b ]
  | Copy { src; _ } -> [ src ]
  | Load { base; _ } -> [ Temp base ]
  | Store { base; src; _ } -> [ Temp base; src ]
  | FrameAddr { base; _ } -> (match base with None -> [] | Some b -> [ Temp b ])
  | Addr _ -> []
  | Call { args; link; _ } -> args @ (match link with None -> [] | Some l -> [ l ])
  | Phi p -> List.map snd p.pargs

let term_operands = function
  | Branch { a; b; _ } -> [ a; b ]
  | Jump _ -> []
  | Ret { value } -> (match value with None -> [] | Some v -> [ v ])

let temps_of ops = List.filter_map (function Temp t -> Some t | Imm _ -> None) ops
let uses q = temps_of (operands q)
let term_uses t = temps_of (term_operands t)

let defs = function
  | Bin { dst; _ } | Copy { dst; _ } | Load { dst; _ } | FrameAddr { dst; _ } | Addr { dst; _ } ->
    [ dst ]
  | Phi p -> [ p.pdst ]
  | Call { dst; _ } -> (match dst with None -> [] | Some d -> [ d ])
  | Store _ | Check _ -> []

(** Replace every operand x by f x, in place.  A base address must stay a
    temp: where f gives an immediate for one, the base is left as it was. *)
let map_operands f q =
  let base t = match f (Temp t) with Temp r -> r | Imm _ -> t in
  (* f is applied to the operands in order, a before b *)
  match q with
  | Bin r ->
      let a = f r.a in
      let b = f r.b in
      r.a <- a;
      r.b <- b
  | Check r ->
      let a = f r.a in
      let b = f r.b in
      r.a <- a;
      r.b <- b
  | Copy r -> r.src <- f r.src
  | Load r -> r.base <- base r.base
  | Store r ->
      let b = base r.base in
      let s = f r.src in
      r.base <- b;
      r.src <- s
  | FrameAddr ({ base = Some b; _ } as r) -> r.base <- Some (base b)
  | FrameAddr _ | Addr _ -> ()
  | Call r ->
    r.args <- List.map f r.args;
    (match r.link with Some l -> r.link <- Some (f l) | None -> ())
  | Phi p -> p.pargs <- List.map (fun (k, v) -> (k, f v)) p.pargs

let map_term_operands f t =
  match t with
  | Branch r ->
      let a = f r.a in
      let b = f r.b in
      r.a <- a;
      r.b <- b
  | Jump _ -> ()
  | Ret ({ value = Some v } as r) -> r.value <- Some (f v)
  | Ret _ -> ()

(** A fresh instruction with the same fields, to be changed apart from the
    original (a call too: the inliner copies the calls of the routine it
    inlines; doc/21-backopt.md §5). *)
let copy_quad = function
  | Bin r -> Bin { r with dst = r.dst }
  | Copy r -> Copy { r with dst = r.dst }
  | Load r -> Load { r with dst = r.dst }
  | Store r -> Store { r with base = r.base }
  | Check r -> Check { r with code = r.code }
  | Addr r -> Addr { r with dst = r.dst }
  | FrameAddr r -> FrameAddr { r with dst = r.dst }
  | Call r -> Call { r with dst = r.dst }
  | Phi p -> Phi { p with pdst = p.pdst }

let copy_term = function
  | Branch r -> Branch { r with rel = r.rel }
  | Jump { target } -> Jump { target }
  | Ret { value } -> Ret { value }

(** No effect but defining its destination: may be removed if unused, moved if invariant. *)
let is_pure = function
  | Bin _ | Copy _ | FrameAddr _ | Addr _ | Phi _ -> true
  | Load _ | Store _ | Call _ | Check _ -> false

(* Small helpers on φ arguments (ordered like a Python dict). *)
let phi_get p k = List.assoc k p.pargs

let phi_set p k v =
  if List.mem_assoc k p.pargs then
    p.pargs <- List.map (fun (k', v') -> (k', if k' = k then v else v')) p.pargs
  else p.pargs <- p.pargs @ [ (k, v) ]

let phi_remove p k = p.pargs <- List.remove_assoc k p.pargs

(* Printing, as Python's str does. *)

let show_operand = function Imm v -> Int64.to_string v | Temp t -> "%" ^ string_of_int t

let show_phi show_arg pdst pargs =
  let arg (k, v) = Printf.sprintf "B%d: %s" k (show_arg v) in
  Printf.sprintf "%%%d = \xcf\x86(%s)" pdst (String.concat ", " (List.map arg pargs))

let show_call show_args dst fn link =
  let lk = match link with None -> "" | Some l -> " link " ^ show_operand l in
  let call = Printf.sprintf "call %s(%s)%s" fn (String.concat ", " show_args) lk in
  match dst with None -> call | Some d -> Printf.sprintf "%%%d = %s" d call

(* A constant that is a real, shown as a real. *)
let show_real_operand o = match o with Imm v -> show_real v | Temp t -> "%" ^ string_of_int t

(* The quads whose constants are reals ([show_quad]); None for the others. *)
let show_real_quad is_real fsig q =
  let r = show_real_operand in
  let has_signature fn = match fsig with Some l -> List.mem_assoc fn l | None -> false in
  match q with
  | Copy { dst; src = Imm _ as x } when is_real dst -> Some (Printf.sprintf "%%%d = %s" dst (r x))
  | Call { dst; fn; args; link } when has_signature fn ->
      let sg, _ = List.assoc fn (Option.get fsig) in
      let rec zip a b = match a, b with x :: a, y :: b -> (x, y) :: zip a b | _ -> [] in
      let shown = List.map (fun (a, real) -> if real then r a else show_operand a) (zip args sg) in
      Some (show_call shown dst fn link)
  | Phi { pdst; pargs } when is_real pdst -> Some (show_phi r pdst pargs)
  | _ -> None

(* [reals] (the temps that hold reals, [Fclass]) and [fsig] show the
   constants that are reals as reals: copied into a real temp, passed as a
   real argument, returned as a real result. *)
let show_quad ?reals ?fsig q =
  let s = show_operand in
  let r = show_real_operand in
  let real_quad =
    match reals with None -> None | Some is_real -> show_real_quad is_real fsig q
  in
  match real_quad with
  | Some x -> x
  | None -> (
      match q with
      | Bin { dst; op; a; _ } when is_unary op ->
          Printf.sprintf "%%%d = %s %s" dst (spelling op)
            (match a with Imm _ when real_operands op -> r a | _ -> s a)
      | Bin { dst; op; a; b } when real_operands op ->
          Printf.sprintf "%%%d = %s %s %s" dst (r a) (spelling op) (r b)
      | Bin { dst; op; a; b } -> Printf.sprintf "%%%d = %s %s %s" dst (s a) (spelling op) (s b)
      | Copy { dst; src } -> Printf.sprintf "%%%d = %s" dst (s src)
      | Load { dst; base; off; width } ->
          Printf.sprintf "%%%d = load%d [%%%d + %Ld]" dst width base off
      | Store { base; off; src; width } ->
          Printf.sprintf "store%d [%%%d + %Ld] = %s" width base off (s src)
      | FrameAddr { dst; slot; base } ->
          let where = match base with None -> "fp" | Some b -> "%" ^ string_of_int b in
          Printf.sprintf "%%%d = frameaddr %s" dst where
          ^ (match slot with None -> "" | Some sl -> Printf.sprintf " slot%d" sl)
      | Addr { dst; sym } -> Printf.sprintf "%%%d = addr %s" dst sym
      | Call { dst; fn; args; link } -> show_call (List.map s args) dst fn link
      | Check { code; rel; a; b } ->
          Printf.sprintf "check%d %s %s %s" code (s a) (spelling rel) (s b)
      | Phi { pdst; pargs } -> show_phi s pdst pargs)

let show_term ?(real_ret = false) t =
  let s = show_operand in
  match t with
  | Branch { rel; a; b; then_; else_ } ->
    Printf.sprintf "if %s %s %s goto B%d else B%d" (s a) (spelling rel) (s b) then_ else_
  | Jump { target } -> Printf.sprintf "jump B%d" target
  | Ret { value = None } -> "ret"
  | Ret { value = Some (Imm v) } when real_ret -> "ret " ^ show_real v
  | Ret { value = Some v } -> "ret " ^ s v

let show_function ?reals ?fsig ?(real_ret = false) f =
  let buf = Buffer.create 1024 in
  let temp t = "%" ^ string_of_int t in
  Printf.bprintf buf "function %s(%s)" f.name (String.concat ", " (List.map temp f.params));
  Option.iter (Printf.bprintf buf " link %%%d") f.link;
  List.iter
    (fun b ->
      Printf.bprintf buf "\nB%d:" b.id;
      let line x = Printf.bprintf buf "\n    %s" x in
      List.iter (fun p -> line (show_quad ?reals ?fsig (Phi p))) b.phis;
      List.iter (fun q -> line (show_quad ?reals ?fsig q)) b.body;
      line (show_term ~real_ret b.term))
    (blocks f);
  Buffer.contents buf
