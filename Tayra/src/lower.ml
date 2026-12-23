open Tast
module B = Build
module C = Cdfg

(* ---------- partition geometry ---------- *)

let factor dims (p : partition) =
  let n = List.nth dims (p.dim - 1) in
  match p.scheme with Complete -> n | Cyclic k | Block k -> k

(* The dimensions of one bank. *)
let bank_dims dims (p : partition) =
  let k = factor dims p in
  List.mapi (fun i n -> if i = p.dim - 1 then n / k else n) dims

let bank_shape dims part =
  match part with
  | None -> (1, List.fold_left ( * ) 1 dims)
  | Some p -> (factor dims p, List.fold_left ( * ) 1 (bank_dims dims p))

(* Bank and index within the bank of one index along the split dimension. *)
let split dims (p : partition) i =
  let n = List.nth dims (p.dim - 1) and k = factor dims p in
  match p.scheme with
  | Complete -> (i, 0)
  | Cyclic _ -> (i mod k, i / k)
  | Block _ -> let s = n / k in (i / s, i mod s)

let unflatten dims flat =
  let r = ref flat in
  List.rev_map (fun d -> let i = !r mod d in r := !r / d; i) (List.rev dims)

let flatten dims idx = List.fold_left2 (fun acc i d -> (acc * d) + i) 0 idx dims

let locate dims part flat =
  match part with
  | None -> (0, flat)
  | Some p ->
      let idx = unflatten dims flat in
      let bank, inner = split dims p (List.nth idx (p.dim - 1)) in
      let idx = List.mapi (fun d i -> if d = p.dim - 1 then inner else i) idx in
      (bank, flatten (bank_dims dims p) idx)

(* ---------- state ---------- *)

