(** Integer types and C23's conversion rules, as Tayra applies them.

    Every scalar is an integer of at most 62 bits: a bit-precise type
    ([_BitInt(N)], never promoted), a standard type ([int], [uint8_t], ...,
    promoted to [int] when narrower), or [bool]. *)

(** Which family a type belongs to: it decides promotion and rank. *)
type kind = Bitint | Std | Boolean

(** A scalar type. [bool] is [{ width = 1; signed = false; kind = Boolean }]. *)
type t = { width : int; signed : bool; kind : kind }

(** The widest integer Tayra handles (it computes in OCaml's [int]). *)
val max_width : int

val int : t
val unsigned : t
val bool : t

(** [bitint signed n] is [_BitInt(n)] or [unsigned _BitInt(n)]. *)
val bitint : bool -> int -> t

(** The name of a type as a user writes it: [u8], [i40], [int],
    [unsigned int], [uint8_t], [bool]. *)
val show : t -> string

(** The type a typedef name or [int]/[unsigned]/[bool] stands for. *)
val of_name : string -> t option

(** C's integer promotions: standard types and [bool] narrower than [int]
    become [int]; bit-precise types stay as they are. *)
val promote : t -> t

(** The common type of C's usual arithmetic conversions (after promotion). *)
val common : t -> t -> t

(** Whether every value of the first type is a value of the second. *)
val fits_type : t -> t -> bool

(** Whether an integer value is a value of the type. *)
val fits_value : int -> t -> bool

(** The value converted to the type, as C converts: modulo 2^width, and
    for [bool], [v <> 0]. *)
val convert : t -> int -> int

(** The smallest and largest values of the type. *)
val range : t -> int * int
