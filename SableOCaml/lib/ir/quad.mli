(** Quad IR: three-address code in a control-flow graph of basic blocks
    (Sable/sable/quad.py).

    Every operand is an atom, a temp or an immediate.  Every block ends in
    exactly one terminator, and a [Branch] names both of its targets.
    Immediates and load/store offsets are [int64] (values are 64-bit two's
    complement, as on RV64; Python's offsets are unbounded); temps, block
    ids, slot ids and sizes are [int]s.

    Instructions are variants with inline records whose fields are mutable:
    the passes rewrite instructions in place, as Python's do, and compare
    them by physical identity ([==]; Python's are [eq=False] dataclasses). *)

(** A temp: below [phys] a machine register, above it a virtual register. *)
type temp = int

(** A block's number in its function. *)
type block_id = int

(** A frame slot's number in its module. *)
type slot_id = int

(** An operand: a temp or a 64-bit immediate. *)
type operand = Temp of temp | Imm of int64

(** The constructors are in the order of Python's [Op] enum: polymorphic
    comparison of ops orders them as Python's enum does, so do not reorder. *)
type op =
  | ADD | SUB | MUL | DIV | REM | AND | OR | XOR | SHL | SHR | SAR
  | EQ | NE | LT | LE | GT | GE | LTU | LEU | GTU | GEU
  (** reals: the operands and the result are bit patterns of doubles *)
  | FADD | FSUB | FMUL | FDIV | FEQ | FLT | FLE | FNEG | FABS | FSQRT | I2F | F2I | F2B | B2F

(** Every op, in the order of the type. *)
val all_ops : op list

(** How the op is written in dumps and in the Quad JSON: [+], [div], [<=u]... *)
val spelling : op -> string

(** The op written this way, if any (the inverse of [spelling]). *)
val op_of_spelling : string -> op option

(** The comparisons, EQ to GEU. *)
val rels : op list

(** Whether the op is a comparison. *)
val is_rel : op -> bool

(** The opposite comparison ([a < b] becomes [a >= b]); [Invalid_argument]
    for an arithmetic op. *)
val negate : op -> op

(** The comparison with its operands exchanged ([a < b] becomes [b > a]). *)
val swap : op -> op

(** 1 for true, 0 for false. *)
val of_bool : bool -> int64

(** The meaning of every binary operator, as RV64 computes it: division by
    zero gives -1, the remainder of a division by zero the dividend, shifts
    use the low 6 bits. *)
val evaluate : op -> int64 -> int64 -> int64

(** {1 Reals} *)

(** One operand (the second is [Imm 0]). *)
val is_unary : op -> bool

(** The result is a real. *)
val real_result : op -> bool

(** The operands are reals. *)
val real_operands : op -> bool

(** Every NaN an operator makes. *)
val nan_bits : int64

(** The double whose bits these are. *)
val to_real : int64 -> float

(** The bits of a double; every NaN is [nan_bits]. *)
val real_bits : float -> int64

(** f2i: the double truncated; outside the 64-bit integers (or a NaN), the
    smallest integer. *)
val real_to_int : float -> int64

(** A real constant as Python's repr writes the double. *)
val show_real : int64 -> string

(** {1 Instructions and functions} *)

(** A φ: its arguments are ordered like a Python dict (predecessor -> value). *)
type phi = {
  mutable dst : temp;  (** the temp the φ defines *)
  mutable args : (block_id * operand) list;  (** predecessor -> the value on that edge *)
}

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

(** How a block ends: a conditional branch, a jump or a return. *)
type term =
  | Branch of { mutable rel : op; mutable a : operand; mutable b : operand;
                mutable then_ : block_id; mutable else_ : block_id }
  | Jump of { mutable target : block_id }
  | Ret of { mutable value : operand option }

(** A basic block: its φs, its straight-line body and its terminator.  Made by
    [new_block] (or the front end's lowering), mutated by every pass. *)
type block = {
  id : block_id;
  mutable phis : phi list;  (** at the top, in order; empty before SSA and after its destruction *)
  mutable body : quad list;
  mutable term : term;
}

(** A frame slot: a variable that lives in memory. *)
type slot = {
  size : int;  (** bytes *)
  align : int;  (** bytes, a power of two *)
  name : string;  (** the variable's source name, for the dumps *)
}

(** A routine: its parameters, static link, blocks and frame slots.  Built by
    the front end's lowering, then rewritten in place by the passes. *)
type function_ = {
  name : string;  (** the assembly label *)
  mutable params : temp list;  (** the temps that receive the arguments, in order *)
  mutable link : temp option;  (** the temp that receives the static link of a nested routine *)
  mutable entry : block_id;
  blocks : (block_id, block) Ordered_table.t;  (** in the order they were made *)
  slots : (slot_id, slot) Ordered_table.t;
  mutable next_temp : int;  (** the next temp [new_temp] gives *)
  mutable next_block : int;  (** the next id [new_block] gives *)
  mutable has_calls : bool;  (** the routine calls another (set by the lowering) *)
  loop_depth : (block_id, int) Hashtbl.t;  (** loop nesting of each preheader (Forest), else 0 *)
  mutable fregs : bool;  (** the module uses reals: temps 32..63 are FP registers *)
  mutable freal : (temp, unit) Hashtbl.t;  (** the virtual temps in FP registers *)
}

(** The temps below this are machine registers: 64 with [fregs], else 32. *)
val phys : function_ -> int

(** Which arguments are reals, and whether the result is one. *)
type fsig = bool list * bool

(** Static data: a variable of the program or a unit, or a constant. *)
type data = {
  label : string;  (** the assembly label *)
  size : int;  (** bytes *)
  align : int;  (** bytes, a power of two *)
  init : string option;  (** None: zero-initialised (.bss) *)
  readonly : bool;
}

(** A program or a unit: its routines and data. *)
type module_ = {
  mutable functions : function_ list;  (** inlining and the like add or remove routines *)
  data : data list;
  main : string;  (** the label of the program's entry routine *)
  exports : string list;  (** labels made .globl (a unit's interface and its init), in order *)
  mutable fsig : (string * fsig) list;  (** the routines with a real parameter or result *)
}

(** {1 Constructors} *)

(** A function with no blocks and no slots yet. *)
val mk_function :
  ?link:temp option -> ?has_calls:bool -> ?fregs:bool -> name:string -> params:temp list ->
  entry:block_id -> next_temp:int -> next_block:int -> unit -> function_

(** A temp not used in the function yet. *)
val new_temp : function_ -> temp

(** A new empty block (ending in [ret]), added last to [f.blocks]. *)
val new_block : function_ -> block

(** The block with this id; [Not_found] if there is none. *)
val block : function_ -> block_id -> block

(** The blocks, in the order of [f.blocks]. *)
val blocks : function_ -> block list

(** {1 Utilities} *)

(** The distinct targets of a terminator, then first. *)
val successors : term -> block_id list

(** Predecessors of every block, in the order of [f.blocks]. *)
val predecessors : function_ -> (block_id, block_id list) Hashtbl.t

(** The operands an instruction reads, in order (a base address as a temp). *)
val operands : quad -> operand list

(** The operands a terminator reads. *)
val term_operands : term -> operand list

(** The temps an instruction reads. *)
val uses : quad -> temp list

(** The temps a terminator reads. *)
val term_uses : term -> temp list

(** The temps an instruction writes (none or one). *)
val defs : quad -> temp list

(** Replace every operand x by f x, in place.  A base address must stay a
    temp: where f gives an immediate for one, the base is left as it was. *)
val map_operands : (operand -> operand) -> quad -> unit

(** Replace every operand x of a terminator by f x, in place. *)
val map_term_operands : (operand -> operand) -> term -> unit

(** A fresh instruction with the same fields, to be changed apart from the
    original (Python's [copy.copy]). *)
val copy_quad : quad -> quad

(** A fresh terminator with the same fields. *)
val copy_term : term -> term

(** No effect but defining its destination: may be removed if unused, moved if invariant. *)
val is_pure : quad -> bool

(** {1 φ arguments, ordered like a Python dict} *)

(** The value a φ takes on the edge from this predecessor. *)
val phi_get : phi -> block_id -> operand

(** [p.args[k] = v]: a new predecessor goes last. *)
val phi_set : phi -> block_id -> operand -> unit

(** Forget the argument of this predecessor. *)
val phi_remove : phi -> block_id -> unit

(** {1 Printing, as Python's [str]} *)

(** A temp as %n, an immediate as its value. *)
val show_operand : operand -> string

(** One instruction, as the dumps print it. With [reals] (the temps that hold
    reals) and [fsig], real constants are shown as reals. *)
val show_quad : ?reals:(temp -> bool) -> ?fsig:(string * fsig) list -> quad -> string

(** One terminator, as the dumps print it; [real_ret]: the value returned is a real. *)
val show_term : ?real_ret:bool -> term -> string

(** A whole function: its blocks, φs, instructions and terminators. *)
val show_function :
  ?reals:(temp -> bool) -> ?fsig:(string * fsig) list -> ?real_ret:bool -> function_ -> string
