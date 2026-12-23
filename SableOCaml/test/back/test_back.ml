(* Property tests of the IR and the back end (QCheck). *)

open Sable_ir
open Sable_back
open Quad
module G = QCheck.Gen

let count = try int_of_string (Sys.getenv "SABLE_QCHECK_COUNT") with _ -> 300

(* ------------------------------------------- evaluate, against a model *)

(* An independent model of RV64 arithmetic on arrays of 64 bits (bit 0 least
   significant), with no Int64 arithmetic. *)
module Bits = struct
  let of_int64 v = Array.init 64 (fun i -> Int64.logand (Int64.shift_right_logical v i) 1L = 1L)
  let to_int64 b =
    let r = ref 0L in
    for i = 63 downto 0 do r := Int64.logor (Int64.shift_left !r 1) (if b.(i) then 1L else 0L) done;
    !r
  let zero () = Array.make 64 false
  let add a b =
    let r = zero () and c = ref false in
    for i = 0 to 63 do
      let s = (a.(i) <> b.(i)) <> !c in
      c := (a.(i) && b.(i)) || (!c && (a.(i) <> b.(i)));
      r.(i) <- s
    done;
    r
  let one () = let r = zero () in r.(0) <- true; r
  let neg a = add (Array.map not a) (one ())
  let sub a b = add a (neg b)
  let shl a k = Array.init 64 (fun i -> i >= k && a.(i - k))
  let shr a k = Array.init 64 (fun i -> i + k < 64 && a.(i + k))
  let sar a k = Array.init 64 (fun i -> if i + k < 64 then a.(i + k) else a.(63))
  let mul a b =
    let r = ref (zero ()) in
    for i = 0 to 63 do if b.(i) then r := add !r (shl a i) done;
    !r
  let is_zero a = Array.for_all not a
  let neg_p a = a.(63)
  (* unsigned comparison: -1, 0, 1 *)
  let ucmp a b =
    let r = ref 0 in
    for i = 63 downto 0 do if !r = 0 && a.(i) <> b.(i) then r := if a.(i) then 1 else -1 done;
    !r
  let scmp a b = if a.(63) <> b.(63) then (if a.(63) then -1 else 1) else ucmp a b
  (* restoring division of unsigned numbers *)
  let udivmod a b =
    let q = zero () and r = ref (zero ()) in
    for i = 63 downto 0 do
      r := shl !r 1;
      !r.(0) <- a.(i);
      if ucmp !r b >= 0 then (r := sub !r b; q.(i) <- true)
    done;
    (q, !r)
  let abs a = if neg_p a then neg a else a
  let amount b = (if b.(0) then 1 else 0) + (if b.(1) then 2 else 0) + (if b.(2) then 4 else 0)
                 + (if b.(3) then 8 else 0) + (if b.(4) then 16 else 0) + (if b.(5) then 32 else 0)
  let bool x = if x then one () else zero ()
  let eval op a b =
    match op with
    | ADD -> add a b | SUB -> sub a b | MUL -> mul a b
    | DIV ->
      if is_zero b then Array.make 64 true
      else
        let q, _ = udivmod (abs a) (abs b) in
        if neg_p a <> neg_p b then neg q else q
    | REM ->
      if is_zero b then a
      else
        let _, r = udivmod (abs a) (abs b) in
        if neg_p a then neg r else r
    | AND -> Array.map2 ( && ) a b | OR -> Array.map2 ( || ) a b | XOR -> Array.map2 ( <> ) a b
    | SHL -> shl a (amount b) | SHR -> shr a (amount b) | SAR -> sar a (amount b)
    | EQ -> bool (ucmp a b = 0) | NE -> bool (ucmp a b <> 0)
    | LT -> bool (scmp a b < 0) | LE -> bool (scmp a b <= 0) | GT -> bool (scmp a b > 0) | GE -> bool (scmp a b >= 0)
    | LTU -> bool (ucmp a b < 0) | LEU -> bool (ucmp a b <= 0) | GTU -> bool (ucmp a b > 0) | GEU -> bool (ucmp a b >= 0)
    | _ -> invalid_arg "Bits.eval: a real operator"
end

