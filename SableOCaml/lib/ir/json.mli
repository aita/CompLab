(** A small JSON reader and writer, enough for the Quad JSON
    (Sable/lean/QUAD.md).  Numbers are integers only, read as [int64].  The
    writer prints like Python's [json.dumps] with its default separators
    [", "] and [": "] and [ensure_ascii], so that files can be compared with
    Python's. *)

type t =
  | Null
  | Bool of bool
  | Int of int64
  | String of string
  | List of t list
  | Assoc of (string * t) list

(** A malformed document, or one of the wrong shape. *)
exception Error of string

val error : ('a, unit, string, 'b) format4 -> 'a

val parse : string -> t
val to_string : t -> string

(** {1 Access}  Each raises [Error] on a value of another kind. *)

val member : string -> t -> t
val member_opt : string -> t -> t option
val to_int : t -> int
val to_int64 : t -> int64
val to_string_v : t -> string
val to_list : t -> t list
val to_bool : t -> bool

(** [Null] is [None]. *)
val to_option : (t -> 'a) -> t -> 'a option
