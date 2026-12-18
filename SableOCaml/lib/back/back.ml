(* The back end's entry point: Quad module in, assembly out, for any target
   (RISC-V by default), without the runtime.

   Python counterpart: Sable/sable/compiler.py (ModuleCompiler, compile_module).
   Book: Sable/doc/00-pipeline.md for the whole; each stage has its chapter.

   Per routine: tidy, (-O) promotion, SSA, the scalar and loop passes and SSA
   destruction, instruction selection, register allocation (IRC or naive),
   (-O) peephole and scheduling; then emission of the module. *)

open Sable_ir

(* The stages whose output --dump can print, in the order they run. *)
module Stage = struct
  type t = Quad | Ssa | Opt | Dessa | Asm | Alloc | Peep | Sched

  let all = [ Quad; Ssa; Opt; Dessa; Asm; Alloc; Peep; Sched ]

  let name = function
    | Quad -> "quad"
    | Ssa -> "ssa"
    | Opt -> "opt"
    | Dessa -> "dessa"
    | Asm -> "asm"
    | Alloc -> "alloc"
    | Peep -> "peep"
    | Sched -> "sched"

  let of_name n = List.find_opt (fun s -> name s = n) all
end

type stat = Int of int | Pair of int * int

type output = {
  program : string;  (** the module's assembly, without the runtime *)
  dumps : (Stage.t * string) list;
      (** stage -> text, for the stages that ran, in [Stage.all] order *)
  stats : (string * (string * stat) list) list;  (** per function, as Python's --stats *)
}

let show_stat = function
  | Int n -> string_of_int n
  | Pair (a, b) -> Printf.sprintf "(%d, %d)" a b

(** The lines Python's [--stats] prints, one per function. *)
let show_stats o =
  let line (name, st) =
    let fields = List.map (fun (k, v) -> k ^ "=" ^ show_stat v) st in
    name ^ " " ^ String.concat " " fields ^ "\n"
  in
  String.concat "" (List.map line o.stats)

(** What [--dump a,b] prints for the modules compiled: "==== stage ====\n<text>\n\n"
    for each stage asked for, the modules' texts joined by blank lines. *)
let show_dumps outs (wanted : Stage.t list) =
  let section s =
    match List.filter_map (fun o -> List.assoc_opt s o.dumps) outs with
    | ds when List.mem s wanted && ds <> [] ->
      Some (Printf.sprintf "==== %s ====\n%s\n\n" (Stage.name s) (String.concat "\n\n" ds))
    | _ -> None
  in
  String.concat "" (List.filter_map section Stage.all)

type regalloc = Irc | Naive

let count_quads (f : Quad.function_) =
  List.fold_left (fun n (b : Quad.block) -> n + List.length b.body + List.length b.phis) 0
    (Quad.blocks f)

(** The routines a RISC-V call reaches with jal at -O (compiler.py's
    near_routines): the module's own, not exported, while its code is surely
    shorter than 1 MiB (64 bytes for each operand of each quad, and 64). *)
let near_routines (m : Quad.module_) : string list =
  let size =
    List.fold_left
      (fun n (f : Quad.function_) ->
        List.fold_left
          (fun n (b : Quad.block) ->
            let quad_size n q = n + (64 * (List.length (Quad.operands q) + 1)) in
            let n = List.fold_left quad_size n b.body in
            n + (64 * (List.length (Quad.term_operands b.term) + 1)))
          n (Quad.blocks f))
      0 m.functions
  in
  if size >= 1 lsl 20 then []
  else
    List.filter_map
      (fun (f : Quad.function_) -> if List.mem f.name m.exports then None else Some f.name)
      m.functions

(** Whether nothing before the frame label of a shrink-wrapped routine uses
    the frame: no frame pointer, no slot (compiler.py's wrap_ok). *)
let wrap_ok (f : Quad.function_) (code : Assem.instr list) fp =
  let fl = Layout.frame_label f in
  let rec go = function
    | [] -> true
    | Assem.Label { label; _ } :: rest -> label = fl || go rest
    | Assem.Move { dst; src; _ } :: rest -> not (dst = fp || src = fp) && go rest
    | Assem.Oper { slot; dst; src; _ } :: rest ->
      slot = None && not (List.mem fp src || List.mem fp dst) && go rest
  in
  go code

(* The state of one module's compilation (compiler.py ModuleCompiler). *)
type module_compiler = {
  target : Target.t;
  optimize : bool;  (** -O *)
  regalloc : regalloc;
  k : int;  (** the number of colours the allocator may use *)
  m : Quad.module_;  (** rewritten in place *)
  dumps : (Stage.t, string list) Hashtbl.t;  (* stage -> texts, reversed *)
  places : (string * int) list;  (* -O: in-place updates per routine *)
  calls : (string * (int * int)) list;  (* -O: tail calls and inlined calls per routine *)
  promotion : Promote.t option;  (* -O: module-wide facts for register promotion *)
  tune : Target.tuning option;  (** what -O asks of selection and the emitter *)
  callee : int list;  (* the callee-saved registers among the K colours *)
  fcallee : int list;  (* the same for reals *)
}

let dump mc s text = Tbl.push mc.dumps s text
let show mc f = Fclass.show_function ~fsig:mc.m.fsig f

(** (advanced: -O only) What runs on the whole module before any routine:
    in-place updates, tail recursion, Sin/Cos pairing and inlining
    (doc/21-backopt.md §5, §6, §8; doc/23-real.md §6).  Tail recursion goes
    first (it skips routines with a frame slot, and pairing gives one); Sin
    and Cos are paired before inlining, which splits blocks. *)
let optimise_module (m : Quad.module_) =
  let places = Inplace.inplace_module m in
  List.iter Cfg.tidy m.functions;
  let tails = Inline.tailrec_module m in
  ignore (Sincos.sincos_module m);
  let calls = Inline.inline_module ~tails m in
  (places, calls)

let create ~(target : Target.t) ~optimize ~regalloc ~k (m : Quad.module_) =
  let places, calls = if optimize then optimise_module m else ([], []) in
  let promotion = if optimize then Some (Promote.analyse m) else None in
  let callee =
    let colours_k = Target.colours target k in
    match regalloc with
    | Irc -> List.filter (fun r -> List.mem r colours_k) target.int.callee
    | Naive -> []
  in
  let fcallee =
    let fcolours_k = Target.fcolours target k in
    match regalloc with
    | Irc -> List.filter (fun r -> List.mem r fcolours_k) target.float.callee
    | Naive -> []
  in
  let tune =
    if optimize then
      Some { Target.default_tuning with near = near_routines m; saved = List.length callee }
    else None
  in
  { target; optimize; regalloc; k; m; dumps = Hashtbl.create 8; places; calls; promotion; tune;
    callee; fcallee }

(** -O: promotion, SSA, the optimisations and SSA destruction.  Gives the
    stats so far and the shrink-wrapping plan: the block that sets up the
    frame, and the routine as it was before. *)
let optimise mc (f : Quad.function_) =
  Option.iter (fun p -> ignore (Promote.rewrite p f)) mc.promotion;
  ignore (Ssa_build.build f);
  dump mc Stage.Ssa (show mc f);
  let before = count_quads f in
  let tail, inlined = List.assoc f.name mc.calls in
  let head =
    [ ("inplace", Int (List.assoc f.name mc.places)); ("tail", Int tail); ("inlined", Int inlined) ]
  in
  let passes = List.map (fun (k, v) -> (k, Int v)) (Pipeline.optimize f) in
  let quads = ("quads", Pair (before, count_quads f)) in
  dump mc Stage.Opt (show mc f);
  Ssa_destruct.destruct f;
  Cfg.tidy f;
  let merged = ("merged", Int (Ssa_destruct.merge_latch_copies f)) in
  let wrap =
    if mc.regalloc = Irc then begin
      let unwrapped = Layout.snapshot f in
      match Layout.shrink_wrap f with
      | Some fb -> Some (fb, unwrapped)
      | None -> Layout.restore f unwrapped; None (* what peel_entry did, if it led nowhere *)
    end
    else None
  in
  dump mc Stage.Dessa (show mc f);
  (head @ passes @ [ quads; merged ], wrap)

(** Instruction selection and register allocation.  Short conditional
    branches unless the code, allocated, is too long for them (RISC-V's reach
    ±4 KiB): then select again with long ones, and allocate again, without
    the spill slots of the first try.  A routine shrink-wrapped (-O) whose
    frameless part, allocated, uses the frame after all (a spill) is selected
    and allocated again as it was before shrink_wrap (and peel_entry).
    [saved] are the routine's slots before selection. *)
let select_and_allocate mc (f : Quad.function_) ~wrap ~saved =
  let target = mc.target in
  let restore () =
    Ordered_table.clear f.slots;
    List.iter (fun (s, v) -> Ordered_table.replace f.slots s v) saved
  in
  let rec attempt ~long ~wrap =
    let ftune =
      Option.map (fun (t : Target.tuning) -> { t with wrap = Option.map fst wrap }) mc.tune
    in
    let callee = if f.fregs then mc.callee @ mc.fcallee else mc.callee in
    let instrs = target.select mc.m.fsig f callee long ftune in
    let final, colour, irc =
      match mc.regalloc with
      | Naive -> (Naive.allocate ~target f instrs, Hashtbl.create 1, None)
      | Irc ->
        let r = Regalloc.allocate ~target ~tuned:mc.optimize f instrs mc.k in
        (r.code, r.colour, Some r)
    in
    match wrap with
    | Some (_, unwrapped) when not (wrap_ok f final target.fp) ->
      restore ();
      Layout.restore f unwrapped;
      Hashtbl.replace mc.dumps Stage.Dessa
        (Quad.show_function f :: List.tl (Hashtbl.find mc.dumps Stage.Dessa));
      attempt ~long ~wrap:None
    | _ when long || not (target.out_of_reach f final colour) -> (instrs, final, colour, irc)
    | _ ->
      restore ();
      attempt ~long:true ~wrap
  in
  attempt ~long:false ~wrap

(** (advanced: -O with IRC only; doc/21-backopt.md §17, §18) The peephole
    optimiser, then scheduling, over the allocated code. *)
let peephole_and_schedule mc (f : Quad.function_) final colour ~saved =
  let target = mc.target in
  let phys = Quad.phys f in
  let show code =
    String.concat "\n" (List.map (fun i -> Target.format_instr ~colour ~phys target i) code)
  in
  let spills =
    List.filter_map
      (fun (s, _) -> if List.mem_assoc s saved then None else Some s)
      (Ordered_table.bindings f.slots)
  in
  let code, peeps = Peephole.peephole final colour target spills in
  dump mc Stage.Peep (show code);
  let code, moved = Sched.schedule code target colour in
  dump mc Stage.Sched (show code);
  (code, [ ("peephole", Int peeps); ("scheduled", Int moved) ])

(** One routine, from Quad to allocated code; its stats. *)
let routine mc (f : Quad.function_) =
  let target = mc.target in
  Cfg.tidy f;
  dump mc Stage.Quad (show mc f);
  let st, wrap = if mc.optimize then optimise mc f else ([], None) in
  let saved = Ordered_table.bindings f.slots in
  let instrs, final, colour, irc = select_and_allocate mc f ~wrap ~saved in
  let alloc_stats =
    match irc with
    | Some (r : Regalloc.result) ->
      [ ("rounds", Int r.rounds); ("spilled", Int (List.length r.spilled));
        ("coalesced", Int r.coalesced) ]
    | None -> []
  in
  let phys = Quad.phys f in
  let show ?colour code =
    String.concat "\n" (List.map (fun i -> Target.format_instr ?colour ~phys target i) code)
  in
  dump mc Stage.Asm (show instrs);
  dump mc Stage.Alloc (show ~colour final);
  let final, post_stats =
    if mc.optimize && mc.regalloc = Irc then peephole_and_schedule mc f final colour ~saved
    else (final, [])
  in
  (final, colour, st @ alloc_stats @ post_stats)

let compile ?(target = Riscv64.target) ~optimize ~(regalloc : regalloc) ~k (m : Quad.module_) :
    output =
  let mc = create ~target ~optimize ~regalloc ~k m in
  let code = Hashtbl.create 16 and colours = Hashtbl.create 16 in
  let stats =
    List.map
      (fun (f : Quad.function_) ->
        let final, colour, st = routine mc f in
        Hashtbl.replace code f.name final;
        Hashtbl.replace colours f.name colour;
        (f.name, st))
      m.functions
  in
  let program = Emit.emit_module ~light:optimize ~target m code colours in
  let dumps =
    List.filter_map
      (fun s ->
        Option.map (fun l -> (s, String.concat "\n\n" (List.rev l))) (Hashtbl.find_opt mc.dumps s))
      Stage.all
  in
  { program; dumps; stats }
