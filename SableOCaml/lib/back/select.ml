(* Instruction selection: Quad IR to RISC-V instructions over temps (port of
   Sable/sable/select.py). *)

open Sable_ir
open Quad
open Assem

let branch = function
  | EQ -> "beq" | NE -> "bne" | LT -> "blt" | GE -> "bge" | LE -> "ble" | GT -> "bgt"
  | LTU -> "bltu" | GEU -> "bgeu" | LEU -> "bleu" | GTU -> "bgtu"
  | o -> invalid_arg ("branch " ^ spelling o)

let alu = function
  | ADD -> "add" | SUB -> "sub" | MUL -> "mul" | DIV -> "div" | REM -> "rem" | AND -> "and" | OR -> "or"
  | XOR -> "xor" | SHL -> "sll" | SHR -> "srl" | SAR -> "sra"
  | o -> invalid_arg ("alu " ^ spelling o)

let alu_imm = function
  | ADD -> Some "addi" | AND -> Some "andi" | OR -> Some "ori" | XOR -> Some "xori" | SHL -> Some "slli"
  | SHR -> Some "srli" | SAR -> Some "srai" | _ -> None

let fits12 v = Int64.compare v (-2048L) >= 0 && Int64.compare v 2048L < 0
let fits12i v = -2048 <= v && v < 2048
let fits12l v = Int64.compare (-2048L) v <= 0 && Int64.compare v 2048L < 0
let block_label (f : function_) b = Printf.sprintf ".L%s.B%d" f.name b
let i64 = Int64.to_string

type selector = {
  f : function_;
  mutable out : instr list;  (* reversed *)
  mutable count : int;
  callee_saved : int list;
  mutable saves : (int * int) list;
  long : bool;
  tune : Target.tuning option;
  mutable flip : (block_id, unit) Hashtbl.t;
  mutable homes : (block_id, block_id) Hashtbl.t;  (** loop block -> preheader (-O) *)
  mutable room : (block_id, int option) Hashtbl.t;  (** preheader -> how many constants *)
  mutable cur : block_id;  (** the block being selected *)
  mutable framed : bool;  (** false before a shrink-wrapped frame *)
  consts : (block_id * int64, int) Hashtbl.t;  (** (preheader, value) -> temp *)
  pending : (block_id, (int64 * int) list) Hashtbl.t;  (** preheader -> [(value, temp)], reversed *)
}

let emit s i = s.out <- i :: s.out; s.count <- s.count + 1
let op s ?jumps ?slot asm dst src = emit s (oper ?jumps ?slot asm dst src)
let mv s d src = if d <> src then emit s (Move { asm = "mv `d0, `s0"; dst = d; src })
let tmp s = new_temp s.f

(** An operand in a register: zero for 0, otherwise li into a fresh temp. *)
let const s v =
  let pre =
    match Hashtbl.find_opt s.homes s.cur with
    | Some pre when not (Hashtbl.mem s.consts (pre, v)) -> (
      match Hashtbl.find s.room pre with
      | Some room when List.length (try Hashtbl.find s.pending pre with Not_found -> []) >= room -> None
      | _ -> Some pre)
    | x -> x
  in
  match pre with
  | None -> let t = tmp s in op s ("li `d0, " ^ i64 v) [ t ] []; t
  | Some pre ->
    (match Hashtbl.find_opt s.consts (pre, v) with
     | Some t -> t
     | None ->
       let t = tmp s in
       Hashtbl.replace s.consts (pre, v) t;
       Hashtbl.replace s.pending pre ((v, t) :: (try Hashtbl.find s.pending pre with Not_found -> []));
       t)

let reg s = function
  | Temp t -> t
  | Imm 0L -> zero
  | Imm v -> const s v

let to_ s d = function Imm v -> op s ("li `d0, " ^ i64 v) [ d ] [] | Temp t -> mv s d t

let compare_ s d op_ a b =
  let op_, a, b = match op_ with GT | GTU | LE | LEU -> (swap op_, b, a) | _ -> (op_, a, b) in
  match op_ with
  | EQ | NE ->
    let ra = reg s a in
    let x =
      match b with
      | Imm 0L -> ra
      | _ ->
        let x = tmp s in
        (match b with
         | Imm v when fits12 v -> op s ("xori `d0, `s0, " ^ i64 v) [ x ] [ ra ]
         | _ -> let rb = reg s b in op s "xor `d0, `s0, `s1" [ x ] [ ra; rb ]);
        x
    in
    op s (if op_ = EQ then "seqz `d0, `s0" else "snez `d0, `s0") [ d ] [ x ]
  | _ ->
    let unsigned = op_ = LTU || op_ = GEU in
    let ins = if unsigned then "sltu" else "slt" in
    let target = if op_ = LT || op_ = LTU then d else tmp s in
    (match b with
     | Imm v when fits12 v ->
       let ra = reg s a in
       op s ((if unsigned then "sltiu" else "slti") ^ " `d0, `s0, " ^ i64 v) [ target ] [ ra ]
     | _ -> let ra = reg s a in let rb = reg s b in op s (ins ^ " `d0, `s0, `s1") [ target ] [ ra; rb ]);
    if target <> d then op s "xori `d0, `s0, 1" [ d ] [ target ]

