(* What the selectors of all three machines share: the shape of a routine, the register
   classes, the hoisted constants.  Each machine gives its own instruction patterns as a
   [Common.ops] (select.ml for RISC-V, aarch64.ml, x86_64.ml).

   Python counterpart: Sable/sable/target/common.py.
   Book: Sable/doc/07-select.md, Sable/doc/18-targets.md.

   The shape of a routine is Appel's: at entry the callee-saved registers are
   moved into temps, then the parameters out of the argument registers and
   the static link out of its register; the blocks follow in the order of
   [Cfg.layout]; at a return the result goes to the result register and the
   callee-saved temps go back. A call is one instruction that reads the
   argument registers it uses and defines every caller-saved register.
   Arguments past the eighth go on the stack the same way on every target:
   the caller stores the ninth at its sp, the tenth at sp+8, ... (the
   outgoing area, [Quadinterp.outgoing_size]) before it fills the argument
   registers, and the callee, whose fp is that sp, loads them at entry from
   fp, fp+8, ... A
   conditional branch lists both successors; when neither is the next block
   the fall-through gets a label of its own (.f, numbered by the length of
   the output so far). *)

open Sable_ir
open Quad
open Assem
module IS = Set.Make (Int)

let block_label (f : function_) b = Printf.sprintf ".L%s.B%d" f.name b

(** Where a call argument goes, on every target: (false, k) the k-th argument
    register of its class, (true, k) the stack at sp + 8k (doc/23-real.md §4). *)
let arg_places (reals : bool list) : (bool * int) list =
  let used = [| 0; 0 |] (* registers taken: integer, real *) in
  let stack = ref 0 in
  List.map
    (fun real ->
      let c = if real then 1 else 0 in
      if used.(c) < 8 then begin
        let k = used.(c) in
        used.(c) <- k + 1;
        (false, k)
      end
      else begin
        let k = !stack in
        incr stack;
        (true, k)
      end)
    reals

(** Whether a routine touches the floating-point registers: a real temp, a
    real parameter or result, or a call of a routine that has one. *)
let uses_reals (f : function_) fsig =
  let calls_real = function
    | Call { fn; _ } -> List.mem_assoc fn fsig
    | _ -> false in
  f.fregs
  && (Hashtbl.length f.freal > 0
      || List.mem_assoc f.name fsig
      || List.exists (fun b -> List.exists calls_real b.body) (blocks f))

(** The argument classes of a call of [fn] with [n] arguments, and whether the result is a real. *)
let sig_of fsig fn n =
  match List.assoc_opt fn fsig with
  | Some (a, r) -> (a, r)
  | None -> (List.init n (fun _ -> false), false)

let rec zip3 a b c =
  match a, b, c with
  | x :: a, y :: b, z :: c -> (x, y, z) :: zip3 a b c
  | _ -> []

