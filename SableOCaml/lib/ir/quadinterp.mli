(** An interpreter for Quad IR, before or after SSA (Sable/sable/quadinterp.py
    and the run-time library of runtime.py).

    It is the reference the optimisations are tested against.  φ-functions
    are evaluated at the entry of their block, all at once, with the values
    on the edge just taken.  Values are [int64]. *)

(** How the program stopped. *)
type ending =
  | Exited of int  (** returned from the main routine (0), halt(n), or a run-time error n *)
  | Fault of string  (** a bad address or a stack overflow: the machine code gets SIGSEGV *)
  | Out_of_fuel  (** stopped after [fuel] steps (Python's OutOfFuel) *)

(** What a run gives. *)
type outcome = {
  output : string;  (** what the program wrote, up to where it stopped *)
  steps : int;
  ending : ending;
}

(** Run the main routine of the module, with [stdin] as its input, for at
    most [fuel] steps (default 50 000 000).  An instruction that should not
    be there (a φ in a block body, an undefined temp, an unknown run-time
    routine) raises [Failure]. *)
val run : ?stdin:string -> ?fuel:int -> Quad.module_ -> outcome

(** The exit status of the machine code: the program's own, -11 for a fault
    (SIGSEGV), 124 when it ran out of fuel (as a time-out). *)
val exit_code : ending -> int

(** Offsets of slots below the frame pointer (ra and the old fp take 16
    bytes), and the size of the frame: the slots and, below them, at the
    stack pointer, the outgoing arguments past the eighth. *)
val frame_layout : Quad.function_ -> (Quad.slot_id * int) list * int
