(** The compiler's stages as single calls. *)

(** Whether [cdfg] narrows bit widths ([Bitwidth]); on by default. *)
val narrowing : bool ref

(** The cleaned-up CDFG of a checked program: unroll, lower (inlining),
    clean up, if-convert, rotate pipelined loops, narrow. *)
val cdfg : Tast.program -> Cdfg.func

(** Everything from the CDFG to the machine. *)
type hw = { g : Cdfg.func; sched : Sched.t; bind : Bind.t; fsmd : Fsmd.t }

(** Schedules, binds and builds the machine ([config] defaults to
    [Sched.default_config]). *)
val hardware : ?config:Sched.config -> Tast.program -> hw
