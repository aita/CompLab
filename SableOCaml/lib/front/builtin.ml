(* The predefined routines (Write, Inc, Ord, ...), named once here so that the
   semantic analysis and the lowering match on a variant, not on a string. *)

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
  | Cast  (* a type used as a function, e.g. Char(65): never a name in scope *)

(* The names a program can call, in the order Python declares them (the order
   they are entered into the outermost scope). [Cast] is not among them. *)
let all =
  [ Write; Writeln; Read; Readln; Inc; Dec; Ord; Chr; Succ; Pred; Low;
    High; Length; Copy; Pos; Str; Upcase; Abs; Sqr; Odd; Sizeof; Halt;
    New; Dispose; Break; Continue; Exit ]

let to_string = function
  | Write -> "write"
  | Writeln -> "writeln"
  | Read -> "read"
  | Readln -> "readln"
  | Inc -> "inc"
  | Dec -> "dec"
  | Ord -> "ord"
  | Chr -> "chr"
  | Succ -> "succ"
  | Pred -> "pred"
  | Low -> "low"
  | High -> "high"
  | Length -> "length"
  | Copy -> "copy"
  | Pos -> "pos"
  | Str -> "str"
  | Upcase -> "upcase"
  | Abs -> "abs"
  | Sqr -> "sqr"
  | Odd -> "odd"
  | Sizeof -> "sizeof"
  | Halt -> "halt"
  | New -> "new"
  | Dispose -> "dispose"
  | Break -> "break"
  | Continue -> "continue"
  | Exit -> "exit"
  | Cast -> "cast"

(* The builtins that are procedures: calling one as a function is an error,
   and so is calling any other builtin as a statement. *)
let is_procedure = function
  | Write | Writeln | Read | Readln | Inc | Dec | Str | Halt | New | Dispose | Break | Continue | Exit -> true
  | Ord | Chr | Succ | Pred | Low | High | Length | Copy | Pos | Upcase | Abs | Sqr | Odd | Sizeof | Cast -> false
