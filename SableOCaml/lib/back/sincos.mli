(** A Sin and a Cos of the same value become one call of SysReal's SinCos
    (Sable/sable/opt/sincos.py, doc/23-real.md §6). *)

open Sable_ir

(** Pair the Sin and Cos calls of every routine of the module, block by
    block; returns how many pairs each routine had. *)
val sincos_module : Quad.module_ -> (string * int) list
