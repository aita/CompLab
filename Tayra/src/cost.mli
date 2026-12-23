(** The cost model (design §5): delays in ns and latencies in cycles. The
    numbers are rough ASIC-like guesses, for comparing schedules, not
    calibrated against any technology. *)

(** What an operation occupies while it runs. *)
type res =
  | R_add                    (** adder/subtracter *)
  | R_cmp                    (** comparator *)
  | R_mul                    (** pipelined multiplier *)
  | R_div                    (** sequential divider (also [%]) *)
  | R_port of int            (** a port of this memory *)
  | R_stream                 (** the stream handshake (one per cycle in all) *)

(** The resource an operation needs, if any. Bit operations, extensions,
    shifts and multiplexers are wiring and logic: none. *)
val resource : Cdfg.op -> res option

(** The name of a resource kind for directives and reports ([add], ...). *)
val res_name : res -> string

(** Cycles from issue until the result can be used: 0 for combinational
    operations, 1 for a RAM read, 2 for a multiplier (1 up to 16 bits), the
    width plus one for a divider. *)
val latency : Cdfg.instr -> int

(** Cycles the resource stays busy from issue: the latency for a divider,
    1 otherwise. *)
val busy : Cdfg.instr -> int

(** The combinational delay (ns) from the inputs to the output, for
    chaining; 0 for operations whose result is registered and for shifts by
    a constant ([is_const] tells which values are constants). *)
val delay : is_const:(Cdfg.value -> bool) -> Cdfg.instr -> float

(** The default clock period, 10 ns. *)
val default_clock : float
