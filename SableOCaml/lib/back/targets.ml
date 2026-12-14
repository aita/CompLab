(* The targets by name (Sable/sable/target/__init__.py: get). *)

let names = [ "riscv64"; "aarch64"; "x86_64" ]

let get = function
  | "riscv64" -> Riscv64.target
  | "aarch64" -> Aarch64.target
  | "x86_64" -> X86_64.target
  | n -> invalid_arg (Printf.sprintf "unknown target '%s': one of %s" n (String.concat ", " names))
