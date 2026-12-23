(** The test bench for a generated module: it models the external memories
    (a read takes a cycle, a write lands at the end of the cycle), feeds the
    input streams and drains the output streams with pseudo-random gaps in
    [valid] and [ready] (so that stalls are exercised), runs every test,
    and prints what [Interp.show_output] prints, followed by a
    [#cycles N] line: the cycles from [start] to [done]. *)

(** The text of the test bench module [tb] for the tests (inputs per test). *)
val text : Fsmd.t -> Interp.input list list -> string
