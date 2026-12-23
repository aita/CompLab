(** Loop unrolling on the typed tree, before the CDFG is built.

    A loop with [#pragma tayra unroll] becomes one copy of its body per
    iteration, each after [Decl_var (i, Const c)]; with [factor=k] the loop
    stays, with k copies of the body per iteration and the left-over
    iterations unrolled after it. Either way the trip count must be known at
    compile time. Constants flow from an outer unrolled loop into the bounds
    of an inner one: a variable declared with a constant initializer and
    never assigned counts as a constant. *)

(** Unrolls every loop that asks for it, in every function. *)
val program : Tast.program -> Tast.program

(** The counter values of a canonical loop whose bounds are constant under
    the given constants (variable id to value), or [None]. *)
val trip_values : (int, int) Hashtbl.t -> Tast.for_loop -> int list option
