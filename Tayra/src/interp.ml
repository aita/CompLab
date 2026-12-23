open Tast

type input = Scalar of int | Array of int array | Stream of int list

type output = {
  ret : int option;
  arrays : (string * int array) list;
  streams : (string * int list) list;
}

exception Error of Diag.loc * string

(* The machine: scalar variables, arrays and streams by id, and the fuel. *)
type st = {
  prog : program;
  vars : (int, int) Hashtbl.t;
  arrs : (int, int array) Hashtbl.t;
  streams : (int, int Queue.t) Hashtbl.t;
  mutable fuel : int;
}

let fail loc fmt = Printf.ksprintf (fun s -> raise (Error (loc, s))) fmt

let flat_index loc a idx =
  List.fold_left2 (fun acc i d ->
      if i < 0 || i >= d then fail loc "index %d is out of bounds for '%s' (size %d)" i a.aname d;
      (acc * d) + i) 0 idx a.dims

let get st v = try Hashtbl.find st.vars v.id with Not_found -> fail v.vloc "'%s' unset" v.name
let arr st a = try Hashtbl.find st.arrs a.aid with Not_found -> fail a.aloc "'%s' unbound" a.aname
let queue st s = Hashtbl.find st.streams s.sid

let rec eval st e =
  try eval_desc st e with Ops.Undefined msg -> fail e.loc "undefined behaviour: %s" msg

and eval_desc st e =
  match e.desc with
  | Const v -> v
  | Var v -> get st v
  | Conv x -> Ty.convert e.ty (eval st x)
  | Unop (op, x) -> Ops.unary op e.ty (eval st x)
  | Binop (Ast.Land, a, b) -> if eval st a <> 0 && eval st b <> 0 then 1 else 0
  | Binop (Ast.Lor, a, b) -> if eval st a <> 0 || eval st b <> 0 then 1 else 0
  | Binop (op, a, b) ->
      let va = eval st a in
      let vb = eval st b in
      binop op e.ty va vb
  | Cond (c, a, b) -> if eval st c <> 0 then eval st a else eval st b
  | Load (a, idx) -> (arr st a).(flat_index e.loc a (List.map (eval st) idx))
  | Assign (lv, x) -> let v = eval st x in store st e.loc lv v; v
  | Incdec (pre, inc, lv) ->
      let old = load st e.loc lv in
      let nv = Ty.convert e.ty (if inc then old + 1 else old - 1) in
      store st e.loc lv nv;
      if pre then nv else old
  | Call (f, args) -> Option.value (call st f args) ~default:0
  | Read s ->
      let q = queue st s in
      if Queue.is_empty q then fail e.loc "read from the empty stream '%s'" s.sname;
      Queue.pop q

and binop op ty va vb =
  match op with
  | Ast.Shl | Ast.Shr -> Ops.shift op ty va vb
  | Ast.Lt | Ast.Le | Ast.Gt | Ast.Ge | Ast.Eq | Ast.Ne -> Ops.compare op va vb
  | _ -> Ops.arith op ty va vb

and load st loc = function
  | Lvar v -> get st v
  | Lelem (a, idx) -> (arr st a).(flat_index loc a (List.map (eval st) idx))

and store st loc lv v =
  match lv with
  | Lvar x -> Hashtbl.replace st.vars x.id v
  | Lelem (a, idx) -> (arr st a).(flat_index loc a (List.map (eval st) idx)) <- v

and call st f args =
  let fn = find_func st.prog f in
  let vals = List.map (function A_scalar e -> `S (eval st e) | A_array a -> `A (arr st a)
                                | A_stream s -> `Q (queue st s)) args in
  List.iter2 (fun p v -> match (p, v) with
      | P_scalar x, `S n -> Hashtbl.replace st.vars x.id n
      | P_array a, `A m -> Hashtbl.replace st.arrs a.aid m
      | P_stream s, `Q q -> Hashtbl.replace st.streams s.sid q
      | _ -> assert false) fn.params vals;
  exec_block st fn.body

(* Runs statements; the value of a final [return], if any. *)
and exec_block st ss =
  List.fold_left (fun _ s -> exec st s) None ss

and exec st s =
  match s with
  | Decl_var (v, e) -> Hashtbl.replace st.vars v.id (eval st e); None
  | Decl_arr a -> Hashtbl.replace st.arrs a.aid (Array.copy a.init); None
  | Expr e -> ignore (eval st e); None
  | Write (s, e) -> Queue.push (eval st e) (queue st s); None
  | If (c, t, e) -> ignore (exec_block st (if eval st c <> 0 then t else e)); None
  | For f ->
      Hashtbl.replace st.vars f.ivar.id (eval st f.lo);
      while eval st f.cond <> 0 do
        tick st f.floc;
        ignore (exec_block st f.body);
        ignore (eval st f.step)
      done;
      None
  | While (c, body, _, l) ->
      while eval st c <> 0 do tick st l; ignore (exec_block st body) done;
      None
  | Return e -> Option.map (eval st) e

and tick st l =
  st.fuel <- st.fuel - 1;
  if st.fuel < 0 then fail l "out of fuel: the loop runs too long (or forever)"

let bind_inputs st fn inputs =
  if List.length inputs <> List.length fn.params then
    fail fn.floc "'%s' takes %d inputs, given %d" fn.fname (List.length fn.params)
      (List.length inputs);
  List.iter2 (fun p i -> match (p, i) with
      | P_scalar v, Scalar n -> Hashtbl.replace st.vars v.id (Ty.convert v.vty n)
      | P_array a, Array m when Array.length m = size a ->
          Hashtbl.replace st.arrs a.aid (Array.map (Ty.convert a.elt) m)
      | P_stream s, Stream l -> Hashtbl.replace st.streams s.sid (Queue.of_seq (List.to_seq l))
      | _ -> fail fn.floc "an input does not match the parameters of '%s'" fn.fname)
    fn.params inputs

let collect st fn ret =
  let arrays = List.filter_map (function
      | P_array a when a.storage = Arg false -> Some (a.aname, Array.copy (arr st a))
      | _ -> None) fn.params in
  let streams = List.filter_map (function
      | P_stream s when s.dir = Out -> Some (s.sname, List.of_seq (Queue.to_seq (queue st s)))
      | _ -> None) fn.params in
  { ret; arrays; streams }

let run ?(fuel = 10_000_000) prog inputs =
  let st = { prog; vars = Hashtbl.create 64; arrs = Hashtbl.create 16;
             streams = Hashtbl.create 4; fuel } in
  List.iter (fun a -> Hashtbl.replace st.arrs a.aid (Array.copy a.init)) prog.roms;
  let fn = find_func prog prog.top in
  bind_inputs st fn inputs;
  collect st fn (exec_block st fn.body)

let show_output o =
  let b = Buffer.create 64 in
  Option.iter (fun v -> Printf.bprintf b "return %d\n" v) o.ret;
  let line name vs =
    Printf.bprintf b "%s:%s\n" name (String.concat "" (List.map (Printf.sprintf " %d") vs)) in
  List.iter (fun (n, a) -> line n (Array.to_list a)) o.arrays;
  List.iter (fun (n, l) -> line n l) o.streams;
  Buffer.contents b
