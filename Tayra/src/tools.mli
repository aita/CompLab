(** The other tools: Verilator as a linter, yosys for cell counts. Both run
    with standard input from /dev/null in a scratch directory. *)

(** [verilator --lint-only -Wall] on the design; [Error] with the messages
    when there is any warning or error. *)
val lint : dir:string -> top:string -> string -> (unit, string) result

(** The cells after [synth -flatten] (yosys's generic gates), or [None]
    when yosys fails. *)
val cells : dir:string -> top:string -> string -> int option
