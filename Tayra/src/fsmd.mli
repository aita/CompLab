(** The finite-state machine with datapath: one state per control step of
    every block, plus [IDLE] and [DONE], which the Verilog writer adds.

    What a state computes is a graph of combinational nodes over registers,
    unit outputs, memory read data and stream inputs; the Verilog writer
    turns each node into one named wire. In each state the machine
    presents inputs to the units it uses, requests memory ports, may
    handshake on streams (at most once per stream; while any of them is
    not ready the whole machine stalls, and no handshake completes), writes
    registers at the end of the state, and picks the next state. *)

(** A combinational node. Widths are explicit; signedness is a property of
    the operation ([signed] for comparisons, [>>], extensions), not of the
    wire. *)
type node =
  | N_const of int * int                 (** width, value *)
  | N_reg of int
  | N_fu of int * int                    (** unit, output (a divider: 0 quotient, 1 remainder) *)
  | N_mem of int * int                   (** memory, port: the read data *)
  | N_stream of int                      (** an input stream's data *)
  | N_param of int                       (** a scalar input port (read in IDLE only) *)
  | N_bin of Cdfg.binop * bool * int * node * node  (** op, operands signed?, result width *)
  | N_not of int * node
  | N_ext of bool * int * int * node     (** source signed?, source width, result width *)
  | N_mux of int * node * node * node    (** width, 1-bit condition, then, else *)

(** The inputs a unit gets in a state; [sel] picks the operation
    (add: 0 add, 1 sub; comparator: 0 eq, 1 ne, 2 lt, 3 le). *)
type fu_input = { fu : int; a : node; b : node; sel : int }

(** A memory port request; [write] is the data and the predicate. *)
type mem_req = { mem : int; port : int; addr : node; write : (node * node option) option }

(** How a state ends. *)
type next = Goto of int | If of node * int * int | Finish of node option

(** One state. [sets] are register writes at the end of the state, each
    with an optional 1-bit guard. *)
type state = {
  sid : int;
  label : string;                        (** "B2.1": block 2, step 1 *)
  sets : (int * node * node option) list;
  fu_in : fu_input list;
  mem_reqs : mem_req list;
  recvs : (int * node option) list;      (** stream, predicate *)
  sends : (int * node * node option) list;  (** stream, data, predicate *)
  next : next;
}

(** The machine. [params] are loaded into their registers on [start]. *)
type t = {
  name : string;
  states : state array;
  entry : int;
  regs : Bind.reg array;
  fus : Bind.fu array;
  params : (int * node) list;            (** (register, value loaded on start) *)
  func : Cdfg.func;
}

(** Builds the machine for a scheduled and bound function. *)
val build : Cdfg.func -> Sched.t -> Bind.t -> t

(** The width of a node. *)
val width : t -> node -> int

(** The width of a unit's output. *)
val fu_out_width : Bind.fu -> int -> int

(** Every memory port in use, as (memory, port). *)
val ports : t -> (int * int) list

(** A short listing of the states. *)
val to_string : t -> string
