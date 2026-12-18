(** Python's argparse (3.13), as far as sablec and sableas use it: the same
    arguments are accepted with the same meaning, and the same ones refused
    with the same message -- unambiguous prefixes of long options, values
    attached (-ofoo, -o=foo, --opt=value), single-dash flags run together
    (-cO), "--", negative numbers as values, int() for integer values. *)

(** An option: its names (["-h"; "--help"]), and whether it takes a value. *)
type option_spec = { names : string list; takes_arg : bool }

(** nargs of the one positional argument: '?' or '+' *)
type positional = Optional | One_or_more

(** argparse's ArgumentError, as parser.error prints it *)
exception Arg_error of string

(** argparse's parse_known_args. The options are given in the order argparse
    knows them (prefix matching and "ambiguous option" depend on every one),
    with the mutually exclusive [groups] (indices into [options]) and the
    positional argument's nargs and name. Calls [take i value] for each
    option in order ([value] for those with an argument), [take_positional]
    with the positional argument's values, and returns the extras (parse_args's
    "unrecognized arguments"). Raises [Arg_error]. *)
val parse :
  options:option_spec array -> ?groups:int list list -> positional:positional * string ->
  take:(int -> string option -> unit) -> take_positional:(string list -> unit) -> string list ->
  string list

(** Python's int() as an argparse type for option i: [Arg_error] "invalid int value". *)
val int_value : options:option_spec array -> int -> string -> int

(** choices=[...] for option i: [Arg_error] "invalid choice". *)
val choice : options:option_spec array -> int -> string -> string list -> unit
