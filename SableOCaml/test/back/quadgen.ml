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
            return (Load { dst = d; base; off = Int64.of_int (o * 8); width = w }));
        (2, let* s = opnd and* o = int_range 0 7 and* w = oneofl [ 1; 8 ] in
            return (Store { base; off = Int64.of_int (o * 8); src = s; width = w }));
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
  Ordered_table.replace f.slots 0 { size = 64; align = 8; name = "buf" };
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
      Ordered_table.replace f.blocks i { id = i; phis = []; body; term })
    (List.combine bodies terms);
  ignore ret;
  (* the helper: P.h(a, b) = (a * 3) xor (b - 1), through a branch *)
  let h = mk_function ~name:"P.h" ~params:[ 32; 33 ] ~entry:0 ~next_temp:36 ~next_block:3 () in
  Ordered_table.replace h.blocks 0
    { id = 0; phis = []; body = [ Bin { dst = 34; op = MUL; a = Temp 32; b = Imm 3L } ];
      term = Branch { rel = LT; a = Temp 33; b = Imm 5L; then_ = 1; else_ = 2 } };
  Ordered_table.replace h.blocks 1
    { id = 1; phis = []; body = [ Bin { dst = 35; op = SUB; a = Temp 33; b = Imm 1L } ]; term = Jump { target = 2 } };
  Ordered_table.replace h.blocks 2
    { id = 2; phis = []; body = [ Bin { dst = 34; op = XOR; a = Temp 34; b = Temp 33 } ]; term = Ret { value = Some (Temp 34) } };
  ignore ret;
  return { functions = [ f; h ]; data = []; main = "sable_main"; exports = []; fsig = [] }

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
  List.iteri (fun i t -> Ordered_table.replace f.blocks i { id = i; phis = []; body = []; term = t }) terms;
  return f

(** A module with nested routines, in the shape lowering gives escaped
    variables, for register promotion: an owner [P.F] whose frame has slots
    1, 2 (8 bytes), 3 (one byte) and 4 (8 bytes, whose address goes to the
    top-level [P.V], as a var argument would); two routines nested in it,
    [P.F.G0] and [P.F.G1], that read and write some of those slots through
    their static link and call each other or themselves (recursion bounded
    by a decreasing argument).  [P.F] stores every slot in its entry block,
    then runs random blocks of loads and stores of the slots, arithmetic and
    calls, and finally writes every variable and slot.  Slot 1's address
    sometimes goes to [P.V] too.  [P.F.G0] keeps its static link in its own
    slot 5, as lowering does for a routine with routines nested in it, and
    calls [P.F.G0.H], nested in it: [H] reaches [P.F]'s slots by loading
    slot 5 through its own static link (the chain, again for every access),
    in a loop that may call [H] itself or [P.F.G1] (with [P.F]'s frame as the
    link). *)
