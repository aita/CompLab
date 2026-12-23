(** A cycle-accurate interpreter of the FSMD, with the meaning the Verilog
    writer gives it: every node is a wire of its width (values are bit
    patterns), registers and memory reads change at the end of a cycle, the
    multiplier is a pipeline, the divider runs the same restoring steps as
    [tayra_div], and a state with a pending handshake stalls. Input streams
    are always valid while they have data, output streams always ready.

    It sits between the CDFG interpreter and iverilog: when they disagree,
    it tells whether the machine or its Verilog is wrong. *)

(** The output and the number of cycles from [start] to [done], as the test
    bench counts them. [Failure] when the machine runs past the limit. *)
val run : ?limit:int -> Fsmd.t -> Interp.input list -> Interp.output * int
