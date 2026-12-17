(* The targets by machine, and by name.

   Python counterpart: Sable/sable/target/__init__.py (get).
   Book: Sable/doc/18-targets.md. *)

open Sable_ir

let of_machine : Machine.t -> Target.t = function
  | Riscv64 -> Riscv64.target
  | Aarch64 -> Aarch64.target
  | X86_64 -> X86_64.target

let get name =
  match Machine.of_name name with
  | Some m -> of_machine m
  | None ->
      let names = List.map Machine.name Machine.all in
      invalid_arg (Printf.sprintf "unknown target '%s': one of %s" name (String.concat ", " names))
