(** The control/data-flow graph: basic blocks of SSA instructions.

    A value has a width and a signedness; signedness matters only where the
    operation reads it ([Lt], [Le], [Shr], [Div], [Mod], [Ext]). Each
    operation computes modulo 2^width of its destination. Operations here
    never trap: what C leaves undefined has a fixed hardware answer
    ([x / 0 = 0], [x % 0 = x], a shift by the width or more gives 0 or the
    sign), because after if-conversion an operation may run on a path where
    C would not run it. *)

(** An SSA value. *)
type value = { id : int; width : int; signed : bool }

(** Binary operators. Comparisons give a 1-bit value; [>] and [>=] are
    written with the operands swapped. *)
type binop = Add | Sub | Mul | Div | Mod | Shl | Shr | And | Or | Xor | Eq | Ne | Lt | Le

(** Operations. [Store], [Send] and [Recv] may carry a predicate (after
    if-conversion): they act only when it is non-zero. *)
type op =
  | Const of int
  | Param of int                        (** the scalar argument at this position *)
  | Bin of binop * value * value
  | Not of value                        (** bitwise complement *)
  | Ext of value                        (** resize: sign- or zero-extend by the source, or cut *)
  | Mux of value * value * value        (** [c ? a : b] *)
  | Load of int * value                 (** memory id, address *)
  | Store of int * value * value * value option   (** memory, address, data, predicate *)
  | Recv of int * value option          (** stream id, predicate *)
  | Send of int * value * value option
  | Phi of (int * value) list           (** (predecessor block id, value) *)

(** An instruction; [dst] is [None] for [Store] and [Send]. *)
type instr = { dst : value option; op : op }

(** How a block ends. *)
type term = Jump of int | Branch of value * int * int | Return of value option

(** What the source said about the loop whose header this block is. *)
type loop_info = { pipeline : int option; trip : int option; max_trip : int option }

(** A basic block. Phis come first in [instrs]. *)
type block = {
  bid : int;
  mutable instrs : instr list;
  mutable term : term;
  mutable preds : int list;
  mutable loop : loop_info option;
}

(** Where a memory comes from. [part] says how the array was split, so that
    a test bench can put each element in the right bank. *)
type origin = {
  array : string;                       (** the array's name in the source *)
  dims : int list;                      (** the array's dimensions *)
  part : Tast.partition option;
  bank : int;
}

(** What a memory is. *)
type mem_kind = Mem_arg | Mem_local | Mem_rom of int array

(** A memory: a RAM, a ROM, or the port of an external memory. *)
type mem = {
  mid : int;
  mname : string;                       (** a Verilog-friendly name, unique *)
  mwidth : int;
  msigned : bool;
  depth : int;
  kind : mem_kind;
  ports : int;
  origin : origin;
  written : bool;                       (** some [Store] writes it *)
}

(** A stream port. *)
type stream = { sid : int; sname : string; swidth : int; ssigned : bool; dir : Tast.dir }

(** A scalar parameter. *)
type param = { pname : string; pwidth : int; psigned : bool }

(** A function (after inlining, the whole design). [blocks.(i).bid = i]. *)
type func = {
  name : string;
  mutable blocks : block array;
  mutable entry : int;
  mutable mems : mem list;             (** unused local memories are dropped *)
  streams : stream list;
  params : param list;
  ret : (int * bool) option;            (** width and signedness of the result *)
  pragma : Tast.func_pragma;
  source : Tast.func;                   (** the top-level function, for its interface *)
}

(** The value operands of an operation. *)
val operands : op -> value list

(** The operation with each operand mapped. *)
val map_operands : (value -> value) -> op -> op

(** Whether an operation has an effect beyond its result. *)
val has_effect : op -> bool

(** The successors of a block. *)
val succs : block -> int list

(** A readable listing, one instruction per line. *)
val to_string : func -> string

(** Names of operators, for listings and reports. *)
val binop_name : binop -> string