let nested_gen : module_ G.t =
  let open G in
  let* nv = int_range 2 4 in
  let* nb = int_range 2 6 in
  let vars = List.init nv (fun i -> 32 + i) in
  let counter = 32 + nv in
  let next = ref (33 + nv) in
  let fresh () = let t = !next in incr next; t in
  let var = oneofl vars in
  let opnd = frequency [ (3, map (fun v -> Temp v) var); (1, map (fun i -> Imm i) imm_gen) ] in
  let width s = if s = 3 then 1 else 8 in
  let op_gen =
    frequency
      [ (3, let* d = var and* s = int_range 1 3 in return (`Load (d, s)));
        (3, let* s = int_range 1 3 and* x = opnd in return (`Store (s, x)));
        (3, let* d = opt var and* g = int_range 0 1 and* k = int_range 0 3 in return (`CallG (d, g, k)));
        (1, let* s = frequency [ (3, return 4); (1, return 1) ] in return (`CallV s));
        (3, let* d = var and* op = oneofl arith_ops and* a = opnd and* b = opnd in return (`Bin (d, op, a, b)));
        (1, let* x = opnd in return (`Write x)) ]
  in
  let* bodies = list_repeat nb (list_size (int_range 0 6) op_gen) in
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
  let* slot_inits = list_repeat 4 imm_gen in
  (* each nested routine: the slots it reads before and after its call, the slots it writes, its callee *)
  let* gs =
    list_repeat 2
      (let* reads = list_size (int_range 0 2) (int_range 1 3)
       and* writes = list_size (int_range 0 2) (int_range 1 3)
       and* after = list_size (int_range 0 1) (int_range 1 3)
       and* callee = int_range 0 1
       and* c = imm_gen in
       return (reads, writes, after, callee, c))
  in
  (* the routine nested in G0: its accesses before, in and after a loop, the loop's call, the count *)
  let access = pair bool (int_range 1 3) in
  let* h_spec =
    let* before = list_size (int_range 0 2) access
    and* inside = list_size (int_range 0 3) access
    and* after = list_size (int_range 0 2) access
    and* call = int_range 0 2
    and* cnt = int_range 1 3
    and* c = imm_gen in
    return (before, inside, after, call, cnt, c)
  in
  let expand op =
    match op with
    | `Load (d, s) -> let a = fresh () in [ FrameAddr { dst = a; slot = Some s; base = None }; Load { dst = d; base = a; off = 0L; width = width s } ]
    | `Store (s, x) -> let a = fresh () in [ FrameAddr { dst = a; slot = Some s; base = None }; Store { base = a; off = 0L; src = x; width = width s } ]
    | `CallG (d, g, k) ->
      let fp = fresh () in
      [ FrameAddr { dst = fp; slot = None; base = None };
        Call { dst = d; fn = Printf.sprintf "P.F.G%d" g; args = [ Imm (Int64.of_int k) ]; link = Some (Temp fp) } ]
    | `CallV s -> let a = fresh () in [ FrameAddr { dst = a; slot = Some s; base = None }; Call { dst = None; fn = "P.V"; args = [ Temp a ]; link = None } ]
    | `Bin (d, op, a, b) -> [ Bin { dst = d; op; a; b } ]
    | `Write x -> [ Call { dst = None; fn = "__rt_write_int"; args = [ x; Imm 0L ]; link = None } ]
  in
  let f = mk_function ~has_calls:true ~name:"P.F" ~params:[] ~entry:0 ~next_temp:0 ~next_block:nb () in
  Ordered_table.replace f.slots 1 { size = 8; align = 8; name = "a" };
  Ordered_table.replace f.slots 2 { size = 8; align = 8; name = "b" };
  Ordered_table.replace f.slots 3 { size = 1; align = 1; name = "c" };
  Ordered_table.replace f.slots 4 { size = 8; align = 8; name = "d" };
  List.iteri
    (fun i (ops, t) ->
      let body = List.concat_map expand ops in
      let body =
        if i = 0 then
          List.map2 (fun v x -> Copy { dst = v; src = Imm x }) vars inits
          @ [ Copy { dst = counter; src = Imm 3L } ]
          @ List.concat (List.mapi (fun k x -> expand (`Store (k + 1, Imm x))) slot_inits)
          @ body
        else body
      in
      let body, term =
        match t with
        | `Ret ->
          ( body
            @ List.concat_map (fun v -> expand (`Write (Temp v))) vars
            @ List.concat_map (fun s -> let d = fresh () in expand (`Load (d, s)) @ expand (`Write (Temp d))) [ 1; 2; 3; 4 ]
            @ [ Call { dst = None; fn = "__rt_writeln"; args = []; link = None } ],
            Ret { value = None } )
        | `Jump j -> (body, Jump { target = j })
        | `Branch (rel, a, b, t, e) -> (body, Branch { rel; a; b; then_ = t; else_ = e })
        | `Back j ->
          ( body @ [ Bin { dst = counter; op = SUB; a = Temp counter; b = Imm 1L } ],
            Branch { rel = GT; a = Temp counter; b = Imm 0L; then_ = j; else_ = i + 1 } )
      in
      Ordered_table.replace f.blocks i { id = i; phis = []; body; term })
    (List.combine bodies terms);
  f.next_temp <- !next;
  let mk_g gi (reads, writes, after, callee, c) =
    (* %32 = k, %33 = link, %34 = acc *)
    let n = ref 35 in
    let fr () = let t = !n in incr n; t in
    (* G0: the link in slot 5, and a call of H *)
    let save_link, call_h =
      if gi <> 0 then ([], [])
      else
        let a = fr () and fp = fr () and k1 = fr () and r = fr () in
        ( [ FrameAddr { dst = a; slot = Some 5; base = None }; Store { base = a; off = 0L; src = Temp 33; width = 8 } ],
          [ FrameAddr { dst = fp; slot = None; base = None };
            Bin { dst = k1; op = SUB; a = Temp 32; b = Imm 1L };
            Call { dst = Some r; fn = "P.F.G0.H"; args = [ Temp k1 ]; link = Some (Temp fp) };
            Bin { dst = 34; op = ADD; a = Temp 34; b = Temp r } ] )
    in
    let read s = let a = fr () and x = fr () in
      [ FrameAddr { dst = a; slot = Some s; base = Some 33 }; Load { dst = x; base = a; off = 0L; width = width s };
        Bin { dst = 34; op = ADD; a = Temp 34; b = Temp x } ] in
    let write s = let a = fr () in
      [ FrameAddr { dst = a; slot = Some s; base = Some 33 }; Store { base = a; off = 0L; src = Temp 34; width = width s } ] in
    let b0 =
      save_link @ [ Bin { dst = 34; op = ADD; a = Temp 32; b = Imm c } ] @ List.concat_map read reads
      @ List.concat_map write writes
    in
    let k1 = fr () and r = fr () in
    let b1 =
      [ Bin { dst = k1; op = SUB; a = Temp 32; b = Imm 1L };
        Call { dst = Some r; fn = Printf.sprintf "P.F.G%d" callee; args = [ Temp k1 ]; link = Some (Temp 33) };
        Bin { dst = 34; op = XOR; a = Temp 34; b = Temp r } ]
      @ call_h @ List.concat_map read after
    in
    let g = mk_function ~has_calls:true ~link:(Some 33) ~name:(Printf.sprintf "P.F.G%d" gi) ~params:[ 32 ] ~entry:0
        ~next_temp:!n ~next_block:3 () in
    Ordered_table.replace g.blocks 0 { id = 0; phis = []; body = b0; term = Branch { rel = GT; a = Temp 32; b = Imm 0L; then_ = 1; else_ = 2 } };
    Ordered_table.replace g.blocks 1 { id = 1; phis = []; body = b1; term = Jump { target = 2 } };
    Ordered_table.replace g.blocks 2 { id = 2; phis = []; body = []; term = Ret { value = Some (Temp 34) } };
    if gi = 0 then Ordered_table.replace g.slots 5 { size = 8; align = 8; name = "link" };
    g
  in
  let g0 = mk_g 0 (List.nth gs 0) and g1 = mk_g 1 (List.nth gs 1) in
  let h =
    let before, inside, after, call, cnt, c = h_spec in
    (* %32 = k, %33 = link (G0's frame), %34 = acc, %35 = loop count *)
    let n = ref 36 in
    let fr () = let t = !n in incr n; t in
    let chain () =
      let a = fr () and fp = fr () in
      ([ FrameAddr { dst = a; slot = Some 5; base = Some 33 }; Load { dst = fp; base = a; off = 0L; width = 8 } ], fp)
    in
    let acc (w, s) =
      let code, fp = chain () in
      let a = fr () in
      if w then code @ [ FrameAddr { dst = a; slot = Some s; base = Some fp }; Store { base = a; off = 0L; src = Temp 34; width = width s } ]
      else
        let x = fr () in
        code
        @ [ FrameAddr { dst = a; slot = Some s; base = Some fp }; Load { dst = x; base = a; off = 0L; width = width s };
            Bin { dst = 34; op = ADD; a = Temp 34; b = Temp x } ]
    in
    let call_code =
      let k1 = fr () and r = fr () in
      let tail = [ Bin { dst = 34; op = XOR; a = Temp 34; b = Temp r } ] in
      match call with
      | 1 -> [ Bin { dst = k1; op = SUB; a = Temp 32; b = Imm 1L };
               Call { dst = Some r; fn = "P.F.G0.H"; args = [ Temp k1 ]; link = Some (Temp 33) } ] @ tail
      | 2 ->
        let code, fp = chain () in
        code @ [ Bin { dst = k1; op = SUB; a = Temp 32; b = Imm 1L };
                 Call { dst = Some r; fn = "P.F.G1"; args = [ Temp k1 ]; link = Some (Temp fp) } ] @ tail
      | _ -> []
    in
    let b0 = [ Bin { dst = 34; op = ADD; a = Temp 32; b = Imm c }; Copy { dst = 35; src = Imm (Int64.of_int cnt) } ]
             @ List.concat_map acc before in
    let b1 = List.concat_map acc inside @ call_code @ [ Bin { dst = 35; op = SUB; a = Temp 35; b = Imm 1L } ] in
    let b2 = List.concat_map acc after in
    let h = mk_function ~has_calls:true ~link:(Some 33) ~name:"P.F.G0.H" ~params:[ 32 ] ~entry:0 ~next_temp:!n
        ~next_block:4 () in
    Ordered_table.replace h.blocks 0 { id = 0; phis = []; body = b0; term = Branch { rel = GT; a = Temp 32; b = Imm 0L; then_ = 1; else_ = 3 } };
    Ordered_table.replace h.blocks 1 { id = 1; phis = []; body = b1; term = Branch { rel = GT; a = Temp 35; b = Imm 0L; then_ = 1; else_ = 2 } };
    Ordered_table.replace h.blocks 2 { id = 2; phis = []; body = b2; term = Jump { target = 3 } };
    Ordered_table.replace h.blocks 3 { id = 3; phis = []; body = []; term = Ret { value = Some (Temp 34) } };
    h
  in
  let v = mk_function ~name:"P.V" ~params:[ 32 ] ~entry:0 ~next_temp:35 ~next_block:1 () in
  Ordered_table.replace v.blocks 0
    { id = 0; phis = [];
      body = [ Load { dst = 33; base = 32; off = 0L; width = 8 }; Bin { dst = 34; op = ADD; a = Temp 33; b = Imm 7L };
               Store { base = 32; off = 0L; src = Temp 34; width = 8 } ];
      term = Ret { value = None } };
  let main = mk_function ~has_calls:true ~name:"sable_main" ~params:[] ~entry:0 ~next_temp:32 ~next_block:1 () in
  Ordered_table.replace main.blocks 0
    { id = 0; phis = []; body = [ Call { dst = None; fn = "P.F"; args = []; link = None } ]; term = Ret { value = None } };
  return { functions = [ main; f; g0; g1; h; v ]; data = []; main = "sable_main"; exports = []; fsig = [] }
