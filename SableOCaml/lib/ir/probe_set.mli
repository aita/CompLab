(** A set of non-negative ints that iterates in the order CPython's [set]
    does (Objects/setobject.c: open addressing, linear probes of 9, then
    perturbed probing; resized at 3/5 full).  A small int hashes to itself,
    so the order is a deterministic function of the sequence of insertions.

    Python's SSA construction and loop code iterate over sets of block ids
    and temps (dominance frontiers, definition sites, loop bodies), and that
    order decides the order of φs and the choice of exit test; to produce the
    same assembly, the port iterates over the same order.  Only what those
    passes do is supported: no removal (it would leave dummies, which the
    passes never make). *)

type t

val create : unit -> t
val length : t -> int
val mem : t -> int -> bool

(** [s.add(k)]; raises [Invalid_argument] for a negative [k]. *)
val add : t -> int -> unit

(** [set(l)] *)
val of_list : int list -> t

(** [a | b] *)
val union : t -> t -> t

(** {1 In CPython's iteration order} *)

val iter : (int -> unit) -> t -> unit
val fold : (int -> 'acc -> 'acc) -> t -> 'acc -> 'acc
val elements : t -> int list
