(** The C reference: the same source compiled by clang 18 and run, as a
    second check of Tayra's meaning of C ([-std=c23 -fwrapv] and undefined
    behaviour trapped by [-fsanitize=undefined -fsanitize-trap=undefined]).

    A generated [main] includes the source, calls the top-level function on
    each test's inputs and prints what [Interp.show_output] prints, after a
    [== test K] line. *)

(** The C driver for the tests (one list of inputs per test). *)
val driver : source:string -> Tast.func -> Interp.input list list -> string

(** Compiles the driver with clang (the include directory holds [tayra.h])
    and runs it with standard input from /dev/null; [Ok output], or
    [Error message] when clang or the program fails. *)
val run :
  include_dir:string -> workdir:string -> source:string -> Tast.func ->
  Interp.input list list -> (string, string) result
