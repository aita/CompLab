(** A builder for SSA basic blocks, after Braun et al., "Simple and
    Efficient Construction of Static Single Assignment Form" (CC 2013).

    Variables are keys; [write] records a key's value at the end of the
    current block and [read] finds it, placing phis where paths join. A
    block is sealed once all its predecessors are known; reads in an
    unsealed block (a loop header) leave incomplete phis that sealing fills
    in. Trivial phis are replaced on the fly.

    [emit] folds an operation whose operands are all constants into a
    constant; constants live in the entry block, one per value and type. *)

(** A variable: a scalar, an element of an array split into registers, or a
    temporary of [&&], [||] and [?:]. *)
type key = Kvar of int | Kelem of int * int | Ktmp of int

(** The state of one function's construction. *)
type t

(** A new builder; the entry block is current and sealed. *)
val create : unit -> t

(** The current block's id. *)
val current : t -> int

(** Makes a block current. *)
val switch : t -> int -> unit

(** A new, unsealed block. *)
val new_block : t -> int

(** Seals a block: its predecessors are all known. *)
val seal : t -> int -> unit

(** Ends the current block; records it as a predecessor of the targets. *)
val terminate : t -> Cdfg.term -> unit

(** Records loop information on a block. *)
val set_loop : t -> int -> Cdfg.loop_info -> unit

(** A fresh temporary key. *)
val fresh_tmp : t -> key

(** [write b key v]: the key holds [v] at the end of the current block. *)
val write : t -> key -> Cdfg.value -> unit

(** The key's value in the current block; [(width, signed)] types a phi. *)
val read : t -> key -> int * bool -> Cdfg.value

(** A constant of the given width and signedness (normalized). *)
val const : t -> int -> int * bool -> Cdfg.value

(** The value of a constant value, if it is one. *)
val const_of : t -> Cdfg.value -> int option

(** Emits an operation with a result of the given type into the current
    block, or returns the folded constant. *)
val emit : t -> Cdfg.op -> int * bool -> Cdfg.value

(** Emits an operation without a result ([Store], [Send]). *)
val emit_effect : t -> Cdfg.op -> unit

(** The blocks, with replaced phis resolved, indexed by id. *)
val finish : t -> Cdfg.block array
