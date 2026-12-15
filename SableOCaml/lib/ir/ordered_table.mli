(** An insertion-ordered dictionary, with the semantics of a Python dict:
    iteration follows the order of first insertion; replacing the value of a
    present key keeps its position; removing a key and inserting it again puts
    it at the end.  The ports of the Python passes iterate over
    [Ordered_table]s where Python iterates over dicts, so that the output
    follows the same order. *)

type ('k, 'v) t

val create : unit -> ('k, 'v) t
val length : ('k, 'v) t -> int
val mem : ('k, 'v) t -> 'k -> bool
val find : ('k, 'v) t -> 'k -> 'v
val find_opt : ('k, 'v) t -> 'k -> 'v option

(** [d[k] = v]: a new key goes last, a present one keeps its place. *)
val replace : ('k, 'v) t -> 'k -> 'v -> unit

(** [d.pop(k, None)] *)
val remove : ('k, 'v) t -> 'k -> unit

val clear : ('k, 'v) t -> unit

(** [d.copy()] *)
val copy : ('k, 'v) t -> ('k, 'v) t

(** {1 In insertion order} *)

val bindings : ('k, 'v) t -> ('k * 'v) list
val keys : ('k, 'v) t -> 'k list
val values : ('k, 'v) t -> 'v list
val iter : ('k -> 'v -> unit) -> ('k, 'v) t -> unit
val fold : ('k -> 'v -> 'acc -> 'acc) -> ('k, 'v) t -> 'acc -> 'acc
