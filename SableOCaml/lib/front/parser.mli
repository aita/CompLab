(** The parser: recursive descent, LL(1) (Sable/sable/parser.py). An "else"
    belongs to the innermost "if"; a "(" at the start of a type begins an
    enumeration. Errors are [Source.Compile_error] at the first one. *)

(** A node number, unique across every parse of a run. *)
val fresh : unit -> int

(** A statement node with a fresh number. *)
val mk_s : Source.pos -> Ast.sdesc -> Ast.stmt

(** A program. *)
val parse : string -> Ast.program

(** A program or a unit; with [iface_only] a unit is read up to
    "implementation" only. *)
val parse_comp_unit : ?iface_only:bool -> string -> Ast.comp_unit
