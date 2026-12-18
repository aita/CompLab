(* The routines of the run-time library (runtime/rt.s) that compiled code
   calls. The lowering emits calls of them, the interpreter carries them
   out, and the back end's in-place pass recognises some of them. In the
   Quad IR a call names its routine by its label, "__rt_<name>".

   Python counterpart: Sable/sable/runtime.py.
   Book: Sable/doc/09-emit.md. *)

type t =
  | Write_int | Write_char | Write_bool | Write_str | Writeln
  | Read_int | Read_char | Read_str | Readln
  | Str_assign | Str_concat | Str_cmp | Str_copy | Str_pos | Int_str | Upcase
  | Memcpy | Memzero | New
  | Set_in | Set_range | Set_union | Set_inter | Set_diff | Set_eq | Set_le
  | Halt

let all =
  [ Write_int; Write_char; Write_bool; Write_str; Writeln; Read_int; Read_char; Read_str; Readln;
    Str_assign; Str_concat; Str_cmp; Str_copy; Str_pos; Int_str; Upcase; Memcpy; Memzero; New;
    Set_in; Set_range; Set_union; Set_inter; Set_diff; Set_eq; Set_le; Halt ]

let name = function
  | Write_int -> "write_int"
  | Write_char -> "write_char"
  | Write_bool -> "write_bool"
  | Write_str -> "write_str"
  | Writeln -> "writeln"
  | Read_int -> "read_int"
  | Read_char -> "read_char"
  | Read_str -> "read_str"
  | Readln -> "readln"
  | Str_assign -> "str_assign"
  | Str_concat -> "str_concat"
  | Str_cmp -> "str_cmp"
  | Str_copy -> "str_copy"
  | Str_pos -> "str_pos"
  | Int_str -> "int_str"
  | Upcase -> "upcase"
  | Memcpy -> "memcpy"
  | Memzero -> "memzero"
  | New -> "new"
  | Set_in -> "set_in"
  | Set_range -> "set_range"
  | Set_union -> "set_union"
  | Set_inter -> "set_inter"
  | Set_diff -> "set_diff"
  | Set_eq -> "set_eq"
  | Set_le -> "set_le"
  | Halt -> "halt"

let prefix = "__rt_"

let label r = prefix ^ name r

let of_name n = List.find_opt (fun r -> name r = n) all

let of_label l =
  let n = String.length prefix in
  if String.length l > n && String.sub l 0 n = prefix then
    of_name (String.sub l n (String.length l - n))
  else None