let binop s d op_ a b =
  let a, b =
    match a, b with
    | Imm _, Temp _ when List.mem op_ [ ADD; AND; OR; XOR; MUL; EQ; NE ] -> (b, a)
    | _ -> (a, b)
  in
  if is_rel op_ then compare_ s d op_ a b
  else
    let done_ =
      match b with
      | Imm v ->
        if op_ = SUB && fits12 (Int64.neg v) && v <> Int64.min_int then begin
          let ra = reg s a in
          op s ("addi `d0, `s0, " ^ i64 (Int64.neg v)) [ d ] [ ra ];
          true
        end else (
          match alu_imm op_ with
          | Some ins when op_ = SHL || op_ = SHR || op_ = SAR || fits12 v ->
            let v = if op_ = SHL || op_ = SHR || op_ = SAR then Int64.logand v 63L else v in
            let ra = reg s a in
            op s (ins ^ " `d0, `s0, " ^ i64 v) [ d ] [ ra ];
            true
          | _ -> false)
      | Temp _ -> false
    in
    if not done_ then begin
      let ra = reg s a in
      let rb = reg s b in
      op s (alu op_ ^ " `d0, `s0, `s1") [ d ] [ ra; rb ]
    end

let rec quad s q =
  match q with
  | Bin { dst; op = op_; a; b } -> binop s dst op_ a b
  | Copy { dst; src } -> to_ s dst src
  | Load { dst; base; off; width } ->
    let ins = if width = 1 then "lbu" else "ld" in
    if fits12l off then op s (Printf.sprintf "%s `d0, %Ld(`s0)" ins off) [ dst ] [ base ]
    else if s.tune <> None then begin
      (* the offset may be a hoisted constant *)
      let c = const s off in
      let t = tmp s in
      op s "add `d0, `s0, `s1" [ t ] [ base; c ];
      op s (ins ^ " `d0, 0(`s0)") [ dst ] [ t ]
    end
    else begin
      let t = tmp s in
      op s (Printf.sprintf "li `d0, %Ld" off) [ t ] [];
      op s "add `d0, `s0, `s1" [ t ] [ base; t ];
      op s (ins ^ " `d0, 0(`s0)") [ dst ] [ t ]
    end
  | Store { base; off; src; width } ->
    let ins = if width = 1 then "sb" else "sd" in
    let sr = reg s src in
    if fits12l off then op s (Printf.sprintf "%s `s0, %Ld(`s1)" ins off) [] [ sr; base ]
    else if s.tune <> None then begin
      let c = const s off in
      let t = tmp s in
      op s "add `d0, `s0, `s1" [ t ] [ base; c ];
      op s (ins ^ " `s0, 0(`s1)") [] [ sr; t ]
    end
    else begin
      let t = tmp s in
      op s (Printf.sprintf "li `d0, %Ld" off) [ t ] [];
      op s "add `d0, `s0, `s1" [ t ] [ base; t ];
      op s (ins ^ " `s0, 0(`s1)") [] [ sr; t ]
    end
  | FrameAddr { dst; slot; base } -> (
    let base = match base with None -> fp | Some b -> b in
    match slot with
    | None -> op s "addi `d0, `s0, 0" [ dst ] [ base ]
    | Some sl -> op s ~slot:sl "addi `d0, `s0, {off}" [ dst ] [ base ])
  | Addr { dst; sym } -> op s ("la `d0, " ^ sym) [ dst ] []
  | Call { dst; fn; args = xs; link } ->
    (* past the eighth: at sp, sp+8, ..., before a0..a7 are filled *)
    List.iteri (fun i a -> if i >= 8 then quad s (Store { base = sp; off = Int64.of_int (8 * (i - 8)); src = a; width = 8 })) xs;
    let used = ref [] in
    List.iteri
      (fun i a ->
        if i < 8 then begin
          let r = List.nth args i in
          to_ s r a;
          used := !used @ [ r ]
        end)
      xs;
    (match link with Some lk -> to_ s t2 lk; used := !used @ [ t2 ] | None -> ());
    (* -O: jal (±1 MiB) to a routine of this module that is not exported *)
    let near = match s.tune with Some t -> List.mem fn t.near | None -> false in
    op s ((if near then "jal " else "call ") ^ fn) caller !used;
    Option.iter (fun d -> mv s d (List.hd args)) dst
  | Check { code; rel; a; b } ->
    let ra = reg s a in
    let rb = reg s b in
    (* [call], not [j]: the runtime is after all the text, maybe past the ±1 MiB of [j];
       [__rt_error] never returns, so [ra] may go *)
    op s (Printf.sprintf "%s `s0, `s1, 1f\n    call __rt_error%d\n1:" (branch rel) code) [] [ ra; rb ]
  | Phi _ -> failwith "φ reached instruction selection"