(* The prefix of the literal pool's labels, and the label of real constant v
   (its bits) in the module's literal pool (target/common.py literal). *)
let pool_prefix = "__sable_real_"
let literal (v : int64) = Printf.sprintf "%s%016Lx" pool_prefix v

(* The selector of one routine, on every target: built by [make] and read by
   [run], which returns the instructions; one routine's lifetime.  The
   machine's own parts ([ops]) are given at [make]; everything else is the
   shared driver's own state, mutated by the functions below. *)
type sel = {
  target : Target.t;
  f : function_;
  ops : ops;
  callee_saved : int list;  (** the callee-saved registers to save, both classes *)
  tune : Target.tuning option;  (** None at -O0 *)
  fsig : (string * fsig) list;  (** the module's routines with a real parameter or result *)
  fpu : bool;  (** the routine touches the floating-point registers *)
  mutable out : instr list;  (** the instructions so far, reversed *)
  mutable count : int;  (** [List.length out] *)
  mutable saves : (int * int) list;  (** (callee-saved register, the temp that keeps it) *)
  mutable flip : Layout.IS.t;  (** -O: branches to their else, jumping to their then *)
  mutable homes : (block_id, block_id) Hashtbl.t;  (** loop block -> preheader (-O) *)
  mutable room : (block_id, int option) Hashtbl.t;  (** preheader -> how many constants *)
  mutable cur : block_id;  (** the block being selected *)
  mutable framed : bool;  (** false before a shrink-wrapped frame *)
  consts : (block_id * int64, int) Hashtbl.t;  (** (preheader, value) -> temp *)
  fconsts : (block_id * int64, int) Hashtbl.t;  (** the same as consts, for real constants *)
  pending : (block_id, (int64 * int) list) Hashtbl.t;  (** preheader -> [(value, temp)], reversed *)
}

(* The machine's own parts of a selector: instruction patterns, written once per machine. *)
and ops = {
  li : sel -> int -> int64 -> unit;  (** a constant into a register *)
  store_arg : sel -> int -> operand -> unit;
      (** an argument past the eighth into the outgoing area, at sp + the offset *)
  call_asm : string -> string;  (** the assembly of a call of the routine *)
  jump_asm : string -> string;  (** the assembly of a jump to the label *)
  quad : sel -> quad -> unit;  (** the quads that the register classes do not change *)
  branch : sel -> op -> operand -> operand -> string -> string list Lazy.t -> unit;
      (** a conditional branch to the label when a rel b; the list holds both successors.
          The else's jump gets a label made from [count], when the list is first forced:
          a machine forces it before or after the instructions that read a and b, and the
          labels differ by their number (so keep the order of the first selectors) *)
  fconst_asm : int64 -> string * int list;
      (** the real whose bits are v into `d0, and the sources *)
  cross : bool -> string;
      (** the move of 64 bits into the other register file (true: into a real one) *)
  fbinop : sel -> int -> op -> operand -> operand -> unit;
      (** an operator on reals, or between reals and integers (doc/23-real.md §4) *)
  fload : sel -> int -> int -> int64 -> unit;  (** [fload s d base off] *)
  fstore : sel -> int -> int -> int64 -> unit;  (** [fstore s src base off] *)
  start_block : sel -> block -> unit;  (** called before the quads of each block are selected *)
}

(* A selector's own state, fresh; the machine's parts are filled in by the
   caller. Whether the routine touches the floating-point registers, and the
   callee-saved registers it must save (the integer ones only, if not). *)
let prepare (f : function_) callee_saved fsig =
  f.freal <- (if f.fregs then Fclass.real_temps f fsig else Hashtbl.create 1);
  let fpu = uses_reals f fsig in
  (fpu, if fpu then callee_saved else List.filter (fun r -> r < 32) callee_saved)

(** A selector for [f] with the machine's parts given; its own state fresh. *)
let make (target : Target.t) (f : function_) ~callee_saved ~tune ~fsig ~fpu ops =
  { target; f; ops; callee_saved; tune; fsig; fpu; out = []; count = 0; saves = [];
    flip = Layout.IS.empty; homes = Hashtbl.create 1; room = Hashtbl.create 1; cur = -1;
    framed = (match tune with Some (tn : Target.tuning) -> tn.wrap = None | None -> true);
    consts = Hashtbl.create 8; fconsts = Hashtbl.create 8; pending = Hashtbl.create 8 }

(** How often each temp of [f] is read, into [counts] (common.py use_counts). *)
let use_counts (f : function_) (counts : (int, int) Hashtbl.t) =
  Hashtbl.reset counts;
  let count t =
    Hashtbl.replace counts t (1 + Option.value (Hashtbl.find_opt counts t) ~default:0)
  in
  List.iter
    (fun (blk : block) ->
      List.iter
        (fun (p : phi) -> List.iter (function _, Temp t -> count t | _ -> ()) p.args)
        blk.phis;
      List.iter (fun q -> List.iter count (Quad.uses q)) blk.body;
      List.iter count (Quad.term_uses blk.term))
    (blocks f)

let emit s i =
  s.out <- i :: s.out;
  s.count <- s.count + 1
let tmp s = new_temp s.f
(* A fresh temp for a real: it goes in a floating-point register. *)
let ftmp s =
  let t = new_temp s.f in
  Hashtbl.replace s.f.freal t ();
  t

(** Whether temp t is in a floating-point register. *)
let isf s t = s.f.fregs && (Hashtbl.mem s.f.freal t || (32 <= t && t < 64))

let op s ?jumps ?slot asm dst src = emit s (oper ?jumps ?slot asm dst src)
let mv s d src =
  if d <> src then begin
    let asm = if isf s d then s.target.float.move_asm else s.target.int.move_asm in
    emit s (Move { asm; dst = d; src })
  end

(** (advanced: -O only; doc/21-backopt.md §2) The preheader in which to
    build constant [v] for the current block, or None to build it in place:
    outside a loop, or when the preheader has no room left for another
    ([built] has the constants it already has). *)
let hoist_to s built v =
  match Hashtbl.find_opt s.homes s.cur with
  | Some pre when not (Hashtbl.mem built (pre, v)) -> (
    match Hashtbl.find s.room pre with
    | Some room when List.length (Tbl.list s.pending pre) >= room -> None
    | _ -> Some pre)
  | x -> x

(** An operand in a register: the zero register for 0 if there is one,
    otherwise a fresh temp (at -O, in the loop's preheader). *)
let const s v =
  match hoist_to s s.consts v with
  | None ->
    let r = tmp s in
    s.ops.li s r v;
    r
  | Some pre ->
    (match Hashtbl.find_opt s.consts (pre, v) with
     | Some t -> t
     | None ->
       let t = tmp s in
       Hashtbl.replace s.consts (pre, v) t;
       Tbl.push s.pending pre (v, t);
       t)

(** A floating-point register that holds the real whose bits are v: like
    [const], built before the loop at -O. *)
let fconst s v =
  match hoist_to s s.fconsts v with
  | None ->
    let t = ftmp s in
    let asm, src = s.ops.fconst_asm v in
    op s asm [ t ] src;
    t
  | Some pre ->
    (match Hashtbl.find_opt s.fconsts (pre, v) with
     | Some t -> t
     | None ->
       let t = ftmp s in
       Hashtbl.replace s.fconsts (pre, v) t;
       Tbl.push s.pending pre (v, t);
       t)

let reg s = function
  | Temp t when isf s t ->
    (* a real's bits, moved across *)
    let x = tmp s in
    op s (s.ops.cross false) [ x ] [ t ];
    x
  | Temp t -> t
  | Imm 0L when s.target.zero <> None -> Option.get s.target.zero
  | Imm v -> const s v

let to_ s d = function Imm v -> s.ops.li s d v | Temp t -> mv s d t

(** An operand in a floating-point register. *)
let freg s = function
  | Imm v -> fconst s v
  | Temp t when isf s t -> t
  | Temp t ->
    let x = ftmp s in
    op s (s.ops.cross true) [ x ] [ t ];
    x

(** [make r] writes a register of the class [real]; d gets its value, moved
    across if d is of the other class. *)
let into s d real make =
  if isf s d = real then make d
  else begin
    let r = if real then ftmp s else tmp s in
    make r;
    op s (s.ops.cross (not real)) [ d ] [ r ]
  end

(** d := o, whatever the classes of d and o. *)
let move_to s d o =
  if not s.f.fregs then to_ s d o
  else if isf s d then (
    match o with
    | Imm v ->
      let asm, src = s.ops.fconst_asm v in
      op s asm [ d ] src
    | Temp t when isf s t -> mv s d t
    | Temp t -> op s (s.ops.cross true) [ d ] [ t ])
  else
    match o with
    | Temp t when isf s t -> op s (s.ops.cross false) [ d ] [ t ]
    | _ -> to_ s d o

(** Every quad: those whose selection the classes change here, the rest by the machine. *)
let rec quad s q = if not (real_quad s q) then s.ops.quad s q

and real_quad s q =
  if not s.f.fregs then false
  else
    match q with
    | Bin { dst; op = op_; a; b } when real_result op_ || real_operands op_ ->
      if op_ = F2B || op_ = B2F then move_to s dst a  (* the same bits, moved across if need be *)
      else s.ops.fbinop s dst op_ a b;
      true
    | Bin { dst; op = op_; a; b } when isf s dst ->
      (* an integer operator into a real temp: computed in an integer register *)
      into s dst false (fun r -> quad s (Bin { dst = r; op = op_; a; b }));
      true
    | Copy { dst; src } ->
      move_to s dst src;
      true
    | Load { dst; base; off; width } when isf s dst ->
      if width = 8 then s.ops.fload s dst base off
      else into s dst false (fun r -> quad s (Load { dst = r; base; off; width }));
      true
    | Store { base; off; src = Temp t; width = 8 } when isf s t ->
      s.ops.fstore s t base off;
      true
    | _ -> false

let call s d fn (args : operand list) lk =
  let t = s.target in
  let reals, real_res = sig_of s.fsig fn (List.length args) in
  let places = arg_places reals in
  (* past the eighth of a class: at sp, sp+8, ... *)
  List.iter2 (fun a (stack, k) -> if stack then s.ops.store_arg s (8 * k) a) args places;
  let regs =
    List.filter_map
      (fun (a, r, (stack, k)) ->
        if stack then None
        else begin
          let reg = List.nth (if r then t.float.args else t.int.args) k in
          move_to s reg a;
          Some reg
        end)
      (zip3 args reals places)
  in
  let used = regs @ (match lk with Some l -> to_ s t.link l; [ t.link ] | None -> []) in
  op s (s.ops.call_asm fn) (Target.caller t @ if s.fpu then Target.fcaller t else []) used;
  let ret = if List.mem_assoc fn s.fsig && real_res then Target.fret t else t.int.ret in
  Option.iter (fun d -> move_to s d (Temp ret)) d

let term s tm nxt here =
  let f = s.f and t = s.target in
  match tm with
  | Jump { target } ->
    if Some target <> nxt then
      let l = block_label f target in
      op s ~jumps:[ l ] (s.ops.jump_asm l) [] []
  | Branch { rel; a; b; then_; else_ } ->
    let rel, th, el =
      (* fall into then, or (-O) jump to the colder then: branch on the negation *)
      if Some then_ = nxt || (Some else_ <> nxt && Layout.IS.mem here s.flip) then
        (negate rel, else_, then_)
      else (rel, then_, else_)
    in
    let lt = block_label f th and le = block_label f el in
    let jumps = lazy [ lt; (if Some el = nxt then le else lt ^ ".f" ^ string_of_int s.count) ] in
    s.ops.branch s rel a b lt jumps;
    let fall = List.nth (Lazy.force jumps) 1 in
    if Some el <> nxt then begin
      emit s (Label { asm = fall ^ ":"; label = fall });
      op s ~jumps:[ le ] (s.ops.jump_asm le) [] []
    end
  | Ret { value } ->
    let ret =
      match List.assoc_opt f.name s.fsig with Some (_, true) -> Target.fret t | _ -> t.int.ret
    in
    Option.iter (fun v -> move_to s ret v) value;
    if s.framed then List.iter (fun (r, x) -> mv s r x) s.saves;
    let src = (if value <> None then [ ret ] else []) @ List.map fst s.saves in
    op s ~jumps:[] "ret" [] src

let shrink_wrap s = match s.tune with Some t -> t.wrap | None -> None

(* The order of the blocks: Cfg.layout, or at -O the rotated layout with the
   branches it flips; shrink-wrapped (doc/21-backopt.md §3), the entry, the
   frameless return, then the rest. *)
let block_order s =
  let f = s.f in
  let order =
    match s.tune with
    | None -> Cfg.layout f
    | Some tune ->
      let order, flip =
        if tune.rotate then Layout.rotated_layout f else (Cfg.layout f, Layout.IS.empty)
      in
      s.flip <- flip;
      if tune.hoist then begin
        let homes, room = Layout.hoist_homes f tune.saved in
        s.homes <- homes;
        s.room <- room
      end;
      order
  in
  match shrink_wrap s with
  | None -> order
  | Some w ->
    let x =
      match (block f f.entry).term with
      | Branch r -> if r.else_ = w then r.then_ else r.else_
      | _ -> assert false
    in
    f.entry :: x :: List.filter (fun b -> b <> f.entry && b <> x) order

(* The entry: each callee-saved register into a temp of its class (not
   before a shrink-wrapped frame), then the parameters and the static link. *)
let entry s =
  let f = s.f and t = s.target in
  emit s (Label { asm = f.name ^ ":"; label = f.name });
  List.iter
    (fun r ->
      let x = if r >= 32 then ftmp s else tmp s in
      s.saves <- s.saves @ [ (r, x) ];
      if shrink_wrap s = None then mv s x r)
    s.callee_saved;

  (* the parameters: the first eight of each class arrive in registers *)
  let reals, _ = sig_of s.fsig f.name (List.length f.params) in
  let places = zip3 f.params reals (arg_places reals) in
  List.iter
    (fun (p, real, (stack, k)) ->
      if not stack then move_to s p (Temp (List.nth (if real then t.float.args else t.int.args) k)))
    places;
  (* the caller stored the ones past the eighth of a class at its sp: our fp *)
  List.iter
    (fun (p, _, (stack, k)) ->
      if stack then quad s (Load { dst = p; base = t.fp; off = Int64.of_int (8 * k); width = 8 }))
    places;
  Option.iter (fun l -> mv s l t.link) f.link

(* The blocks in [order].  The result maps the position of each preheader's
   jump to the preheader, for the hoisted constants. *)
let select_blocks s order =
  let f = s.f in
  let pres = Hashtbl.fold (fun _ p acc -> IS.add p acc) s.homes IS.empty in
  let at = Hashtbl.create 8 in
  let rec go = function
    | [] -> ()
    | b :: rest ->
      let nxt = match rest with n :: _ -> Some n | [] -> None in
      let blk = block f b in
      let lab = block_label f b in
      emit s (Label { asm = lab ^ ":"; label = lab });
      if Some b = shrink_wrap s then begin
        (* the frame is set up here (emit) *)
        let fl = Layout.frame_label f in
        emit s (Label { asm = fl ^ ":"; label = fl });
        s.framed <- true;
        List.iter (fun (r, x) -> mv s x r) s.saves
      end;
      s.cur <- b;
      s.ops.start_block s blk;
      List.iter (quad s) blk.body;
      if IS.mem b pres then Hashtbl.replace at s.count b;
      term s blk.term nxt b;
      go rest
  in
  go order;
  at

(* The constants hoisted into preheader [p], selected on their own. *)
let hoisted_constants s p =
  let saved = s.out and count = s.count in
  s.out <- [];
  List.iter
    (fun (v, x) ->
      if Hashtbl.mem s.f.freal x then begin
        let asm, src = s.ops.fconst_asm v in
        op s asm [ x ] src
      end
      else s.ops.li s x v)
    (List.rev (Tbl.list s.pending p));
  let l = List.rev s.out in
  s.out <- saved;
  s.count <- count;
  l

(** The routine's instructions: its entry, then its blocks in layout order,
    with the hoisted constants before each preheader's jump. *)
let run s =
  let order = block_order s in
  entry s;
  let at = select_blocks s order in
  let out = List.rev s.out in
  let hoisted k = match Hashtbl.find_opt at k with Some p -> hoisted_constants s p | None -> [] in
  List.concat (List.mapi (fun k i -> hoisted k @ [ i ]) out) @ hoisted (List.length out)

(** The loop of every target's [emit_function]: [header] first, [prologue
    size] after the routine's label (or its frame label, when shrink-wrapped)
    when the routine needs a frame, [epilogue size] before each ret inside
    the frame; [frame_offset] fills in a slot's offset.  [calls] are the
    prefixes of the instructions that call. *)
let emit_code ~fp ~(format : int -> Target.colour -> instr -> string) ~header ~calls ~prologue
    ~epilogue ~frame_offset (f : function_) (code : instr list) (colour : Target.colour)
    (offsets : (int, int) Hashtbl.t) =
  let _, size = Quadinterp.frame_layout f in
  let format = format (Quad.phys f) in
  let framed = Target.needs_frame f code fp calls in
  let wrap = Layout.frame_label f in
  let start =
    if List.exists (function Label { label; _ } -> label = wrap | _ -> false) code then wrap
    else f.name
  in
  let col r = Option.value ~default:r (Hashtbl.find_opt colour r) in
  let line (inside, acc) i =
    match i with
    | Label { label; _ } ->
      let acc = (label ^ ":") :: acc in
      if label = start then (true, if framed then List.rev_append (prologue size) acc else acc)
      else (inside, acc)
    | Move { dst; src; _ } -> (inside, if col dst <> col src then format colour i :: acc else acc)
    | Oper { asm = "ret"; _ } ->
      (inside, "    ret" :: (if framed && inside then List.rev_append (epilogue size) acc else acc))
    | Oper { asm; dst; src; slot; _ } ->
      let text =
        match slot with None -> asm | Some sl -> frame_offset asm (Hashtbl.find offsets sl)
      in
      (inside, format colour (oper text dst src) :: acc)
  in
  List.rev (snd (List.fold_left line (false, List.rev header) code))

(** [emit_function] for AArch64 and x86-64. *)
let emit_function (t : Target.t) ~p2align ~call ~prologue ~epilogue ~frame_offset globl f code
    colour offsets =
  emit_code ~fp:t.fp ~format:(fun phys colour i -> Target.format_instr ~colour ~phys t i)
    ~header:[ Target.globl_line f globl; "    .p2align " ^ string_of_int p2align ]
    ~calls:[ call ] ~prologue ~epilogue:(fun _ -> epilogue) ~frame_offset f code colour offsets

(* The literal pool of real constants: one label per bit pattern (literal). *)
let pool_prefix = pool_prefix
let literal = literal

(** The literal pool of the real constants that [lines] read, in .rodata. *)
let pool (lines : string list) : string list =
  let seen = Hashtbl.create 8 in
  let n = String.length pool_prefix in
  let is_hex c = ('0' <= c && c <= '9') || ('a' <= c && c <= 'f') in
  List.iter
    (fun l ->
      let len = String.length l in
      let rec go i =
        if i + n + 16 <= len then
          if String.sub l i n = pool_prefix && String.for_all is_hex (String.sub l (i + n) 16)
          then begin
            Hashtbl.replace seen (String.sub l (i + n) 16) ();
            go (i + n + 16)
          end
          else go (i + 1)
      in
      go 0)
    lines;
  let hs = List.sort compare (Hashtbl.fold (fun h () acc -> h :: acc) seen []) in
  if hs = [] then []
  else
    (* 16 bytes each, aligned: x86-64's andpd and xorpd read 16 *)
    [ "    .section .rodata"; "    .p2align 4" ]
    @ List.concat_map (fun h -> [ pool_prefix ^ h ^ ":"; "    .quad 0x" ^ h ^ ", 0" ]) hs
