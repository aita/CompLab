(* Targets: what the back end needs to know about one machine (port of
   Sable/sable/target/__init__.py).

   From instruction selection on, everything that depends on a machine is in
   a [Target.t]: register names (temps 0..31 are the machine's registers on
   every target, virtual temps start at 32), the calling convention, the
   order in which the allocator tries colours, the selector, the two spill
   instructions, the emitter. The allocators and liveness know nothing else.
   Colour 0 is never used: on RISC-V temp 0 is zero, on AArch64 xzr (temp n
   is x(n-1)), on x86-64 temp 0 is not a register (temp n is the hardware's
   register n-1).

   The instances are [Riscv64.target], [Aarch64.target] and [X86_64.target];
   [Targets.get] finds one by name. *)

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
  wrap : Quad.block_id option;  (** the block that sets up the frame (Layout.shrink_wrap), per routine *)
}

let default_tuning = { rotate = true; hoist = true; near = []; saved = 0; wrap = None }

type t = {
  name : string;
  regs : string array;  (** 32 names: regs.(t) for temp t < 32 *)
  wide : (char * string array) list;  (** other widths: 'b' byte (x86), 'd' 32-bit (x86), 'w' 32-bit (AArch64) *)
  zero : int option;  (** a register that reads 0, if the machine has one *)
  fp : int;
  args : int list;
  ret : int;
  link : int;  (** the static link, on a call to a nested routine *)
  temps : int list;  (** caller-saved registers that are not arguments *)
  callee : int list;  (** callee-saved registers the allocator may use *)
  kmin : int;
  k_reason : string;
  naive_scratch : int list;
  move_asm : string;
  prelude : string list;
  format : colour option -> instr -> string;
  select : Quad.function_ -> int list -> bool -> tuning option -> instr list;
      (** [select f callee_saved long_branches tuning] *)
  out_of_reach : Quad.function_ -> instr list -> colour -> bool;
      (** whether a short conditional branch in the allocated code may not reach
          its target: then the function is selected again with long branches *)
  spill_load : int -> int -> instr;  (** [spill_load r slot] *)
  spill_store : int -> int -> instr;
  emit_function : bool -> bool -> Quad.function_ -> instr list -> colour -> (int, int) Hashtbl.t -> string list;
      (** [emit_function globl light f code colour offsets]; [light]: -O's lighter frame, where the machine has one *)
}

(** The registers a call clobbers. *)
let caller t = t.temps @ t.args

(** Caller-saved first, the arguments from the last one down, callee-saved last. *)
let allocatable t = t.temps @ List.rev t.args @ t.callee

let kmax t = List.length (allocatable t)

(** The first [k] colours: every argument register always, then the temps,
    then the callee-saved registers, in the allocatable order. *)
let colours t k =
  let alloc = allocatable t in
  if k >= List.length alloc then alloc
  else if k < t.kmin then invalid_arg (Printf.sprintf "K must be at least %d: %s" t.kmin t.k_reason)
  else
    let rest = List.filteri (fun i _ -> i < k - List.length t.args) (t.temps @ t.callee) in
    List.filter (fun r -> List.mem r t.args || List.mem r rest) alloc

(** What the command line says when --k is out of range. *)
let k_error t =
  if t.name = "riscv64" then Printf.sprintf "--k must be between %d and %d: %s" t.kmin (kmax t) t.k_reason
  else Printf.sprintf "--k must be between %d and %d on %s: %s" t.kmin (kmax t) t.name t.k_reason

let format_instr ?colour t i = t.format colour i

let reg_name t ?colour ?width r =
  let r, virt =
    if r >= 32 then
      match colour with
      | Some c when Hashtbl.mem c r -> (Hashtbl.find c r, false)
      | _ -> (r, true)
    else (r, false)
  in
  if virt then "%" ^ string_of_int r ^ (match width with Some w -> "." ^ String.make 1 w | None -> "")
  else match width with Some w -> (List.assoc w t.wide).(r) | None -> t.regs.(r)

(** An instruction as text: `d0 and `s1 become register names; a suffix .b,
    .w names the register at another width (the regex `([sd])(\d+)(?:\.([a-z]))?). *)
let generic_format t colour i =
  match i with
  | Label { label; _ } -> label ^ ":"
  | _ ->
    let asm = match i with Oper o -> o.asm | Move m -> m.asm | Label l -> l.asm in
    let d = defs i and s = uses i in
    let b = Buffer.create (String.length asm + 16) in
    let n = String.length asm in
    let digit c = c >= '0' && c <= '9' in
    let i = ref 0 in
    while !i < n do
      let c = asm.[!i] in
      if c = '`' && !i + 2 < n && (asm.[!i + 1] = 'd' || asm.[!i + 1] = 's') && digit asm.[!i + 2] then begin
        let j = ref (!i + 2) in
        while !j < n && digit asm.[!j] do incr j done;
        let k = int_of_string (String.sub asm (!i + 2) (!j - !i - 2)) in
        let lst = if asm.[!i + 1] = 'd' then d else s in
        let width =
          if !j + 1 < n && asm.[!j] = '.' && asm.[!j + 1] >= 'a' && asm.[!j + 1] <= 'z' then begin
            let w = asm.[!j + 1] in
            j := !j + 2;
            Some w
          end else None
        in
        Buffer.add_string b (reg_name t ?colour ?width (List.nth lst k));
        i := !j
      end else begin
        Buffer.add_char b c;
        incr i
      end
    done;
    "    " ^ Buffer.contents b

(** A frame is needed for slots, for a call (it overwrites the return
    address), and wherever the frame pointer is used (target/common.py). *)
let needs_frame (f : Quad.function_) (code : instr list) fp call =
  Ordered_table.length f.slots > 0
  || List.exists
       (function
         | Oper { asm; dst; src; _ } ->
           (String.length asm >= String.length call && String.sub asm 0 (String.length call) = call)
           || List.mem fp src || List.mem fp dst
         | Move { dst; src; _ } -> dst = fp || src = fp
         | Label _ -> false)
       code

let globl_line (f : Quad.function_) globl = if globl || f.name = "sable_main" then "    .globl " ^ f.name else ""

(** Python's str.replace: every occurrence. *)
let replace_all s sub by =
  let b = Buffer.create (String.length s) in
  let n = String.length s and m = String.length sub in
  let i = ref 0 in
  while !i < n do
    if !i + m <= n && String.sub s !i m = sub then (Buffer.add_string b by; i := !i + m)
    else (Buffer.add_char b s.[!i]; incr i)
  done;
  Buffer.contents b

(** Python's str.replace(old, new, 1). *)
let replace_first s sub by =
  let n = String.length s and m = String.length sub in
  let rec go i =
    if i + m > n then s
    else if String.sub s i m = sub then String.sub s 0 i ^ by ^ String.sub s (i + m) (n - i - m)
    else go (i + 1)
  in
  go 0
