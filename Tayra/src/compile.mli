(** The compiler's stages as single calls. *)

(** The cleaned-up CDFG of a checked program: unroll, lower (inlining),
    clean up. *)
val cdfg : Tast.program -> Cdfg.func

(** Everything from the CDFG to the machine. *)
type hw = { g : Cdfg.func; sched : Sched.t; bind : Bind.t; fsmd : Fsmd.t }

(** Schedules, binds and builds the machine ([config] defaults to
    [Sched.default_config]). *)
val hardware : ?config:Sched.config -> Tast.program -> hw
