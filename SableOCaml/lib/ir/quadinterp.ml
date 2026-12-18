(* An interpreter for Quad IR, before or after SSA (port of quadinterp.py and
   of the run-time library of runtime.py).

   Python counterpart: Sable/sable/quadinterp.py.
   Book: Sable/doc/03-quad.md.

   It is the reference the optimisations are tested against.  φ-functions
   are evaluated at the entry of their block, all at once, with the values
   on the edge just taken.  Values are [int64]. *)

open Quad

let data_base = 0x10000
let stack_size = 1 lsl 23   (* 8 MiB, as the machine's stack *)
let page_size = 4096        (* the stack and the heap start on pages of their own *)

(* The most guest memory (data, stack and heap) a run may have: New past it
   fails with error 203. The machine code's heap grows with brk as long as the
   kernel lets it; the interpreter's memory holds every page, so it stops at
   1 GiB, 16 times the largest variable. *)
let mem_limit = 1 lsl 30
let brk_slack = 1 lsl 16    (* the heap grows past the block, as rt.s grows the break *)

type ending = Exited of int | Fault of string | Out_of_fuel
type outcome = { output : string; steps : int; ending : ending }

let sigsegv = -11

(* How the interpreted program stops, inside the interpreter. *)
exception Exit of int
exception Memory_error of string
exception Fuel_spent

(* The bytes at the bottom of the frame where the routine stores the
   arguments past the eighth of its calls (8 each, at sp, sp+8, ...): as many
   as its largest call needs. *)
let outgoing_size (f : function_) =
  let widest n = function Call { args; _ } -> max n (List.length args - 8) | _ -> n in
  8 * List.fold_left (fun n (b : block) -> List.fold_left widest n b.body) 0 (blocks f)

let align n a = (n + a - 1) / a * a

(* Offsets of slots below the frame pointer (ra and the old fp take 16
   bytes), and the size of the frame: the slots and, below them, at the
   stack pointer, the outgoing arguments. *)
let frame_layout (f : function_) : (slot_id * int) list * int =
  let top, offsets =
    List.fold_left_map
      (fun off (sid, (s : slot)) ->
        let off = align (off + s.size) s.align in
        (off, (sid, -off)))
      16 (Ordered_table.bindings f.slots)
  in
  (offsets, align (top + outgoing_size f) 16)

(* The guest's memory and the state of the run-time library. *)

(* One per run: made by [load_module], mutated by every load, store and run-time call.
   [mem] holds the bytes below [mapped] (and maybe more: it grows by doubling); the memory
   grows with the heap ([grow]). *)
type guest = {
  mutable mem : Bytes.t;
  mutable mapped : int;  (** the addresses below this are valid *)
  mutable heap : int;  (** the program break: the next heap block starts here *)
  out : Buffer.t;  (** what the program wrote to standard output *)
  input : string;  (** standard input, whole *)
  mutable input_pos : int;  (** how much of [input] the program has read *)
}

(* Python's f"{a:#x}": a negative address as -0x... *)
let bad_address a =
  Memory_error
    (if Int64.compare a 0L < 0 then Printf.sprintf "bad address -%#Lx" (Int64.neg a)
     else Printf.sprintf "bad address %#Lx" a)

(* Fail unless the n bytes at address a are mapped (the first page never is). *)
let check guest a n =
  if a < 0x1000 || a + n > guest.mapped then raise (bad_address (Int64.of_int a))

(* Map the memory up to [end_] (zero bytes, as brk gives). *)
let grow guest end_ =
  if end_ > guest.mapped then begin
    if end_ > Bytes.length guest.mem then begin
      let nw = Bytes.make (min mem_limit (max end_ (2 * Bytes.length guest.mem))) '\000' in
      Bytes.blit guest.mem 0 nw 0 guest.mapped;
      guest.mem <- nw
    end;
    guest.mapped <- end_
  end

let load guest a w =
  check guest a w;
  if w = 1 then Int64.of_int (Bytes.get_uint8 guest.mem a) else Bytes.get_int64_le guest.mem a

let store guest a v w =
  check guest a w;
  if w = 1 then Bytes.set_uint8 guest.mem a (Int64.to_int v land 255)
  else Bytes.set_int64_le guest.mem a v

let pstr guest a =
  let n = Int64.to_int (load guest a 1) in
  check guest a (n + 1);
  Bytes.sub_string guest.mem (a + 1) n

let set_pstr guest a s maxlen =
  let s = if String.length s > maxlen then String.sub s 0 (max 0 maxlen) else s in
  check guest a (String.length s + 1);
  Bytes.set_uint8 guest.mem a (String.length s);
  Bytes.blit_string s 0 guest.mem (a + 1) (String.length s)

let fail guest code =
  Printf.bprintf guest.out "Runtime error %d\n" code;
  raise (Exit code)

let pad guest s w =
  (* compare as int64: [Int64.to_int] of a width near min_int64 would wrap to a large one *)
  let len = Int64.of_int (String.length s) in
  if Int64.compare w len > 0 then
    Buffer.add_string guest.out (String.make (Int64.to_int (Int64.sub w len)) ' ');
  Buffer.add_string guest.out s

(* The run-time library, carried out by the interpreter. *)

(* The name a call uses, without the "__rt_" prefix if it has one. *)
let strip_rt name =
  let p = Runtime.prefix in
  let n = String.length p in
  if String.length name > n && String.sub name 0 n = p then
    String.sub name n (String.length name - n)
  else name

(* The run-time errors the library itself reports. *)
let invalid_numeric_format = 106
let heap_overflow = 203

(* The input, one byte at a time: -1 at its end. *)
let peek guest =
  if guest.input_pos < String.length guest.input then Char.code guest.input.[guest.input_pos]
  else -1
let advance guest = guest.input_pos <- guest.input_pos + 1
let is_digit c = c >= Char.code '0' && c <= Char.code '9'
let newline = Char.code '\n'

let rec skip_while guest p =
  if p (peek guest) then begin
    advance guest;
    skip_while guest p
  end

(* Read(i): blanks, an optional sign, then at least one digit. *)
let read_int guest =
  let is_blank c = c = Char.code ' ' || c = Char.code '\t' || c = Char.code '\r' || c = newline in
  skip_while guest is_blank;
  let neg = peek guest = Char.code '-' in
  if neg || peek guest = Char.code '+' then advance guest;
  if not (is_digit (peek guest)) then fail guest invalid_numeric_format;
  (* the largest magnitude, unsigned: 2^63 - 1, or 2^63 after a minus; more is error 106 *)
  let limit = if neg then Int64.min_int else Int64.max_int in
  let rec digits v =
    if is_digit (peek guest) then begin
      if Int64.unsigned_compare v (Int64.unsigned_div limit 10L) > 0 then
        fail guest invalid_numeric_format;
      let v = Int64.add (Int64.mul v 10L) (Int64.of_int (peek guest - Char.code '0')) in
      if Int64.unsigned_compare v limit > 0 then fail guest invalid_numeric_format;
      advance guest;
      digits v
    end else v
  in
  let v = digits 0L in
  if neg then Int64.neg v else v

(* Read(s): up to the end of the line, at most [maxlen] characters. *)
let read_str guest maxlen =
  let b = Buffer.create 16 in
  let rec go () =
    let room = Int64.of_int (Buffer.length b) < maxlen in
    if peek guest <> -1 && peek guest <> newline && room then begin
      Buffer.add_char b (Char.chr (peek guest));
      advance guest;
      go ()
    end
  in
  go ();
  Buffer.contents b

(* up to and past the next newline *)
let rec readln guest =
  let c = peek guest in
  if c <> -1 then begin
    advance guest;
    if c <> newline then readln guest
  end

(* Copy(src, ix, n): Python's slicing, with the index from 1. *)
let str_copy src ix n =
  let ix = if ix < 1L then 1L else ix in
  let len = Int64.of_int (String.length src) in
  if ix <= len then
    let st = Int64.to_int ix - 1 in
    let cnt = if n < 0L then 0 else if n > len then String.length src else Int64.to_int n in
    String.sub src st (min cnt (String.length src - st))
  else ""

(* Python's s.find(sub) + 1, for a non-empty [sub] *)
let str_pos x y =
  let lx = String.length x and ly = String.length y in
  let rec find k =
    if k + lx > ly then -1
    else if String.sub y k lx = x then k
    else find (k + 1)
  in
  find 0 + 1

let set_bytes = 32

let no_routine name args =
  failwith (Printf.sprintf "no runtime routine %s/%d" name (List.length args))

let to_int = Int64.to_int

(* Write and Writeln: each value right-aligned in its width w. *)
let write_call guest name (routine : Runtime.t) args =
  (match routine, args with
   | Write_int, [ v; w ] -> pad guest (Int64.to_string v) w
   | Write_char, [ c; w ] -> pad guest (String.make 1 (Char.chr (to_int c land 255))) w
   | Write_bool, [ b; w ] -> pad guest (if to_int b land 255 <> 0 then "TRUE" else "FALSE") w
   | Write_str, [ a; w ] -> pad guest (pstr guest (to_int a)) w
   | Writeln, [] -> Buffer.add_char guest.out '\n'
   | _ -> no_routine name args);
  0L

(* Read and Readln. *)
let read_call guest name (routine : Runtime.t) args =
  match routine, args with
  | Read_int, [] -> read_int guest
  | Read_char, [] ->
      (* at the end of the input, Ctrl-Z (26), as Turbo Pascal *)
      let c = peek guest in
      if c = -1 then 26L
      else begin
        advance guest;
        Int64.of_int c
      end
  | Read_str, [ a; maxlen ] ->
      set_pstr guest (to_int a) (read_str guest maxlen) (to_int maxlen);
      0L
  | Readln, [] ->
      readln guest;
      0L
  | _ -> no_routine name args

(* Str(v:w, s): v right-aligned in w columns, as Write does, then cut to maxlen. *)
let int_str guest v dst maxlen w =
  let digits = Int64.to_string v in
  let len = Int64.of_int (String.length digits) in
  let pad = if w > len then min (Int64.sub w len) 255L else 0L in
  set_pstr guest (to_int dst) (String.make (to_int pad) ' ' ^ digits) (to_int maxlen)

(* The string routines: assignment, +, comparison, Copy, Pos, Str, UpCase. *)
let string_call guest name (routine : Runtime.t) args =
  let str a = pstr guest (to_int a) in
  match routine, args with
  | Str_assign, [ dst; maxlen; src ] ->
      set_pstr guest (to_int dst) (str src) (to_int maxlen);
      0L
  | Str_concat, [ dst; a; b ] ->
      set_pstr guest (to_int dst) (str a ^ str b) 255;
      0L
  | Str_cmp, [ a; b ] -> Int64.of_int (compare (str a) (str b))
  | Str_copy, [ dst; s; ix; n ] ->
      set_pstr guest (to_int dst) (str_copy (str s) ix n) 255;
      0L
  | Str_pos, [ sub; s ] ->
      let x = str sub and y = str s in
      if x = "" then 0L else Int64.of_int (str_pos x y)
  | Int_str, [ v; dst; maxlen; w ] ->
      int_str guest v dst maxlen w;
      0L
  | Upcase, [ c ] ->
      let lower_a = Int64.of_int (Char.code 'a') and lower_z = Int64.of_int (Char.code 'z') in
      if c >= lower_a && c <= lower_z then Int64.sub c 32L else c
  | _ -> no_routine name args

(* New(n): the heap grows up from the end of the data, 8 bytes at a time. *)
let new_block guest n =
  let a = guest.heap in
  guest.heap <- guest.heap + ((max n 1 + 7) land lnot 7);
  if guest.heap > mem_limit then fail guest heap_overflow;
  if guest.heap > guest.mapped then grow guest (min (guest.heap + brk_slack) mem_limit);
  check guest a n;
  if n > 0 then Bytes.fill guest.mem a n '\000';
  Int64.of_int a

(* Memcpy, Memzero, New and Halt. *)
let memory_call guest name (routine : Runtime.t) args =
  match routine, args with
  | Memcpy, [ dst; src; n ] ->
      let n = to_int n in
      check guest (to_int dst) n;
      check guest (to_int src) n;
      if n > 0 then Bytes.blit guest.mem (to_int src) guest.mem (to_int dst) n;
      0L
  | Memzero, [ dst; n ] ->
      let n = to_int n in
      check guest (to_int dst) n;
      if n > 0 then Bytes.fill guest.mem (to_int dst) n '\000';
      0L
  | New, [ n ] -> new_block guest (to_int n)
  | Halt, [ n ] -> raise (Exit (to_int n))
  | _ -> no_routine name args

let set_byte guest s k = Bytes.get_uint8 guest.mem (to_int s + k)

(* dst := op a b, byte by byte over the 32 bytes of a set. *)
let set_op guest op dst a b =
  for k = 0 to set_bytes - 1 do
    let byte = op (set_byte guest a k) (set_byte guest b k) land 255 in
    Bytes.set_uint8 guest.mem (to_int dst + k) byte
  done;
  0L

(* s := s + [a..b] *)
let set_range guest s a b =
  (* clamp as int64 first: [Int64.to_int] of a bound past 2^62 wraps *)
  let lo = to_int (min (max a 0L) 256L) and hi = to_int (max (min b 255L) (-1L)) in
  for x = lo to hi do
    let p = to_int s + (x lsr 3) in
    Bytes.set_uint8 guest.mem p (Bytes.get_uint8 guest.mem p lor (1 lsl (x land 7)))
  done

(* The routines of sets in memory (32 bytes, a bit per element 0..255). *)
let set_call guest name (routine : Runtime.t) args =
  match routine, args with
  | Set_in, [ x; s ] ->
      if x >= 0L && x <= 255L then begin
        let x = to_int x in
        Int64.of_int ((set_byte guest s (x lsr 3) lsr (x land 7)) land 1)
      end
      else 0L
  | Set_range, [ s; a; b ] ->
      set_range guest s a b;
      0L
  | Set_union, [ dst; a; b ] -> set_op guest ( lor ) dst a b
  | Set_inter, [ dst; a; b ] -> set_op guest ( land ) dst a b
  | Set_diff, [ dst; a; b ] -> set_op guest (fun x y -> x land lnot y) dst a b
  | Set_eq, [ a; b ] ->
      of_bool (Bytes.sub guest.mem (to_int a) set_bytes = Bytes.sub guest.mem (to_int b) set_bytes)
  | Set_le, [ a; b ] ->
      (* every byte is read, as Python does: a bad address fails the same way *)
      let subset ok k = set_byte guest a k land lnot (set_byte guest b k) = 0 && ok in
      of_bool (List.fold_left subset true (List.init set_bytes Fun.id))
  | _ -> no_routine name args

(* Carry out a call of the run-time library; the result is 0 for a procedure. *)
let rt_call guest name (args : int64 list) : int64 =
  let name = strip_rt name in
  match Runtime.of_name name with
  | None -> no_routine name args
  | Some routine -> (
      match routine with
      | Write_int | Write_char | Write_bool | Write_str | Writeln ->
          write_call guest name routine args
      | Read_int | Read_char | Read_str | Readln -> read_call guest name routine args
      | Str_assign | Str_concat | Str_cmp | Str_copy | Str_pos | Int_str | Upcase ->
          string_call guest name routine args
      | Memcpy | Memzero | New | Halt -> memory_call guest name routine args
      | Set_in | Set_range | Set_union | Set_inter | Set_diff | Set_eq | Set_le ->
          set_call guest name routine args)

(* Running a module: frames, one instruction at a time. *)

(* A Pascal call is not an OCaml call: the frames are on a list, so that a
   deep recursion is limited by the 8 MiB of the guest's stack, as in
   Python's interpreter, not by OCaml's own stack. *)
type frame = {
  fn : function_;
  env : (temp, int64) Hashtbl.t;  (** the value of every temp defined so far *)
  fp : int;  (** the frame pointer: the stack pointer at the call *)
  mutable current : block;  (** the block being run *)
  mutable rest : quad list;  (** what is left of the block's body *)
  ret_dst : temp option;  (** the caller's destination for the result *)
}

(* What [load_module] lays out once for a module; read-only afterwards. *)
type tables = {
  funcs : (string, function_) Hashtbl.t;  (** the routines by name *)
  labels : (string, int) Hashtbl.t;  (** the address of every data label *)
  frame_size : (string, int) Hashtbl.t;  (** the size of every routine's frame *)
  slot_offset : (slot_id, int) Hashtbl.t;  (** the offset of every slot from its frame pointer *)
}

(* The machine of one run: memory and the run-time library's state, the module's
   tables, the stack pointer and the steps taken. *)
type machine = {
  guest : guest;
  tables : tables;
  mutable sp : int;  (** the stack pointer *)
  stack_top : int;  (** where the stack starts (it grows down, for [stack_size]) *)
  mutable steps : int;  (** the instructions run so far *)
  fuel : int;  (** the most steps allowed *)
}

let load_module ~stdin ~fuel (m : module_) : machine =
  (* the static data from data_base, as the linker lays it out; the stack
     follows on pages of its own, then the heap. The machine code has the
     stack at the top of the address space instead; no program sees where. *)
  let labels = Hashtbl.create 16 in
  let data_end =
    List.fold_left
      (fun a d ->
        let a = align a d.align in
        Hashtbl.replace labels d.label a;
        a + d.size)
      data_base m.data
  in
  let stack_top = align data_end page_size + stack_size in
  let heap = stack_top + page_size in
  let mem = Bytes.make heap '\000' in
  let initialise d s = Bytes.blit_string s 0 mem (Hashtbl.find labels d.label) (String.length s) in
  List.iter (fun d -> Option.iter (initialise d) d.init) m.data;
  let funcs = Hashtbl.create 16 in
  let frame_size = Hashtbl.create 16 in
  let slot_offset = Hashtbl.create 16 in
  List.iter
    (fun f ->
      Hashtbl.replace funcs f.name f;
      let offs, size = frame_layout f in
      Hashtbl.replace frame_size f.name size;
      List.iter (fun (s, o) -> Hashtbl.replace slot_offset s o) offs)
    m.functions;
  let guest = { mem; mapped = heap; heap; out = Buffer.create 256; input = stdin; input_pos = 0 } in
  let tables = { funcs; labels; frame_size; slot_offset } in
  { guest; tables; sp = stack_top; stack_top; steps = 0; fuel }

let tick machine =
  machine.steps <- machine.steps + 1;
  if machine.steps > machine.fuel then raise Fuel_spent

let get frame t =
  match Hashtbl.find_opt frame.env t with
  | Some v -> v
  | None -> failwith (Printf.sprintf "%s: %%%d undefined" frame.fn.name t)

let value frame = function Imm v -> v | Temp t -> get frame t

(* past OCaml's 63 bits the address is bad anyway: say so as [check] would *)
let addr frame t off =
  let a = Int64.add (get frame t) off in
  if Int64.compare a (Int64.of_int max_int) > 0 || Int64.compare a (Int64.of_int min_int) < 0 then
    raise (bad_address a)
  else Int64.to_int a

(* enter block [b] of [frame]: its φ-functions with the values on the edge from [prev] *)
let enter frame prev b =
  if b.phis <> [] then begin
    let prev = match prev with Some p -> p | None -> failwith "φ in the entry block" in
    let nw = List.map (fun p -> (p.dst, value frame (phi_get p prev))) b.phis in
    List.iter (fun (d, v) -> Hashtbl.replace frame.env d v) nw
  end;
  frame.current <- b;
  frame.rest <- b.body

let push machine f (args : int64 list) (link : int64 option) ret_dst =
  let fp = machine.sp in
  machine.sp <- machine.sp - Hashtbl.find machine.tables.frame_size f.name;
  if machine.sp < machine.stack_top - stack_size then raise (Memory_error "stack overflow");
  let env : (temp, int64) Hashtbl.t = Hashtbl.create 64 in
  (* Python's dict(zip(params, args)): the shorter list decides (a call with
     more or fewer arguments than parameters, in hand-written Quad JSON) *)
  let rec bind params args =
    match params, args with
    | p :: params, x :: args ->
        Hashtbl.replace env p x;
        bind params args
    | _ -> ()
  in
  bind f.params args;
  (match f.link, link with
   | Some l, Some v -> Hashtbl.replace env l v
   | Some _, None -> failwith "missing static link"
   | None, _ -> ());
  let b = block f f.entry in
  let frame = { fn = f; env; fp; current = b; rest = []; ret_dst } in
  enter frame None b;
  frame

(* One instruction of the top frame; the new stack. *)
let exec machine frame stack quad =
  let set d v = Hashtbl.replace frame.env d v in
  match quad with
  | Bin { dst; op; a; b } ->
      set dst (evaluate op (value frame a) (value frame b));
      stack
  | Copy { dst; src } ->
      set dst (value frame src);
      stack
  | Load { dst; base; off; width } ->
      set dst (load machine.guest (addr frame base off) width);
      stack
  | Store { base; off; src; width } ->
      store machine.guest (addr frame base off) (value frame src) width;
      stack
  | FrameAddr { dst; slot; base } ->
      let frame_base = match base with None -> frame.fp | Some b -> Int64.to_int (get frame b) in
      let offsets = machine.tables.slot_offset in
      let offset = match slot with None -> 0 | Some s -> Hashtbl.find offsets s in
      set dst (Int64.of_int (frame_base + offset));
      stack
  | Addr { dst; sym } ->
      set dst (Int64.of_int (Hashtbl.find machine.tables.labels sym));
      stack
  | Call { dst; fn; args; link } -> (
      (* a routine of the module gets a new frame; anything else is the runtime's *)
      let vs = List.map (value frame) args in
      match Hashtbl.find_opt machine.tables.funcs fn with
      | Some g -> push machine g vs (Option.map (value frame) link) dst :: stack
      | None ->
          let r = rt_call machine.guest fn vs in
          Option.iter (fun d -> set d r) dst;
          stack)
  | Check { code; rel; a; b } ->
      if evaluate rel (value frame a) (value frame b) = 0L then fail machine.guest code else stack
  | Phi _ -> failwith "φ inside a block body"

(* The terminator of the top frame's block, whose body is done; the new stack. *)
let terminate machine frame callers stack =
  let current = frame.current in
  match current.term with
  | Branch { rel; a; b; then_; else_ } ->
      let next = if evaluate rel (value frame a) (value frame b) <> 0L then then_ else else_ in
      enter frame (Some current.id) (block frame.fn next);
      stack
  | Jump { target } ->
      enter frame (Some current.id) (block frame.fn target);
      stack
  | Ret { value = result } ->
      let r = match result with None -> 0L | Some v -> value frame v in
      machine.sp <- frame.fp;
      (match callers, frame.ret_dst with
       | caller :: _, Some d -> Hashtbl.replace caller.env d r
       | _ -> ());
      callers

(* Run until the main routine returns. *)
let rec loop machine = function
  | [] -> ()
  | frame :: callers as stack -> (
      tick machine;
      match frame.rest with
      | quad :: rest ->
          frame.rest <- rest;
          loop machine (exec machine frame stack quad)
      | [] -> loop machine (terminate machine frame callers stack))

let run ?(stdin = "") ?(fuel = 50_000_000) (m : module_) : outcome =
  let machine = load_module ~stdin ~fuel m in
  let ending =
    match loop machine [ push machine (Hashtbl.find machine.tables.funcs m.main) [] None None ] with
    | () -> Exited 0
    | exception Exit c -> Exited c
    (* a bad address or a stack overflow: what the machine code does, SIGSEGV *)
    | exception Memory_error e -> Fault e
    | exception Fuel_spent -> Out_of_fuel
  in
  { output = Buffer.contents machine.guest.out; steps = machine.steps; ending }

let exit_code = function Exited c -> c | Fault _ -> sigsegv | Out_of_fuel -> 124
