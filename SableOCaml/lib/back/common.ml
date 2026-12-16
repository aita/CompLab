(* What the selectors of AArch64 and x86-64 share (port of
   Sable/sable/target/common.py; RISC-V keeps its own selector, select.ml).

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

type sel = {
  t : Target.t;
  f : function_;
  mutable out : instr list;  (* reversed *)
  mutable count : int;  (* List.length out *)
  callee_saved : int list;
  mutable saves : (int * int) list;
  tune : Target.tuning option;
  mutable flip : Layout.IS.t;  (** -O: branches to their else, jumping to their then *)
  mutable homes : (block_id, block_id) Hashtbl.t;  (** loop block -> preheader (-O) *)
  mutable room : (block_id, int option) Hashtbl.t;  (** preheader -> how many constants *)
  mutable cur : block_id;  (** the block being selected *)
  mutable framed : bool;  (** false before a shrink-wrapped frame *)
  consts : (block_id * int64, int) Hashtbl.t;  (** (preheader, value) -> temp *)
  pending : (block_id, (int64 * int) list) Hashtbl.t;  (** preheader -> [(value, temp)], reversed *)
  (* the machine's own parts *)
  li : sel -> int -> int64 -> unit;
  store_arg : sel -> int -> operand -> unit;
      (** an argument past the eighth into the outgoing area, at sp + the offset *)
  call_asm : string -> string;
  jump_asm : string -> string;
  quad : sel -> quad -> unit;
  branch : sel -> op -> operand -> operand -> string -> string list -> unit;
      (** a conditional branch to the label when a rel b; the list holds both successors *)
}

let emit s i =
  s.out <- i :: s.out;
  s.count <- s.count + 1

let tmp s = new_temp s.f
let op s ?jumps ?slot asm dst src = emit s (oper ?jumps ?slot asm dst src)
let mv s d src = if d <> src then emit s (Move { asm = s.t.move_asm; dst = d; src })

(** An operand in a register: the zero register for 0 if there is one,
    otherwise a fresh temp. *)
let const s v =
  let pre =
    match Hashtbl.find_opt s.homes s.cur with
    | Some pre when not (Hashtbl.mem s.consts (pre, v)) -> (
      match Hashtbl.find s.room pre with
      | Some room when List.length (Tbl.list s.pending pre) >= room -> None
      | _ -> Some pre)
    | x -> x
  in
  match pre with
  | None ->
    let r = tmp s in
    s.li s r v;
    r
  | Some pre ->
    (match Hashtbl.find_opt s.consts (pre, v) with
     | Some t -> t
     | None ->
       let t = tmp s in
       Hashtbl.replace s.consts (pre, v) t;
       Tbl.push s.pending pre (v, t);
       t)

let reg s = function
  | Temp t -> t
  | Imm 0L when s.t.zero <> None -> Option.get s.t.zero
  | Imm v -> const s v

let to_ s d = function Imm v -> s.li s d v | Temp t -> mv s d t

let call s d fn (args : operand list) lk =
  let t = s.t in
  List.iteri (fun i a -> if i >= 8 then s.store_arg s (8 * (i - 8)) a) args;
  (* the first eight into their registers, in order, then the static link *)
  let in_regs = List.filteri (fun i _ -> i < 8) args in
  let regs = List.filteri (fun i _ -> i < List.length in_regs) t.args in
  List.iter2 (to_ s) regs in_regs;
  let used = regs @ (match lk with Some l -> to_ s t.link l; [ t.link ] | None -> []) in
  op s (s.call_asm fn) (Target.caller t) used;
  Option.iter (fun d -> mv s d t.ret) d

let term s tm nxt here =
  let f = s.f and t = s.t in
  match tm with
  | Jump { target } ->
    if Some target <> nxt then
      let l = block_label f target in
      op s ~jumps:[ l ] (s.jump_asm l) [] []
  | Branch { rel; a; b; then_; else_ } ->
    let rel, th, el =
      (* fall into then, or (-O) jump to the colder then: branch on the negation *)
      if Some then_ = nxt || (Some else_ <> nxt && Layout.IS.mem here s.flip) then (negate rel, else_, then_)
      else (rel, then_, else_)
    in
    let lt = block_label f th and le = block_label f el in
    let fall = if Some el = nxt then le else lt ^ ".f" ^ string_of_int s.count in
    s.branch s rel a b lt [ lt; fall ];
    if Some el <> nxt then begin
      emit s (Label { asm = fall ^ ":"; label = fall });
      op s ~jumps:[ le ] (s.jump_asm le) [] []
    end
  | Ret { value } ->
    Option.iter (fun v -> to_ s t.ret v) value;
    if s.framed then List.iter (fun (r, x) -> mv s r x) s.saves;
    let src = (if value <> None then [ t.ret ] else []) @ List.map fst s.saves in
    op s ~jumps:[] "ret" [] src

let run s =
  let f = s.f and t = s.t in
  let order =
    match s.tune with
    | None -> Cfg.layout f
    | Some tune ->
      let order, flip = Layout.rotated_layout f in
      s.flip <- flip;
      if tune.hoist then begin
        let homes, room = Layout.hoist_homes f tune.saved in
        s.homes <- homes;
        s.room <- room
      end;
      order
  in
  let wrap = match s.tune with Some t -> t.wrap | None -> None in
  let order =
    match wrap with
    | None -> order
    | Some w ->
      (* shrink-wrapped: the entry, the frameless return, the rest *)
      let x = match (block f f.entry).term with Branch r -> if r.else_ = w then r.then_ else r.else_ | _ -> assert false in
      f.entry :: x :: List.filter (fun b -> b <> f.entry && b <> x) order
  in
  emit s (Label { asm = f.name ^ ":"; label = f.name });
  (* each callee-saved register into a temp (not before a shrink-wrapped frame) *)
  List.iter
    (fun r ->
      let x = tmp s in
      s.saves <- s.saves @ [ (r, x) ];
      if wrap = None then mv s x r)
    s.callee_saved;
  List.iteri (fun i p -> if i < 8 then mv s p (List.nth t.args i)) f.params;
  (* the caller stored the ninth and later at its sp: our fp *)
  List.iteri (fun i p -> if i >= 8 then s.quad s (Load { dst = p; base = t.fp; off = Int64.of_int (8 * (i - 8)); width = 8 })) f.params;
  Option.iter (fun l -> mv s l t.link) f.link;
  let pres = Hashtbl.fold (fun _ p acc -> IS.add p acc) s.homes IS.empty in
  let at = Hashtbl.create 8 in
  let rec go = function
    | [] -> ()
    | b :: rest ->
      let nxt = match rest with n :: _ -> Some n | [] -> None in
      let blk = block f b in
      let lab = block_label f b in
      emit s (Label { asm = lab ^ ":"; label = lab });
      if Some b = wrap then begin
        (* the frame is set up here (emit) *)
        let fl = Layout.frame_label f in
        emit s (Label { asm = fl ^ ":"; label = fl });
        s.framed <- true;
        List.iter (fun (r, x) -> mv s x r) s.saves
      end;
      s.cur <- b;
      List.iter (s.quad s) blk.body;
      if IS.mem b pres then Hashtbl.replace at s.count b;
      term s blk.term nxt b;
      go rest
  in
  go order;
  (* the constants, before each preheader's jump *)
  let out = List.rev s.out in
  let ins k =
    match Hashtbl.find_opt at k with
    | Some p ->
      let saved = s.out and count = s.count in
      s.out <- [];
      List.iter (fun (v, x) -> s.li s x v) (List.rev (Tbl.list s.pending p));
      let l = List.rev s.out in
      s.out <- saved;
      s.count <- count;
      l
    | None -> []
  in
  List.concat (List.mapi (fun k i -> ins k @ [ i ]) out) @ ins (List.length out)

(** The loop of every target's [emit_function]: [header] first, [prologue
    size] after the routine's label (or its frame label, when shrink-wrapped)
    when the routine needs a frame, [epilogue size] before each ret inside
    the frame; [frame_offset] fills in a slot's offset.  [calls] are the
    prefixes of the instructions that call. *)
let emit_code ~fp ~(format : Target.colour -> instr -> string) ~header ~calls ~prologue ~epilogue ~frame_offset
    (f : function_) (code : instr list) (colour : Target.colour) (offsets : (int, int) Hashtbl.t) =
  let _, size = Quadinterp.frame_layout f in
  let framed = Target.needs_frame f code fp calls in
  let wrap = Layout.frame_label f in
  let start = if List.exists (function Label { label; _ } -> label = wrap | _ -> false) code then wrap else f.name in
  let col r = Option.value ~default:r (Hashtbl.find_opt colour r) in
  let line (inside, acc) i =
    match i with
    | Label { label; _ } ->
      let acc = (label ^ ":") :: acc in
      if label = start then (true, if framed then List.rev_append (prologue size) acc else acc) else (inside, acc)
    | Move { dst; src; _ } -> (inside, if col dst <> col src then format colour i :: acc else acc)
    | Oper { asm = "ret"; _ } ->
      (inside, "    ret" :: (if framed && inside then List.rev_append (epilogue size) acc else acc))
    | Oper { asm; dst; src; slot; _ } ->
      let text = match slot with None -> asm | Some sl -> frame_offset asm (Hashtbl.find offsets sl) in
      (inside, format colour (oper text dst src) :: acc)
  in
  List.rev (snd (List.fold_left line (false, List.rev header) code))

(** [emit_function] for AArch64 and x86-64. *)
let emit_function (t : Target.t) ~p2align ~call ~prologue ~epilogue ~frame_offset globl f code colour offsets =
  emit_code ~fp:t.fp ~format:(fun colour i -> Target.format_instr ~colour t i)
    ~header:[ Target.globl_line f globl; "    .p2align " ^ string_of_int p2align ]
    ~calls:[ call ] ~prologue ~epilogue:(fun _ -> epilogue) ~frame_offset f code colour offsets
