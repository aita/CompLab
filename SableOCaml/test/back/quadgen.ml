(* Random Quad modules for the property tests, in the shape the front end
   produces (no φs, temps assigned many times).  Every module terminates: a
   backward edge is taken only while a counter that nothing else writes is
   positive.  The main routine initialises every variable in its entry
   block, reads and writes a frame slot through a base that is never
   reassigned, calls a helper routine, may fail a check (run-time error
   201), and finally writes every variable. *)

open Sable_ir
open Quad
module G = QCheck.Gen

let imm_gen : int64 G.t =
  G.frequency
    [ (6, G.map Int64.of_int (G.int_range (-4) 9));
      (2, G.oneofl [ 2047L; 2048L; -2048L; -2049L; 63L; 64L; 65L; 4096L; 100000L ]);
      (1, G.oneofl [ Int64.max_int; Int64.min_int; -1L; 0x1234_5678_9abcL ]);
      (1, G.map Int64.of_int G.int) ]

let arith_ops = [ ADD; SUB; MUL; DIV; REM; AND; OR; XOR; SHL; SHR; SAR ]

(** A module: [nv] variables, [nb] blocks. *)
let module_gen : module_ G.t =
  let open G in
  let* nv = int_range 2 6 in
  let* nb = int_range 2 7 in
  let vars = List.init nv (fun i -> 32 + i) in
  let counter = 32 + nv and base = 33 + nv in
  let first_free = 34 + nv in
  let var = oneofl vars in
  let opnd = frequency [ (3, map (fun v -> Temp v) var); (1, map (fun i -> Imm i) imm_gen) ] in
  let quad_gen =
    frequency
      [ (6, let* d = var and* op = oneofl (arith_ops @ rels) and* a = opnd and* b = opnd in
            return (Bin { dst = d; op; a; b }));
        (3, let* d = var and* s = opnd in return (Copy { dst = d; src = s }));
        (2, let* d = var and* o = int_range 0 7 and* w = oneofl [ 1; 8 ] in
            return (Load { dst = d; base; off = o * 8; width = w }));
        (2, let* s = opnd and* o = int_range 0 7 and* w = oneofl [ 1; 8 ] in
            return (Store { base; off = o * 8; src = s; width = w }));
        (1, let* d = var and* a = opnd and* b = opnd in
            return (Call { dst = Some d; fn = "P.h"; args = [ a; b ]; link = None }));
        (1, let* a = opnd in return (Call { dst = None; fn = "__rt_write_int"; args = [ a; Imm 0L ]; link = None }));
        (1, let* a = opnd and* hi = int_range 0 20 in
            return (Check { code = 201; rel = LEU; a; b = Imm (Int64.of_int hi) }));
        (1, let* d = var and* lo = int_range (-3) 3 and* v = var in
            (* a range-check shape: d := v - lo; check 0 <=u d <=u n *)
            return (Bin { dst = d; op = SUB; a = Temp v; b = Imm (Int64.of_int lo) })) ]
  in
  let* bodies = list_repeat nb (list_size (int_range 0 5) quad_gen) in
  let* terms =
    flatten_l
      (List.init nb (fun i ->
           if i = nb - 1 then return `Ret
           else
             frequency
               ((if i >= 1 then [ (2, map (fun j -> `Back j) (int_range 1 i)) ] else [])
               @ [ (3, map (fun j -> `Jump j) (int_range (i + 1) (nb - 1)));
                 (3, let* r = oneofl rels and* a = opnd and* b = opnd and* t = int_range (i + 1) (nb - 1)
                     and* e = int_range (i + 1) (nb - 1) in
                     return (`Branch (r, a, b, t, e))) ])))
  in
  let* inits = list_repeat nv imm_gen in
  let* ret = opnd in
  let f = mk_function ~name:"sable_main" ~params:[] ~entry:0 ~next_temp:first_free ~next_block:nb () in
  Odict.replace f.slots 0 { size = 64; align = 8; name = "buf" };
  List.iteri
    (fun i (body, t) ->
      let body =
        if i = 0 then
          List.map2 (fun v x -> Copy { dst = v; src = Imm x }) vars inits
          @ [ Copy { dst = counter; src = Imm 3L }; FrameAddr { dst = base; slot = Some 0; base = None } ]
          @ body
        else body
      in
      let body, term =
        match t with
        | `Ret ->
          ( body
            @ List.map (fun v -> Call { dst = None; fn = "__rt_write_int"; args = [ Temp v; Imm 1L ]; link = None }) vars
            @ [ Call { dst = None; fn = "__rt_writeln"; args = []; link = None } ],
            Ret { value = None } )
        | `Jump j -> (body, Jump { target = j })
        | `Branch (rel, a, b, t, e) -> (body, Branch { rel; a; b; then_ = t; else_ = e })
        | `Back j ->
          ( body @ [ Bin { dst = counter; op = SUB; a = Temp counter; b = Imm 1L } ],
            Branch { rel = GT; a = Temp counter; b = Imm 0L; then_ = j; else_ = i + 1 } )
      in
      Odict.replace f.blocks i { id = i; phis = []; body; term })
    (List.combine bodies terms);
  ignore ret;
  (* the helper: P.h(a, b) = (a * 3) xor (b - 1), through a branch *)
  let h = mk_function ~name:"P.h" ~params:[ 32; 33 ] ~entry:0 ~next_temp:36 ~next_block:3 () in
  Odict.replace h.blocks 0
    { id = 0; phis = []; body = [ Bin { dst = 34; op = MUL; a = Temp 32; b = Imm 3L } ];
      term = Branch { rel = LT; a = Temp 33; b = Imm 5L; then_ = 1; else_ = 2 } };
  Odict.replace h.blocks 1
    { id = 1; phis = []; body = [ Bin { dst = 35; op = SUB; a = Temp 33; b = Imm 1L } ]; term = Jump { target = 2 } };
  Odict.replace h.blocks 2
    { id = 2; phis = []; body = [ Bin { dst = 34; op = XOR; a = Temp 34; b = Temp 33 } ]; term = Ret { value = Some (Temp 34) } };
  ignore ret;
  return { functions = [ f; h ]; data = []; main = "sable_main"; exports = [] }

(** A deep copy, through the JSON form. *)
let copy m = Quadjson.of_string (Quadjson.to_string m)

let show m = String.concat "\n\n" (List.map show_function m.functions)

(** A random control-flow graph: [n] blocks with arbitrary jumps and branches. *)
let cfg_gen : function_ G.t =
  let open G in
  let* n = int_range 1 12 in
  let* terms =
    list_repeat n
      (frequency
         [ (2, map (fun j -> Jump { target = j }) (int_range 0 (n - 1)));
           (3, map2 (fun t e -> Branch { rel = EQ; a = Temp 32; b = Imm 0L; then_ = t; else_ = e })
                 (int_range 0 (n - 1)) (int_range 0 (n - 1)));
           (1, return (Ret { value = None })) ])
  in
  let f = mk_function ~name:"g" ~params:[ 32 ] ~entry:0 ~next_temp:33 ~next_block:n () in
  List.iteri (fun i t -> Odict.replace f.blocks i { id = i; phis = []; body = []; term = t }) terms;
  return f
