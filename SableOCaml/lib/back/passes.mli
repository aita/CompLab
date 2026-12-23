(** What a pass is, and how a list of them runs (Sable/sable/passes.py).

    A pass has a name (what [--skip] and [--list-passes] call it), the level
    of the program it works on, a one-line description, the [--stats]
    counters it reports, and the function that runs it. A pipeline is data:
    a list of steps, each a pass, a fixpoint (passes repeated while one of
    them changes something) or a nest (passes over a structure built for
    them, such as the loop forest). *)

(** What a pass works on, in the order the compiler gets there: the whole
    module before SSA, one routine not in SSA, one routine in SSA, its loop
    forest, a choice of instruction selection and the emitter, allocated code. *)
type level = Module | Quad | Ssa | Loops | Select | Code

(** The level as [--list-passes] prints it. *)
val level_name : level -> string

(** Counters for [--stats], by name, in order. *)
type counts = (string * int) list

(** What a pass reports: whether it changed something, its counters, or (a
    module pass) its counters for each routine. *)
type report =
  | Changed of bool
  | Counts of counts
  | By_routine of (string * counts) list
  | Nothing

(** A pass's name, level, description and the counters it reports (0 when skipped). *)
type info = { name : string; level : level; doc : string; stats : string list }

(** A pass over a ['c] (the level's IR, or a context holding it). *)
type 'c pass = { info : info; run : 'c -> report }

(** A step of a pipeline: a pass; passes repeated while any changes something,
    at most so many times; or a structure ['d] built over the ['c] ([enter],
    with its own counters) and passes over it, once, skipped as one by [info.name]. *)
type 'c step =
  | Pass : 'c pass -> 'c step
  | Fixpoint : int * 'c pass list -> 'c step
  | Nest : { info : info; enter : 'c -> 'd * counts; passes : 'd pass list } -> 'c step

(** [make ~stats name level doc run]: a pass. *)
val make : ?stats:string list -> string -> level -> string -> ('c -> report) -> 'c pass

(** [pass ~stats name level doc run]: a step of one pass. *)
val pass : ?stats:string list -> string -> level -> string -> ('c -> report) -> 'c step

(** Every counter the steps report, at 0, in order. *)
val zeros : 'c step list -> counts

(** Every pass and nest of the steps, in order, each once. *)
val infos : 'c step list -> info list

(** [counts] with [more] added in: a known name added up, a new one at the end. *)
val add : counts -> counts -> counts

(** Where a run puts the counters: its own, and (module passes) each routine's. *)
type sink = { mutable counts : counts; mutable routines : (string * counts) list }

(** An empty sink. *)
val sink : unit -> sink

(** How to run: the passes left out ([--skip]). *)
type runner = { skip : string list }

(** [run ?after runner steps ctx sink] runs the steps over [ctx], leaving out the
    skipped passes; whether any pass changed something. [after name ctx] is
    called after each pass and nest, skipped or not. *)
val run : ?after:(string -> 'c -> unit) -> runner -> 'c step list -> 'c -> sink -> bool

(** [run] into a new sink: the counters. *)
val counts : ?after:(string -> 'c -> unit) -> runner -> 'c step list -> 'c -> counts
