(* An interpreter for Quad IR, before or after SSA (port of quadinterp.py and
   of the run-time library of runtime.py).

   It is the reference the optimisations are tested against.  φ-functions
   are evaluated at the entry of their block, all at once, with the values
   on the edge just taken.  Values are [int64]. *)

open Quad

let mem_size = 1 lsl 25
let data_base = 0x10000
let stack_top = mem_size - 16

exception Exit of int
exception Out_of_fuel
exception Memory_error of string

type result = {
  output : string;
  code : int;
  steps : int;
  fault : string;     (* a bad address: the machine code gets SIGSEGV (code -11) *)
}

(** Offsets of slots below the frame pointer (ra and the old fp take 16
    bytes), and the frame size. *)
(* The bytes at the bottom of the frame where the routine stores the
   arguments past the eighth of its calls (8 each, at sp, sp+8, ...): as many
   as its largest call needs. *)
let outgoing_size (f : function_) =
  let n = ref 0 in
  List.iter
    (fun (_, (b : block)) ->
      List.iter (function Call { args; _ } -> n := max !n (List.length args - 8) | _ -> ()) b.body)
    (Ordered_table.bindings f.blocks);
  8 * !n

(* Offsets of slots below the frame pointer (ra and the old fp take 16
   bytes), and the size of the frame: the slots and, below them, at the
   stack pointer, the outgoing arguments. *)
let frame_layout (f : function_) : (slot_id * int) list * int =
  let off = ref 16 in
  let offsets =
    List.map
      (fun (sid, (s : slot)) ->
        off := !off + s.size;
        off := (!off + s.align - 1) / s.align * s.align;
        (sid, - !off))
      (Ordered_table.bindings f.slots)
  in
  (offsets, (!off + outgoing_size f + 15) / 16 * 16)

(* ------------------------------------------------------------ memory *)

type rt = {
  mem : Bytes.t;
  mutable heap : int;
  out : Buffer.t;
  inp : string;
  mutable ip : int;
}