let test_evaluate =
  QCheck.Test.make ~name:"evaluate agrees with a bit-level model of RV64" ~count:(count * 10)
    QCheck.(make ~print:(fun (o, a, b) -> Printf.sprintf "%s %Ld %Ld" (spelling o) a b)
              G.(triple (oneofl (List.filter (fun o -> not (real_result o || real_operands o)) all_ops)) Quadgen.imm_gen Quadgen.imm_gen))
    (fun (op, a, b) -> evaluate op a b = Bits.to_int64 (Bits.eval op (Bits.of_int64 a) (Bits.of_int64 b)))

(* ------------------------------------------- dominators, brute force *)

let test_dominators =
  QCheck.Test.make ~name:"dominators, idoms and frontiers agree with brute force" ~count
    (QCheck.make ~print:show_function Quadgen.cfg_gen)
    (fun f ->
      let d = Dom.dominators f in
      let reach_without x =
        let seen = Hashtbl.create 16 in
        let rec go b =
          if b <> x && not (Hashtbl.mem seen b) then begin
            Hashtbl.replace seen b ();
            List.iter go (successors (block f b).term)
          end
        in
        go f.entry;
        seen
      in
      let rpo = d.rpo in
      let all = reach_without (-1) in
      List.length rpo = Hashtbl.length all
      && List.for_all (Hashtbl.mem all) rpo
      && (* a dominates b iff b is unreachable without a *)
      List.for_all
        (fun a ->
          let r = reach_without a in
          List.for_all (fun b -> Dom.dominates d a b = (a = b || not (Hashtbl.mem r b))) rpo)
        rpo
      && (* the idom is the closest strict dominator *)
      List.for_all
        (fun b ->
          b = f.entry
          || (let i = Hashtbl.find d.idom b in
              Dom.strictly_dominates d i b
              && List.for_all (fun x -> (not (Dom.strictly_dominates d x b)) || Dom.dominates d x i) rpo))
        rpo
      && (* DF(x) = { y | x dominates a pred of y, and not x strictly dominates y } *)
      List.for_all
        (fun x ->
          List.for_all
            (fun y ->
              let expected =
                List.exists (fun p -> Dom.dominates d x p) (Dom.preds d y) && not (Dom.strictly_dominates d x y)
              in
              Probe_set.mem (Hashtbl.find d.frontier x) y = expected)
            rpo)
        rpo)

(* ---------------------------------------------- SSA, interpretation *)

let run m =
  let r = Quadinterp.run ~fuel:1_000_000 m in
  match r.ending with
  | Out_of_fuel -> failwith "out of fuel"
  | e -> (r.output, Quadinterp.exit_code e)

let module_arb = QCheck.make ~print:Quadgen.show Quadgen.module_gen

let test_strict_ssa =
  QCheck.Test.make ~name:"SSA construction gives strict SSA" ~count module_arb (fun m ->
      let m = Quadgen.copy m in
      List.iter (fun f -> Cfg.tidy f; ignore (Ssa_build.build f); Ssa_build.check_ssa f) m.functions;
      true)

(* Each pass, after SSA construction, leaves the interpreter's result as it was
   (output and exit code), and the function in strict SSA. *)
let passes : (string * (function_ -> unit) * bool) list =
  [ ("tidy", (fun f -> Cfg.tidy f), false);
    ("build", (fun f -> ignore (Ssa_build.build f)), true);
    ("sccp", (fun f -> ignore (Ssa_build.build f); ignore (Sccp.sccp f)), true);
    ("copyprop", (fun f -> ignore (Ssa_build.build f); ignore (Simple.copyprop f)), true);
    ("dvnt", (fun f -> ignore (Ssa_build.build f); ignore (Simple.dvnt f)), true);
    ("reassoc", (fun f -> ignore (Ssa_build.build f); ignore (Reassoc.reassoc f)), true);
    ("gvn", (fun f -> ignore (Ssa_build.build f); ignore (Gvn.gvn f)), true);
    ("dce", (fun f -> ignore (Ssa_build.build f); ignore (Simple.dce f)), true);
    ("adce", (fun f -> ignore (Ssa_build.build f); ignore (Adce.adce f)), true);
    ("dse", (fun f -> ignore (Ssa_build.build f); ignore (Simple.dvnt f); ignore (Dse.dse f)), true);
    ("loadvn", (fun f -> ignore (Ssa_build.build f); ignore (Simple.dvnt f); ignore (Loads.loadvn f)), true);
    ("divconst", (fun f -> ignore (Ssa_build.build f); ignore (Arith.divconst f)), true);
    ("divchecks", (fun f -> ignore (Ssa_build.build f); ignore (Arith.divchecks f)), true);
    ("pre", (fun f -> ignore (Ssa_build.build f); ignore (Simple.dvnt f); ignore (Pre.pre f)), true);
    ("scalar", (fun f -> ignore (Ssa_build.build f); Pipeline.scalar f), true);
    ("loops", (fun f -> ignore (Ssa_build.build f); Pipeline.scalar f; ignore (Pipeline.loops f)), true);
    ("addrfold", (fun f -> ignore (Ssa_build.build f); ignore (Simple.addrfold f)), true);
    ("optimize", (fun f -> ignore (Ssa_build.build f); ignore (Pipeline.optimize f)), true);
    ("destruct", (fun f -> ignore (Ssa_build.build f); ignore (Pipeline.optimize f); Ssa_destruct.destruct f; Cfg.tidy f),
     false) ]

