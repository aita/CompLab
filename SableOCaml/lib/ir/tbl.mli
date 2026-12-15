(** Small helpers on [Hashtbl]s used as multimaps and counters. *)

(** The value bound to the key, or [default]. *)
val find_or : ('k, 'v) Hashtbl.t -> 'k -> default:'v -> 'v

(** The list bound to the key, or [[]]. *)
val list : ('k, 'v list) Hashtbl.t -> 'k -> 'v list

(** Prepend a value to the list bound to the key. *)
val push : ('k, 'v list) Hashtbl.t -> 'k -> 'v -> unit

(** Add one to the count of the key (absent counts as 0). *)
val incr : ('k, int) Hashtbl.t -> 'k -> unit

(** The count of the key, 0 when absent. *)
val count : ('k, int) Hashtbl.t -> 'k -> int
