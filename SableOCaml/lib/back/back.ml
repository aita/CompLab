(* The back end's entry point: a port of the per-function loop of
   Sable/sable/compiler.py (compile_module), without the runtime, for any
   target (RISC-V by default). *)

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
  dumps : (Stage.t * string) list;  (** stage -> text, for the stages that ran, in [Stage.all] order *)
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
  List.fold_left (fun n (b : Quad.block) -> n + List.length b.body + List.length b.phis) 0 (Quad.blocks f)

(** The routines a RISC-V call reaches with jal at -O (compiler.py's
    near_routines): the module's own, not exported, while its code is surely
    shorter than 1 MiB (64 bytes for each operand of each quad, and 64). *)
let near_routines (m : Quad.module_) : string list =
  let size =
    List.fold_left
      (fun n (f : Quad.function_) ->
        List.fold_left
          (fun n (b : Quad.block) ->
            let n = List.fold_left (fun n q -> n + (64 * (List.length (Quad.operands q) + 1))) n b.body in
            n + (64 * (List.length (Quad.term_operands b.term) + 1)))
          n (Quad.blocks f))
      0 m.functions
  in
  if size >= 1 lsl 20 then []
  else List.filter_map (fun (f : Quad.function_) -> if List.mem f.name m.exports then None else Some f.name) m.functions

