(** An interpreter for the CDFG: runs the blocks with the operations of
    [Hwops], and gives the same kind of output as the reference interpreter,
    so the two can be compared. *)

(** Runs the function on the inputs of the top-level function's
    parameters. [Failure] when the fuel (block visits) runs out or a stream
    read finds no data. *)
val run : ?fuel:int -> Cdfg.func -> Interp.input list -> Interp.output

(** The initial contents of every memory for the inputs (array arguments
    split into banks, ROMs, zeros), indexed by memory id. Shared with the
    other simulators. *)
val initial_mems : Cdfg.func -> Interp.input list -> int array array

(** The output read back from final memory contents, a return value and the
    output streams' data. *)
val collect :
  Cdfg.func -> int array array -> int option -> (int * int list) list -> Interp.output