let test_passes =
  List.map
    (fun (name, pass, ssa) ->
      QCheck.Test.make ~name:("interpreter result unchanged by " ^ name) ~count module_arb (fun m ->
          let expected = run (Quadgen.copy m) in
          let m' = Quadgen.copy m in
          List.iter (fun f -> Cfg.tidy f; pass f; if ssa then Ssa_build.check_ssa f) m'.functions;
          let got = run m' in
          if got <> expected then
            QCheck.Test.fail_reportf "before: %S (%d)\nafter: %S (%d)\n%s" (fst expected) (snd expected) (fst got)
              (snd got) (Quadgen.show m');
          true))
    passes

(* Register promotion (Promote) on modules with nested routines that share
   frame slots: the interpreter's result is unchanged after the promotion,
   and after the whole middle end that follows it.  Slot 4's address is
   passed to a routine, so it is never promoted; slots 1-3 usually are, in
   the owner P.F and in the nested routines that use them (P.F.G0.H through
   the static-link chain, which promotion computes once at its entry). *)
let promoted_some = ref 0
let promoted_inner = ref 0

let test_promote =
  QCheck.Test.make ~name:"interpreter result unchanged by promote" ~count
    (QCheck.make ~print:Quadgen.show Quadgen.nested_gen) (fun m ->
      let expected = run (Quadgen.copy m) in
      let m' = Quadgen.copy m in
      List.iter Cfg.tidy m'.functions;
      let f = List.find (fun (f : function_) -> f.name = "P.F") m'.functions in
      (* slot 4 escapes if its address still reaches P.V *)
      let qs = List.concat_map (fun b -> b.body) (blocks f) in
      let addr4 t = List.exists (function FrameAddr { dst; slot = Some 4; _ } -> dst = t | _ -> false) qs in
      let escapes = List.exists (function Call { fn = "P.V"; args = [ Temp t ]; _ } -> addr4 t | _ -> false) qs in
      let n = Promote.promote m' in
      if List.assoc "P.F" n > 0 then incr promoted_some;
      if List.assoc "P.F.G0.H" n > 0 then incr promoted_inner;
      let slot4 = (not escapes) || (Ordered_table.mem f.slots 4 && List.assoc "P.F" n <= 3) in
      let got = run m' in
      List.iter
        (fun f -> ignore (Ssa_build.build f); Ssa_build.check_ssa f; ignore (Pipeline.optimize f); Ssa_destruct.destruct f; Cfg.tidy f)
        m'.functions;
      let got2 = run m' in
      (* H's chain is computed once: after the middle end, slot 5 is named only in H's entry block *)
      let h = List.find (fun (f : function_) -> f.name = "P.F.G0.H") m'.functions in
      let slot5 = function FrameAddr { slot = Some 5; _ } -> true | _ -> false in
      let chain_once =
        List.for_all (fun b -> b.id = h.entry || not (List.exists slot5 b.body)) (blocks h)
      in
      if got <> expected || got2 <> expected || not slot4 || not chain_once then
        QCheck.Test.fail_reportf "before: %S (%d)\npromoted: %S (%d)\noptimised: %S (%d)\n%s" (fst expected) (snd expected)
          (fst got) (snd got) (fst got2) (snd got2) (Quadgen.show m');
      true)

(* ---------------------------------------------------- sequentialize *)

let par_gen =
  let open G in
  let* n = int_range 0 8 in
  let* dsts = shuffle_l (List.init 10 (fun i -> 32 + i)) in
  let dsts = List.filteri (fun i _ -> i < n) dsts in
  let* srcs = list_repeat n (frequency [ (4, map (fun t -> Temp (32 + t)) (int_range 0 9)); (1, map (fun v -> Imm v) Quadgen.imm_gen) ]) in
  return (List.combine dsts srcs)

let test_sequentialize =
  QCheck.Test.make ~name:"sequentialize is correct and minimal" ~count:(count * 3)
    (QCheck.make
       ~print:(fun p -> String.concat ", " (List.map (fun (d, s) -> Printf.sprintf "%%%d := %s" d (show_operand s)) p))
       par_gen)
    (fun par ->
      let fresh = 99 in
      let seq = Ssa_destruct.sequentialize par fresh in
      let env = Hashtbl.create 16 in
      for t = 32 to 41 do Hashtbl.replace env t (Int64.of_int (t * 1000)) done;
      let value e = function Imm v -> v | Temp t -> Hashtbl.find e t in
      let after = Hashtbl.copy env in
      List.iter (fun (d, s) -> Hashtbl.replace after d (value after s)) seq;
      let correct =
        List.for_all (fun t ->
            match List.assoc_opt t par with
            | Some s -> Hashtbl.find after t = value env s
            | None -> Hashtbl.find after t = Hashtbl.find env t) (List.init 10 (fun i -> 32 + i))
      in
      (* minimal: one copy per non-trivial copy, plus one per cycle *)
      let nontrivial = List.filter (fun (d, s) -> s <> Temp d) par in
      let src_of d = match List.assoc_opt d nontrivial with Some (Temp s) -> Some s | _ -> None in
      let cycles =
        let seen = Hashtbl.create 8 in
        List.fold_left
          (fun n (d, _) ->
            if Hashtbl.mem seen d then n
            else begin
              (* walk sources from d; a cycle if we return to d *)
              let rec walk x k = match src_of x with Some s when s = d -> Some k | Some s when k < 20 -> walk s (k + 1) | _ -> None in
              match walk d 0 with
              | Some _ ->
                let rec mark x = if not (Hashtbl.mem seen x) then (Hashtbl.replace seen x (); Option.iter mark (src_of x)) in
                mark d;
                n + 1
              | None -> n
            end)
          0 nontrivial
      in
      correct && List.length seq = List.length nontrivial + cycles)

(* ----------------------------------------------------------- IRC *)

let test_irc =
  QCheck.Test.make ~name:"IRC colourings are valid" ~count
    (QCheck.make ~print:(fun (k, m) -> Printf.sprintf "K=%d\n%s" k (Quadgen.show m)) G.(pair (int_range 9 25) Quadgen.module_gen))
    (fun (k, m) ->
      let m = Quadgen.copy m in
      List.for_all
        (fun f ->
          Cfg.tidy f;
          ignore (Ssa_build.build f);
          ignore (Pipeline.optimize f);
          Ssa_destruct.destruct f;
          Cfg.tidy f;
          let instrs = Select.select Riscv64.target f (List.filter (fun r -> List.mem r (Assem.colours k)) Assem.callee) (Some Target.default_tuning) in
          let r = Regalloc.allocate f instrs k in
          let code = Array.of_list r.code in
          let live = Liveness.liveness code in
          let col t = if t < 32 then Some t else Hashtbl.find_opt r.colour t in
          let allowed = Assem.colours k in
          (* every virtual temp has a colour among the K *)
          Array.for_all
            (fun i -> List.for_all (fun t -> t < 32 || match col t with Some c -> List.mem c allowed | None -> false)
                (Assem.defs i @ Assem.uses i))
            code
          && (* a definition never shares a register with what is live after it (but a move's source) *)
          (let ok = ref true in
           Array.iteri
             (fun n i ->
               let out = live.(n) in
               let out = match i with Assem.Move { src; _ } -> Liveness.IS.remove src out | _ -> out in
               List.iter
                 (fun d ->
                   Liveness.IS.iter (fun x -> if x <> d && col x = col d && (d >= 32 || x >= 32) then ok := false) out)
                 (Assem.defs i))
             code;
           !ok))
        m.functions)

(* -------------------------------------------------------- targets *)

(* RISC-V through Target is the old description (Python's test_riscv_is_the_old_description). *)
let test_riscv_target =
  QCheck.Test.make ~name:"RISC-V's Target colours are Assem's" ~count:1 QCheck.unit (fun () ->
      let t = Riscv64.target in
      Target.allocatable t = Assem.allocatable && Target.caller t = Assem.caller
      && List.for_all (fun k -> Target.colours t k = Assem.colours k) (List.init 22 (fun i -> i + 9)))

(* On every target: colours in 1..31, K max 25 / 27 / 14, and IRC over the
   target's own selection gives a valid colouring among them. *)
let test_targets =
  let targets = [ Riscv64.target; Aarch64.target; X86_64.target ] in
  QCheck.Test.make ~name:"IRC colourings are valid on every target" ~count
    (QCheck.make ~print:(fun ((t, k), m) -> Printf.sprintf "%s K=%d\n%s" t k (Quadgen.show m))
       G.(pair (pair (oneofl [ "riscv64"; "aarch64"; "x86_64" ]) (int_range 9 27)) Quadgen.module_gen))
    (fun ((tname, k), m) ->
      let t = Targets.get tname in
      let k = min k (Target.kmax t) in
      let m = Quadgen.copy m in
      List.map Target.kmax targets = [ 25; 27; 14 ]
      && List.for_all (fun t -> List.for_all (fun c -> 1 <= c && c <= 31) (Target.allocatable t)) targets
      && List.for_all
           (fun f ->
             Cfg.tidy f;
             let allowed = Target.colours t k in
             let instrs = t.select [] f (List.filter (fun r -> List.mem r allowed) t.int.callee) false None in
             let r = Regalloc.allocate ~target:t f instrs k in
             let code = Array.of_list r.code in
             let live = Liveness.liveness code in
             let col x = if x < 32 then Some x else Hashtbl.find_opt r.colour x in
             Array.for_all
               (fun i -> List.for_all (fun x -> x < 32 || match col x with Some c -> List.mem c allowed | None -> false)
                   (Assem.defs i @ Assem.uses i))
               code
             && (let ok = ref true in
                 Array.iteri
                   (fun n i ->
                     let out = live.(n) in
                     let out = match i with Assem.Move { src; _ } -> Liveness.IS.remove src out | _ -> out in
                     List.iter
                       (fun d -> Liveness.IS.iter (fun x -> if x <> d && col x = col d && (d >= 32 || x >= 32) then ok := false) out)
                       (Assem.defs i))
                   code;
                 !ok)
             (* and the emitter fills in every frame offset *)
             && (let offsets = Hashtbl.create 16 in
                 List.iter (fun g -> List.iter (fun (s, o) -> Hashtbl.replace offsets s o) (fst (Quadinterp.frame_layout g)))
                   m.functions;
                 List.for_all (fun l -> not (String.length l > 0 && String.contains l '{'))
                   (t.emit_function false false f r.code r.colour offsets)))
           m.functions)

(* -------------------------------------------------------- JSON *)

let test_json =
  QCheck.Test.make ~name:"Quad JSON round-trips" ~count module_arb (fun m ->
      let s = Quadjson.to_string m in
      Quadjson.to_string (Quadjson.of_string s) = s
      && String.concat "" (List.map show_function m.functions)
         = String.concat "" (List.map show_function (Quadjson.of_string s).functions))

let () =
  let r =
    QCheck_base_runner.run_tests ~verbose:false
      ([ test_evaluate; test_dominators; test_strict_ssa; test_sequentialize; test_irc; test_riscv_target; test_targets; test_json; test_promote ]
       @ test_passes)
  in
  (* the generator must exercise the pass: most modules promote something *)
  if !promoted_some * 2 < count then begin
    Printf.printf "promote: only %d of %d modules promoted a slot\n" !promoted_some count;
    exit 1
  end;
  if !promoted_inner * 4 < count then begin
    Printf.printf "promote: only %d of %d modules promoted a slot in a nested routine\n" !promoted_inner count;
    exit 1
  end;
  exit r