(** Whether nothing before the frame label of a shrink-wrapped routine uses
    the frame: no frame pointer, no slot (compiler.py's wrap_ok). *)
let wrap_ok (f : Quad.function_) (code : Assem.instr list) fp =
  let fl = Layout.frame_label f in
  let rec go = function
    | [] -> true
    | Assem.Label { label; _ } :: rest -> label = fl || go rest
    | Assem.Move { dst; src; _ } :: rest -> not (dst = fp || src = fp) && go rest
    | Assem.Oper { slot; dst; src; _ } :: rest -> slot = None && not (List.mem fp src || List.mem fp dst) && go rest
  in
  go code

let compile ?(target = Riscv64.target) ~optimize ~(regalloc : regalloc) ~k (m : Quad.module_) : output =
  let dumps = Hashtbl.create 8 in
  let dump s text = Tbl.push dumps s text in
  let code = Hashtbl.create 16 and colours = Hashtbl.create 16 in
  (* in-place updates, tail recursion and inlining (doc/21-backopt.md §5, §6, §8) *)
  let places = if optimize then Inplace.inplace_module m else [] in
  let calls =
    if optimize then begin
      List.iter Cfg.tidy m.functions;
      (* tail recursion first (it skips routines with a frame slot, and pairing gives
         one); Sin and Cos are paired before inlining, which splits blocks (doc/23-real.md §6) *)
      let tails = Inline.tailrec_module m in
      ignore (Sincos.sincos_module m);
      Inline.inline_module ~tails m
    end
    else []
  in
  (* module-wide facts for register promotion, before any routine changes *)
  let promotion = if optimize then Some (Promote.analyse m) else None in
  let callee_saved () =
    let colours_k = Target.colours target k in
    match regalloc with Irc -> List.filter (fun r -> List.mem r colours_k) target.callee | Naive -> []
  in
  let fcallee =
    let fcolours_k = Target.fcolours target k in
    match regalloc with Irc -> List.filter (fun r -> List.mem r fcolours_k) target.fcallee | Naive -> []
  in
  let show f = Fclass.show_function ~fsig:m.fsig f in
  let tune =
    if optimize then Some { Target.default_tuning with near = near_routines m; saved = List.length (callee_saved ()) }
    else None
  in
  (* -O: promotion, SSA, the optimisations and SSA destruction; the stats so
     far and the shrink-wrapping plan *)
  let optimise (f : Quad.function_) =
    Option.iter (fun p -> ignore (Promote.rewrite p f)) promotion;
    ignore (Ssa_build.build f);
    dump Stage.Ssa (show f);
    let before = count_quads f in
    let tail, inlined = List.assoc f.name calls in
    let head = [ ("inplace", Int (List.assoc f.name places)); ("tail", Int tail); ("inlined", Int inlined) ] in
    let passes = List.map (fun (k, v) -> (k, Int v)) (Pipeline.optimize f) in
    let quads = ("quads", Pair (before, count_quads f)) in
    dump Stage.Opt (show f);
    Ssa_destruct.destruct f;
    Cfg.tidy f;
    let merged = ("merged", Int (Ssa_destruct.merge_latch_copies f)) in
    (* the block that sets up the frame, and the routine as it was before *)
    let wrap =
      if regalloc = Irc then begin
        let unwrapped = Layout.snapshot f in
        match Layout.shrink_wrap f with
        | Some fb -> Some (fb, unwrapped)
        | None -> Layout.restore f unwrapped; None (* what peel_entry did, if it led nowhere *)
      end
      else None
    in
    dump Stage.Dessa (show f);
    (head @ passes @ [ quads; merged ], wrap)
  in
  let stats =
    List.map
      (fun (f : Quad.function_) ->
        Cfg.tidy f;
        dump Stage.Quad (show f);
        let st, wrap = if optimize then optimise f else ([], None) in
        let callee = callee_saved () in
        let saved = Ordered_table.bindings f.slots in
        (* Short conditional branches unless the code, allocated, is too long
           for them (RISC-V's reach ±4 KiB): then select again with long ones,
           and allocate again, without the spill slots of the first try. A
           routine shrink-wrapped (-O) whose frameless part, allocated, uses
           the frame after all (a spill) is selected and allocated again as
           it was before shrink_wrap (and peel_entry). *)
        let restore () =
          Ordered_table.clear f.slots;
          List.iter (fun (s, v) -> Ordered_table.replace f.slots s v) saved
        in
        let rec attempt ~long ~wrap =
          let ftune = Option.map (fun (t : Target.tuning) -> { t with wrap = Option.map fst wrap }) tune in
          let instrs = target.select m.fsig f (if f.fregs then callee @ fcallee else callee) long ftune in
          let final, colour, irc =
            match regalloc with
            | Naive -> (Naive.allocate ~target f instrs, Hashtbl.create 1, None)
            | Irc ->
              let r = Regalloc.allocate ~target ~tuned:optimize f instrs k in
              (r.code, r.colour, Some r)
          in
          match wrap with
          | Some (_, unwrapped) when not (wrap_ok f final target.fp) ->
            restore ();
            Layout.restore f unwrapped;
            Hashtbl.replace dumps Stage.Dessa (Quad.show_function f :: List.tl (Hashtbl.find dumps Stage.Dessa));
            attempt ~long ~wrap:None
          | _ when long || not (target.out_of_reach f final colour) -> (instrs, final, colour, irc)
          | _ ->
            restore ();
            attempt ~long:true ~wrap
        in
        let instrs, final, colour, irc = attempt ~long:false ~wrap in
        let alloc_stats =
          match irc with
          | Some (r : Regalloc.result) ->
            [ ("rounds", Int r.rounds); ("spilled", Int (List.length r.spilled)); ("coalesced", Int r.coalesced) ]
          | None -> []
        in
        let phys = Quad.phys f in
        dump Stage.Asm (String.concat "\n" (List.map (fun i -> Target.format_instr ~phys target i) instrs));
        dump Stage.Alloc (String.concat "\n" (List.map (fun i -> Target.format_instr ~colour ~phys target i) final));
        (* -O: the peephole optimiser, then scheduling, over the allocated code
           (doc/21-backopt.md §17, §18) *)
        let final, post_stats =
          if optimize && regalloc = Irc then begin
            let show code = String.concat "\n" (List.map (fun i -> Target.format_instr ~colour ~phys target i) code) in
            let spills =
              List.filter_map (fun (s, _) -> if List.mem_assoc s saved then None else Some s) (Ordered_table.bindings f.slots)
            in
            let code, peeps = Peephole.peephole final colour target spills in
            dump Stage.Peep (show code);
            let code, moved = Sched.schedule code target colour in
            dump Stage.Sched (show code);
            (code, [ ("peephole", Int peeps); ("scheduled", Int moved) ])
          end
          else (final, [])
        in
        Hashtbl.replace code f.name final;
        Hashtbl.replace colours f.name colour;
        (f.name, st @ alloc_stats @ post_stats))
      m.functions
  in
  let program = Emit.emit_module ~light:optimize ~target m code colours in
  let dumps =
    List.filter_map
      (fun s -> Option.map (fun l -> (s, String.concat "\n\n" (List.rev l))) (Hashtbl.find_opt dumps s))
      Stage.all
  in
  { program; dumps; stats }

