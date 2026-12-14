(* The back end's entry point: a port of the per-function loop of
   Sable/sable/compiler.py (compile_module), without the runtime, for any
   target (RISC-V by default). *)

open Sable_ir

let stages = [ "quad"; "ssa"; "opt"; "dessa"; "asm"; "alloc" ]

type stat = Int of int | Pair of int * int

type output = {
  program : string;  (** the module's assembly, without the runtime *)
  dumps : (string * string) list;  (** stage -> text, for the stages that ran, in [stages] order *)
  stats : (string * (string * stat) list) list;  (** per function, as Python's --stats *)
}

let show_stat = function Int n -> string_of_int n | Pair (a, b) -> Printf.sprintf "(%d, %d)" a b

(** The lines Python's [--stats] prints, one per function. *)
let show_stats o =
  String.concat ""
    (List.map
       (fun (name, st) -> name ^ " " ^ String.concat " " (List.map (fun (k, v) -> k ^ "=" ^ show_stat v) st) ^ "\n")
       o.stats)

(** What [--dump a,b] prints: "==== stage ====\n<text>\n\n" for each stage asked for. *)
let show_dumps o (wanted : string list) =
  String.concat ""
    (List.filter_map
       (fun s ->
         if List.mem s wanted then Option.map (fun d -> Printf.sprintf "==== %s ====\n%s\n\n" s d) (List.assoc_opt s o.dumps)
         else None)
       stages)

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

let compile ?(target = Riscv64.target) ~optimize ~(regalloc : [ `Irc | `Naive ]) ~k (m : Quad.module_) : output =
  let dumps = Hashtbl.create 8 in
  let dump s text = Hashtbl.replace dumps s (text :: (try Hashtbl.find dumps s with Not_found -> [])) in
  let code = Hashtbl.create 16 and colours = Hashtbl.create 16 in
  (* module-wide facts for register promotion, before any routine changes *)
  let promotion = if optimize then Some (Promote.analyse m) else None in
  let tune =
    if optimize then
      let colours_k = Target.colours target k in
      let callee = match regalloc with `Irc -> List.filter (fun r -> List.mem r colours_k) target.callee | `Naive -> [] in
      Some { Target.default_tuning with near = near_routines m; saved = List.length callee }
    else None
  in
  let stats =
    List.map
      (fun (f : Quad.function_) ->
        let st = ref [] in
        Cfg.tidy f;
        dump "quad" (Quad.show_function f);
        if optimize then begin
          Option.iter (fun p -> ignore (Promote.rewrite p f)) promotion;
          ignore (Ssa_build.build f);
          dump "ssa" (Quad.show_function f);
          let before = count_quads f in
          st := List.map (fun (k, v) -> (k, Int v)) (Pipeline.optimize f);
          st := !st @ [ ("quads", Pair (before, count_quads f)) ];
          dump "opt" (Quad.show_function f);
          Ssa_destruct.destruct f;
          Cfg.tidy f;
          dump "dessa" (Quad.show_function f)
        end;
        let colours_k = Target.colours target k in
        let callee = match regalloc with `Irc -> List.filter (fun r -> List.mem r colours_k) target.callee | `Naive -> [] in
        let saved = Odict.bindings f.slots in
        (* Short conditional branches unless the code, allocated, is too long
           for them (RISC-V's reach ±4 KiB): then select again with long ones,
           and allocate again, without the spill slots of the first try. *)
        let rec attempt long =
          let instrs = target.select f callee long tune in
          let final, colour, irc =
            match regalloc with
            | `Naive -> (Naive.allocate ~target f instrs, Hashtbl.create 1, None)
            | `Irc ->
              let r = Regalloc.allocate ~target f instrs k in
              (r.code, r.colour, Some r)
          in
          if long || not (target.out_of_reach f final colour) then (instrs, final, colour, irc)
          else begin
            Odict.clear f.slots;
            List.iter (fun (s, v) -> Odict.replace f.slots s v) saved;
            attempt true
          end
        in
        let instrs, final, colour, irc = attempt false in
        Option.iter
          (fun (r : Regalloc.result) ->
            st := !st @ [ ("rounds", Int r.rounds); ("spilled", Int (List.length r.spilled)); ("coalesced", Int r.coalesced) ])
          irc;
        dump "asm" (String.concat "\n" (List.map (fun i -> Target.format_instr target i) instrs));
        Hashtbl.replace code f.name final;
        Hashtbl.replace colours f.name colour;
        dump "alloc" (String.concat "\n" (List.map (fun i -> Target.format_instr ~colour target i) final));
        (f.name, !st))
      m.functions
  in
  let program = Emit.emit_module ~target m code colours in
  let dumps =
    List.filter_map
      (fun s -> Option.map (fun l -> (s, String.concat "\n\n" (List.rev l))) (Hashtbl.find_opt dumps s))
      stages
  in
  { program; dumps; stats }

(** The assembly of a module, without the runtime. *)
let compile_module ?target ~optimize ~regalloc ~k m = (compile ?target ~optimize ~regalloc ~k m).program
