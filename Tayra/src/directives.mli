(** Directives from the command line, applied to a checked program so that
    one source can be measured under several settings:

    - [loop=WORDS] replaces the directives of every loop that asks for
      pipelining ([loop=none] removes them): [loop=pipeline II=2],
      [loop=unroll factor=4];
    - [func=WORDS] adds a function directive to the top-level function:
      [func=resource mul=2], [func=clock ns=5], [func=partition variable=a cyclic factor=4];
    - [nopartition] drops the partitions of the top-level function. *)

(** A set of overrides. *)
type t = { loop : string list option; func : string list list; no_partition : bool }

(** No overrides. *)
val none : t

(** Adds one [--set] argument; [Diag.Error] when it is malformed. *)
val add : t -> string -> t

(** The program with the overrides applied. *)
val apply : t -> Tast.program -> Tast.program

(** A short label of the overrides for reports. *)
val label : t -> string