(* How an array is held. *)
type binding = {
  arr : arr;
  part : partition option;
  banks : [ `Mem of int | `Regs ] array;    (* `Regs: one element per bank, as SSA keys *)
}

type st = {
  b : B.t;
  prog : program;
  top : func;
  arrays : (int, binding) Hashtbl.t;
  streams : (int, int) Hashtbl.t;           (* Tast stream id to CDFG stream id *)
  mutable mems : C.mem list;
  mutable cstreams : C.stream list;
  mutable names : string list;
}

let vt (t : Ty.t) = (t.width, t.signed)
let int_t = vt Ty.int

let unique st name =
  let rec go k =
    let n = if k = 0 then name else Printf.sprintf "%s_%d" name k in
    if List.mem n st.names then go (k + 1) else (st.names <- n :: st.names; n)
  in
  go 0

let fail (a : arr) fmt = Diag.error a.aloc fmt

let check_part (a : arr) (p : partition) =
  let nd = List.length a.dims in
  if p.dim < 1 || p.dim > nd then fail a "partition dim=%d, but '%s' has %d dimension(s)" p.dim
      a.aname nd;
  let n = List.nth a.dims (p.dim - 1) in
  match p.scheme with
  | Cyclic k | Block k when k > n || n mod k <> 0 ->
      fail a "partition factor %d does not divide dimension %d (%d) of '%s'" k p.dim n a.aname
  | _ -> ()

let new_mem st (a : arr) part bank depth ports =
  let kind = match a.storage with
    | Arg _ -> C.Mem_arg
    | Local -> C.Mem_local
    | Rom ->
        let contents = Array.make depth 0 in
        Array.iteri (fun flat v ->
            let bk, addr = locate a.dims part flat in
            if bk = bank then contents.(addr) <- v) a.init;
        C.Mem_rom contents in
  let name = if part = None then a.aname else Printf.sprintf "%s_b%d" a.aname bank in
  let m = { C.mid = List.length st.mems; mname = unique st name; mwidth = a.elt.width;
            msigned = a.elt.signed; depth; kind; ports;
            origin = { array = a.aname; dims = a.dims; part; bank };
            written = a.storage <> Rom && a.storage <> Arg true } in
  st.mems <- st.mems @ [ m ];
  m.mid

let bind_array st (a : arr) =
  match Hashtbl.find_opt st.arrays a.aid with
  | Some bd -> bd
  | None ->
      let part = List.assoc_opt a.aname st.top.pragma.partitions in
      Option.iter (check_part a) part;
      let nbanks, depth = bank_shape a.dims part in
      let ports = Option.value (List.assoc_opt a.aname st.top.pragma.rams) ~default:1 in
      let regs = part <> None && depth = 1 && a.storage <> Arg false && a.storage <> Arg true in
      let banks = Array.init nbanks (fun k ->
          if regs then `Regs else `Mem (new_mem st a part k depth ports)) in
      let bd = { arr = a; part; banks } in
      Hashtbl.replace st.arrays a.aid bd;
      bd

(* ---------- values ---------- *)

let const st c ty = B.const st.b c ty
let emit st op ty = B.emit st.b op ty

(* [e] converted to type [t], as C converts. *)
let conv st (x : C.value) (t : Ty.t) =
  if t.kind = Ty.Boolean then
    if x.width = 1 && not x.signed then x
    else emit st (C.Bin (C.Ne, x, const st 0 (x.width, x.signed))) (1, false)
  else if x.width = t.width && x.signed = t.signed then x
  else emit st (C.Ext x) (vt t)

(* A 1-bit test: [x != 0]. *)
let test st (x : C.value) =
  if x.width = 1 && not x.signed then x
  else emit st (C.Bin (C.Ne, x, const st 0 (x.width, x.signed))) (1, false)

let to_int st x = emit st (C.Ext x) int_t

let binop_of = function
  | Ast.Add -> C.Add | Sub -> C.Sub | Mul -> C.Mul | Div -> C.Div | Mod -> C.Mod
  | Shl -> C.Shl | Shr -> C.Shr | Band -> C.And | Bor -> C.Or | Bxor -> C.Xor
  | Eq -> C.Eq | Ne -> C.Ne | Lt -> C.Lt | Le -> C.Le
  | Gt | Ge | Land | Lor -> invalid_arg "Lower.binop_of"

let compare st op (a : C.value) (b : C.value) =
  let c = match op with
    | Ast.Gt -> emit st (C.Bin (C.Lt, b, a)) (1, false)
    | Ast.Ge -> emit st (C.Bin (C.Le, b, a)) (1, false)
    | op -> emit st (C.Bin (binop_of op, a, b)) (1, false) in
  to_int st c

(* ---------- array addresses ---------- *)

(* An index value (any integer type) as a 32-bit int. *)
let index_value st (x : C.value) = if x.width = 32 && x.signed then x else emit st (C.Ext x) int_t

let add st x y = emit st (C.Bin (C.Add, x, y)) int_t

let log2 k = let rec go n = if 1 lsl n >= k then n else go (n + 1) in go 0

(* Address arithmetic: a row size that is a power of two is a shift. *)
let mul_const st x k =
  if k = 1 then x
  else if k land (k - 1) = 0 then emit st (C.Bin (C.Shl, x, const st (log2 k) int_t)) int_t
  else emit st (C.Bin (C.Mul, x, const st k int_t)) int_t

let flat_address st dims idx =
  List.fold_left2 (fun acc i d -> match acc with
      | None -> Some i
      | Some a -> Some (add st (mul_const st a d) i)) None idx dims |> Option.get

let div_const st x k =
  if k land (k - 1) = 0 then emit st (C.Bin (C.Shr, x, const st (log2 k) int_t)) int_t
  else emit st (C.Bin (C.Div, x, const st k int_t)) int_t

let mod_const st x k =
  if k land (k - 1) = 0 then emit st (C.Bin (C.And, x, const st (k - 1) int_t)) int_t
  else emit st (C.Bin (C.Mod, x, const st k int_t)) int_t

(* (bank value, address within the bank) of an access. *)
let place st bd (idx : C.value list) =
  match bd.part with
  | None -> (const st 0 int_t, flat_address st bd.arr.dims idx)
  | Some p ->
      let d = p.dim - 1 in
      let i = List.nth idx d and n = List.nth bd.arr.dims d and k = factor bd.arr.dims p in
      let bank, inner = match p.scheme with
        | Complete -> (i, const st 0 int_t)
        | Cyclic _ -> (mod_const st i k, div_const st i k)
        | Block _ -> (div_const st i (n / k), mod_const st i (n / k)) in
      let idx = List.mapi (fun j x -> if j = d then inner else x) idx in
      (bank, flat_address st (bank_dims bd.arr.dims p) idx)

let addr_width depth = max 1 (log2 depth)
let addr st depth a = emit st (C.Ext a) (addr_width depth, false)
let depth bd = snd (bank_shape bd.arr.dims bd.part)

(* The banks an access may touch: one when the bank is a constant. *)
let banks_of st bd bank =
  match B.const_of st.b bank with
  | Some k -> [ k ]
  | None -> List.init (Array.length bd.banks) Fun.id

let elem_key bd bank addr = B.Kelem (bd.arr.aid, (bank * 1_000_000) + addr)

let rec load st bd idx =
  let consts = List.map (B.const_of st.b) idx in
  if bd.arr.storage = Rom && List.for_all Option.is_some consts then
    let idx = List.map Option.get consts in
    if List.for_all2 (fun i d -> i >= 0 && i < d) idx bd.arr.dims then
      const st bd.arr.init.(flatten bd.arr.dims idx) (vt bd.arr.elt)
    else const st 0 (vt bd.arr.elt)
  else load_mem st bd idx

and load_mem st bd idx =
  let bank, a = place st bd idx in
  let ty = vt bd.arr.elt in
  let one k =
    match bd.banks.(k) with
    | `Mem m -> emit st (C.Load (m, addr st (depth bd) a)) ty
    | `Regs -> B.read st.b (elem_key bd k 0) ty in
  match banks_of st bd bank with
  | [ k ] -> one k
  | ks ->
      List.fold_left (fun acc k ->
          let hit = emit st (C.Bin (C.Eq, bank, const st k int_t)) (1, false) in
          emit st (C.Mux (hit, one k, acc)) ty) (one (List.hd ks)) (List.tl ks)

let store st bd idx (v : C.value) =
  let bank, a = place st bd idx in
  let one k pred =
    match bd.banks.(k) with
    | `Mem m -> B.emit_effect st.b (C.Store (m, addr st (depth bd) a, v, pred))
    | `Regs ->
        let key = elem_key bd k 0 in
        let v = match pred with
          | None -> v
          | Some p -> emit st (C.Mux (p, v, B.read st.b key (vt bd.arr.elt))) (vt bd.arr.elt) in
        B.write st.b key v in
  match banks_of st bd bank with
  | [ k ] -> one k None
  | ks -> List.iter (fun k ->
      one k (Some (emit st (C.Bin (C.Eq, bank, const st k int_t)) (1, false)))) ks

(* ---------- expressions ---------- *)

let rec expr st (e : expr) : C.value =
  match e.desc with
  | Const c -> const st c (vt e.ty)
  | Var v -> B.read st.b (B.Kvar v.id) (vt v.vty)
  | Conv x -> conv st (expr st x) e.ty
  | Unop (Ast.Neg, x) -> let x = expr st x in emit st (C.Bin (C.Sub, const st 0 (vt e.ty), x))
      (vt e.ty)
  | Unop (Ast.Bnot, x) -> emit st (C.Not (expr st x)) (vt e.ty)
  | Unop (Ast.Lnot, x) ->
      let x = expr st x in
      to_int st (emit st (C.Bin (C.Eq, x, const st 0 (x.width, x.signed))) (1, false))
  | Unop (Ast.Plus, x) -> expr st x
  | Binop ((Ast.Land | Ast.Lor) as op, a, b) -> logical st op a b
  | Binop ((Ast.Lt | Le | Gt | Ge | Eq | Ne) as op, a, b) ->
      let a = expr st a in
      compare st op a (expr st b)
  | Binop (op, a, b) ->
      let a = expr st a in
      let b = expr st b in
      emit st (C.Bin (binop_of op, a, b)) (vt e.ty)
  | Cond (c, a, b) -> choice st (test st (expr st c)) (fun () -> expr st a) (fun () -> expr st b)
                        (vt e.ty)
  | Load (a, idx) -> let bd = bind_array st a in load st bd (indices st idx)
  | Assign (lv, x) -> let v = expr st x in assign st lv v; v
  | Incdec (pre, inc, lv) ->
      let old = lval_read st lv e.ty in
      let one = const st 1 (vt e.ty) in
      let nv = emit st (C.Bin ((if inc then C.Add else C.Sub), old, one)) (vt e.ty) in
      assign st lv nv;
      if pre then nv else old
  | Call (f, args) -> (
      match call st f args with Some v -> v | None -> const st 0 int_t)
  | Read s -> emit st (C.Recv (Hashtbl.find st.streams s.sid, None)) (vt e.ty)

and indices st idx = List.map (fun i -> index_value st (expr st i)) idx

and lval_read st lv ty =
  match lv with
  | Lvar v -> B.read st.b (B.Kvar v.id) (vt ty)
  | Lelem (a, idx) -> let bd = bind_array st a in load st bd (indices st idx)

and assign st lv v =
  match lv with
  | Lvar x -> B.write st.b (B.Kvar x.id) v
  | Lelem (a, idx) -> let bd = bind_array st a in store st bd (indices st idx) v

(* [c ? a () : b ()] as control flow joined by a phi (if-conversion may turn
   it into a mux later); a constant [c] lowers one side only. *)
and choice st c a b ty =
  match B.const_of st.b c with
  | Some k -> if k <> 0 then a () else b ()
  | None ->
      let tmp = B.fresh_tmp st.b in
      let bt = B.new_block st.b and bf = B.new_block st.b and join = B.new_block st.b in
      B.terminate st.b (C.Branch (c, bt, bf));
      B.seal st.b bt; B.seal st.b bf;
      List.iter (fun (blk, f) ->
          B.switch st.b blk;
          B.write st.b tmp (f ());
          B.terminate st.b (C.Jump join)) [ (bt, a); (bf, b) ];
      B.seal st.b join;
      B.switch st.b join;
      B.read st.b tmp ty

and logical st op a b =
  let ca = test st (expr st a) in
  let rhs () = to_int st (test st (expr st b)) in
  let short () = const st (if op = Ast.Land then 0 else 1) int_t in
  if op = Ast.Land then choice st ca rhs short int_t else choice st ca short rhs int_t

(* ---------- calls (inlined) ---------- *)

and call st f args =
  let fn = find_func st.prog f in
  List.iter2 (fun p a -> match (p, a) with
      | P_scalar v, A_scalar e -> B.write st.b (B.Kvar v.id) (expr st e)
      | P_array pa, A_array aa -> Hashtbl.replace st.arrays pa.aid (bind_array st aa)
      | P_stream ps, A_stream sa -> Hashtbl.replace st.streams ps.sid
          (Hashtbl.find st.streams sa.sid)
      | _ -> assert false) fn.params args;
  stmts st fn.body

(* ---------- statements ---------- *)

and stmts st ss = List.fold_left (fun _ s -> stmt st s) None ss

and stmt st s : C.value option =
  match s with
  | Decl_var (v, e) -> B.write st.b (B.Kvar v.id) (expr st e); None
  | Decl_arr a -> init_array st (bind_array st a); None
  | Expr e -> ignore (expr st e); None
  | Write (s, e) ->
      let v = expr st e in
      B.emit_effect st.b (C.Send (Hashtbl.find st.streams s.sid, v, None)); None
  | If (c, t, e) ->
      let ty = (1, false) in
      ignore (choice st (test st (expr st c))
                (fun () -> ignore (stmts st t); const st 0 ty)
                (fun () -> ignore (stmts st e); const st 0 ty) ty);
      None
  | For f -> for_loop st f; None
  | While (c, body, fp, _) ->
      loop st ~cond:(fun () -> test st (expr st c)) ~body:(fun () -> ignore (stmts st body))
        { C.pipeline = None; trip = None; max_trip = fp.max_trip };
      None
  | Return e -> Option.map (expr st) e

and init_array st bd =
  if bd.arr.storage = Local then
    Array.iteri (fun flat v ->
        let bank, a = locate bd.arr.dims bd.part flat in
        let value = const st v (vt bd.arr.elt) in
        match bd.banks.(bank) with
        | `Mem m -> B.emit_effect st.b (C.Store (m, const st a (addr_width (depth bd), false),
            value, None))
        | `Regs -> B.write st.b (elem_key bd bank 0) value) bd.arr.init

and for_loop st f =
  B.write st.b (B.Kvar f.ivar.id) (expr st f.lo);
  let trip = Option.map List.length (Unroll.trip_values (Hashtbl.create 1) f) in
  loop st ~cond:(fun () -> test st (expr st f.cond))
    ~body:(fun () -> ignore (stmts st f.body); ignore (expr st f.step))
    { C.pipeline = f.fp.pipeline; trip; max_trip = f.fp.max_trip }

(* header: test; body; back to the header. The header is sealed last. *)
and loop st ~cond ~body info =
  let header = B.new_block st.b in
  B.terminate st.b (C.Jump header);
  B.switch st.b header;
  B.set_loop st.b header info;
  let c = cond () in
  let bbody = B.new_block st.b and exit = B.new_block st.b in
  B.terminate st.b (C.Branch (c, bbody, exit));
  B.seal st.b bbody;
  B.switch st.b bbody;
  body ();
  B.terminate st.b (C.Jump header);
  B.seal st.b header;
  B.seal st.b exit;
  B.switch st.b exit

(* ---------- the program ---------- *)

let params st (fn : func) =
  List.filter_map (fun p -> match p with
      | P_scalar v -> Some v
      | P_array a -> ignore (bind_array st a); None
      | P_stream s ->
          let cs = { C.sid = List.length st.cstreams; sname = unique st s.sname;
                     swidth = s.selt.width; ssigned = s.selt.signed; dir = s.dir } in
          st.cstreams <- st.cstreams @ [ cs ];
          Hashtbl.replace st.streams s.sid cs.sid;
          None) fn.params

let program prog =
  let top = find_func prog prog.top in
  let st = { b = B.create (); prog; top; arrays = Hashtbl.create 8; streams = Hashtbl.create 4;
             mems = []; cstreams = []; names = [] } in
  let scalars = params st top in
  List.iteri (fun i (v : var) ->
      B.write st.b (B.Kvar v.id) (emit st (C.Param i) (vt v.vty))) scalars;
  let r = stmts st top.body in
  B.terminate st.b (C.Return r);
  { C.name = top.fname; blocks = B.finish st.b; entry = 0; mems = st.mems; streams = st.cstreams;
    params = List.map (fun (v : var) -> { C.pname = v.name; pwidth = v.vty.width;
                                          psigned = v.vty.signed }) scalars;
    ret = Option.map vt top.ret; pragma = top.pragma; source = top }
