(* Lowering: the checked AST to Quad IR, one Function per routine.

   Python counterpart: Sable/sable/lower.py.  Book: Sable/doc/03-quad.md
   (reals: doc/23-real.md).  Entry points: [lower] and [lower_ex] (which also
   gives a unit's exports).

   Appel, Modern Compiler Implementation, ch. 7 (translation to intermediate
   code) without the trees: a condition is never turned into a value unless a
   value is wanted; [cond e t f] emits branches to the two blocks it is given,
   and and/or/not only rearrange those targets.

   Where a variable lives was decided by the escape analysis (Semant):
     - in a temp (Reg)          scalars used only by their own routine;
     - in a frame slot (Frame)  everything else declared in a routine;
     - in static data (Global)  everything else declared in the main program,
                                every variable at the top of a unit, typed constants;
     - behind a pointer (Ref)   var parameters, const aggregates and the
                                hidden result of a string function.

   The file goes: module state and storage, one routine's state ([func]),
   variables and places, conditions, values, calls and builtins, statements,
   whole routines ([run]), the module ([lower_ex]). *)

open Ast
open Types
open Semant
module Q = Sable_ir.Quad
module Ordered_table = Sable_ir.Ordered_table
module Rt = Sable_ir.Runtime

type loc =
  | Reg of Q.temp
  | Frame of { slot : int; level : int }   (* a slot of the frame of the routine at [level] *)
  | Global of string
  | Ref of loc

(* The Quad relation of a comparison operator. *)
let rel = function
  | Eq -> Q.EQ
  | Ne -> Q.NE
  | Lt -> Q.LT
  | Le -> Q.LE
  | Gt -> Q.GT
  | Ge -> Q.GE
  | op -> invalid_arg ("rel " ^ binop_text op)

(* The Quad operation of an arithmetic or logical operator. *)
let arith = function
  | Add -> Q.ADD
  | Sub -> Q.SUB
  | Mul -> Q.MUL
  | And -> Q.AND
  | Or -> Q.OR
  | Xor -> Q.XOR
  | Shl -> Q.SHL
  | Shr -> Q.SHR
  | op -> failwith ("arith " ^ binop_text op)

(* The exit codes of Turbo Pascal's run-time errors, which a failed Check reports. *)
let division_by_zero = 200
let range_check_error = 201
let nil_pointer_error = 204
let invalid_float_operation = 207

(* 2^63: the reals that Trunc takes lie in [-2^63, 2^63). *)
let two_to_63 = 9223372036854775808.0

let imm n = Q.Imm n
let imm_i n = Q.Imm (Int64.of_int n)
let width t = if size_of t = 1 then 1 else 8

(* The state shared by the whole module being lowered. *)

(* The read-only strings of the module, each stored once ([string_label]). *)
type string_pool = {
  by_text : (string * int, string) Hashtbl.t;      (* (text, size in bytes) -> label *)
  mutable count : int;                              (* numbers the next label *)
}

(* The frame slots of every routine of the module. [allocate_storage] fills
   it before any routine is lowered, because a nested routine addresses the
   slots of its parents; each routine then copies its own into its function. *)
type slot_table = {
  table : (int, Q.slot) Hashtbl.t;                  (* by slot number *)
  mutable owners : (int * routine_sym) list;        (* reversed: slot, the routine that owns it *)
  of_var : (int, int) Hashtbl.t;                    (* variable id -> its slot *)
  of_link : (int, int) Hashtbl.t;                   (* routine id -> the slot of its static link *)
  mutable next : int;                               (* the number of the next slot *)
}

(* Made by [new_module_state] for one [lower_ex]; [data] and [fsig] grow while
   routines are lowered. *)
type module_state = {
  info : info;
  prefix : string;                                  (* "U$" in unit U *)
  mutable data : Q.data list;                       (* reversed *)
  strings : string_pool;
  slots : slot_table;
  mutable fsig : (string * Q.fsig) list;            (* in order of first note *)
}

let new_module_state (info : info) =
  { info; prefix = (if info.unit <> "" then info.unit ^ "$" else ""); data = [];
    strings = { by_text = Hashtbl.create 16; count = 0 };
    slots =
      { table = Hashtbl.create 32; owners = []; of_var = Hashtbl.create 32;
        of_link = Hashtbl.create 8; next = 1 };
    fsig = [] }

(* Note a routine with a real argument or result (Module.fsig). *)
let sign mstate label args result =
  if List.mem true args || result then
    if List.mem_assoc label mstate.fsig then
      let update (k, v) = if k = label then (k, (args, result)) else (k, v) in
      mstate.fsig <- List.map update mstate.fsig
    else mstate.fsig <- mstate.fsig @ [ (label, (args, result)) ]

(* Which of r's arguments are reals (the hidden result buffer of a string
   function first), and whether its result is one. *)
let signature (r : routine_sym) =
  ((if returns_string r then [ false ] else [])
   @ List.map (fun (p : var_sym) -> p.ty == TReal && not (is_ref p)) r.params,
   match r.result_ty with Some TReal -> true | _ -> false)

(* The routines of SysReal (runtime/sysreal.pas) that compiled code calls. *)
module Sysreal = struct
  type t = Sin | Cos | Arctan | Exp | Ln | Int | Frac | Round | Write_real | Str_real

  (* The name SysReal declares it by. *)
  let name = function
    | Sin -> "Sin"
    | Cos -> "Cos"
    | Arctan -> "ArcTan"
    | Exp -> "Exp"
    | Ln -> "Ln"
    | Int -> "Int"
    | Frac -> "Frac"
    | Round -> "Round"
    | Write_real -> "WriteReal"
    | Str_real -> "StrReal"

  (* Which arguments are reals, and whether the result is one. *)
  let signature = function
    | Sin | Cos | Arctan | Exp | Ln | Int | Frac -> ([ true ], true)
    | Round -> ([ true ], false)
    | Write_real -> ([ true; false; false ], false)
    | Str_real -> ([ true; false; false; false; false ], false)

  (* WriteReal and StrReal are procedures; the others return a value. *)
  let has_result = function
    | Write_real | Str_real -> false
    | Sin | Cos | Arctan | Exp | Ln | Int | Frac | Round -> true

  (* The routine that computes a builtin real function. *)
  let of_builtin : Builtin.t -> t = function
    | Sin -> Sin
    | Cos -> Cos
    | Arctan -> Arctan
    | Exp -> Exp
    | Ln -> Ln
    | Round -> Round
    | Int -> Int
    | Frac -> Frac
    | b -> invalid_arg ("Sysreal.of_builtin " ^ Builtin.to_string b)
end

(* A string or Char constant as a string (a Char is a code). *)
let const_string = function
  | CStr s -> s
  | CInt n -> String.make 1 (Char.chr (Int64.to_int n land 255))
  | CReal _ -> assert false

let new_slot mstate (owner : routine_sym) size align name =
  let t = mstate.slots in
  let s = t.next in
  t.next <- s + 1;
  Hashtbl.replace t.table s { Q.size; align; name };
  t.owners <- (s, owner) :: t.owners;
  s

let add_data mstate d = mstate.data <- d :: mstate.data

(* The label of a string literal, added to the read-only data once; padded
   with zeros to [size] bytes if that is more than it needs. *)
let string_label ?(size = 0) mstate (s : string) =
  let n = String.length s in
  let size = max size (n + 1) in
  let pool = mstate.strings in
  match Hashtbl.find_opt pool.by_text (s, size) with
  | Some l -> l
  | None ->
      let label = Printf.sprintf "%sS.%d" mstate.prefix pool.count in
      pool.count <- pool.count + 1;
      Hashtbl.replace pool.by_text (s, size) label;
      add_data mstate
        { Q.label; dsize = size; dalign = 1;
          init = Some (String.make 1 (Char.chr (n land 255)) ^ s); readonly = true };
      label

(* G.x and C.k in the main program; U$x and U$.C.k in unit U. *)
let global_label (v : var_sym) =
  let unit = match v.owner with Some o -> o.unit | None -> "" in
  let pre = if unit <> "" then unit ^ "$" else "" in
  if v.kind <> Typedconst then (if unit <> "" then pre ^ v.name else "G." ^ v.name)
  else
    (* a typed constant belongs to its routine: two routines may each have
       their own k; in a unit under the compiler's own U$. names *)
    let cpre = if unit <> "" then pre ^ ".C." else "C." in
    match v.owner with
    | None -> cpre ^ v.name
    | Some o when o.level = 0 -> cpre ^ v.name
    | Some o ->
        let skip = if unit <> "" then String.length pre else 2 in
        let rest = String.sub o.label skip (String.length o.label - skip) in
        Printf.sprintf "%s%s.%s" cpre rest v.name

(* The 8 bytes of n, little-endian. *)
let le64 (n : int64) =
  let byte k = Int64.logand (Int64.shift_right_logical n (8 * k)) 255L in
  String.init 8 (fun k -> Char.chr (Int64.to_int (byte k)))

(* The bytes of a typed constant's initial value. *)
let rec encode_init (info : info) (init : expr) (t : ty) : string =
  match init.e, t with
  | InitList items, TArray { elem; _ } ->
      String.concat "" (List.map (fun x -> encode_init info x elem) items)
  | _, TSet _ ->
      (* The bits of the elements a set of this size holds (as on assignment). *)
      let n = size_of t in
      let b = Bytes.make n '\000' in
      IntSet.iter
        (fun x ->
          if x >= 0 && x < 8 * n then
            Bytes.set b (x / 8) (Char.chr (Char.code (Bytes.get b (x / 8)) lor (1 lsl (x mod 8)))))
        (Option.get (set_value info init));
      Bytes.to_string b
  | _, TPointer _ -> String.make 8 '\000'             (* nil *)
  | _ -> (
      let v = Node.const info init in
      match t with
      | TReal ->
          let x = match v with CReal x -> x | CInt n -> Int64.to_float n | CStr _ -> assert false in
          le64 (Int64.bits_of_float x)
      | TString { maxlen } ->
          let s = const_string v in
          let raw = if String.length s > maxlen then String.sub s 0 maxlen else s in
          let b = String.make 1 (Char.chr (String.length raw)) ^ raw in
          b ^ String.make (maxlen + 1 - String.length b) '\000'
      | _ ->
          let n = ordinal_value v in
          if size_of t = 1 then
            String.make 1 (Char.chr (Int64.to_int (Int64.logand n 255L))) else le64 n)

(* The state of the function being lowered. *)

(* The blocks that Break and Continue jump to in the innermost loop. *)
type loop = { break_to : int; continue_to : int }

(* One routine being lowered: made by [new_func], mutated by every function
   that emits code, dropped when [run] returns the finished [ir]. *)
type func = {
  mstate : module_state;
  routine : routine_sym;
  ir : Q.function_;                               (* the function being built *)
  mutable current : Q.block;                      (* where code is emitted *)
  bodies : (int, Q.quad list) Hashtbl.t;          (* reversed bodies, by block *)
  locations : (int, loc) Hashtbl.t;               (* variable id -> where it lives *)
  mutable loops : loop list;                      (* innermost first *)
  exit : Q.block;                                 (* where a result is returned from *)
  with_bases : (int * int, Q.temp) Hashtbl.t;     (* (with, record) -> its address *)
  mutable result_ptr : Q.temp option;             (* a string function's hidden result buffer *)
}

let info func = func.mstate.info

let emit func q = Sable_ir.Tbl.push func.bodies func.current.id q

let tmp func = Q.new_temp func.ir
let new_block func = Q.new_block func.ir

(* Terminate the current block; code after it goes into a fresh, unreachable one. *)
let end_ func t =
  func.current.term <- t;
  func.current <- new_block func

let start func b = func.current <- b

let jump_to func (b : Q.block) =
  func.current.term <- Q.Jump { target = b.id };
  func.current <- b

let end_to func (b : Q.block) =
  func.current.term <- Q.Jump { target = b.id };
  func.current <- new_block func

let bin func op a b =
  let d = tmp func in
  emit func (Q.Bin { dst = d; op; a; b });
  d

let as_temp func (o : Q.operand) =
  match o with
  | Q.Temp t -> t
  | Q.Imm _ ->
      let d = tmp func in
      emit func (Q.Copy { dst = d; src = o });
      d

let call func ?(result = true) ?link fn args =
  let d = if result then Some (tmp func) else None in
  emit func (Q.Call { dst = d; fn; args; link });
  func.ir.has_calls <- true;
  d

(* Calls of the runtime's routines: a function and a procedure. *)
let rt func (fn : Rt.t) args =
  match call func (Rt.label fn) args with
  | Some d -> d
  | None -> assert false

let rt_proc func (fn : Rt.t) args = ignore (call func ~result:false (Rt.label fn) args)

(* A record or array of at most this many 8-byte words is copied and zeroed inline. *)
let inline_words_max = 8

(* The number of 8-byte words of a record or array value that is copied and
   zeroed by loads and stores of whole words rather than by __rt_memcpy and
   __rt_memzero: one 8-byte aligned, of a size a multiple of 8 and at most
   inline_words_max words. Any two values of one type are the same place or
   do not overlap, so copying word by word is the byte copy. Sets and strings
   keep their calls, which -O rewrites as whole statements (inplace.ml). *)
let inline_words t =
  match t with
  | (TRecord _ | TArray _) when align_of t >= 8 ->
      let n = size_of t in
      if n mod 8 = 0 && 0 < n && n <= 8 * inline_words_max then Some (n / 8) else None
  | _ -> None

(* Copy a value of type t, not a scalar, from address src to dst: word by
   word if it is small (inline_words), otherwise with __rt_memcpy. *)
let copy_block func dst src t =
  match inline_words t with
  | None -> rt_proc func Rt.Memcpy [ Q.Temp dst; Q.Temp src; imm_i (size_of t) ]
  | Some n ->
      for k = 0 to n - 1 do
        let w = tmp func in
        let off = Int64.of_int (8 * k) in
        emit func (Q.Load { dst = w; base = src; off; width = 8 });
        emit func (Q.Store { base = dst; off; src = Q.Temp w; width = 8 })
      done

(* A call of SysReal's fn: the result, if it has one. *)
let lib func (fn : Sysreal.t) args =
  let label = real_unit ^ "$" ^ Sysreal.name fn in
  let a, r = Sysreal.signature fn in
  sign func.mstate label a r;
  call func ~result:(Sysreal.has_result fn) label args

let fbin func op a = Q.Temp (bin func op a (Q.Imm 0L))
let real_imm x = Q.Imm (Q.real_bits x)

let slot_addr ?base func slot =
  let d = tmp func in
  emit func (Q.FrameAddr { dst = d; slot = Some slot; base });
  d

(* A new frame slot for a temporary aggregate, and its address. *)
let temp_slot func size align name =
  let s = new_slot func.mstate func.routine size align name in
  Ordered_table.replace func.ir.slots s (Hashtbl.find func.mstate.slots.table s);
  slot_addr func s

let ty func (e : expr) = Node.type_ (info func) e
let ty_opt func (e : expr) = Node.type_opt (info func) e
let const_opt func (e : expr) = Node.const_opt (info func) e
let unaliased func (e : expr) =
  match Node.alias_opt (info func) e with
  | Some n -> n
  | None -> e

let tw t = Q.Temp t

(* Where each variable lives: a temp, a frame slot, or a global. *)

let var_loc func (v : var_sym) : loc =
  match Hashtbl.find_opt func.locations v.id with
  | Some l -> l
  | None ->
      if v.kind = Typedconst || (match v.owner with Some o -> o.level = 0 | None -> false) then
        Global (global_label v)
      else (
        match Hashtbl.find_opt func.mstate.slots.of_var v.id, v.owner with
        | Some s, Some o ->
            if is_ref v || (v.kind = Result && returns_string o) then
              Ref (Frame { slot = s; level = o.level })
            else Frame { slot = s; level = o.level }
        | _ -> failwith ("no location for " ^ v.name))

(* The frame pointer of the enclosing routine at [level] (None: our own). *)
let frame_of func level : Q.temp option =
  if level = func.routine.level then None
  else begin
    let parent (r : routine_sym) = match r.parent with Some p -> p | None -> assert false in
    (* follow the static links up from r's frame, held in fp *)
    let rec up fp (r : routine_sym) =
      if r.level > level then begin
        let d = tmp func in
        let a = slot_addr ~base:fp func (Hashtbl.find func.mstate.slots.of_link r.id) in
        emit func (Q.Load { dst = d; base = a; off = 0L; width = 8 });
        up d (parent r)
      end
      else Some fp
    in
    up (match func.ir.link with Some l -> l | None -> assert false) (parent func.routine)
  end

(* The address of a variable in a frame slot or in static data. *)
let loc_addr func (l : loc) : Q.temp =
  match l with
  | Global label ->
      let d = tmp func in
      emit func (Q.Addr { dst = d; sym = label });
      d
  | Frame { slot; level } -> (
      match frame_of func level with
      | Some b -> slot_addr ~base:b func slot
      | None -> slot_addr func slot)
  | _ -> assert false

(* The pointer held by a [Ref] location. *)
let ref_ptr func (l : loc) : Q.temp =
  match l with
  | Ref (Reg t) -> t
  | Ref p ->
      let d = tmp func in
      let a = loc_addr func p in
      emit func (Q.Load { dst = d; base = a; off = 0L; width = 8 });
      d
  | _ -> assert false

let var_place func (v : var_sym) : Q.temp * int64 =
  match var_loc func v with
  | Ref _ as l -> (ref_ptr func l, 0L)
  | Reg _ -> failwith (v.name ^ " lives in a register and has no address")
  | l -> (loc_addr func l, 0L)

(* A variable's value (for an aggregate, its address). *)
let read_var func (v : var_sym) : Q.operand =
  match var_loc func v with
  | Reg t -> Q.Temp t
  | _ ->
      let b, o = var_place func v in
      if not (is_scalar v.ty) then Q.Temp b
      else begin
        let d = tmp func in
        emit func (Q.Load { dst = d; base = b; off = o; width = width v.ty });
        Q.Temp d
      end

(* Places: the address (base temp and offset) of a variable, field or element. *)

(* k * es, the offset of element k of size es: a shift for a power of two. *)
let scale func (k : Q.operand) es : Q.operand =
  if es = 1 then k
  else if es land (es - 1) = 0 then begin
    let rec bit_length n = if n = 0 then 0 else 1 + bit_length (n lsr 1) in
    Q.Temp (bin func Q.SHL k (imm_i (bit_length es - 1)))
  end
  else Q.Temp (bin func Q.MUL k (imm_i es))

(* The address of a designator, as a base temp and a constant offset. *)
let is_reg func (e : expr) : Q.temp option =
  let e = unaliased func e in
  match e.e with
  | Name _ -> (
      match Node.symbol_opt (info func) e with
      | Some (SVar v) -> (match var_loc func v with Reg t -> Some t | _ -> None)
      | _ -> None)
  | _ -> None

(* {$R+}: check that a value fits a subrange or enumeration type. *)
let range_check func (v : Q.operand) (t : ty) =
  match t with
  | TSub _ | TEnum _ ->
      let lo, hi = bounds t in
      let k = if lo <> 0L then Q.Temp (bin func Q.SUB v (imm lo)) else v in
      let b = imm (Int64.sub hi lo) in
      emit func (Q.Check { code = range_check_error; rel = Q.LEU; a = k; b })
  | _ -> ()

(* Conditions: a Boolean expression lowered to branches. *)

(* Trunc: run-time error 207 unless -2^63 <= x < 2^63 (a NaN fails both). *)
let trunc func x : Q.operand =
  let lo = bin func Q.FLE (real_imm (-.two_to_63)) x in
  emit func (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw lo; b = imm 0L });
  let hi = bin func Q.FLT x (real_imm two_to_63) in
  emit func (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw hi; b = imm 0L });
  fbin func Q.F2I x

(* Sqrt(-0.0) is -0.0; a negative or a NaN: run-time error 207. *)
let sqrt func x : Q.operand =
  let ok = bin func Q.FLE (imm 0L) x in
  emit func (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw ok; b = imm 0L });
  fbin func Q.FSQRT x

(* A real function of SysReal (Sin, Exp, Round, ...) applied to x. *)
let lib_function func (fn : Sysreal.t) x : Q.operand =
  match lib func fn [ x ] with
  | Some d -> tw d
  | None -> assert false

(* The bits of a..b clamped to 0..63:
     a2 := a; if a2 < 0 then a2 := 0;  b2 := b; if b2 > 63 then b2 := 63;
     m := 0; if a2 <= b2 then m := (-1 shl a2) and (-1 shr (63 - b2)) *)
let small_range func a b : Q.temp =
  let clamp x rel edge =
    let d = tmp func in
    emit func (Q.Copy { dst = d; src = x });
    let fix = new_block func in
    let join = new_block func in
    func.current.term <- Q.Branch { rel; a = tw d; b = imm edge; then_ = fix.id; else_ = join.id };
    start func fix;
    emit func (Q.Copy { dst = d; src = imm edge });
    jump_to func join;
    d
  in
  let a2 = clamp a Q.LT 0L in
  let b2 = clamp b Q.GT 63L in
  let m = tmp func in
  emit func (Q.Copy { dst = m; src = imm 0L });
  let some = new_block func in
  let join = new_block func in
  func.current.term <-
    Q.Branch { rel = Q.LE; a = tw a2; b = tw b2; then_ = some.id; else_ = join.id };
  start func some;
  let x = bin func Q.SHL (imm (-1L)) (tw a2) in
  let y = bin func Q.SHR (imm (-1L)) (tw (bin func Q.SUB (imm 63L) (tw b2))) in
  emit func (Q.Bin { dst = m; op = Q.AND; a = tw x; b = tw y });
  jump_to func join;
  m

(* {$R+} was in force at the call's "(". *)
let call_rcheck (e : expr) = match e.e with Call (_, _, rc) -> rc | _ -> false

(* Is e a var string parameter? It may hold more characters than its type's
   maximum length (Semant.same_for_var lets a longer string pass). *)
let var_string_param func (e : expr) =
  let e = unaliased func e in
  match e.e with
  | Name _ -> (
      match Node.symbol_opt (info func) e with
      | Some (SVar v) -> v.kind = Param && v.mode = Var
      | _ -> false)
  | _ -> false

(* A nested routine gets the frame of its parent as the static link. *)
let static_link func (r : routine_sym) : Q.operand =
  let parent = match r.parent with Some p -> p | None -> assert false in
  match frame_of func parent.level with
  | Some fp -> tw fp
  | None ->
      let fp = tmp func in
      emit func (Q.FrameAddr { dst = fp; slot = None; base = None });
      tw fp

(* x in a constant set constructor: one comparison per element or range, each
   falling through to the next. *)
let in_constant_set func x elems t f =
  List.iter
    (fun (lo, hi) ->
      let nxt = new_block func in
      let a = ordinal_value (Node.const (info func) lo) in
      (match hi with
       | None ->
           func.current.term <-
             Q.Branch { rel = Q.EQ; a = tw x; b = imm a; then_ = t; else_ = nxt.id }
       | Some hi ->
           let b = ordinal_value (Node.const (info func) hi) in
           let k = if a <> 0L then Q.Temp (bin func Q.SUB (tw x) (imm a)) else tw x in
           func.current.term <-
             (if Int64.compare b a >= 0 then
                let b = imm (Int64.sub b a) in
                Q.Branch { rel = Q.LEU; a = k; b; then_ = t; else_ = nxt.id }
              else Q.Jump { target = nxt.id }));
      start func nxt)
    elems;
  end_ func (Q.Jump { target = f })

let rec place func (e : expr) : Q.temp * int64 =
  let e = unaliased func e in
  match e.e with
  | Name _ -> (
      match Node.symbol (info func) e with
      | SWithField { stmt; record; offset; _ } ->
          (Hashtbl.find func.with_bases (stmt, record), Int64.of_int offset)
      | SVar v -> var_place func v
      | _ ->
          (* a string constant or a parameterless function: a value *)
          (as_temp func (value func e), 0L))
  | Field (b, n, _) -> (
      match ty func b with
      | TRecord { fields; _ } ->
          let base, off = place func b in
          (base, Int64.add off (Int64.of_int (fst (List.assoc n fields))))
      | _ -> assert false)
  | Index (b, ix, rc) -> (
      let bt = ty func b in
      let base, off = place func b in
      let lo, hi, es =
        match bt with
        | TString { maxlen } -> (0L, Int64.of_int maxlen, 1)
        | TArray { index; elem; _ } -> let lo, hi = bounds index in (lo, hi, size_of elem)
        | _ -> assert false
      in
      match const_opt func ix with
      | Some v ->
          (base, Int64.add off (Int64.mul (Int64.sub (ordinal_value v) lo) (Int64.of_int es)))
      | None ->
          let i = value func ix in
          let k, lo_off =
            if rc then begin
              let k = if lo <> 0L then Q.Temp (bin func Q.SUB i (imm lo)) else i in
              let b = imm (Int64.sub hi lo) in
              emit func (Q.Check { code = range_check_error; rel = Q.LEU; a = k; b });
              (k, 0L)
            end
            else (i, Int64.mul lo (Int64.of_int es))
          in
          let scaled = scale func k es in
          (bin func Q.ADD (tw base) scaled, Int64.sub off lo_off))
  | Deref (b, rc) ->
      let p = as_temp func (value func b) in
      if rc then emit func (Q.Check { code = nil_pointer_error; rel = Q.NE; a = tw p; b = imm 0L });
      (p, 0L)
  | _ ->
      (* an aggregate value that is not a variable (a string function's result, a literal) *)
      (as_temp func (value func e), 0L)

and address func (e : expr) : Q.temp =
  let b, o = place func e in
  if o = 0L then b else bin func Q.ADD (tw b) (imm o)

(* Assign a scalar value to a designator. *)
and store func (target : expr) (v : Q.operand) (t : ty) =
  match is_reg func target with
  | Some r ->
      (* a one-byte variable kept in a register wraps like the byte in memory would *)
      (match v with
       | Q.Imm n when width t = 1 -> emit func (Q.Copy { dst = r; src = imm (Int64.logand n 255L) })
       | _ when width t = 1 -> emit func (Q.Bin { dst = r; op = Q.AND; a = v; b = imm 255L })
       | _ -> emit func (Q.Copy { dst = r; src = v }))
  | None ->
      let b, o = place func target in
      emit func (Q.Store { base = b; off = o; src = v; width = width t })

and cond func (e : expr) (t : int) (f : int) =
  match const_opt func e with
  | Some v -> end_ func (Q.Jump { target = (if ordinal_value v <> 0L then t else f) })
  | None -> (
      let is_bool x = match base_of (ty func x) with TBool -> true | _ -> false in
      match e.e with
      | Unary (Not, x) when is_bool x -> cond func x f t
      | Binary (And, l, r) when is_bool l ->
          let mid = new_block func in
          cond func l mid.id f;
          start func mid;
          cond func r t f
      | Binary (Or, l, r) when is_bool l ->
          let mid = new_block func in
          cond func l t mid.id;
          start func mid;
          cond func r t f
      | Binary (op, l, r) when is_rel op -> (
          let lt = ty func l and rt_ = ty func r in
          match lt, rt_ with
          | _ when lt == TReal || rt_ == TReal ->
              let c = real_compare func op l r in
              end_ func (Q.Branch { rel = Q.NE; a = c; b = imm 0L; then_ = t; else_ = f })
          | _ when is_scalar lt && is_scalar rt_ && (match lt with TSet _ -> false | _ -> true) ->
              let a = value func l in
              let b = value func r in
              end_ func (Q.Branch { rel = rel op; a; b; then_ = t; else_ = f })
          | TSet _, TSet _ -> set_compare func op l r t f
          | _ ->
              (* strings (a Char on either side becomes a one-character string) *)
              let a = string_addr func l in
              let b = string_addr func r in
              let c = rt func Rt.Str_cmp [ tw a; tw b ] in
              end_ func (Q.Branch { rel = rel op; a = tw c; b = imm 0L; then_ = t; else_ = f }))
      | Binary (In, l, r) -> in_ func l r t f
      | _ ->
          let x = value func e in
          end_ func (Q.Branch { rel = Q.NE; a = x; b = imm 0L; then_ = t; else_ = f }))

(* A set in st's representation: the bits in a register, or the address of 32 bytes. *)
and set_value func e st =
  let v = value func e in
  let et = ty func e in
  match et with
  | TSet _ when is_small_set et <> is_small_set st ->
      if is_small_set st then begin
        (* 32 bytes to a register: elements 0..63 are the first 8 bytes *)
        let d = tmp func in
        emit func (Q.Load { dst = d; base = as_temp func v; off = 0L; width = 8 });
        tw d
      end
      else begin
        (* a register to 32 bytes: the bits are bytes 0..7, little-endian; the rest are empty *)
        let m = temp_slot func 32 8 "set" in
        rt_proc func Rt.Memzero [ tw m; imm 32L ];
        emit func (Q.Store { base = m; off = 0L; src = v; width = 8 });
        tw m
      end
  | _ -> v

(* Compare two sets (=, <>, <=, >=) and branch. *)
and set_compare func op l r t f =
  let op, l, r = if op = Ge then (Le, r, l) else (op, l, r) in
  let lt = ty func l and rt' = ty func r in
  (* a set in memory on either side: compare in memory *)
  let st = if is_small_set lt && not (is_small_set rt') then rt' else lt in
  let a = set_value func l st in
  let b = set_value func r st in
  if is_small_set st then begin
    let a, b =
      if op = Le then
        (* a <= b  <=>  a and not b = 0 *)
        (Q.Temp (bin func Q.AND a (tw (bin func Q.XOR b (imm (-1L))))), imm 0L)
      else (a, b)
    in
    end_ func (Q.Branch { rel = (if op = Ne then Q.NE else Q.EQ); a; b; then_ = t; else_ = f })
  end
  else begin
    let k = rt func (if op = Le then Rt.Set_le else Rt.Set_eq) [ a; b ] in
    let rel = if op = Ne then Q.EQ else Q.NE in
    end_ func (Q.Branch { rel; a = tw k; b = imm 0L; then_ = t; else_ = f })
  end

(* x in s, as a branch to [t] or [f]. *)
and in_ func l r t f =
  let st = ty func r in
  let r = unaliased func r in
  let r =
    match r.e with
    | Name _ -> (
        match Node.symbol_opt (info func) r with
        | Some (SConst { value = CSet cons; _ }) -> cons
        | _ -> r)
    | _ -> r
  in
  let has x = Node.has_const (info func) x in
  match r.e with
  | SetCons elems
    when List.for_all (fun (x, y) -> has x && Option.fold ~none:true ~some:has y) elems ->
      (* a constant constructor: a chain of comparisons, as Turbo Pascal does it *)
      let x = as_temp func (value func l) in
      in_constant_set func x elems t f
  | _ ->
      if is_small_set st then begin
        let s = value func r in
        let x = as_temp func (value func l) in
        let inrange = new_block func in
        end_ func (Q.Branch { rel = Q.LTU; a = tw x; b = imm 64L; then_ = inrange.id; else_ = f });
        start func inrange;
        let bit = bin func Q.AND (tw (bin func Q.SHR s (tw x))) (imm 1L) in
        end_ func (Q.Branch { rel = Q.NE; a = tw bit; b = imm 0L; then_ = t; else_ = f })
      end
      else begin
        let s = value func r in
        let x = value func l in
        let k = rt func Rt.Set_in [ x; s ] in
        end_ func (Q.Branch { rel = Q.NE; a = tw k; b = imm 0L; then_ = t; else_ = f })
      end

(* Expressions: lowered to a value (a scalar) or an address (an aggregate). *)

(* A scalar's value, or an aggregate's address. *)
and value ?(want_result = true) func (e : expr) : Q.operand =
  match const_opt func e, ty_opt func e with
  | Some (CReal x), Some _ -> real_imm x
  | Some v, Some t ->
      let is_str = match t with TString _ -> true | _ -> false in
      let multi_char = match v with CStr s -> String.length s <> 1 | CInt _ | CReal _ -> false in
      if is_str || multi_char then begin
        let a = tmp func in
        let s = const_string v in
        emit func (Q.Addr { dst = a; sym = string_label func.mstate s });
        Q.Temp a
      end
      else imm (ordinal_value v)
  | _ -> (
      let e = unaliased func e in
      match e.e with
      | Name n -> (
          let sym = Node.symbol (info func) e in
          if Node.has_call (info func) e then call_expr func e [] want_result
          else
            match sym with
            | SVar v -> read_var func v
            | SWithField _ -> load_place func e
            | SConst { value = CSet cons; _ } -> set_cons func cons
            | _ -> failwith ("unexpected name " ^ n.id))
      | Field _ | Index _ | Deref _ -> load_place func e
      | Call (_, args, _) -> call_expr func e args want_result
      | NilLit -> imm 0L
      | Unary (op, x) ->
          let xv = value func x in
          (* FNEG gives -0.0 for 0.0, which 0 - x would not *)
          if op = Neg && ty func x == TReal then fbin func Q.FNEG xv
          else if op = Neg then Q.Temp (bin func Q.SUB (imm 0L) xv)
          else if op = Pos then xv
          else if (match base_of (ty func x) with TBool -> true | _ -> false) then
            Q.Temp (bin func Q.XOR xv (imm 1L))
          else Q.Temp (bin func Q.XOR xv (imm (-1L)))
      | Binary (op, l, r) -> binary func e op l r
      | SetCons _ -> set_cons func e
      | AddrOf x -> Q.Temp (address func x)
      | _ -> failwith "cannot lower this expression")

(* The value at a designator's place (an aggregate: its address). *)
and load_place func (e : expr) : Q.operand =
  let t = ty func e in
  let b, o = place func e in
  if not (is_scalar t) then (if o = 0L then Q.Temp b else Q.Temp (bin func Q.ADD (tw b) (imm o)))
  else begin
    let d = tmp func in
    emit func (Q.Load { dst = d; base = b; off = o; width = width t });
    Q.Temp d
  end

(* A condition turned into a value 0 or 1, through two blocks. *)
and as_bool func (e : expr) : Q.operand =
  let d = tmp func in
  let bt = new_block func in
  let bf = new_block func in
  let join = new_block func in
  cond func e bt.id bf.id;
  start func bt;
  emit func (Q.Copy { dst = d; src = imm 1L });
  end_to func join;
  start func bf;
  emit func (Q.Copy { dst = d; src = imm 0L });
  jump_to func join;
  Q.Temp d

(* The value of e as a real: an integer is converted (Turbo Pascal's rule for
   mixed arithmetic, assignments to a real and value arguments). *)
and real_value func (e : expr) : Q.operand =
  if ty func e == TReal then value func e
  else
    match const_opt func e with
    | Some (CInt v) -> real_imm (Int64.to_float v)
    | _ -> fbin func Q.I2F (value func e)

(* 0 or 1, for a comparison with a real on either side. A NaN compares false
   with everything (and <> true); > and >= swap the operands. *)
and real_compare func op l r : Q.operand =
  let a = real_value func l in
  let b = real_value func r in
  let fb o x y = Q.Temp (bin func o x y) in
  match op with
  | Eq -> fb Q.FEQ a b
  | Ne -> Q.Temp (bin func Q.XOR (fb Q.FEQ a b) (imm 1L))
  | Lt -> fb Q.FLT a b
  | Le -> fb Q.FLE a b
  | Gt -> fb Q.FLT b a
  | _ -> fb Q.FLE b a

(* x, its width and its decimals for SysReal's WriteReal and StrReal: no
   width is 17, no decimals -1 (scientific notation). *)
and real_format func (a : arg) : Q.operand list =
  let w = match a.width with Some w -> value func w | None -> imm 17L in
  let d = match a.decimals with Some d -> value func d | None -> imm (-1L) in
  [ real_value func a.expr; w; d ]

(* A binary operator's value: Boolean results that need branches go through
   [as_bool]; strings and sets in memory use the runtime. *)
and binary func e op l r : Q.operand =
  let lt = ty func l and rt_ = ty func r in
  let rest = ty func e in
  let scalar_cmp = is_scalar lt && is_scalar rt_ && (match lt with TSet _ -> false | _ -> true) in
  if (match base_of rest with TBool -> true | _ -> false)
     && (List.mem op [ And; Or; In ] || (is_rel op && not scalar_cmp))
  then as_bool func e
  else if is_rel op && (lt == TReal || rt_ == TReal) then real_compare func op l r
  else if is_rel op then begin
    let a = value func l in
    let b = value func r in
    Q.Temp (bin func (rel op) a b)
  end
  else
    match rest with
    | TReal ->
        let fop = match op with Add -> Q.FADD | Sub -> Q.FSUB | Mul -> Q.FMUL | _ -> Q.FDIV in
        let a = real_value func l in
        let b = real_value func r in
        Q.Temp (bin func fop a b)
    | TString _ ->
        let a = string_addr func l in
        let b = string_addr func r in
        let dst = temp_slot func 256 1 "concat" in
        rt_proc func Rt.Str_concat [ tw dst; tw a; tw b ];
        Q.Temp dst
    | TSet _ -> set_operation func op rest l r
    | _ ->
        let a = value func l in
        let b = value func r in
        if op = Div || op = Mod then begin
          emit func (Q.Check { code = division_by_zero; rel = Q.NE; a = b; b = imm 0L });
          Q.Temp (bin func (if op = Div then Q.DIV else Q.REM) a b)
        end
        else Q.Temp (bin func (arith op) a b)

(* Union, intersection or difference (the + * - operators) of two sets of type [rest]. *)
and set_operation func op rest l r =
  let a = set_value func l rest in
  let b = set_value func r rest in
  if is_small_set rest then begin
    (* union is or, intersection is and, difference is "and not" *)
    if op = Add then Q.Temp (bin func Q.OR a b)
    else if op = Mul then Q.Temp (bin func Q.AND a b)
    else Q.Temp (bin func Q.AND a (tw (bin func Q.XOR b (imm (-1L)))))
  end
  else begin
    let dst = temp_slot func 32 8 "set" in
    let routine =
      match op with Add -> Rt.Set_union | Mul -> Rt.Set_inter | _ -> Rt.Set_diff
    in
    rt_proc func routine [ tw dst; a; b ];
    Q.Temp dst
  end

(* A set constructor: in a register, the or of one mask per element or
   range; in memory, a cleared set with each range added by the runtime. *)
and set_cons func (e : expr) : Q.operand =
  let st = Node.set_context (info func) e in
  let elems = match e.e with SetCons el -> el | _ -> assert false in
  if is_small_set st then begin
    List.fold_left
      (fun acc (lo, hi) ->
        let a = value func lo in
        let m =
          match hi with
          | None ->
              let one = match a with Q.Imm _ -> imm 1L | _ -> tw (bin func Q.LTU a (imm 64L)) in
              bin func Q.SHL one a
          | Some hi -> (
              let b = value func hi in
              match a, b with
              | Q.Imm _, Q.Imm _ ->
                  let x = bin func Q.SHL (imm (-1L)) a in
                  let y = bin func Q.SHR (imm (-1L)) (tw (bin func Q.SUB (imm 63L) b)) in
                  bin func Q.AND (tw x) (tw y)
              | _ -> small_range func a b)
        in
        Q.Temp (bin func Q.OR acc (tw m)))
      (imm 0L) elems
  end
  else begin
    let dst = temp_slot func 32 8 "set" in
    rt_proc func Rt.Memzero [ tw dst; imm 32L ];
    List.iter
      (fun (lo, hi) ->
        let a = value func lo in
        match hi with
        | None -> rt_proc func Rt.Set_range [ tw dst; a; a ]
        | Some hi ->
            let b = value func hi in
            rt_proc func Rt.Set_range [ tw dst; a; b ])
      elems;
    Q.Temp dst
  end

(* The address of a string value (a Char is made a one-character string). *)
and string_addr func (e : expr) : Q.temp =
  match ty func e with
  | TString _ -> as_temp func (value func e)
  | _ ->
      (* a Char where a string is wanted: a one-character string in the frame *)
      let c = value func e in
      let d = temp_slot func 2 1 "char" in
      emit func (Q.Store { base = d; off = 0L; src = imm 1L; width = 1 });
      emit func (Q.Store { base = d; off = 1L; src = c; width = 1 });
      d

(* Calls of routines and builtins. *)

(* A call of a routine: a string result goes to a frame slot whose address
   is the hidden first argument; a nested routine gets its static link. *)
and call_expr func (e : expr) (args : arg list) want_result : Q.operand =
  ignore want_result;
  match Node.call (info func) e with
  | CBuiltin name -> builtin func e name args
  | CRoutine r ->
      let rc = call_rcheck e in
      (* the caller provides the buffer for a string result, as a hidden first argument *)
      let result = if returns_string r then Some (temp_slot func 256 1 "result") else None in
      let rec arguments args params =
        match args, params with
        | a :: ar, p :: pr ->
            let v = argument func a p rc in
            v :: arguments ar pr
        | _ -> []
      in
      let argv = List.map tw (Option.to_list result) @ arguments args r.params in
      (let a, res = signature r in sign func.mstate r.label a res);
      let link = if has_link r then Some (static_link func r) else None in
      match result with
      | Some res ->
          ignore (call func ~result:false ?link r.label argv);
          tw res
      | None -> (
          match call func ~result:(r.result_ty <> None) ?link r.label argv with
          | Some d -> tw d
          | None -> imm 0L)

(* The operand passed for parameter p: an address for a var parameter or an
   aggregate, a value otherwise. Under {$R+} (rc) a value for a subrange or
   enumeration is checked, as in an assignment. *)
and argument func (a : arg) (p : var_sym) rc : Q.operand =
  if p.mode = Var then tw (address func a.expr)
  else if is_string p.ty then begin
    match p.mode, p.ty with
    | Const, TString { maxlen } -> tw (const_string_arg func a.expr maxlen)
    | _ -> tw (string_addr func a.expr)
  end
  else if (match p.ty with TSet _ -> true | _ -> false) then begin
    let v = set_value func a.expr p.ty in
    if is_small_set p.ty then v else tw (as_temp func v)
  end
  else if not (is_scalar p.ty) then tw (as_temp func (value func a.expr))
  else if p.ty == TReal then real_value func a.expr
  else begin
    let v = value func a.expr in
    if rc then range_check func v p.ty;
    if width p.ty = 1 && size_of (ty func a.expr) <> 1 then
      (* passing a value parameter is an assignment: a wider value wraps to the byte *)
      match v with
      | Q.Imm n -> imm (Int64.logand n 255L)
      | v -> tw (bin func Q.AND v (imm 255L))
    else v
  end

(* The address passed for a const string parameter of maximum length n.
   const means a value parameter, so the callee must see n + 1 bytes of its
   own, cut to n characters and defined up to s[n]: a constant is put in the
   read-only data padded with zeros; a string variable of maximum length n
   is passed by address; any other is copied into a zeroed slot. A var string
   parameter is copied too: its type's maximum length is only a lower bound,
   as a longer string may be passed for it. *)
and const_string_arg func (e : expr) n : Q.temp =
  match const_opt func e with
  | Some ((CStr _ | CInt _) as v) ->
      let s = const_string v in
      let s = if String.length s > n then String.sub s 0 n else s in
      let a = tmp func in
      emit func (Q.Addr { dst = a; sym = string_label ~size:(n + 1) func.mstate s });
      a
  | _ ->
      let src = string_addr func e in
      let m = match ty func e with TString { maxlen } -> maxlen | _ -> 1 in
      if m = n && not (var_string_param func e) then src
      else begin
        let d = temp_slot func (n + 1) 1 "const" in
        rt_proc func Rt.Memzero [ tw d; imm_i (n + 1) ];
        rt_proc func Rt.Str_assign [ tw d; imm_i n; tw src ];
        d
      end

(* A call of a builtin: Write and Read become calls of the runtime, one per
   argument; the arithmetic ones become Quad instructions.  A procedure gives
   Imm 0. *)
and builtin func (e : expr) (name : Builtin.t) (args : arg list) : Q.operand =
  if Builtin.is_procedure name then begin
    builtin_procedure func name args (call_rcheck e);
    imm 0L
  end
  else builtin_function func e name args

(* Write, Read, Inc, Break, Exit, Halt, New, Str, ...: called for their effect;
   rc: {$R+} was in force at the call *)
and builtin_procedure func (name : Builtin.t) (args : arg list) rc : unit =
  let first_arg = match args with a :: _ -> Some a.expr | [] -> None in
  let first () = match first_arg with Some x -> x | None -> assert false in
  let argn k = (List.nth args k).expr in
  match name with
  | Write | Writeln ->
      write func args;
      if name = Writeln then rt_proc func Rt.Writeln []
  | Read | Readln ->
      read func args rc;
      if name = Readln then rt_proc func Rt.Readln []
  | Inc | Dec ->
      let step = if List.length args = 2 then value func (argn 1) else imm 1L in
      increment func (first ()) (if name = Inc then Q.ADD else Q.SUB) step
  | Break | Continue ->
      let loop = List.hd func.loops in
      let target = if name = Break then loop.break_to else loop.continue_to in
      end_ func (Q.Jump { target })
  | Exit ->
      end_ func (Q.Jump { target = func.exit.id })
  | Runerror ->
      (* a check that always fails: the code is a constant (semant) *)
      let code =
        match const_opt func (first ()) with Some (CInt c) -> Int64.to_int c | _ -> assert false
      in
      emit func (Q.Check { code; rel = Q.NE; a = imm 0L; b = imm 0L })
  | Halt ->
      let v = match first_arg with Some x -> value func x | None -> imm 0L in
      rt_proc func Rt.Halt [ v ]
  | New -> (
      let x = first () in
      match ty func x with
      | TPointer { target = Some tt; _ } as pt ->
          let p = rt func Rt.New [ imm_i (size_of tt) ] in
          store func x (tw p) pt
      | _ -> assert false)
  | Dispose -> ()
  | Str -> str func (List.hd args) (argn 1)
  | _ -> assert false

(* Str(x:w:d, s): SysReal's StrReal for a real, the runtime's Int_str otherwise. *)
and str func (x : arg) (s : expr) =
  match ty func s with
  | TString { maxlen } ->
      let ad () = address func s in
      if ty func x.expr == TReal then begin
        (* the format before the string's address, as Python evaluates them *)
        let format = real_format func x in
        ignore (lib func Str_real (format @ [ tw (ad ()); imm_i maxlen ]))
      end
      else begin
        (* the width first, as in Write *)
        let w = match x.width with Some w -> value func w | None -> imm 0L in
        let v = value func x.expr in
        rt_proc func Rt.Int_str [ v; tw (ad ()); imm_i maxlen; w ]
      end
  | _ -> assert false

(* Ord, Chr, Abs, Sqrt, Length, Copy, ...: called for their value *)
and builtin_function func (e : expr) (name : Builtin.t) (args : arg list) : Q.operand =
  let first_arg = match args with a :: _ -> Some a.expr | [] -> None in
  let first () = match first_arg with Some x -> x | None -> assert false in
  match name with
  | Realbits -> fbin func Q.F2B (real_value func (first ()))
  | Bitsreal -> fbin func Q.B2F (value func (first ()))
  | (Chr | Cast) when size_of (ty func e) = 1 && size_of (ty func (first ())) <> 1 -> (
      (* Chr, Byte(...), Char(...): a wider value wraps to the byte, as when folded *)
      match value func (first ()) with
      | Q.Imm n -> imm (Int64.logand n 255L)
      | v -> tw (bin func Q.AND v (imm 255L)))
  | Ord | Chr | Cast -> value func (first ())
  | Succ | Pred ->
      let op = if name = Succ then Q.ADD else Q.SUB in
      tw (bin func op (value func (first ())) (imm 1L))
  | Abs when ty func (first ()) == TReal -> fbin func Q.FABS (value func (first ()))
  | Sqr when ty func (first ()) == TReal ->
      let v = as_temp func (value func (first ())) in
      tw (bin func Q.FMUL (tw v) (tw v))
  | Sqrt -> sqrt func (real_value func (first ()))
  | Trunc -> trunc func (real_value func (first ()))
  | Sin | Cos | Arctan | Exp | Ln | Round | Int | Frac ->
      lib_function func (Sysreal.of_builtin name) (real_value func (first ()))
  | Abs ->
      (* |v| = (v xor s) - s, where s = v >> 63 is 0 or -1 *)
      let v = value func (first ()) in
      let s = bin func Q.SAR v (imm 63L) in
      tw (bin func Q.SUB (tw (bin func Q.XOR v (tw s))) (tw s))
  | Sqr ->
      let v = as_temp func (value func (first ())) in
      tw (bin func Q.MUL (tw v) (tw v))
  | Odd -> tw (bin func Q.AND (value func (first ())) (imm 1L))
  | Upcase ->
      let v = value func (first ()) in
      tw (rt func Rt.Upcase [ v ])
  | Length | Copy | Pos -> string_function func name (List.map (fun a -> a.expr) args)
  | _ ->
      let msg = Printf.sprintf "builtin %s not lowered" (Builtin.to_string name) in
      raise (Source.error e.pos msg)

(* Length(s), Copy(s, index, count) and Pos(sub, s). *)
and string_function func (name : Builtin.t) args : Q.operand =
  match name, args with
  | Length, x :: _ -> (
      match ty func x with
      | TString _ ->
          let d = tmp func in
          let a = string_addr func x in
          emit func (Q.Load { dst = d; base = a; off = 0L; width = 1 });
          tw d
      | _ -> imm 1L)
  | Copy, x :: index :: count :: _ ->
      let dst = temp_slot func 256 1 "copy" in
      let s = string_addr func x in
      let p = value func index in
      let n = value func count in
      rt_proc func Rt.Str_copy [ tw dst; tw s; p; n ];
      tw dst
  | Pos, sub :: s :: _ ->
      let a = string_addr func sub in
      let b = string_addr func s in
      tw (rt func Rt.Str_pos [ tw a; tw b ])
  | _ -> assert false

(* Write each argument with the runtime routine for its type. *)
and write func (args : arg list) =
  List.iter
    (fun a ->
      let t = ty func a.expr in
      if t == TReal then ignore (lib func Write_real (real_format func a))
      else begin
        let w = match a.width with Some w -> value func w | None -> imm 0L in
        match t with
        | TString _ ->
            let s = string_addr func a.expr in
            rt_proc func Rt.Write_str [ tw s; w ]
        | _ ->
            let routine =
              match base_of t with
              | TChar -> Rt.Write_char
              | TBool -> Rt.Write_bool
              | _ -> Rt.Write_int
            in
            let v = value func a.expr in
            rt_proc func routine [ v; w ]
      end)
    args

(* Read each argument: a string, a Char or an integer; under {$R+} (rc) a
   value for a subrange is checked, as in an assignment. *)
and read func (args : arg list) rc =
  List.iter
    (fun a ->
      let t = ty func a.expr in
      match t with
      | TString { maxlen } ->
          let ad = address func a.expr in
          rt_proc func Rt.Read_str [ tw ad; imm_i maxlen ]
      | _ ->
          let routine = match base_of t with TChar -> Rt.Read_char | _ -> Rt.Read_int in
          let v = rt func routine [] in
          if rc then range_check func (tw v) t;
          store func a.expr (tw v) t)
    args

(* Inc and Dec: x := x op step, loading and storing x once if it is in memory. *)
and increment func (x : expr) op step =
  let t = ty func x in
  match is_reg func x with
  | Some r -> store func x (tw (bin func op (tw r) step)) t
  | None ->
      let b, o = place func x in
      let old = tmp func in
      emit func (Q.Load { dst = old; base = b; off = o; width = width t });
      let nv = bin func op (tw old) step in
      emit func (Q.Store { base = b; off = o; src = tw nv; width = width t })

(* Statements. *)

(* target := v: strings are copied by the runtime, other aggregates by copy_block. *)
let assign func tgt v rc =
  let tt = ty func tgt in
  match tt with
  | TString { maxlen } ->
      let src = string_addr func v in
      let a = address func tgt in
      rt_proc func Rt.Str_assign [ tw a; imm_i maxlen; tw src ]
  | _ when is_scalar tt ->
      let x =
        match tt with
        | TSet _ -> set_value func v tt
        | TReal -> real_value func v
        | _ -> value func v
      in
      if rc then range_check func x tt;
      store func tgt x tt
  | _ ->
      let src = as_temp func (match tt with TSet _ -> set_value func v tt | _ -> value func v) in
      let a = address func tgt in
      copy_block func a src tt

(* Lower [body] with Break and Continue going to the loop's blocks. *)
let in_loop func ~break_to ~continue_to body =
  func.loops <- { break_to; continue_to } :: func.loops;
  body ();
  func.loops <- List.tl func.loops

(* The final value of a for loop, evaluated once, in the control
   variable's type. *)
let for_bound func (v : var_sym) hi_e =
  let hi = value func hi_e in
  match hi with
  | _ when width v.ty = 1 && size_of (ty func hi_e) <> 1 -> (
      (* The bound is converted to the control variable's type, as Turbo Pascal does. *)
      match hi with
      | Q.Imm n -> imm (Int64.logand n 255L)
      | _ -> tw (bin func Q.AND hi (imm 255L)))
  | Q.Temp t ->
      (* the bound is evaluated once *)
      let d = tmp func in
      emit func (Q.Copy { dst = d; src = Q.Temp t });
      Q.Temp d
  | _ -> hi

let rec stmt func (s : stmt) =
  match s.s with
  | Assign (tgt, v, rc) -> assign func tgt v rc
  | CallStmt c -> ignore (value ~want_result:false func c)
  | Compound ss -> List.iter (stmt func) ss
  | If (c, th, el) -> if_ func c th el
  | While (c, b) -> while_ func c b
  | Repeat (b, c) -> repeat func b c
  | For (var, lo, hi, down, body) -> for_ func s var lo hi down body
  | Case (e, arms, el) -> case func e arms el
  | With (recs, b) ->
      (* The record is found once: in `with p^ do`, p may change in the body. *)
      List.iteri
        (fun k r ->
          let a = address func r in
          let d = tmp func in
          emit func (Q.Copy { dst = d; src = tw a });
          Hashtbl.replace func.with_bases (s.uid, k) d)
        recs;
      stmt func b
  | Empty -> ()

and if_ func c th el =
  let bt = new_block func in
  let join = new_block func in
  let bf = match el with Some _ -> new_block func | None -> join in
  cond func c bt.id bf.id;
  start func bt;
  stmt func th;
  match el with
  | None -> jump_to func join
  | Some el ->
      end_to func join;
      start func bf;
      stmt func el;
      jump_to func join

(* test: if c then body else done; body: b; goto test *)
and while_ func c b =
  let test = new_block func in
  let body = new_block func in
  let done_ = new_block func in
  jump_to func test;
  cond func c body.id done_.id;
  start func body;
  in_loop func ~break_to:done_.id ~continue_to:test.id (fun () -> stmt func b);
  jump_to func test;
  start func done_

(* body: b; test: if c then done else body *)
and repeat func b c =
  let body = new_block func in
  let test = new_block func in
  let done_ = new_block func in
  jump_to func body;
  in_loop func ~break_to:done_.id ~continue_to:test.id (fun () -> List.iter (stmt func) b);
  jump_to func test;
  cond func c done_.id body.id;
  start func done_

(* for v := lo to hi do body, as
     v := lo; if v > hi then goto done;
     body: <body>;  step: if v = hi then goto done;  incr: v := v + 1; goto body
   so that v never passes hi (no overflow at the type's last value). *)
and for_ func s var lo hi down body =
  let v = Hashtbl.find (info func).tables.for_vars s.uid in
  let lo = value func lo in
  let hi = for_bound func v hi in
  store func var lo v.ty;
  let bbody = new_block func in
  let step = new_block func in
  let incr = new_block func in
  let done_ = new_block func in
  let i = value func var in
  let past = if down then Q.LT else Q.GT in
  func.current.term <-
    Q.Branch { rel = past; a = i; b = hi; then_ = done_.id; else_ = bbody.id };
  start func bbody;
  in_loop func ~break_to:done_.id ~continue_to:step.id (fun () -> stmt func body);
  jump_to func step;
  let i = value func var in
  func.current.term <- Q.Branch { rel = Q.EQ; a = i; b = hi; then_ = done_.id; else_ = incr.id };
  start func incr;
  store func var (tw (bin func (if down then Q.SUB else Q.ADD) i (imm 1L))) v.ty;
  func.current.term <- Q.Jump { target = bbody.id };
  start func done_

(* case: for each arm, a test per label (a range is one unsigned compare)
   that jumps to the arm's body or to the next test; then the else part. *)
and case func e arms el =
  let sel = as_temp func (value func e) in
  let done_ = new_block func in
  List.iter
    (fun arm ->
      let body = new_block func in
      let nxt = new_block func in
      let n = List.length arm.labels in
      List.iteri
        (fun k (lo, hi) ->
          let miss = if k = n - 1 then nxt else new_block func in
          let a = ordinal_value (Node.const (info func) lo) in
          (match hi with
           | None ->
               func.current.term <-
                 Q.Branch { rel = Q.EQ; a = tw sel; b = imm a; then_ = body.id; else_ = miss.id }
           | Some hi ->
               let b = ordinal_value (Node.const (info func) hi) in
               let t = if a <> 0L then Q.Temp (bin func Q.SUB (tw sel) (imm a)) else tw sel in
               let b = imm (Int64.sub b a) in
               func.current.term <-
                 Q.Branch { rel = Q.LEU; a = t; b; then_ = body.id; else_ = miss.id });
          start func miss)
        arm.labels;
      start func body;
      stmt func arm.body;
      func.current.term <- Q.Jump { target = done_.id };
      start func nxt)
    arms;
  (match el with Some ss -> List.iter (stmt func) ss | None -> ());
  jump_to func done_

(* Whole routines: entry, parameters, body and exit. *)

(* The start of sable_main or U$init (appendix B §1.6):
     if U$inited <> 0 then return;  U$inited := 1;     (U$init only)
     V$init for each unit V in uses, in the order written *)

let init_units func =
  let i = info func in
  if i.unit <> "" then begin
    let flag = tmp func in
    emit func (Q.Addr { dst = flag; sym = i.unit ^ "$.inited" });
    let done_ = tmp func in
    emit func (Q.Load { dst = done_; base = flag; off = 0L; width = 1 });
    let first = new_block func in
    func.current.term <-
      Q.Branch { rel = Q.NE; a = tw done_; b = imm 0L; then_ = func.exit.id; else_ = first.id };
    start func first;
    emit func (Q.Store { base = flag; off = 0L; src = imm 1L; width = 1 })
  end;
  List.iter (fun label -> ignore (call func ~result:false label [])) i.inits

(* Each parameter arrives in a temp; one that escapes is stored in its frame
   slot (a value aggregate is copied there), and the others stay in temps. *)
let bind_params func =
  let mstate = func.mstate and r = func.routine in
  List.iter
    (fun (p : var_sym) ->
      let pt = tmp func in
      func.ir.params <- func.ir.params @ [ pt ];
      if is_ref p then begin
        match Hashtbl.find_opt mstate.slots.of_var p.id with
        | Some s ->
            let a = slot_addr func s in
            emit func (Q.Store { base = a; off = 0L; src = tw pt; width = 8 });
            Hashtbl.replace func.locations p.id (Ref (Frame { slot = s; level = r.level }))
        | None -> Hashtbl.replace func.locations p.id (Ref (Reg pt))
      end
      else
        match Hashtbl.find_opt mstate.slots.of_var p.id with
        | Some s ->
            Hashtbl.replace func.locations p.id (Frame { slot = s; level = r.level });
            let dst = slot_addr func s in
            if is_scalar p.ty then
              emit func (Q.Store { base = dst; off = 0L; src = tw pt; width = width p.ty })
            else (
              match p.ty with
              | TString { maxlen } -> rt_proc func Rt.Str_assign [ tw dst; imm_i maxlen; tw pt ]
              | _ -> copy_block func dst pt p.ty)
        | None -> Hashtbl.replace func.locations p.id (Reg pt))
    r.params

(* Locals start as zero (a Sable rule), in a temp, a frame slot or static data.
   A string function's result is the caller's buffer, which starts empty. *)
let init_locals func =
  let mstate = func.mstate and r = func.routine in
  let locals = r.locals @ (match r.result_var with Some v -> [ v ] | None -> []) in
  List.iter
    (fun (v : var_sym) ->
      if v.kind = Result && returns_string r then begin
        let s = Hashtbl.find mstate.slots.of_var v.id in
        let rp = match func.result_ptr with Some p -> p | None -> assert false in
        let a = slot_addr func s in
        emit func (Q.Store { base = a; off = 0L; src = tw rp; width = 8 });
        Hashtbl.replace func.locations v.id (Ref (Frame { slot = s; level = r.level }));
        (* the caller's buffer starts as the empty string *)
        emit func (Q.Store { base = rp; off = 0L; src = imm 0L; width = 1 })
      end
      else if r.level = 0 && v.escapes then
        Hashtbl.replace func.locations v.id (Global (global_label v))
      else
        match Hashtbl.find_opt mstate.slots.of_var v.id with
        | Some s ->
            Hashtbl.replace func.locations v.id (Frame { slot = s; level = r.level });
            let a = slot_addr func s in
            if size_of v.ty <= 8 && is_scalar v.ty then
              emit func (Q.Store { base = a; off = 0L; src = imm 0L; width = width v.ty })
            else (
              match inline_words v.ty with
              | Some n ->
                  for k = 0 to n - 1 do
                    let off = Int64.of_int (8 * k) in
                    emit func (Q.Store { base = a; off; src = imm 0L; width = 8 })
                  done
              | None -> rt_proc func Rt.Memzero [ tw a; imm_i (size_of v.ty) ])
        | None ->
            let t = tmp func in
            Hashtbl.replace func.locations v.id (Reg t);
            (* locals start as zero (a Sable rule) *)
            emit func (Q.Copy { dst = t; src = imm 0L }))
    locals

(* A new function for routine r, its entry block current. *)
let new_func mstate (r : routine_sym) =
  (* with reals, temps 32..63 are the floating-point registers (doc/23-real.md) *)
  let fregs = mstate.info.reals in
  let first_temp = if fregs then 64 else 32 in
  let f =
    Q.mk_function ~fregs ~name:r.label ~params:[] ~entry:0 ~next_temp:first_temp ~next_block:0 ()
  in
  let current = Q.new_block f in
  f.entry <- current.id;
  let exit = Q.new_block f in
  { mstate = mstate; routine = r; ir = f; current; bodies = Hashtbl.create 64;
    locations = Hashtbl.create 32; loops = []; exit; with_bases = Hashtbl.create 8;
    result_ptr = None }

(* The entry: the frame slots the routine owns, the static link (nested
   routines find it in a slot), and a string function's hidden first
   parameter, where the result goes. *)
let receive_link_and_result func =
  let mstate = func.mstate and r = func.routine and f = func.ir in
  List.iter
    (fun (s, owner) ->
      if owner == r then Ordered_table.replace f.slots s (Hashtbl.find mstate.slots.table s))
    (List.rev mstate.slots.owners);
  if has_link r then begin
    let l = tmp func in
    f.link <- Some l;
    match Hashtbl.find_opt mstate.slots.of_link r.id with
    | Some s ->
        let a = slot_addr func s in
        emit func (Q.Store { base = a; off = 0L; src = tw l; width = 8 })
    | None -> ()
  end;
  if returns_string r then begin
    let p = tmp func in
    func.result_ptr <- Some p;
    f.params <- f.params @ [ p ]
  end

(* The exit block returns the result variable of a function; the bodies,
   collected reversed, are put in order. *)
let finish func =
  let r = func.routine in
  (match r.result_var with
   | Some rv when not (returns_string r) ->
       func.exit.term <- Q.Ret { value = Some (read_var func rv) }
   | _ -> func.exit.term <- Q.Ret { value = None });
  List.iter
    (fun (b : Q.block) ->
      match Hashtbl.find_opt func.bodies b.id with Some l -> b.body <- List.rev l | None -> ())
    (Q.blocks func.ir)

(* Lower one routine to a Quad function: the entry (static link, parameters,
   locals, unit initialisation), the body, and the exit block that returns. *)
let run mstate (r : routine_sym) : Q.function_ =
  let func = new_func mstate r in
  receive_link_and_result func;
  bind_params func;
  init_locals func;
  List.iter
    (fun g -> Hashtbl.replace func.locations g.id (Global (global_label g)))
    mstate.info.globals;
  (match mstate.info.main with Some m when m == r -> init_units func | _ -> ());
  (match r.syntax.body with Some b -> stmt func b | None -> assert false);
  jump_to func func.exit;
  finish func;
  func.ir

(* The module: every routine and the global data. *)

type lowered = { quad : Q.module_; exports : string list }

(* A frame slot or a data label for every variable that lives in memory, and
   a slot for the static link of each routine that has nested ones; then the
   typed constants as initialised data. *)
let allocate_storage mstate =
  let info = mstate.info in
  List.iter
    (fun (r : routine_sym) ->
      List.iter
        (fun (v : var_sym) ->
          if v.kind = Param && is_ref v then begin
            if v.escapes then
              Hashtbl.replace mstate.slots.of_var v.id (new_slot mstate r 8 8 v.name)
          end
          else if r.level = 0 then begin
            if v.escapes then
              add_data mstate
                { Q.label = global_label v; dsize = size_of v.ty;
                  dalign = max (align_of v.ty) 8; init = None; readonly = false }
          end
          else if v.escapes || (v.kind = Result && returns_string r) then begin
            if v.kind = Result && returns_string r then
              Hashtbl.replace mstate.slots.of_var v.id (new_slot mstate r 8 8 "result")
            else
              let slot = new_slot mstate r (size_of v.ty) (align_of v.ty) v.name in
              Hashtbl.replace mstate.slots.of_var v.id slot
          end)
        (r.locals @ r.params @ (match r.result_var with Some v -> [ v ] | None -> []));
      if has_link r && r.nested <> [] then
        Hashtbl.replace mstate.slots.of_link r.id (new_slot mstate r 8 8 "link"))
    info.routines;
  List.iter
    (fun (v : var_sym) ->
      let init = match v.init with Some i -> i | None -> assert false in
      add_data mstate
        { Q.label = global_label v; dsize = size_of v.ty; dalign = max (align_of v.ty) 8;
          init = Some (encode_init info init v.ty); readonly = false })
    info.globals

(* Lower a checked module: storage for the escaping variables and typed
   constants first, then one function per routine. *)
let lower_ex (info : info) : lowered =
  let mstate = new_module_state info in
  (* Every escaping variable gets its storage before any routine is lowered,
     because nested routines must know the slots of their parents. *)
  allocate_storage mstate;
  let main = match info.main with Some m -> m | None -> assert false in
  let exports =
    if info.unit <> "" then begin
      (* the one-byte flag that makes U$init run once (appendix B §1.6) *)
      let flag = info.unit ^ "$.inited" in
      add_data mstate { Q.label = flag; dsize = 1; dalign = 1; init = None; readonly = false };
      main.label
      :: List.map (function ExRoutine r -> r.label | ExVar v -> global_label v) info.exports
    end
    else []
  in
  List.iter (fun r -> let a, res = signature r in sign mstate r.label a res) info.routines;
  let funcs = List.map (run mstate) info.routines in
  let data = List.rev mstate.data in
  { quad = { Q.functions = funcs; data; main = main.label; exports; fsig = mstate.fsig }; exports }

let lower info = (lower_ex info).quad
