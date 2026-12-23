(* The -O passes: which run, in which order, at which level (Passes says what
   a pass is). Back runs each list where the compiler gets to its level.

   Python counterpart: Sable/sable/pipeline.py.
   Book: Sable/doc/05-scalar.md §6, Sable/doc/06-loops.md, Sable/doc/21-backopt.md. *)

open Sable_ir
open Passes

type routine = {
  f : Quad.function_;
  promotion : Promote.t option;
  frame : bool;
  mutable wrap : (Quad.block_id * Layout.snapshot) option;
}

type loops = { fn : Quad.function_; forest : Forest.loop list; dom : Dom.t }

type choices = {
  m : Quad.module_;
  mutable rotate : bool;
  mutable hoist : bool;
  mutable near : string list;
  mutable light : bool;
}

type code = {
  mutable code : Assem.instr list;
  colour : (int, int) Hashtbl.t;
  target : Target.t;
  spills : int list;
}

(* A module pass's counter, by routine. *)
let by_routine name l = By_routine (List.map (fun (r, n) -> (r, [ (name, n) ])) l)

let inline (m : Quad.module_) =
  let tails = List.map (fun (f : Quad.function_) -> (f.name, 0)) m.functions in
  by_routine "inlined" (List.map (fun (r, (_, n)) -> (r, n)) (Inline.inline_module ~tails m))

let promote r =
  Option.iter (fun p -> ignore (Promote.rewrite p r.f)) r.promotion;
  Nothing

let forest f =
  let forest, dom = Forest.loops_with_preheaders f in
  ({ fn = f; forest; dom }, [ ("loops", List.length forest) ])

let ivpointers x =
  let pointers, lftr = Loopopts.ivpointers x.fn x.forest x.dom in
  Counts [ ("pointers", pointers); ("lftr", lftr) ]

(* Shrink-wrapping; if it leads nowhere, what peel_entry did is undone. *)
let wrap r =
  if r.frame then begin
    let unwrapped = Layout.snapshot r.f in
    match Layout.shrink_wrap r.f with
    | Some b -> r.wrap <- Some (b, unwrapped)
    | None -> Layout.restore r.f unwrapped
  end;
  Nothing

let peephole c =
  let code, n = Peephole.peephole c.code c.colour c.target c.spills in
  c.code <- code;
  Counts [ ("peephole", n) ]

let schedule c =
  let code, n = Sched.schedule c.code c.target c.colour in
  c.code <- code;
  Counts [ ("scheduled", n) ]

let module_passes : Quad.module_ step list =
  [ pass "inplace" Module "strings and sets updated in place (ch. 21 §6)" ~stats:[ "inplace" ]
      (fun m -> by_routine "inplace" (Inplace.inplace_module m));
    pass "tidy" Module "jumps to empty blocks bypassed, unreachable blocks removed (ch. 3 §12)"
      (fun (m : Quad.module_) ->
        List.iter Cfg.tidy m.functions;
        Nothing);
    pass "tailrec" Module "tail recursion made a loop (ch. 21 §5)" ~stats:[ "tail" ] (fun m ->
        by_routine "tail" (Inline.tailrec_module m));
    pass "sincos" Module "a Sin and a Cos of one value made one SinCos call (ch. 23 §6)" (fun m ->
        ignore (Sincos.sincos_module m);
        Nothing);
    pass "inline" Module "small and nested routines inlined (ch. 21 §5, §8)" inline
      ~stats:[ "inlined" ] ]

let before_ssa : routine step list =
  [ pass "promote" Quad "variables shared with nested routines promoted to temps (ch. 19)"
      promote ]

(* A pass on SSA that reports whether it changed something. *)
let on_ssa name doc run = make name Ssa doc (fun f -> Changed (run f))

let sccp = on_ssa "sccp" "sparse conditional constant propagation (ch. 5 §1)" Sccp.sccp
let copyprop = on_ssa "copyprop" "copy propagation (ch. 5 §2)" Simple.copyprop
let reassoc =
  on_ssa "reassoc" "sums and products of integers reassociated by rank (ch. 26 §1)"
    Reassoc.reassoc

let gvn = on_ssa "gvn" "optimistic global value numbering, through φ (ch. 26 §2)" Gvn.gvn
let loadvn = on_ssa "loadvn" "value numbering of loads (ch. 21 §10)" Loads.loadvn

let divconst =
  on_ssa "divconst"
    "multiplication and division by constants as shifts and multiplications (ch. 21 §11)"
    Arith.divconst

let divchecks =
  on_ssa "divchecks" "division-by-zero checks of divisors known not to be 0 removed (ch. 21 §12)"
    Arith.divchecks

let pre =
  on_ssa "pre" "partial redundancy elimination by lazy code motion (ch. 24)" Pre.pre

let dce = on_ssa "dce" "dead code elimination (ch. 5 §4)" Simple.dce

let adce =
  on_ssa "adce"
    "aggressive dead code elimination: branches no live code depends on removed (ch. 5 §8)"
    Adce.adce

let dse = on_ssa "dse" "stores overwritten or never read again removed (ch. 5 §9)" Dse.dse

let deadslots =
  on_ssa "deadslots" "stores to slots never read again removed (ch. 23 §6)" Loads.deadslots

let addrfold =
  on_ssa "addrfold" "address arithmetic folded into loads and stores (ch. 5 §5)" Simple.addrfold

(* The scalar passes, repeated while any of them changes something. GVN finds
   all that dvnt (ch. 5 §3) finds, and runs in its place (ch. 26 §2). *)
let scalar_passes : Quad.function_ step =
  Fixpoint
    (10,
      [ sccp; copyprop; reassoc; gvn; loadvn; divconst; divchecks; pre; copyprop; dce; adce; dse;
        deadslots ])

(* The loop passes, once, over the loop forest. *)
let loop_passes : Quad.function_ step =
  let info = { name = "loops"; level = Ssa; stats = [ "loops" ];
               doc = "the loop forest with preheaders, for the loop passes (ch. 6 §1-§3)" } in
  let count name f x = Counts [ (name, f x) ] in
  Nest
    { info; enter = forest;
      passes =
        [ make "licm" Loops "loop-invariant code motion (ch. 6 §4)" ~stats:[ "licm" ]
            (count "licm" (fun x -> Loopopts.licm x.fn x.forest));
          make "checkelim" Loops
            "range checks an induction variable always passes removed (ch. 6 §6)"
            ~stats:[ "checks" ]
            (count "checks" (fun x -> Loopopts.checkelim x.fn x.forest x.dom));
          make "strength" Loops "strength reduction (ch. 6 §7)" ~stats:[ "strength" ]
            (count "strength" (fun x -> Loopopts.strength_reduce x.fn x.forest x.dom));
          make "ivpointers" Loops
            "addresses as induction variables, exit tests replaced (LFTR; ch. 21 §4)"
            ~stats:[ "pointers"; "lftr" ] ivpointers ] }

let ssa : Quad.function_ step list =
  [ scalar_passes; loop_passes; scalar_passes; Pass addrfold; Pass dce ]

let out_of_ssa : routine step list =
  [ pass "merge" Quad "the copies at a loop's latch merged (ch. 21 §7)" ~stats:[ "merged" ]
      (fun r -> Counts [ ("merged", Ssa_destruct.merge_latch_copies r.f) ]);
    pass "wrap" Quad "shrink-wrapping: the frame set up only where it is needed (ch. 21 §3, §9)"
      wrap ]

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

let selection : choices step list =
  let switch name doc set = pass name Select doc (fun c -> set c; Nothing) in
  [ switch "near" "calls to the routines in reach made with jal (ch. 21 §2)" (fun c ->
        c.near <- near_routines c.m);
    switch "rotate" "loops rotated in the block order (ch. 21 §1)" (fun c -> c.rotate <- true);
    switch "hoist" "the constants a loop uses built before it (ch. 21 §2)" (fun c ->
        c.hoist <- true);
    switch "light" "small frames set up with fewer instructions (ch. 21 §3)" (fun c ->
        c.light <- true) ]

let after_allocation : code step list =
  [ pass "peephole" Code "peephole optimisation of the allocated code (ch. 21 §17)" peephole
      ~stats:[ "peephole" ];
    pass "sched" Code "instruction scheduling (ch. 21 §18)" schedule ~stats:[ "scheduled" ] ]

let infos =
  List.concat
    [ Passes.infos module_passes; Passes.infos before_ssa; Passes.infos ssa;
      Passes.infos out_of_ssa; Passes.infos selection;
      Passes.infos after_allocation ]

let names = List.map (fun (i : info) -> i.name) infos

let scalar f = ignore (Passes.counts { skip = [] } [ scalar_passes ] f)
let loops f = Passes.counts { skip = [] } [ loop_passes ] f
let optimize ?(skip = []) ?after f = Passes.counts ?after { skip } ssa f
