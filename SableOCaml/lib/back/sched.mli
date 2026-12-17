(** Instruction scheduling (-O only; doc/21-backopt.md §18).

    Python counterpart: Sable/sable/sched.py. *)

(** [schedule code target colour] list-schedules each straight-line run of the
    allocated [code] (RISC-V and AArch64; x86-64 code is returned unchanged).
    A run is reordered only if the latency model says the new order finishes
    sooner. Returns the code and the number of runs that were reordered. *)
val schedule :
  Assem.instr list -> Target.t -> (int, int) Hashtbl.t -> Assem.instr list * int
