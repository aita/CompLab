(** The predefined routines of the language (Write, Inc, Ord, ...). The
    semantic analysis and the lowering match on this variant; the lower-case
    name appears only in messages. *)

(** One predefined routine. *)
type t =
  | Write | Writeln | Read | Readln
  | Inc | Dec
  | Ord | Chr | Succ | Pred
  | Low | High
  | Length | Copy | Pos | Str | Upcase
  | Abs | Sqr | Odd
  | Sizeof | Halt
  | New | Dispose
  | Break | Continue | Exit
  | Sqrt | Sin | Cos | Arctan | Exp | Ln | Trunc | Round | Int | Frac | Pi
  | Realbits | Bitsreal | Runerror  (** only SysReal sees these *)
  | Cast  (** a type used as a function, e.g. Char(65) *)

(** Every builtin a program can name, in the order they enter the outermost
    scope. [Cast] is not one of them. *)
val all : t list

(** The builtins that only SysReal (runtime/sysreal.pas) sees: Realbits,
    Bitsreal and Runerror. *)
val real_unit_only : t list

(** The name in lower case, as the program writes it ("writeln"). *)
val to_string : t -> string

(** Whether the builtin is a procedure (used as a statement) rather than a
    function (used for its value). *)
val is_procedure : t -> bool
