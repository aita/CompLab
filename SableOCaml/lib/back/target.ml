(* Targets: what the back end needs to know about one machine.

   Python counterpart: Sable/sable/target/__init__.py.
   Book: Sable/doc/18-targets.md.

   From instruction selection on, everything that depends on a machine is in
   a [Target.t]: register names (temps 0..31 are the machine's registers on
   every target, virtual temps start at 32), the calling convention, the
   order in which the allocator tries colours, the selector, the two spill
   instructions, the emitter. The allocators and liveness know nothing else.
   Colour 0 is never used: on RISC-V temp 0 is zero, on AArch64 xzr (temp n
   is x(n-1)), on x86-64 temp 0 is not a register (temp n is the hardware's
   register n-1).

   The instances are [Riscv64.target], [Aarch64.target] and [X86_64.target];
   [Targets.of_machine] gives the one for a machine. *)

open Sable_ir
open Assem

type colour = (int, int) Hashtbl.t

(** What -O asks of instruction selection and the emitter (doc/21-backopt.md);
    at -O0 the selectors are given [None]. *)
type tuning = {
  rotate : bool;  (** loops rotated in the block order (Layout) *)
  hoist : bool;  (** constants a loop builds in a register, built before it *)
  near : string list;  (** routines a call reaches directly (RISC-V jal) *)
  saved : int;  (** callee-saved registers the allocator may use *)
  wrap : Quad.block_id option;
      (** the block that sets up the frame (Layout.shrink_wrap), per routine *)
}

let default_tuning = { rotate = true; hoist = true; near = []; saved = 0; wrap = None }

(** The registers of one class, integer (temps 0..31) or floating point (temps 32..63,
    doc/23-real.md). Written once per machine in [Riscv64], [Aarch64] and [X86_64]; read-only. *)
type regfile = {
  names : string array;
      (** assembly names, indexed by the temp (integer) or by the temp minus 32 (floating point) *)
  args : int list;  (** the argument registers, in order *)
  ret : int;  (** the register that returns a result *)
  temps : int list;  (** caller-saved registers that are not arguments *)
  callee : int list;  (** callee-saved registers the allocator may use *)
  move_asm : string;  (** the register move, as an assembly template *)
  naive_scratch : int list;  (** the registers the naive allocator keeps for its own use *)
}

