(** A small JSON reader and writer, enough for the Quad JSON
    (Sable/lean/QUAD.md).  Integers are read as [int64]; other numbers are
    kept as written ([Number]).  The
    writer prints like Python's [json.dumps] with its default separators
    [", "] and [": "] and [ensure_ascii], so that files can be compared with
    Python's. *)

(** A JSON value. *)
type t =
  | Null
  | Bool of bool
  | Int of int64
  | Number of string  (** beyond 64 bits, or with a fraction or an exponent: as written *)
  | String of string
  | List of t list
  | Assoc of (string * t) list

(** A malformed document, or one of the wrong shape. *)
exception Error of string

(** Raise [Error] with a message made like [Printf.sprintf]. *)
val error : ('a, unit, string, 'b) format4 -> 'a

(** The value a JSON text holds; [Error] if it is malformed. *)
val parse : string -> t

(** The value printed as Python's [json.dumps] prints it. *)
val to_string : t -> string

(** {1 Access}  Each raises [Error] on a value of another kind. *)

(** The value of a key of an object. *)
val member : string -> t -> t

(** The value of a key of an object, if the key is there. *)
val member_opt : string -> t -> t option

(** An integer that fits an OCaml [int]. *)
val to_int : t -> int

(** An integer that fits 64 bits. *)
val to_int64 : t -> int64

(** Python's [int(x)] of any number (toward zero for one with a fraction)
    modulo 2^64, as [Q.signed] wraps an immediate read from the Quad JSON;
    [Error] for an infinite float. *)
val to_wrapped_int64 : t -> int64

(** A string value (not to be confused with [to_string], which prints). *)
val to_string_v : t -> string

(** The elements of a list. *)
val to_list : t -> t list

(** A Boolean value. *)
val to_bool : t -> bool

(** [Null] is [None]. *)
val to_option : (t -> 'a) -> t -> 'a option
