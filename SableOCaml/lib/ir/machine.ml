(* The machines Sable compiles for. The back end, the assembler, the linker
   and the command lines all name them with this variant; the spelling of
   --target is only used at the boundary. *)

type t = Riscv64 | Aarch64 | X86_64

let all = [ Riscv64; Aarch64; X86_64 ]

let name = function
  | Riscv64 -> "riscv64"
  | Aarch64 -> "aarch64"
  | X86_64 -> "x86_64"

let of_name n = List.find_opt (fun m -> name m = n) all
