(** Lowering: the typed tree of the top-level function (already unrolled) to
    a CDFG in SSA form.

    Calls are inlined here: a callee's parameters become writes of its
    variables, and its array and stream parameters are bound to the
    caller's. Arrays become memories; an array partitioned with
    [#pragma tayra partition] becomes one memory per bank, or a set of SSA
    variables when each bank holds one element. An access whose bank is
    known at compile time goes to that bank only; otherwise it reads every
    bank and selects, or writes every bank under a predicate. *)

(** The CDFG of the program's top-level function. *)
val program : Tast.program -> Cdfg.func

(** [locate dims part flat]: the bank and the address in the bank of the
    element at row-major index [flat]. *)
val locate : int list -> Tast.partition option -> int -> int * int

(** The number of banks and the depth of each. *)
val bank_shape : int list -> Tast.partition option -> int * int
