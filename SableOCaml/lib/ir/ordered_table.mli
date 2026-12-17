(** An insertion-ordered dictionary, with the semantics of a Python dict:
    iteration follows the order of first insertion; replacing the value of a
    present key keeps its position; removing a key and inserting it again puts
    it at the end.  The ports of the Python passes iterate over
    [Ordered_table]s where Python iterates over dicts, so that the output
    follows the same order. *)

(** A table from ['k] to ['v] that remembers the order of first insertion. *)
type ('k, 'v) t

(** A new empty table. *)
val create : unit -> ('k, 'v) t

(** The number of keys. *)
val length : ('k, 'v) t -> int

(** Whether the key is present. *)
val mem : ('k, 'v) t -> 'k -> bool

(** The value of a key; [Not_found] if it is absent. *)
val find : ('k, 'v) t -> 'k -> 'v

(** The value of a key, if it is present. *)
val find_opt : ('k, 'v) t -> 'k -> 'v option

(** [d[k] = v]: a new key goes last, a present one keeps its place. *)
val replace : ('k, 'v) t -> 'k -> 'v -> unit

(** [d.pop(k, None)] *)
val remove : ('k, 'v) t -> 'k -> unit

(** Remove every key. *)
val clear : ('k, 'v) t -> unit

(** [d.copy()] *)
val copy : ('k, 'v) t -> ('k, 'v) t

(** {1 In insertion order} *)

(** The keys and their values. *)
val bindings : ('k, 'v) t -> ('k * 'v) list

(** The keys. *)
val keys : ('k, 'v) t -> 'k list

(** The values. *)
val values : ('k, 'v) t -> 'v list

(** Apply a function to every key and its value. *)
val iter : ('k -> 'v -> unit) -> ('k, 'v) t -> unit
