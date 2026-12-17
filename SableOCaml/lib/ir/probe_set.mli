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

(** A mutable set of non-negative ints. *)
type t

(** A new empty set. *)
val create : unit -> t

(** The number of elements. *)
val length : t -> int

(** Whether the int is an element. *)
val mem : t -> int -> bool

(** [s.add(k)]; raises [Invalid_argument] for a negative [k]. *)
val add : t -> int -> unit

(** [set(l)] *)
val of_list : int list -> t

(** [a | b] *)
val union : t -> t -> t

(** {1 In CPython's iteration order} *)

(** Apply a function to every element. *)
val iter : (int -> unit) -> t -> unit

(** Fold a function over the elements. *)
val fold : (int -> 'acc -> 'acc) -> t -> 'acc -> 'acc

(** The elements as a list. *)
val elements : t -> int list