let check rt a n =
  ignore rt;
  (* Python's f"{a:#x}": a negative address as -0x... *)
  if a < 0x1000 || a + n > mem_size then
    raise (Memory_error (if a < 0 then Printf.sprintf "bad address -%#Lx" (Int64.neg (Int64.of_int a))
                         else Printf.sprintf "bad address %#x" a))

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
  Buffer.add_string rt.out (Printf.sprintf "Runtime error %d\n" code);
  raise (Exit code)

let pad rt s w =
  (* compare as int64: [Int64.to_int] of a width near min_int64 would wrap to a large one *)
  let len = Int64.of_int (String.length s) in
  if Int64.compare w len > 0 then Buffer.add_string rt.out (String.make (Int64.to_int (Int64.sub w len)) ' ');
  Buffer.add_string rt.out s

let peek rt = if rt.ip < String.length rt.inp then Char.code rt.inp.[rt.ip] else -1
let is_digit c = c >= 48 && c <= 57

let rt_call rt name (args : int64 list) : int64 =
  let name = if String.length name > 5 && String.sub name 0 5 = "__rt_" then String.sub name 5 (String.length name - 5) else name in
  let i = Int64.to_int in
  let unit () = 0L in
  match name, args with
  | "write_int", [ v; w ] -> pad rt (Int64.to_string v) w; unit ()
  | "write_char", [ c; w ] -> pad rt (String.make 1 (Char.chr (i c land 255))) w; unit ()
  | "write_bool", [ b; w ] -> pad rt (if i b land 255 <> 0 then "TRUE" else "FALSE") w; unit ()
  | "write_str", [ a; w ] -> pad rt (pstr rt (i a)) w; unit ()
  | "writeln", [] -> Buffer.add_char rt.out '\n'; unit ()
  | "read_int", [] ->
    while (match peek rt with 32 | 9 | 13 | 10 -> true | _ -> false) do rt.ip <- rt.ip + 1 done;
    let neg = ref false in
    if peek rt = 45 || peek rt = 43 then (neg := peek rt = 45; rt.ip <- rt.ip + 1);
    if not (is_digit (peek rt)) then fail rt 106;
    let v = ref 0L in
    while is_digit (peek rt) do
      v := Int64.add (Int64.mul !v 10L) (Int64.of_int (peek rt - 48));
      rt.ip <- rt.ip + 1
    done;
    if !neg then Int64.neg !v else !v
  | "read_char", [] ->
    let c = peek rt in
    if c = -1 then 26L else (rt.ip <- rt.ip + 1; Int64.of_int c)
  | "read_str", [ a; maxlen ] ->
    let b = Buffer.create 16 in
    while peek rt <> -1 && peek rt <> 10 && Int64.of_int (Buffer.length b) < maxlen do
      Buffer.add_char b (Char.chr (peek rt));
      rt.ip <- rt.ip + 1
    done;
    set_pstr rt (i a) (Buffer.contents b) (i maxlen); unit ()
  | "readln", [] ->
    let stop = ref false in
    while not !stop && peek rt <> -1 do
      let c = peek rt in
      rt.ip <- rt.ip + 1;
      if c = 10 then stop := true
    done;
    unit ()
  | "str_assign", [ dst; maxlen; src ] -> set_pstr rt (i dst) (pstr rt (i src)) (i maxlen); unit ()
  | "str_concat", [ dst; a; b ] -> set_pstr rt (i dst) (pstr rt (i a) ^ pstr rt (i b)) 255; unit ()
  | "str_cmp", [ a; b ] -> Int64.of_int (compare (pstr rt (i a)) (pstr rt (i b)))
  | "str_copy", [ dst; s; ix; n ] ->
    let src = pstr rt (i s) in
    let ix = if ix < 1L then 1L else ix in
    let len = Int64.of_int (String.length src) in
    let part =
      if ix <= len then
        let st = Int64.to_int ix - 1 in
        let cnt = if n < 0L then 0 else if n > len then String.length src else Int64.to_int n in
        String.sub src st (min cnt (String.length src - st))
      else ""
    in
    set_pstr rt (i dst) part 255; unit ()
  | "str_pos", [ sub; s ] ->
    let x = pstr rt (i sub) and y = pstr rt (i s) in
    if x = "" then 0L
    else begin
      let lx = String.length x and ly = String.length y in
      let rec find k = if k + lx > ly then -1 else if String.sub y k lx = x then k else find (k + 1) in
      Int64.of_int (find 0 + 1)
    end
  | "int_str", [ v; dst; maxlen ] -> set_pstr rt (i dst) (Int64.to_string v) (i maxlen); unit ()
  | "upcase", [ c ] -> if c >= 97L && c <= 122L then Int64.sub c 32L else c
  | "memcpy", [ dst; src; n ] ->
    let n = i n in
    check rt (i dst) n; check rt (i src) n;
    if n > 0 then Bytes.blit rt.mem (i src) rt.mem (i dst) n;
    unit ()
  | "memzero", [ dst; n ] ->
    let n = i n in
    check rt (i dst) n;
    if n > 0 then Bytes.fill rt.mem (i dst) n '\000';
    unit ()
  | "new", [ n ] ->
    let a = rt.heap in
    rt.heap <- rt.heap + ((max (i n) 1 + 7) land lnot 7);
    if rt.heap >= stack_top - (1 lsl 22) then fail rt 203;
    check rt a (i n);
    if i n > 0 then Bytes.fill rt.mem a (i n) '\000';
    Int64.of_int a
  | "set_in", [ x; s ] ->
    if x >= 0L && x <= 255L then
      let x = i x in
      Int64.of_int ((Bytes.get_uint8 rt.mem (i s + (x lsr 3)) lsr (x land 7)) land 1)
    else 0L
  | "set_range", [ s; a; b ] ->
    let lo = max (i a) 0 and hi = min (i b) 255 in
    for x = lo to hi do
      let p = i s + (x lsr 3) in
      Bytes.set_uint8 rt.mem p (Bytes.get_uint8 rt.mem p lor (1 lsl (x land 7)))
    done;
    unit ()
  | ("set_union" | "set_inter" | "set_diff"), [ dst; a; b ] ->
    let f =
      match name with
      | "set_union" -> fun x y -> x lor y
      | "set_inter" -> fun x y -> x land y
      | _ -> fun x y -> x land lnot y
    in
    for k = 0 to 31 do
      Bytes.set_uint8 rt.mem (i dst + k)
        (f (Bytes.get_uint8 rt.mem (i a + k)) (Bytes.get_uint8 rt.mem (i b + k)) land 255)
    done;
    unit ()
  | "set_eq", [ a; b ] -> of_bool (Bytes.sub rt.mem (i a) 32 = Bytes.sub rt.mem (i b) 32)
  | "set_le", [ a; b ] ->
    let ok = ref true in
    for k = 0 to 31 do
      if Bytes.get_uint8 rt.mem (i a + k) land lnot (Bytes.get_uint8 rt.mem (i b + k)) <> 0 then ok := false
    done;
    of_bool !ok
  | "halt", [ n ] -> raise (Exit (i n))
  | _ -> failwith (Printf.sprintf "no runtime routine %s/%d" name (List.length args))

(* ----------------------------------------------------------- running *)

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

let run_exn ~stdin ~fuel (m : module_) (rt_out : rt option ref) (steps : int ref) : int =
  let funcs = Hashtbl.create 16 in
  List.iter (fun f -> Hashtbl.replace funcs f.name f) m.functions;
  let mem = Bytes.make mem_size '\000' in
  let labels = Hashtbl.create 16 in
  let a = ref data_base in
  List.iter
    (fun d ->
      a := (!a + d.dalign - 1) / d.dalign * d.dalign;
      Hashtbl.replace labels d.label !a;
      (match d.init with Some s -> Bytes.blit_string s 0 mem !a (String.length s) | None -> ());
      a := !a + d.dsize)
    m.data;
  let rt = { mem; heap = (!a + 4095) / 4096 * 4096; out = Buffer.create 256; inp = stdin; ip = 0 } in
  rt_out := Some rt;
  let layouts = Hashtbl.create 16 in
  let slot_offset = Hashtbl.create 16 in
  List.iter
    (fun f ->
      let offs, size = frame_layout f in
      Hashtbl.replace layouts f.name size;
      List.iter (fun (s, o) -> Hashtbl.replace slot_offset s o) offs)
    m.functions;
  let sp = ref stack_top in
  let tick () = incr steps; if !steps > fuel then raise Out_of_fuel in
  let get fr t =
    match Hashtbl.find_opt fr.env t with Some v -> v | None -> failwith (Printf.sprintf "%s: %%%d undefined" fr.fn.name t) in
  let value fr = function Imm v -> v | Temp t -> get fr t in
  let addr fr t off =
    (* past OCaml's 63 bits the address is bad anyway: say so as check would *)
    let a = Int64.add (get fr t) off in
    if Int64.compare a (Int64.of_int max_int) > 0 || Int64.compare a (Int64.of_int min_int) < 0 then
      raise (Memory_error (if Int64.compare a 0L < 0 then Printf.sprintf "bad address -%#Lx" (Int64.neg a)
                           else Printf.sprintf "bad address %#Lx" a))
    else Int64.to_int a
  in
  (* enter block [b] of [fr]: its φ-functions with the values on the edge from [prev] *)
  let enter fr prev b =
    if b.phis <> [] then begin
      let prev = match prev with Some p -> p | None -> failwith "φ in the entry block" in
      let nw = List.map (fun p -> (p.pdst, value fr (phi_get p prev))) b.phis in
      List.iter (fun (d, v) -> Hashtbl.replace fr.env d v) nw
    end;
    fr.blk <- b;
    fr.rest <- b.body in
  let push f (args : int64 list) (link : int64 option) ret_dst =
    let size = Hashtbl.find layouts f.name in
    let fp = !sp in
    sp := !sp - size;
    if !sp < stack_top - (1 lsl 23) then raise (Memory_error "stack overflow");
    let env : (temp, int64) Hashtbl.t = Hashtbl.create 64 in
    List.iter2 (fun p v -> Hashtbl.replace env p v) f.params args;
    (match f.link, link with
     | Some l, Some v -> Hashtbl.replace env l v
     | Some _, None -> failwith "missing static link"
     | None, _ -> ());
    let b = block f f.entry in
    let fr = { fn = f; env; fp; blk = b; rest = []; ret_dst } in
    enter fr None b;
    fr in
  let stack = ref [ push (Hashtbl.find funcs m.main) [] None None ] in
  let result = ref None in
  while !result = None do
    let fr = List.hd !stack in
    match fr.rest with
    | q :: rest ->
      fr.rest <- rest;
      tick ();
      (match q with
       | Bin { dst; op; a; b } -> Hashtbl.replace fr.env dst (evaluate op (value fr a) (value fr b))
       | Copy { dst; src } -> Hashtbl.replace fr.env dst (value fr src)
       | Load { dst; base; off; width } -> Hashtbl.replace fr.env dst (load rt (addr fr base off) width)
       | Store { base; off; src; width } -> store rt (addr fr base off) (value fr src) width
       | FrameAddr { dst; slot; base } ->
         let bv = match base with None -> fr.fp | Some b -> Int64.to_int (get fr b) in
         Hashtbl.replace fr.env dst
           (Int64.of_int (bv + match slot with None -> 0 | Some s -> Hashtbl.find slot_offset s))
       | Addr { dst; sym } -> Hashtbl.replace fr.env dst (Int64.of_int (Hashtbl.find labels sym))
       | Call { dst; fn; args; link } ->
         let vs = List.map (value fr) args in
         (match Hashtbl.find_opt funcs fn with
          | Some g -> stack := push g vs (Option.map (value fr) link) dst :: !stack
          | None ->
            let r = rt_call rt fn vs in
            (match dst with Some d -> Hashtbl.replace fr.env d r | None -> ()))
       | Check { code; rel; a; b } -> if evaluate rel (value fr a) (value fr b) = 0L then fail rt code
       | Phi _ -> failwith "φ inside a block body")
    | [] ->
      tick ();
      let b = fr.blk in
      (match b.term with
       | Branch { rel; a; b = y; then_; else_ } ->
         let nxt = if evaluate rel (value fr a) (value fr y) <> 0L then then_ else else_ in
         enter fr (Some b.id) (block fr.fn nxt)
       | Jump { target } -> enter fr (Some b.id) (block fr.fn target)
       | Ret { value = v } ->
         let r = match v with None -> 0L | Some v -> value fr v in
         sp := fr.fp;
         (match List.tl !stack with
          | [] -> result := Some r
          | caller :: _ as rest ->
            stack := rest;
            (match fr.ret_dst with Some d -> Hashtbl.replace caller.env d r | None -> ())))
  done;
  0

(* The output so far when the fuel runs out (Python's OutOfFuel). *)
exception Out_of_fuel_after of string * int

let sigsegv = -11

let run ?(stdin = "") ?(fuel = 50_000_000) (m : module_) : result =
  let rt = ref None and steps = ref 0 in
  let output () = match !rt with Some r -> Buffer.contents r.out | None -> "" in
  match run_exn ~stdin ~fuel m rt steps with
  | code -> { output = output (); code; steps = !steps; fault = "" }
  | exception Exit c -> { output = output (); code = c; steps = !steps; fault = "" }
  (* a bad address or a stack overflow: what the machine code does, SIGSEGV *)
  | exception Memory_error e -> { output = output (); code = sigsegv; steps = !steps; fault = e }
  | exception Out_of_fuel -> raise (Out_of_fuel_after (output (), !steps))
