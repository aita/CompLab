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

(* [mem] holds the bytes below [mapped] (and maybe more: it grows by
   doubling); the memory grows with the heap ([grow]). *)
type rt = {
  mutable mem : Bytes.t;
  mutable mapped : int;
  mutable heap : int;
  out : Buffer.t;
  inp : string;
  mutable ip : int;
}

(* Python's f"{a:#x}": a negative address as -0x... *)
let bad_address a =
  Memory_error
    (if Int64.compare a 0L < 0 then Printf.sprintf "bad address -%#Lx" (Int64.neg a)
     else Printf.sprintf "bad address %#Lx" a)

let check rt a n = if a < 0x1000 || a + n > rt.mapped then raise (bad_address (Int64.of_int a))

(* Map the memory up to [end_] (zero bytes, as brk gives). *)
let grow rt end_ =
  if end_ > rt.mapped then begin
    if end_ > Bytes.length rt.mem then begin
      let nw = Bytes.make (min mem_limit (max end_ (2 * Bytes.length rt.mem))) '\000' in
      Bytes.blit rt.mem 0 nw 0 rt.mapped;
      rt.mem <- nw
    end;
    rt.mapped <- end_
  end

let load rt a w =
  check rt a w;
  if w = 1 then Int64.of_int (Bytes.get_uint8 rt.mem a) else Bytes.get_int64_le rt.mem a

let store rt a v w =
  check rt a w;
  if w = 1 then Bytes.set_uint8 rt.mem a (Int64.to_int v land 255) else Bytes.set_int64_le rt.mem a v

let pstr rt a =
  let n = Int64.to_int (load rt a 1) in
  check rt a (n + 1);
  Bytes.sub_string rt.mem (a + 1) n

let set_pstr rt a s maxlen =
  let s = if String.length s > maxlen then String.sub s 0 (max 0 maxlen) else s in
  check rt a (String.length s + 1);
  Bytes.set_uint8 rt.mem a (String.length s);
  Bytes.blit_string s 0 rt.mem (a + 1) (String.length s)

let fail rt code =
  Printf.bprintf rt.out "Runtime error %d\n" code;
  raise (Exit code)

let pad rt s w =
  (* compare as int64: [Int64.to_int] of a width near min_int64 would wrap to a large one *)
  let len = Int64.of_int (String.length s) in
  if Int64.compare w len > 0 then Buffer.add_string rt.out (String.make (Int64.to_int (Int64.sub w len)) ' ');
  Buffer.add_string rt.out s

(* The run-time library, carried out by the interpreter. *)

(* The name a call uses, without the "__rt_" prefix if it has one. *)
let strip_rt name =
  let p = Runtime.prefix in
  let n = String.length p in
  if String.length name > n && String.sub name 0 n = p then String.sub name n (String.length name - n) else name

(* The run-time errors the library itself reports. *)
let invalid_numeric_format = 106
let heap_overflow = 203

(* The input, one byte at a time: -1 at its end. *)
let peek rt = if rt.ip < String.length rt.inp then Char.code rt.inp.[rt.ip] else -1
let advance rt = rt.ip <- rt.ip + 1
let is_digit c = c >= Char.code '0' && c <= Char.code '9'
let newline = Char.code '\n'

let rec skip_while rt p =
  if p (peek rt) then begin
    advance rt;
    skip_while rt p
  end

(* Read(i): blanks, an optional sign, then at least one digit. *)
let read_int rt =
  let is_blank c = c = Char.code ' ' || c = Char.code '\t' || c = Char.code '\r' || c = newline in
  skip_while rt is_blank;
  let neg = peek rt = Char.code '-' in
  if neg || peek rt = Char.code '+' then advance rt;
  if not (is_digit (peek rt)) then fail rt invalid_numeric_format;
  (* the largest magnitude, unsigned: 2^63 - 1, or 2^63 after a minus; more is error 106 *)
  let limit = if neg then Int64.min_int else Int64.max_int in
  let rec digits v =
    if is_digit (peek rt) then begin
      if Int64.unsigned_compare v (Int64.unsigned_div limit 10L) > 0 then fail rt invalid_numeric_format;
      let v = Int64.add (Int64.mul v 10L) (Int64.of_int (peek rt - Char.code '0')) in
      if Int64.unsigned_compare v limit > 0 then fail rt invalid_numeric_format;
      advance rt;
      digits v
    end else v
  in
  let v = digits 0L in
  if neg then Int64.neg v else v

(* Read(s): up to the end of the line, at most [maxlen] characters. *)
let read_str rt maxlen =
  let b = Buffer.create 16 in
  let rec go () =
    if peek rt <> -1 && peek rt <> newline && Int64.of_int (Buffer.length b) < maxlen then begin
      Buffer.add_char b (Char.chr (peek rt));
      advance rt;
      go ()
    end
  in
  go ();
  Buffer.contents b

(* up to and past the next newline *)
let rec readln rt =
  let c = peek rt in
  if c <> -1 then begin
    advance rt;
    if c <> newline then readln rt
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

(* Carry out a call of the run-time library; the result is 0 for a procedure. *)
let rt_call rt name (args : int64 list) : int64 =
  let name = strip_rt name in
  let i = Int64.to_int in
  let byte a k = Bytes.get_uint8 rt.mem (i a + k) in
  let set_op f dst a b =
    for k = 0 to set_bytes - 1 do
      Bytes.set_uint8 rt.mem (i dst + k) (f (byte a k) (byte b k) land 255)
    done;
    0L
  in
  match Runtime.of_name name, args with
  | Some Write_int, [ v; w ] ->
      pad rt (Int64.to_string v) w;
      0L
  | Some Write_char, [ c; w ] ->
      pad rt (String.make 1 (Char.chr (i c land 255))) w;
      0L
  | Some Write_bool, [ b; w ] ->
      pad rt (if i b land 255 <> 0 then "TRUE" else "FALSE") w;
      0L
  | Some Write_str, [ a; w ] ->
      pad rt (pstr rt (i a)) w;
      0L
  | Some Writeln, [] ->
      Buffer.add_char rt.out '\n';
      0L
  | Some Read_int, [] -> read_int rt
  | Some Read_char, [] ->
      (* at the end of the input, Ctrl-Z (26), as Turbo Pascal *)
      let c = peek rt in
      if c = -1 then 26L
      else begin
        advance rt;
        Int64.of_int c
      end
  | Some Read_str, [ a; maxlen ] ->
      set_pstr rt (i a) (read_str rt maxlen) (i maxlen);
      0L
  | Some Readln, [] ->
      readln rt;
      0L
  | Some Str_assign, [ dst; maxlen; src ] ->
      set_pstr rt (i dst) (pstr rt (i src)) (i maxlen);
      0L
  | Some Str_concat, [ dst; a; b ] ->
      set_pstr rt (i dst) (pstr rt (i a) ^ pstr rt (i b)) 255;
      0L
  | Some Str_cmp, [ a; b ] -> Int64.of_int (compare (pstr rt (i a)) (pstr rt (i b)))
  | Some Str_copy, [ dst; s; ix; n ] ->
      set_pstr rt (i dst) (str_copy (pstr rt (i s)) ix n) 255;
      0L
  | Some Str_pos, [ sub; s ] ->
      let x = pstr rt (i sub) and y = pstr rt (i s) in
      if x = "" then 0L else Int64.of_int (str_pos x y)
  | Some Int_str, [ v; dst; maxlen; w ] ->
      (* right-aligned in w columns, as Write does, then cut to maxlen *)
      let d = Int64.to_string v in
      let pad = if w > Int64.of_int (String.length d) then min (Int64.sub w (Int64.of_int (String.length d))) 255L else 0L in
      set_pstr rt (i dst) (String.make (i pad) ' ' ^ d) (i maxlen);
      0L
  | Some Upcase, [ c ] ->
      let lower_a = Int64.of_int (Char.code 'a') and lower_z = Int64.of_int (Char.code 'z') in
      if c >= lower_a && c <= lower_z then Int64.sub c 32L else c
  | Some Memcpy, [ dst; src; n ] ->
      let n = i n in
      check rt (i dst) n;
      check rt (i src) n;
      if n > 0 then Bytes.blit rt.mem (i src) rt.mem (i dst) n;
      0L
  | Some Memzero, [ dst; n ] ->
      let n = i n in
      check rt (i dst) n;
      if n > 0 then Bytes.fill rt.mem (i dst) n '\000';
      0L
  | Some New, [ n ] ->
      (* the heap grows up from the end of the data, 8 bytes at a time *)
      let a = rt.heap in
      rt.heap <- rt.heap + ((max (i n) 1 + 7) land lnot 7);
      if rt.heap > mem_limit then fail rt heap_overflow;
      if rt.heap > rt.mapped then grow rt (min (rt.heap + brk_slack) mem_limit);
      check rt a (i n);
      if i n > 0 then Bytes.fill rt.mem a (i n) '\000';
      Int64.of_int a
  | Some Set_in, [ x; s ] ->
      if x >= 0L && x <= 255L then begin
        let x = i x in
        Int64.of_int ((byte s (x lsr 3) lsr (x land 7)) land 1)
      end
      else 0L
  | Some Set_range, [ s; a; b ] ->
      (* clamp as int64 first: [Int64.to_int] of a bound past 2^62 wraps *)
      let lo = Int64.to_int (min (max a 0L) 256L) and hi = Int64.to_int (max (min b 255L) (-1L)) in
      for x = lo to hi do
        let p = i s + (x lsr 3) in
        Bytes.set_uint8 rt.mem p (Bytes.get_uint8 rt.mem p lor (1 lsl (x land 7)))
      done;
      0L
  | Some Set_union, [ dst; a; b ] -> set_op ( lor ) dst a b
  | Some Set_inter, [ dst; a; b ] -> set_op ( land ) dst a b
  | Some Set_diff, [ dst; a; b ] -> set_op (fun x y -> x land lnot y) dst a b
  | Some Set_eq, [ a; b ] -> of_bool (Bytes.sub rt.mem (i a) set_bytes = Bytes.sub rt.mem (i b) set_bytes)
  | Some Set_le, [ a; b ] ->
      (* every byte is read, as Python does: a bad address fails the same way *)
      let subset ok k = byte a k land lnot (byte b k) = 0 && ok in
      of_bool (List.fold_left subset true (List.init set_bytes Fun.id))
  | Some Halt, [ n ] -> raise (Exit (i n))
  | _ -> failwith (Printf.sprintf "no runtime routine %s/%d" name (List.length args))

(* Running a module: frames, one instruction at a time. *)

(* A Pascal call is not an OCaml call: the frames are on a list, so that a
   deep recursion is limited by the 8 MiB of the guest's stack, as in
   Python's interpreter, not by OCaml's own stack. *)
type frame = {
  fn : function_;
  env : (temp, int64) Hashtbl.t;
  fp : int;
  mutable blk : block;
  mutable rest : quad list;          (* what is left of the block's body *)
  ret_dst : temp option;             (* the caller's destination for the result *)
}

(* The machine: memory and the run-time library's state, the module's
   tables, the stack pointer and the steps taken. *)
type machine = {
  rt : rt;
  funcs : (string, function_) Hashtbl.t;
  labels : (string, int) Hashtbl.t;
  frame_size : (string, int) Hashtbl.t;
  slot_offset : (slot_id, int) Hashtbl.t;
  mutable sp : int;
  stack_top : int;
  mutable steps : int;
  fuel : int;
}

let load_module ~stdin ~fuel (m : module_) : machine =
  (* the static data from data_base, as the linker lays it out; the stack
     follows on pages of its own, then the heap. The machine code has the
     stack at the top of the address space instead; no program sees where. *)
  let labels = Hashtbl.create 16 in
  let data_end =
    List.fold_left
      (fun a d ->
        let a = align a d.dalign in
        Hashtbl.replace labels d.label a;
        a + d.dsize)
      data_base m.data
  in
  let stack_top = align data_end page_size + stack_size in
  let heap = stack_top + page_size in
  let mem = Bytes.make heap '\000' in
  List.iter
    (fun d -> Option.iter (fun s -> Bytes.blit_string s 0 mem (Hashtbl.find labels d.label) (String.length s)) d.init)
    m.data;
  let funcs = Hashtbl.create 16 and frame_size = Hashtbl.create 16 and slot_offset = Hashtbl.create 16 in
  List.iter
    (fun f ->
      Hashtbl.replace funcs f.name f;
      let offs, size = frame_layout f in
      Hashtbl.replace frame_size f.name size;
      List.iter (fun (s, o) -> Hashtbl.replace slot_offset s o) offs)
    m.functions;
  let rt = { mem; mapped = heap; heap; out = Buffer.create 256; inp = stdin; ip = 0 } in
  { rt; funcs; labels; frame_size; slot_offset; sp = stack_top; stack_top; steps = 0; fuel }

let tick mc =
  mc.steps <- mc.steps + 1;
  if mc.steps > mc.fuel then raise Fuel_spent

let get fr t =
  match Hashtbl.find_opt fr.env t with
  | Some v -> v
  | None -> failwith (Printf.sprintf "%s: %%%d undefined" fr.fn.name t)

let value fr = function Imm v -> v | Temp t -> get fr t

(* past OCaml's 63 bits the address is bad anyway: say so as [check] would *)
let addr fr t off =
  let a = Int64.add (get fr t) off in
  if Int64.compare a (Int64.of_int max_int) > 0 || Int64.compare a (Int64.of_int min_int) < 0 then
    raise (bad_address a)
  else Int64.to_int a

(* enter block [b] of [fr]: its φ-functions with the values on the edge from [prev] *)
let enter fr prev b =
  if b.phis <> [] then begin
    let prev = match prev with Some p -> p | None -> failwith "φ in the entry block" in
    let nw = List.map (fun p -> (p.pdst, value fr (phi_get p prev))) b.phis in
    List.iter (fun (d, v) -> Hashtbl.replace fr.env d v) nw
  end;
  fr.blk <- b;
  fr.rest <- b.body

let push mc f (args : int64 list) (link : int64 option) ret_dst =
  let fp = mc.sp in
  mc.sp <- mc.sp - Hashtbl.find mc.frame_size f.name;
  if mc.sp < mc.stack_top - stack_size then raise (Memory_error "stack overflow");
  let env : (temp, int64) Hashtbl.t = Hashtbl.create 64 in
  (* Python's dict(zip(params, args)): the shorter list decides (a call with
     more or fewer arguments than parameters, in hand-written Quad JSON) *)
  let rec bind ps xs = match ps, xs with
    | p :: ps, x :: xs -> Hashtbl.replace env p x; bind ps xs
    | _ -> () in
  bind f.params args;
  (match f.link, link with
   | Some l, Some v -> Hashtbl.replace env l v
   | Some _, None -> failwith "missing static link"
   | None, _ -> ());
  let b = block f f.entry in
  let fr = { fn = f; env; fp; blk = b; rest = []; ret_dst } in
  enter fr None b;
  fr

(* One instruction of the top frame; the new stack. *)
let exec mc fr stack q =
  let set d v = Hashtbl.replace fr.env d v in
  match q with
  | Bin { dst; op; a; b } ->
      set dst (evaluate op (value fr a) (value fr b));
      stack
  | Copy { dst; src } ->
      set dst (value fr src);
      stack
  | Load { dst; base; off; width } ->
      set dst (load mc.rt (addr fr base off) width);
      stack
  | Store { base; off; src; width } ->
      store mc.rt (addr fr base off) (value fr src) width;
      stack
  | FrameAddr { dst; slot; base } ->
      let frame = match base with None -> fr.fp | Some b -> Int64.to_int (get fr b) in
      let offset = match slot with None -> 0 | Some s -> Hashtbl.find mc.slot_offset s in
      set dst (Int64.of_int (frame + offset));
      stack
  | Addr { dst; sym } ->
      set dst (Int64.of_int (Hashtbl.find mc.labels sym));
      stack
  | Call { dst; fn; args; link } -> (
      (* a routine of the module gets a new frame; anything else is the runtime's *)
      let vs = List.map (value fr) args in
      match Hashtbl.find_opt mc.funcs fn with
      | Some g -> push mc g vs (Option.map (value fr) link) dst :: stack
      | None ->
          let r = rt_call mc.rt fn vs in
          Option.iter (fun d -> set d r) dst;
          stack)
  | Check { code; rel; a; b } ->
      if evaluate rel (value fr a) (value fr b) = 0L then fail mc.rt code else stack
  | Phi _ -> failwith "φ inside a block body"

(* Run until the main routine returns. *)
let rec loop mc = function
  | [] -> ()
  | fr :: callers as stack ->
    tick mc;
    (match fr.rest with
     | q :: rest ->
       fr.rest <- rest;
       loop mc (exec mc fr stack q)
     | [] ->
       let b = fr.blk in
       (match b.term with
        | Branch { rel; a; b = y; then_; else_ } ->
          let nxt = if evaluate rel (value fr a) (value fr y) <> 0L then then_ else else_ in
          enter fr (Some b.id) (block fr.fn nxt);
          loop mc stack
        | Jump { target } ->
          enter fr (Some b.id) (block fr.fn target);
          loop mc stack
        | Ret { value = v } ->
          let r = match v with None -> 0L | Some v -> value fr v in
          mc.sp <- fr.fp;
          (match callers, fr.ret_dst with
           | caller :: _, Some d -> Hashtbl.replace caller.env d r
           | _ -> ());
          loop mc callers))

let run ?(stdin = "") ?(fuel = 50_000_000) (m : module_) : outcome =
  let mc = load_module ~stdin ~fuel m in
  let ending =
    match loop mc [ push mc (Hashtbl.find mc.funcs m.main) [] None None ] with
    | () -> Exited 0
    | exception Exit c -> Exited c
    (* a bad address or a stack overflow: what the machine code does, SIGSEGV *)
    | exception Memory_error e -> Fault e
    | exception Fuel_spent -> Out_of_fuel
  in
  { output = Buffer.contents mc.rt.out; steps = mc.steps; ending }

let exit_code = function Exited c -> c | Fault _ -> sigsegv | Out_of_fuel -> 124