(** One machine, built once per run by [Riscv64.target] and the like; read-only. *)
type t = {
  machine : Machine.t;
  int : regfile;
  float : regfile;
  wide : (char * string array) list;
      (** other widths: 'b' byte (x86), 'd' 32-bit (x86), 'w' 32-bit (AArch64) *)
  zero : int option;  (** a register that reads 0, if the machine has one *)
  fp : int;  (** the frame pointer *)
  link : int;  (** the static link, on a call to a nested routine *)
  kmin : int;  (** the least K the allocator accepts *)
  k_reason : string;  (** why K cannot go below [kmin] *)
  prelude : string list;  (** the lines that open the assembly file *)
  format : int -> colour option -> instr -> string;  (** [format phys colour i] *)
  select :
    (string * Quad.fsig) list -> Quad.function_ -> int list -> bool -> tuning option -> instr list;
      (** [select fsig f callee_saved long_branches tuning] *)
  out_of_reach : Quad.function_ -> instr list -> colour -> bool;
      (** whether a short conditional branch in the allocated code may not reach
          its target: then the function is selected again with long branches *)
  remat : int -> instr -> bool;  (** [remat phys i] *)
      (* -O's rematerialisation (doc/08-regalloc.md §12): whether the instruction
          computes its one virtual temp from nothing that changes (a constant, a
          symbol's address, a frame address) *)
  remat_size : instr -> int;  (** how many machine instructions such an instruction is *)
  spill_load : int -> int -> bool -> instr;  (** [spill_load r slot real] *)
  spill_store : int -> int -> bool -> instr;
  emit_function :
    bool -> bool -> Quad.function_ -> instr list -> colour -> (int, int) Hashtbl.t -> string list;
      (** [emit_function globl light f code colour offsets]; [light]: -O's lighter frame, where
          the machine has one *)
}

(** The machine's name, as --target spells it. *)
let name t = Machine.name t.machine

(** The registers a call clobbers. *)
let caller t = t.int.temps @ t.int.args

(** Caller-saved first, the arguments from the last one down, callee-saved last. *)
let allocatable t = t.int.temps @ List.rev t.int.args @ t.int.callee

let kmax t = List.length (allocatable t)

let fret t = t.float.ret

(** The floating-point registers a call clobbers. *)
let fcaller t = t.float.temps @ t.float.args

let fallocatable t = t.float.temps @ List.rev t.float.args @ t.float.callee

(** The floating-point colours for --k k: the same rule as [colours], with at
    most as many as there are (doc/23-real.md §5). *)
let fcolours t k =
  let alloc = fallocatable t in
  if k >= List.length alloc then alloc
  else
    let rf = t.float in
    let rest = List.filteri (fun i _ -> i < k - List.length rf.args) (rf.temps @ rf.callee) in
    List.filter (fun r -> List.mem r rf.args || List.mem r rest) alloc

(** The first [k] colours: every argument register always, then the temps,
    then the callee-saved registers, in the allocatable order. *)
let colours t k =
  let alloc = allocatable t in
  if k >= List.length alloc then alloc
  else if k < t.kmin then invalid_arg (Printf.sprintf "K must be at least %d: %s" t.kmin t.k_reason)
  else
    let rf = t.int in
    let rest = List.filteri (fun i _ -> i < k - List.length rf.args) (rf.temps @ rf.callee) in
    List.filter (fun r -> List.mem r rf.args || List.mem r rest) alloc

(** What the command line says when --k is out of range. *)
let k_error t =
  match t.machine with
  | Riscv64 -> Printf.sprintf "--k must be between %d and %d: %s" t.kmin (kmax t) t.k_reason
  | Aarch64 | X86_64 ->
    Printf.sprintf "--k must be between %d and %d on %s: %s" t.kmin (kmax t) (name t) t.k_reason

let format_instr ?colour ?(phys = 32) t i = t.format phys colour i

let reg_name t ?colour ?width ?(phys = 32) r =
  let colour = if r >= phys then Option.bind colour (fun c -> Hashtbl.find_opt c r) else Some r in
  match colour, width with
  | None, Some w -> Printf.sprintf "%%%d.%c" r w
  | None, None -> "%" ^ string_of_int r
  | Some r, _ when r >= 32 -> t.float.names.(r - 32)
  | Some r, Some w -> (List.assoc w t.wide).(r)
  | Some r, None -> t.int.names.(r)

(** An instruction as text: `d0 and `s1 become register names; a suffix .b,
    .w names the register at another width (the regex `([sd])(\d+)(?:\.([a-z]))?). *)
let generic_format t phys colour i =
  format_with ~widths:true (fun width r -> reg_name t ?colour ?width ~phys r) i

(** A frame is needed for slots, for a call (it overwrites the return
    address), and wherever the frame pointer is used (target/common.py).
    [calls] are the prefixes of the instructions that call. *)
let needs_frame (f : Quad.function_) (code : instr list) fp calls =
  Ordered_table.length f.slots > 0
  || List.exists
       (function
         | Oper { asm; dst; src; _ } ->
           List.exists (fun prefix -> String.starts_with ~prefix asm) calls
           || List.mem fp src || List.mem fp dst
         | Move { dst; src; _ } -> dst = fp || src = fp
         | Label _ -> false)
       code

let globl_line (f : Quad.function_) globl =
  if globl || f.name = "sable_main" then "    .globl " ^ f.name else ""

(** Python's str.replace: every occurrence. *)
let replace_all s sub by =
  let n = String.length s and m = String.length sub in
  let b = Buffer.create n in
  let rec go i =
    if i < n then
      if i + m <= n && String.sub s i m = sub then (Buffer.add_string b by; go (i + m))
      else (Buffer.add_char b s.[i]; go (i + 1))
  in
  go 0;
  Buffer.contents b

(** Python's str.replace(old, new, 1). *)
let replace_first s sub by =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then s
    else if String.sub s i m = sub then
      String.concat "" [ String.sub s 0 i; by; String.sub s (i + m) (n - i - m) ]
    else go (i + 1)
  in
  go 0

(* Python's str.split(): the words between runs of white space *)
let words s =
  String.split_on_char ' ' (String.map (function '\n' | '\t' | '\r' -> ' ' | c -> c) s)
  |> List.filter (fun w -> w <> "")

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

(** Target.remat (target/__init__.py): an instruction with one virtual
    destination and no jumps that builds a constant or an address from nothing
    ([remat_ops], no source) or a frame address from fp alone ([frame_ops]). *)
let remat_with ~fp ~remat_ops ~frame_ops phys = function
  | Oper { asm; dst = [ d ]; src; jumps = None; _ } when d >= phys -> (
    let op = match words asm with w :: _ -> w | [] -> "" in
    match src with
    | [] -> List.mem op remat_ops && not (contains asm " ptr [")  (* x86-64: not a load *)
    | [ s ] -> s = fp && List.mem op frame_ops
    | _ -> false)
  | _ -> false

(** One machine instruction per line of the text. *)
let lines_size i =
  let a = asm_text i in
  1 + String.fold_left (fun n c -> if c = '\n' then n + 1 else n) 0 a
