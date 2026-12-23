(** Running a design with Icarus Verilog (iverilog 12, [-g2001]); the
    program runs with standard input from /dev/null. *)

(** What a simulation printed, without the [#cycles] lines, and the cycle
    count of each test. *)
type result = { text : string; cycles : int list }

(** Writes [design.v] and [tb.v] into [dir], compiles and runs them.
    [Error] carries iverilog's or vvp's messages. *)
val run : dir:string -> design:string -> tb:string -> (result, string) Stdlib.result