let term s t nxt here =
  let f = s.f in
  match t with
  | Jump { target } ->
    if Some target <> nxt then
      let l = block_label f target in
      op s ~jumps:[ l ] ("j " ^ l) [] []
  | Branch { rel; a; b; then_; else_ } ->
    let rel, th, el =
      (* fall into then, or (-O) jump to the colder then: branch on the negation *)
      if Some then_ = nxt || (Some else_ <> nxt && Hashtbl.mem s.flip here) then (negate rel, else_, then_)
      else (rel, then_, else_)
    in
    let ra = reg s a in
    let rb = reg s b in
    let lt = block_label f th and le = block_label f el in
    let fall = if Some el = nxt then le else lt ^ ".f" ^ string_of_int s.count in
    if s.long then
      op s ~jumps:[ lt; fall ] (Printf.sprintf "%s `s0, `s1, 1f\n    j %s\n1:" (branch (negate rel)) lt) [] [ ra; rb ]
    else op s ~jumps:[ lt; fall ] (Printf.sprintf "%s `s0, `s1, %s" (branch rel) lt) [] [ ra; rb ];
    if Some el <> nxt then begin
      emit s (Label { asm = fall ^ ":"; label = fall });
      op s ~jumps:[ le ] ("j " ^ le) [] []
    end
  | Ret { value } ->
    Option.iter (fun v -> to_ s (List.hd args) v) value;
    if s.framed then List.iter (fun (r, t) -> mv s r t) s.saves;
    let src = (if value <> None then [ List.hd args ] else []) @ List.map fst s.saves in
    op s ~jumps:[] "ret" [] src

let run s =
  let f = s.f in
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
  List.iter
    (fun r ->
      let t = tmp s in
      s.saves <- s.saves @ [ (r, t) ];
      if wrap = None then mv s t r)
    s.callee_saved;
  List.iteri (fun i p -> if i < 8 then mv s p (List.nth args i)) f.params;
  (* the caller stored the ninth and later at its sp: our fp *)
  List.iteri (fun i p -> if i >= 8 then quad s (Load { dst = p; base = fp; off = Int64.of_int (8 * (i - 8)); width = 8 })) f.params;
  Option.iter (fun l -> mv s l t2) f.link;
  let pres = Hashtbl.create 8 in
  Hashtbl.iter (fun _ p -> Hashtbl.replace pres p ()) s.homes;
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
      List.iter (quad s) blk.body;
      if Hashtbl.mem pres b then Hashtbl.replace at s.count b;
      term s blk.term nxt b;
      go rest
  in
  go order;
  (* the constants, before each preheader's jump *)
  let out = List.rev s.out in
  let ins k =
    match Hashtbl.find_opt at k with
    | Some p -> List.rev_map (fun (v, t) -> oper ("li `d0, " ^ i64 v) [ t ] []) (try Hashtbl.find s.pending p with Not_found -> [])
    | None -> []
  in
  List.concat (List.mapi (fun k i -> ins k @ [ i ]) out) @ ins (List.length out)

let select (f : function_) (callee_saved : int list) tune : instr list =
  let mk long = { f; out = []; count = 0; callee_saved; saves = []; long; tune; flip = Hashtbl.create 1;
                  homes = Hashtbl.create 1; room = Hashtbl.create 1; cur = -1; framed = (match tune with Some t -> t.Target.wrap = None | None -> true); consts = Hashtbl.create 8;
                  pending = Hashtbl.create 8 } in
  let out = run (mk false) in
  if List.length out > 900 then run (mk true) else out

(** With every conditional branch long (target/riscv64.py: [Selector(f, callee_saved, True).run()]). *)
let select_long (f : function_) (callee_saved : int list) tune : instr list =
  run { f; out = []; count = 0; callee_saved; saves = []; long = true; tune; flip = Hashtbl.create 1;
        homes = Hashtbl.create 1; room = Hashtbl.create 1; cur = -1; framed = (match tune with Some t -> t.Target.wrap = None | None -> true); consts = Hashtbl.create 8;
        pending = Hashtbl.create 8 }
