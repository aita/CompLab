(** The routines of the run-time library that compiled code calls
    (runtime/rt.s). A call in the Quad IR names one by its label,
    "__rt_<name>"; the passes match on this variant instead. *)

(** One routine of the run-time library. *)
type t =
  | Write_int | Write_char | Write_bool | Write_str | Writeln
  | Read_int | Read_char | Read_str | Readln
  | Str_assign | Str_concat | Str_cmp | Str_copy | Str_pos | Int_str | Upcase
  | Memcpy | Memzero | New
  | Set_in | Set_range | Set_union | Set_inter | Set_diff | Set_eq | Set_le
  | Halt

(** Every routine. *)
val all : t list

(** The routine's name without the prefix: "write_int". *)
val name : t -> string

(** "__rt_", the prefix of every routine's label. *)
val prefix : string

(** The routine's label, which calls name: "__rt_write_int". *)
val label : t -> string

(** The routine with this name (no prefix), if there is one. *)
val of_name : string -> t option

(** The routine a call's label names, if it is a runtime routine. *)
val of_label : string -> t option
