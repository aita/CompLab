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

   The file goes: module state and storage, one routine's state ([fl]),
   variables and places, conditions, values, calls and builtins, statements,
   whole routines ([run]), the module ([lower_ex]). *)

open Ast
open Types
open Semant
module Q = Sable_ir.Quad
module Ordered_table = Sable_ir.Ordered_table
module Rt = Sable_ir.Runtime

type loc = Reg of Q.temp | Frame of int * int (* slot, level *) | Global of string | Ref of loc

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

type ms = {
  info : info;
  mutable data : Q.data list;                       (* reversed *)
  strings : (string * int, string) Hashtbl.t;     (* (text, size in bytes) *)
  mutable nstrings : int;
  slots : (int, Q.slot) Hashtbl.t;
  mutable slot_owner : (int * routine_sym) list;   (* reversed *)
  var_slot : (int, int) Hashtbl.t;                  (* vid -> slot *)
  link_slot : (int, int) Hashtbl.t;                 (* rid -> slot *)
  mutable next_slot : int;
  prefix : string;                                  (* "U$" in unit U *)
  mutable fsig : (string * Q.fsig) list;            (* in order of first note *)
}

(* Note a routine with a real argument or result (Module.fsig). *)
let sign ms label args result =
  if List.mem true args || result then
    if List.mem_assoc label ms.fsig then
      ms.fsig <- List.map (fun (k, v) -> if k = label then (k, (args, result)) else (k, v)) ms.fsig
    else ms.fsig <- ms.fsig @ [ (label, (args, result)) ]

(* Which of r's arguments are reals (the hidden result buffer of a string
   function first), and whether its result is one. *)
let signature (r : routine_sym) =
  ((if returns_string r then [ false ] else [])
   @ List.map (fun (p : var_sym) -> p.vty == TReal && not (is_ref p)) r.params,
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

let new_slot ms (owner : routine_sym) size align name =
  let s = ms.next_slot in
  ms.next_slot <- s + 1;
  Hashtbl.replace ms.slots s { Q.size; align; name };
  ms.slot_owner <- (s, owner) :: ms.slot_owner;
  s

let add_data ms d = ms.data <- d :: ms.data

(* The label of a string literal, added to the read-only data once; padded
   with zeros to [size] bytes if that is more than it needs. *)
let string_label ?(size = 0) ms (s : string) =
  let n = String.length s in
  let size = max size (n + 1) in
  match Hashtbl.find_opt ms.strings (s, size) with
  | Some l -> l
  | None ->
      let label = Printf.sprintf "%sS.%d" ms.prefix ms.nstrings in
      ms.nstrings <- ms.nstrings + 1;
      Hashtbl.replace ms.strings (s, size) label;
      add_data ms
        { Q.label; dsize = size; dalign = 1;
          init = Some (String.make 1 (Char.chr (n land 255)) ^ s); readonly = true };
      label

(* G.x and C.k in the main program; U$x and U$.C.k in unit U. *)
let global_label (v : var_sym) =
  let unit = match v.vowner with Some o -> o.runit | None -> "" in
  let pre = if unit <> "" then unit ^ "$" else "" in
  if v.vkind <> Typedconst then (if unit <> "" then pre ^ v.vname else "G." ^ v.vname)
  else
    (* a typed constant belongs to its routine: two routines may each have
       their own k; in a unit under the compiler's own U$. names *)
    let cpre = if unit <> "" then pre ^ ".C." else "C." in
    match v.vowner with
    | None -> cpre ^ v.vname
    | Some o when o.level = 0 -> cpre ^ v.vname
    | Some o ->
        let skip = if unit <> "" then String.length pre else 2 in
        Printf.sprintf "%s%s.%s" cpre (String.sub o.label skip (String.length o.label - skip)) v.vname

(* The 8 bytes of n, little-endian. *)
let le64 (n : int64) =
  String.init 8 (fun k -> Char.chr (Int64.to_int (Int64.logand (Int64.shift_right_logical n (8 * k)) 255L)))

(* The bytes of a typed constant's initial value. *)
let rec encode_init (info : info) (init : expr) (t : ty) : string =
  match init.e, t with
  | InitList items, TArray { elem; _ } -> String.concat "" (List.map (fun x -> encode_init info x elem) items)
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
      let v = Hashtbl.find info.consts init.eid in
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
          if size_of t = 1 then String.make 1 (Char.chr (Int64.to_int (Int64.logand n 255L))) else le64 n)

(* The state of the function being lowered. *)

type fl = {
  ms : ms;
  r : routine_sym;
  f : Q.function_;
  mutable cur : Q.block;
  bodies : (int, Q.quad list) Hashtbl.t;           (* reversed bodies, by block *)
  loc : (int, loc) Hashtbl.t;                       (* vid -> loc *)
  mutable loops : (int * int) list;                 (* (break target, continue target) *)
  exit : Q.block;
  withs : (int * int, Q.temp) Hashtbl.t;
  mutable result_ptr : Q.temp option;
}

let info fl = fl.ms.info

let emit fl q = Sable_ir.Tbl.push fl.bodies fl.cur.id q

let tmp fl = Q.new_temp fl.f
let new_block fl = Q.new_block fl.f

(* Terminate the current block; code after it goes into a fresh, unreachable one. *)
let end_ fl t =
  fl.cur.term <- t;
  fl.cur <- new_block fl

let start fl b = fl.cur <- b

let jump_to fl (b : Q.block) =
  fl.cur.term <- Q.Jump { target = b.id };
  fl.cur <- b

let end_to fl (b : Q.block) =
  fl.cur.term <- Q.Jump { target = b.id };
  fl.cur <- new_block fl

let bin fl op a b =
  let d = tmp fl in
  emit fl (Q.Bin { dst = d; op; a; b });
  d

let as_temp fl (o : Q.operand) =
  match o with
  | Q.Temp t -> t
  | Q.Imm _ ->
      let d = tmp fl in
      emit fl (Q.Copy { dst = d; src = o });
      d

let call fl ?(result = true) ?link fn args =
  let d = if result then Some (tmp fl) else None in
  emit fl (Q.Call { dst = d; fn; args; link });
  fl.f.has_calls <- true;
  d

(* Calls of the runtime's routines: a function and a procedure. *)
let rt fl (fn : Rt.t) args =
  match call fl (Rt.label fn) args with
  | Some d -> d
  | None -> assert false

let rt_proc fl (fn : Rt.t) args = ignore (call fl ~result:false (Rt.label fn) args)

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
let copy_block fl dst src t =
  match inline_words t with
  | None -> rt_proc fl Rt.Memcpy [ Q.Temp dst; Q.Temp src; imm_i (size_of t) ]
  | Some n ->
      for k = 0 to n - 1 do
        let w = tmp fl in
        let off = Int64.of_int (8 * k) in
        emit fl (Q.Load { dst = w; base = src; off; width = 8 });
        emit fl (Q.Store { base = dst; off; src = Q.Temp w; width = 8 })
      done

(* A call of SysReal's fn: the result, if it has one. *)
let lib fl (fn : Sysreal.t) args =
  let label = real_unit ^ "$" ^ Sysreal.name fn in
  let a, r = Sysreal.signature fn in
  sign fl.ms label a r;
  call fl ~result:(Sysreal.has_result fn) label args

let fbin fl op a = Q.Temp (bin fl op a (Q.Imm 0L))
let real_imm x = Q.Imm (Q.real_bits x)

let slot_addr ?base fl slot =
  let d = tmp fl in
  emit fl (Q.FrameAddr { dst = d; slot = Some slot; base });
  d

(* A new frame slot for a temporary aggregate, and its address. *)
let temp_slot fl size align name =
  let s = new_slot fl.ms fl.r size align name in
  Ordered_table.replace fl.f.slots s (Hashtbl.find fl.ms.slots s);
  slot_addr fl s

let ty fl (e : expr) = Hashtbl.find (info fl).types e.eid
let ty_opt fl (e : expr) = Hashtbl.find_opt (info fl).types e.eid
let const_opt fl (e : expr) = Hashtbl.find_opt (info fl).consts e.eid
let unaliased fl (e : expr) =
  match Hashtbl.find_opt (info fl).alias e.eid with
  | Some n -> n
  | None -> e

let tw t = Q.Temp t

(* Where each variable lives: a temp, a frame slot, or a global. *)

let var_loc fl (v : var_sym) : loc =
  match Hashtbl.find_opt fl.loc v.vid with
  | Some l -> l
  | None ->
      if v.vkind = Typedconst || (match v.vowner with Some o -> o.level = 0 | None -> false) then
        Global (global_label v)
      else (
        match Hashtbl.find_opt fl.ms.var_slot v.vid, v.vowner with
        | Some s, Some o ->
            if is_ref v || (v.vkind = Result && returns_string o) then Ref (Frame (s, o.level))
            else Frame (s, o.level)
        | _ -> failwith ("no location for " ^ v.vname))

(* The frame pointer of the enclosing routine at [level] (None: our own). *)
let frame_of fl level : Q.temp option =
  if level = fl.r.level then None
  else begin
    let parent (r : routine_sym) = match r.parent with Some p -> p | None -> assert false in
    (* follow the static links up from r's frame, held in fp *)
    let rec up fp (r : routine_sym) =
      if r.level > level then begin
        let d = tmp fl in
        let a = slot_addr ~base:fp fl (Hashtbl.find fl.ms.link_slot r.rid) in
        emit fl (Q.Load { dst = d; base = a; off = 0L; width = 8 });
        up d (parent r)
      end
      else Some fp
    in
    up (match fl.f.link with Some l -> l | None -> assert false) (parent fl.r)
  end

(* The address of a variable in a frame slot or in static data. *)
let loc_addr fl (l : loc) : Q.temp =
  match l with
  | Global label ->
      let d = tmp fl in
      emit fl (Q.Addr { dst = d; sym = label });
      d
  | Frame (slot, level) -> (
      match frame_of fl level with Some b -> slot_addr ~base:b fl slot | None -> slot_addr fl slot)
  | _ -> assert false

(* The pointer held by a [Ref] location. *)
let ref_ptr fl (l : loc) : Q.temp =
  match l with
  | Ref (Reg t) -> t
  | Ref p ->
      let d = tmp fl in
      let a = loc_addr fl p in
      emit fl (Q.Load { dst = d; base = a; off = 0L; width = 8 });
      d
  | _ -> assert false

let var_place fl (v : var_sym) : Q.temp * int64 =
  match var_loc fl v with
  | Ref _ as l -> (ref_ptr fl l, 0L)
  | Reg _ -> failwith (v.vname ^ " lives in a register and has no address")
  | l -> (loc_addr fl l, 0L)

(* A variable's value (for an aggregate, its address). *)
let read_var fl (v : var_sym) : Q.operand =
  match var_loc fl v with
  | Reg t -> Q.Temp t
  | _ ->
      let b, o = var_place fl v in
      if not (is_scalar v.vty) then Q.Temp b
      else begin
        let d = tmp fl in
        emit fl (Q.Load { dst = d; base = b; off = o; width = width v.vty });
        Q.Temp d
      end

(* Places: the address (base temp and offset) of a variable, field or element. *)

(* k * es, the offset of element k of size es: a shift for a power of two. *)
let scale fl (k : Q.operand) es : Q.operand =
  if es = 1 then k
  else if es land (es - 1) = 0 then begin
    let rec bit_length n = if n = 0 then 0 else 1 + bit_length (n lsr 1) in
    Q.Temp (bin fl Q.SHL k (imm_i (bit_length es - 1)))
  end
  else Q.Temp (bin fl Q.MUL k (imm_i es))

(* The address of a designator, as a base temp and a constant offset. *)
let rec place fl (e : expr) : Q.temp * int64 =
  let e = unaliased fl e in
  match e.e with
  | Name _ -> (
      match Hashtbl.find (info fl).refs e.eid with
      | SWithField { with_id; windex; woffset; _ } -> (Hashtbl.find fl.withs (with_id, windex), Int64.of_int woffset)
      | SVar v -> var_place fl v
      | _ ->
          (* a string constant or a parameterless function: a value *)
          (as_temp fl (value fl e), 0L))
  | Field (b, n, _) -> (
      match ty fl b with
      | TRecord { fields; _ } ->
          let base, off = place fl b in
          (base, Int64.add off (Int64.of_int (fst (List.assoc n fields))))
      | _ -> assert false)
  | Index (b, ix, rc) -> (
      let bt = ty fl b in
      let base, off = place fl b in
      let lo, hi, es =
        match bt with
        | TString { maxlen } -> (0L, Int64.of_int maxlen, 1)
        | TArray { index; elem; _ } -> let lo, hi = bounds index in (lo, hi, size_of elem)
        | _ -> assert false
      in
      match const_opt fl ix with
      | Some v -> (base, Int64.add off (Int64.mul (Int64.sub (ordinal_value v) lo) (Int64.of_int es)))
      | None ->
          let i = value fl ix in
          let k, lo_off =
            if rc then begin
              let k = if lo <> 0L then Q.Temp (bin fl Q.SUB i (imm lo)) else i in
              emit fl (Q.Check { code = range_check_error; rel = Q.LEU; a = k; b = imm (Int64.sub hi lo) });
              (k, 0L)
            end
            else (i, Int64.mul lo (Int64.of_int es))
          in
          let scaled = scale fl k es in
          (bin fl Q.ADD (tw base) scaled, Int64.sub off lo_off))
  | Deref (b, rc) ->
      let p = as_temp fl (value fl b) in
      if rc then emit fl (Q.Check { code = nil_pointer_error; rel = Q.NE; a = tw p; b = imm 0L });
      (p, 0L)
  | _ ->
      (* an aggregate value that is not a variable (a string function's result, a literal) *)
      (as_temp fl (value fl e), 0L)

and address fl (e : expr) : Q.temp =
  let b, o = place fl e in
  if o = 0L then b else bin fl Q.ADD (tw b) (imm o)

and is_reg fl (e : expr) : Q.temp option =
  let e = unaliased fl e in
  match e.e with
  | Name _ -> (
      match Hashtbl.find_opt (info fl).refs e.eid with
      | Some (SVar v) -> (match var_loc fl v with Reg t -> Some t | _ -> None)
      | _ -> None)
  | _ -> None

(* Assign a scalar value to a designator. *)
and store fl (target : expr) (v : Q.operand) (t : ty) =
  match is_reg fl target with
  | Some r ->
      (* a one-byte variable kept in a register wraps like the byte in memory would *)
      (match v with
       | Q.Imm n when width t = 1 -> emit fl (Q.Copy { dst = r; src = imm (Int64.logand n 255L) })
       | _ when width t = 1 -> emit fl (Q.Bin { dst = r; op = Q.AND; a = v; b = imm 255L })
       | _ -> emit fl (Q.Copy { dst = r; src = v }))
  | None ->
      let b, o = place fl target in
      emit fl (Q.Store { base = b; off = o; src = v; width = width t })

(* {$R+}: check that a value fits a subrange or enumeration type. *)
and range_check fl (v : Q.operand) (t : ty) =
  match t with
  | TSub _ | TEnum _ ->
      let lo, hi = bounds t in
      let k = if lo <> 0L then Q.Temp (bin fl Q.SUB v (imm lo)) else v in
      emit fl (Q.Check { code = range_check_error; rel = Q.LEU; a = k; b = imm (Int64.sub hi lo) })
  | _ -> ()

(* Conditions: a Boolean expression lowered to branches. *)

and cond fl (e : expr) (t : int) (f : int) =
  match const_opt fl e with
  | Some v -> end_ fl (Q.Jump { target = (if ordinal_value v <> 0L then t else f) })
  | None -> (
      let is_bool x = match base_of (ty fl x) with TBool -> true | _ -> false in
      match e.e with
      | Unary (Not, x) when is_bool x -> cond fl x f t
      | Binary (And, l, r) when is_bool l ->
          let mid = new_block fl in
          cond fl l mid.id f;
          start fl mid;
          cond fl r t f
      | Binary (Or, l, r) when is_bool l ->
          let mid = new_block fl in
          cond fl l t mid.id;
          start fl mid;
          cond fl r t f
      | Binary (op, l, r) when is_rel op -> (
          let lt = ty fl l and rt_ = ty fl r in
          match lt, rt_ with
          | _ when lt == TReal || rt_ == TReal ->
              let c = real_compare fl op l r in
              end_ fl (Q.Branch { rel = Q.NE; a = c; b = imm 0L; then_ = t; else_ = f })
          | _ when is_scalar lt && is_scalar rt_ && (match lt with TSet _ -> false | _ -> true) ->
              let a = value fl l in
              let b = value fl r in
              end_ fl (Q.Branch { rel = rel op; a; b; then_ = t; else_ = f })
          | TSet _, TSet _ -> set_compare fl op l r t f
          | _ ->
              (* strings (a Char on either side becomes a one-character string) *)
              let a = string_addr fl l in
              let b = string_addr fl r in
              let c = rt fl Rt.Str_cmp [ tw a; tw b ] in
              end_ fl (Q.Branch { rel = rel op; a = tw c; b = imm 0L; then_ = t; else_ = f }))
      | Binary (In, l, r) -> in_ fl l r t f
      | _ ->
          let x = value fl e in
          end_ fl (Q.Branch { rel = Q.NE; a = x; b = imm 0L; then_ = t; else_ = f }))

(* A set in st's representation: the bits in a register, or the address of 32 bytes. *)
and set_value fl e st =
  let v = value fl e in
  let et = ty fl e in
  match et with
  | TSet _ when is_small_set et <> is_small_set st ->
      if is_small_set st then begin
        (* 32 bytes to a register: elements 0..63 are the first 8 bytes *)
        let d = tmp fl in
        emit fl (Q.Load { dst = d; base = as_temp fl v; off = 0L; width = 8 });
        tw d
      end
      else begin
        (* a register to 32 bytes: the bits are bytes 0..7, little-endian; the rest are empty *)
        let m = temp_slot fl 32 8 "set" in
        rt_proc fl Rt.Memzero [ tw m; imm 32L ];
        emit fl (Q.Store { base = m; off = 0L; src = v; width = 8 });
        tw m
      end
  | _ -> v

(* Compare two sets (=, <>, <=, >=) and branch. *)
and set_compare fl op l r t f =
  let op, l, r = if op = Ge then (Le, r, l) else (op, l, r) in
  let lt = ty fl l and rt' = ty fl r in
  (* a set in memory on either side: compare in memory *)
  let st = if is_small_set lt && not (is_small_set rt') then rt' else lt in
  let a = set_value fl l st in
  let b = set_value fl r st in
  if is_small_set st then begin
    let a, b =
      if op = Le then
        (* a <= b  <=>  a and not b = 0 *)
        (Q.Temp (bin fl Q.AND a (tw (bin fl Q.XOR b (imm (-1L))))), imm 0L)
      else (a, b)
    in
    end_ fl (Q.Branch { rel = (if op = Ne then Q.NE else Q.EQ); a; b; then_ = t; else_ = f })
  end
  else begin
    let k = rt fl (if op = Le then Rt.Set_le else Rt.Set_eq) [ a; b ] in
    end_ fl (Q.Branch { rel = (if op = Ne then Q.EQ else Q.NE); a = tw k; b = imm 0L; then_ = t; else_ = f })
  end

(* x in s, as a branch to [t] or [f]. *)
and in_ fl l r t f =
  let st = ty fl r in
  let r = unaliased fl r in
  let r =
    match r.e with
    | Name _ -> (
        match Hashtbl.find_opt (info fl).refs r.eid with
        | Some (SConst { cvalue = CSet cons; _ }) -> cons
        | _ -> r)
    | _ -> r
  in
  let has x = Hashtbl.mem (info fl).consts x.eid in
  match r.e with
  | SetCons elems when List.for_all (fun (x, y) -> has x && (match y with None -> true | Some y -> has y)) elems ->
      (* a constant constructor: a chain of comparisons, as Turbo Pascal does it *)
      let x = as_temp fl (value fl l) in
      List.iter
        (fun (lo, hi) ->
          let nxt = new_block fl in
          let a = ordinal_value (Hashtbl.find (info fl).consts lo.eid) in
          (match hi with
           | None -> fl.cur.term <- Q.Branch { rel = Q.EQ; a = tw x; b = imm a; then_ = t; else_ = nxt.id }
           | Some hi ->
               let b = ordinal_value (Hashtbl.find (info fl).consts hi.eid) in
               let k = if a <> 0L then Q.Temp (bin fl Q.SUB (tw x) (imm a)) else tw x in
               fl.cur.term <-
                 (if Int64.compare b a >= 0 then
                    Q.Branch { rel = Q.LEU; a = k; b = imm (Int64.sub b a); then_ = t; else_ = nxt.id }
                  else Q.Jump { target = nxt.id }));
          start fl nxt)
        elems;
      end_ fl (Q.Jump { target = f })
  | _ ->
      if is_small_set st then begin
        let s = value fl r in
        let x = as_temp fl (value fl l) in
        let inrange = new_block fl in
        end_ fl (Q.Branch { rel = Q.LTU; a = tw x; b = imm 64L; then_ = inrange.id; else_ = f });
        start fl inrange;
        let bit = bin fl Q.AND (tw (bin fl Q.SHR s (tw x))) (imm 1L) in
        end_ fl (Q.Branch { rel = Q.NE; a = tw bit; b = imm 0L; then_ = t; else_ = f })
      end
      else begin
        let s = value fl r in
        let x = value fl l in
        let k = rt fl Rt.Set_in [ x; s ] in
        end_ fl (Q.Branch { rel = Q.NE; a = tw k; b = imm 0L; then_ = t; else_ = f })
      end

(* Expressions: lowered to a value (a scalar) or an address (an aggregate). *)

(* A scalar's value, or an aggregate's address. *)
and value ?(want_result = true) fl (e : expr) : Q.operand =
  match const_opt fl e, ty_opt fl e with
  | Some (CReal x), Some _ -> real_imm x
  | Some v, Some t ->
      let is_str = match t with TString _ -> true | _ -> false in
      if is_str || (match v with CStr s -> String.length s <> 1 | CInt _ | CReal _ -> false) then begin
        let a = tmp fl in
        let s = const_string v in
        emit fl (Q.Addr { dst = a; sym = string_label fl.ms s });
        Q.Temp a
      end
      else imm (ordinal_value v)
  | _ -> (
      let e = unaliased fl e in
      match e.e with
      | Name n -> (
          let sym = Hashtbl.find (info fl).refs e.eid in
          if Hashtbl.mem (info fl).calls e.eid then call_expr fl e [] want_result
          else
            match sym with
            | SVar v -> read_var fl v
            | SWithField _ -> load_place fl e
            | SConst { cvalue = CSet cons; _ } -> set_cons fl cons
            | _ -> failwith ("unexpected name " ^ n.id))
      | Field _ | Index _ | Deref _ -> load_place fl e
      | Call (_, args, _) -> call_expr fl e args want_result
      | NilLit -> imm 0L
      | Unary (op, x) ->
          let xv = value fl x in
          if op = Neg && ty fl x == TReal then fbin fl Q.FNEG xv      (* -0.0 for 0.0: not 0 - x *)
          else if op = Neg then Q.Temp (bin fl Q.SUB (imm 0L) xv)
          else if op = Pos then xv
          else if (match base_of (ty fl x) with TBool -> true | _ -> false) then Q.Temp (bin fl Q.XOR xv (imm 1L))
          else Q.Temp (bin fl Q.XOR xv (imm (-1L)))
      | Binary (op, l, r) -> binary fl e op l r
      | SetCons _ -> set_cons fl e
      | AddrOf x -> Q.Temp (address fl x)
      | _ -> failwith "cannot lower this expression")

(* The value at a designator's place (an aggregate: its address). *)
and load_place fl (e : expr) : Q.operand =
  let t = ty fl e in
  let b, o = place fl e in
  if not (is_scalar t) then (if o = 0L then Q.Temp b else Q.Temp (bin fl Q.ADD (tw b) (imm o)))
  else begin
    let d = tmp fl in
    emit fl (Q.Load { dst = d; base = b; off = o; width = width t });
    Q.Temp d
  end

(* A condition turned into a value 0 or 1, through two blocks. *)
and as_bool fl (e : expr) : Q.operand =
  let d = tmp fl in
  let bt = new_block fl in
  let bf = new_block fl in
  let join = new_block fl in
  cond fl e bt.id bf.id;
  start fl bt;
  emit fl (Q.Copy { dst = d; src = imm 1L });
  end_to fl join;
  start fl bf;
  emit fl (Q.Copy { dst = d; src = imm 0L });
  jump_to fl join;
  Q.Temp d

(* The value of e as a real: an integer is converted (Turbo Pascal's rule for
   mixed arithmetic, assignments to a real and value arguments). *)
and real_value fl (e : expr) : Q.operand =
  if ty fl e == TReal then value fl e
  else
    match const_opt fl e with
    | Some (CInt v) -> real_imm (Int64.to_float v)
    | _ -> fbin fl Q.I2F (value fl e)

(* 0 or 1, for a comparison with a real on either side. A NaN compares false
   with everything (and <> true); > and >= swap the operands. *)
and real_compare fl op l r : Q.operand =
  let a = real_value fl l in
  let b = real_value fl r in
  let fb o x y = Q.Temp (bin fl o x y) in
  match op with
  | Eq -> fb Q.FEQ a b
  | Ne -> Q.Temp (bin fl Q.XOR (fb Q.FEQ a b) (imm 1L))
  | Lt -> fb Q.FLT a b
  | Le -> fb Q.FLE a b
  | Gt -> fb Q.FLT b a
  | _ -> fb Q.FLE b a

(* x, its width and its decimals for SysReal's WriteReal and StrReal: no
   width is 17, no decimals -1 (scientific notation). *)
and real_format fl (a : arg) : Q.operand list =
  let w = match a.width with Some w -> value fl w | None -> imm 17L in
  let d = match a.decimals with Some d -> value fl d | None -> imm (-1L) in
  [ real_value fl a.aexpr; w; d ]

(* Trunc: run-time error 207 unless -2^63 <= x < 2^63 (a NaN fails both). *)
and trunc fl x : Q.operand =
  let lo = bin fl Q.FLE (real_imm (-.two_to_63)) x in
  emit fl (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw lo; b = imm 0L });
  let hi = bin fl Q.FLT x (real_imm two_to_63) in
  emit fl (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw hi; b = imm 0L });
  fbin fl Q.F2I x

(* Sqrt(-0.0) is -0.0; a negative or a NaN: run-time error 207. *)
and sqrt fl x : Q.operand =
  let ok = bin fl Q.FLE (imm 0L) x in
  emit fl (Q.Check { code = invalid_float_operation; rel = Q.NE; a = tw ok; b = imm 0L });
  fbin fl Q.FSQRT x

(* A real function of SysReal (Sin, Exp, Round, ...) applied to x. *)
and lib_function fl (fn : Sysreal.t) x : Q.operand =
  match lib fl fn [ x ] with
  | Some d -> tw d
  | None -> assert false

(* A binary operator's value: Boolean results that need branches go through
   [as_bool]; strings and sets in memory use the runtime. *)
and binary fl e op l r : Q.operand =
  let lt = ty fl l and rt_ = ty fl r in
  let rest = ty fl e in
  let scalar_cmp = is_scalar lt && is_scalar rt_ && (match lt with TSet _ -> false | _ -> true) in
  if (match base_of rest with TBool -> true | _ -> false)
     && (List.mem op [ And; Or; In ] || (is_rel op && not scalar_cmp))
  then as_bool fl e
  else if is_rel op && (lt == TReal || rt_ == TReal) then real_compare fl op l r
  else if is_rel op then begin
    let a = value fl l in
    let b = value fl r in
    Q.Temp (bin fl (rel op) a b)
  end
  else
    match rest with
    | TReal ->
        let fop = match op with Add -> Q.FADD | Sub -> Q.FSUB | Mul -> Q.FMUL | _ -> Q.FDIV in
        let a = real_value fl l in
        let b = real_value fl r in
        Q.Temp (bin fl fop a b)
    | TString _ ->
        let a = string_addr fl l in
        let b = string_addr fl r in
        let dst = temp_slot fl 256 1 "concat" in
        rt_proc fl Rt.Str_concat [ tw dst; tw a; tw b ];
        Q.Temp dst
    | TSet _ ->
        let a = set_value fl l rest in
        let b = set_value fl r rest in
        if is_small_set rest then begin
          (* union is or, intersection is and, difference is "and not" *)
          if op = Add then Q.Temp (bin fl Q.OR a b)
          else if op = Mul then Q.Temp (bin fl Q.AND a b)
          else Q.Temp (bin fl Q.AND a (tw (bin fl Q.XOR b (imm (-1L)))))
        end
        else begin
          let dst = temp_slot fl 32 8 "set" in
          let routine = match op with Add -> Rt.Set_union | Mul -> Rt.Set_inter | _ -> Rt.Set_diff in
          rt_proc fl routine [ tw dst; a; b ];
          Q.Temp dst
        end
    | _ ->
        let a = value fl l in
        let b = value fl r in
        if op = Div || op = Mod then begin
          emit fl (Q.Check { code = division_by_zero; rel = Q.NE; a = b; b = imm 0L });
          Q.Temp (bin fl (if op = Div then Q.DIV else Q.REM) a b)
        end
        else Q.Temp (bin fl (arith op) a b)

(* A set constructor: in a register, the or of one mask per element or
   range; in memory, a cleared set with each range added by the runtime. *)
and set_cons fl (e : expr) : Q.operand =
  let st = Hashtbl.find (info fl).set_ctx e.eid in
  let elems = match e.e with SetCons el -> el | _ -> assert false in
  if is_small_set st then begin
    List.fold_left
      (fun acc (lo, hi) ->
        let a = value fl lo in
        let m =
          match hi with
          | None ->
              let one = match a with Q.Imm _ -> imm 1L | _ -> tw (bin fl Q.LTU a (imm 64L)) in
              bin fl Q.SHL one a
          | Some hi -> (
              let b = value fl hi in
              match a, b with
              | Q.Imm _, Q.Imm _ ->
                  let x = bin fl Q.SHL (imm (-1L)) a in
                  let y = bin fl Q.SHR (imm (-1L)) (tw (bin fl Q.SUB (imm 63L) b)) in
                  bin fl Q.AND (tw x) (tw y)
              | _ -> small_range fl a b)
        in
        Q.Temp (bin fl Q.OR acc (tw m)))
      (imm 0L) elems
  end
  else begin
    let dst = temp_slot fl 32 8 "set" in
    rt_proc fl Rt.Memzero [ tw dst; imm 32L ];
    List.iter
      (fun (lo, hi) ->
        let a = value fl lo in
        match hi with
        | None -> rt_proc fl Rt.Set_range [ tw dst; a; a ]
        | Some hi ->
            let b = value fl hi in
            rt_proc fl Rt.Set_range [ tw dst; a; b ])
      elems;
    Q.Temp dst
  end

(* The bits of a..b clamped to 0..63:
     a2 := a; if a2 < 0 then a2 := 0;  b2 := b; if b2 > 63 then b2 := 63;
     m := 0; if a2 <= b2 then m := (-1 shl a2) and (-1 shr (63 - b2)) *)
and small_range fl a b : Q.temp =
  let clamp x rel edge =
    let d = tmp fl in
    emit fl (Q.Copy { dst = d; src = x });
    let fix = new_block fl in
    let join = new_block fl in
    fl.cur.term <- Q.Branch { rel; a = tw d; b = imm edge; then_ = fix.id; else_ = join.id };
    start fl fix;
    emit fl (Q.Copy { dst = d; src = imm edge });
    jump_to fl join;
    d
  in
  let a2 = clamp a Q.LT 0L in
  let b2 = clamp b Q.GT 63L in
  let m = tmp fl in
  emit fl (Q.Copy { dst = m; src = imm 0L });
  let some = new_block fl in
  let join = new_block fl in
  fl.cur.term <- Q.Branch { rel = Q.LE; a = tw a2; b = tw b2; then_ = some.id; else_ = join.id };
  start fl some;
  let x = bin fl Q.SHL (imm (-1L)) (tw a2) in
  let y = bin fl Q.SHR (imm (-1L)) (tw (bin fl Q.SUB (imm 63L) (tw b2))) in
  emit fl (Q.Bin { dst = m; op = Q.AND; a = tw x; b = tw y });
  jump_to fl join;
  m

(* The address of a string value (a Char is made a one-character string). *)
and string_addr fl (e : expr) : Q.temp =
  match ty fl e with
  | TString _ -> as_temp fl (value fl e)
  | _ ->
      (* a Char where a string is wanted: a one-character string in the frame *)
      let c = value fl e in
      let d = temp_slot fl 2 1 "char" in
      emit fl (Q.Store { base = d; off = 0L; src = imm 1L; width = 1 });
      emit fl (Q.Store { base = d; off = 1L; src = c; width = 1 });
      d

(* Calls of routines and builtins. *)

(* A call of a routine: a string result goes to a frame slot whose address
   is the hidden first argument; a nested routine gets its static link. *)
and call_expr fl (e : expr) (args : arg list) want_result : Q.operand =
  ignore want_result;
  match Hashtbl.find (info fl).calls e.eid with
  | CBuiltin name -> builtin fl e name args
  | CRoutine r ->
      let rc = call_rcheck e in
      (* the caller provides the buffer for a string result, as a hidden first argument *)
      let result = if returns_string r then Some (temp_slot fl 256 1 "result") else None in
      let rec arguments args params =
        match args, params with
        | a :: ar, p :: pr ->
            let v = argument fl a p rc in
            v :: arguments ar pr
        | _ -> []
      in
      let argv = List.map tw (Option.to_list result) @ arguments args r.params in
      (let a, res = signature r in sign fl.ms r.label a res);
      let link = if has_link r then Some (static_link fl r) else None in
      match result with
      | Some res ->
          ignore (call fl ~result:false ?link r.label argv);
          tw res
      | None -> (
          match call fl ~result:(r.result_ty <> None) ?link r.label argv with
          | Some d -> tw d
          | None -> imm 0L)

(* {$R+} was in force at the call's "(". *)
and call_rcheck (e : expr) = match e.e with Call (_, _, rc) -> rc | _ -> false

(* The operand passed for parameter p: an address for a var parameter or an
   aggregate, a value otherwise. Under {$R+} (rc) a value for a subrange or
   enumeration is checked, as in an assignment. *)
and argument fl (a : arg) (p : var_sym) rc : Q.operand =
  if p.vmode = Var then tw (address fl a.aexpr)
  else if is_string p.vty then begin
    match p.vmode, p.vty with
    | Const, TString { maxlen } -> tw (const_string_arg fl a.aexpr maxlen)
    | _ -> tw (string_addr fl a.aexpr)
  end
  else if (match p.vty with TSet _ -> true | _ -> false) then begin
    let v = set_value fl a.aexpr p.vty in
    if is_small_set p.vty then v else tw (as_temp fl v)
  end
  else if not (is_scalar p.vty) then tw (as_temp fl (value fl a.aexpr))
  else if p.vty == TReal then real_value fl a.aexpr
  else begin
    let v = value fl a.aexpr in
    if rc then range_check fl v p.vty;
    if width p.vty = 1 && size_of (ty fl a.aexpr) <> 1 then
      (* passing a value parameter is an assignment: a wider value wraps to the byte *)
      match v with
      | Q.Imm n -> imm (Int64.logand n 255L)
      | v -> tw (bin fl Q.AND v (imm 255L))
    else v
  end

(* The address passed for a const string parameter of maximum length n.
   const means a value parameter, so the callee must see n + 1 bytes of its
   own, cut to n characters and defined up to s[n]: a constant is put in the
   read-only data padded with zeros; a string variable of maximum length n
   is passed by address; any other is copied into a zeroed slot. A var string
   parameter is copied too: its type's maximum length is only a lower bound,
   as a longer string may be passed for it. *)
and const_string_arg fl (e : expr) n : Q.temp =
  match const_opt fl e with
  | Some ((CStr _ | CInt _) as v) ->
      let s = const_string v in
      let s = if String.length s > n then String.sub s 0 n else s in
      let a = tmp fl in
      emit fl (Q.Addr { dst = a; sym = string_label ~size:(n + 1) fl.ms s });
      a
  | _ ->
      let src = string_addr fl e in
      let m = match ty fl e with TString { maxlen } -> maxlen | _ -> 1 in
      if m = n && not (var_string_param fl e) then src
      else begin
        let d = temp_slot fl (n + 1) 1 "const" in
        rt_proc fl Rt.Memzero [ tw d; imm_i (n + 1) ];
        rt_proc fl Rt.Str_assign [ tw d; imm_i n; tw src ];
        d
      end

(* Is e a var string parameter? It may hold more characters than its type's
   maximum length (Semant.same_for_var lets a longer string pass). *)
and var_string_param fl (e : expr) =
  let e = unaliased fl e in
  match e.e with
  | Name _ -> (
      match Hashtbl.find_opt (info fl).refs e.eid with
      | Some (SVar v) -> v.vkind = Param && v.vmode = Var
      | _ -> false)
  | _ -> false

(* A nested routine gets the frame of its parent as the static link. *)
and static_link fl (r : routine_sym) : Q.operand =
  let parent = match r.parent with Some p -> p | None -> assert false in
  match frame_of fl parent.level with
  | Some fp -> tw fp
  | None ->
      let fp = tmp fl in
      emit fl (Q.FrameAddr { dst = fp; slot = None; base = None });
      tw fp

(* A call of a builtin: Write and Read become calls of the runtime, one per
   argument; the arithmetic ones become Quad instructions.  A procedure gives
   Imm 0. *)
and builtin fl (e : expr) (name : Builtin.t) (args : arg list) : Q.operand =
  if Builtin.is_procedure name then begin
    builtin_procedure fl name args (call_rcheck e);
    imm 0L
  end
  else builtin_function fl e name args

(* Write, Read, Inc, Break, Exit, Halt, New, Str, ...: called for their effect;
   rc: {$R+} was in force at the call *)
and builtin_procedure fl (name : Builtin.t) (args : arg list) rc : unit =
  let first_arg = match args with a :: _ -> Some a.aexpr | [] -> None in
  let first () = match first_arg with Some x -> x | None -> assert false in
  let argn k = (List.nth args k).aexpr in
  match name with
  | Write | Writeln ->
      write fl args;
      if name = Writeln then rt_proc fl Rt.Writeln []
  | Read | Readln ->
      read fl args rc;
      if name = Readln then rt_proc fl Rt.Readln []
  | Inc | Dec ->
      let step = if List.length args = 2 then value fl (argn 1) else imm 1L in
      increment fl (first ()) (if name = Inc then Q.ADD else Q.SUB) step
  | Break | Continue ->
      let brk, cont = List.hd fl.loops in
      end_ fl (Q.Jump { target = (if name = Break then brk else cont) })
  | Exit ->
      end_ fl (Q.Jump { target = fl.exit.id })
  | Runerror ->
      (* a check that always fails: the code is a constant (semant) *)
      let code = match const_opt fl (first ()) with Some (CInt c) -> Int64.to_int c | _ -> assert false in
      emit fl (Q.Check { code; rel = Q.NE; a = imm 0L; b = imm 0L })
  | Halt ->
      let v = match first_arg with Some x -> value fl x | None -> imm 0L in
      rt_proc fl Rt.Halt [ v ]
  | New -> (
      let x = first () in
      match ty fl x with
      | TPointer { target = Some tt; _ } as pt ->
          let p = rt fl Rt.New [ imm_i (size_of tt) ] in
          store fl x (tw p) pt
      | _ -> assert false)
  | Dispose -> ()
  | Str -> (
      let x = first () in
      match ty fl (argn 1) with
      | TString { maxlen } ->
          let ad () = address fl (argn 1) in
          if ty fl x == TReal then begin
            (* the format before the string's address, as Python evaluates them *)
            let format = real_format fl (List.hd args) in
            ignore (lib fl Str_real (format @ [ tw (ad ()); imm_i maxlen ]))
          end
          else begin
            (* the width first, as in Write *)
            let w = match (List.hd args).width with Some w -> value fl w | None -> imm 0L in
            let v = value fl x in
            rt_proc fl Rt.Int_str [ v; tw (ad ()); imm_i maxlen; w ]
          end
      | _ -> assert false)
  | _ -> assert false

(* Ord, Chr, Abs, Sqrt, Length, Copy, ...: called for their value *)
and builtin_function fl (e : expr) (name : Builtin.t) (args : arg list) : Q.operand =
  let first_arg = match args with a :: _ -> Some a.aexpr | [] -> None in
  let first () = match first_arg with Some x -> x | None -> assert false in
  let argn k = (List.nth args k).aexpr in
  match name with
  | Realbits -> fbin fl Q.F2B (real_value fl (first ()))
  | Bitsreal -> fbin fl Q.B2F (value fl (first ()))
  | (Chr | Cast) when size_of (ty fl e) = 1 && size_of (ty fl (first ())) <> 1 -> (
      (* Chr, Byte(...), Char(...): a wider value wraps to the byte, as when folded *)
      match value fl (first ()) with
      | Q.Imm n -> imm (Int64.logand n 255L)
      | v -> tw (bin fl Q.AND v (imm 255L)))
  | Ord | Chr | Cast -> value fl (first ())
  | Succ | Pred ->
      let op = if name = Succ then Q.ADD else Q.SUB in
      tw (bin fl op (value fl (first ())) (imm 1L))
  | Abs when ty fl (first ()) == TReal -> fbin fl Q.FABS (value fl (first ()))
  | Sqr when ty fl (first ()) == TReal ->
      let v = as_temp fl (value fl (first ())) in
      tw (bin fl Q.FMUL (tw v) (tw v))
  | Sqrt -> sqrt fl (real_value fl (first ()))
  | Trunc -> trunc fl (real_value fl (first ()))
  | Sin | Cos | Arctan | Exp | Ln | Round | Int | Frac ->
      lib_function fl (Sysreal.of_builtin name) (real_value fl (first ()))
  | Abs ->
      (* |v| = (v xor s) - s, where s = v >> 63 is 0 or -1 *)
      let v = value fl (first ()) in
      let s = bin fl Q.SAR v (imm 63L) in
      tw (bin fl Q.SUB (tw (bin fl Q.XOR v (tw s))) (tw s))
  | Sqr ->
      let v = as_temp fl (value fl (first ())) in
      tw (bin fl Q.MUL (tw v) (tw v))
  | Odd -> tw (bin fl Q.AND (value fl (first ())) (imm 1L))
  | Upcase ->
      let v = value fl (first ()) in
      tw (rt fl Rt.Upcase [ v ])
  | Length -> (
      let x = first () in
      match ty fl x with
      | TString _ ->
          let d = tmp fl in
          let a = string_addr fl x in
          emit fl (Q.Load { dst = d; base = a; off = 0L; width = 1 });
          tw d
      | _ -> imm 1L)
  | Copy ->
      let x = first () in
      let dst = temp_slot fl 256 1 "copy" in
      let s = string_addr fl x in
      let p = value fl (argn 1) in
      let n = value fl (argn 2) in
      rt_proc fl Rt.Str_copy [ tw dst; tw s; p; n ];
      tw dst
  | Pos ->
      let a = string_addr fl (first ()) in
      let b = string_addr fl (argn 1) in
      tw (rt fl Rt.Str_pos [ tw a; tw b ])
  | _ -> raise (Source.error e.epos (Printf.sprintf "builtin %s not lowered" (Builtin.to_string name)))

(* Write each argument with the runtime routine for its type. *)
and write fl (args : arg list) =
  List.iter
    (fun a ->
      let t = ty fl a.aexpr in
      if t == TReal then ignore (lib fl Write_real (real_format fl a))
      else begin
        let w = match a.width with Some w -> value fl w | None -> imm 0L in
        match t with
        | TString _ ->
            let s = string_addr fl a.aexpr in
            rt_proc fl Rt.Write_str [ tw s; w ]
        | _ ->
            let routine =
              match base_of t with
              | TChar -> Rt.Write_char
              | TBool -> Rt.Write_bool
              | _ -> Rt.Write_int
            in
            let v = value fl a.aexpr in
            rt_proc fl routine [ v; w ]
      end)
    args

(* Read each argument: a string, a Char or an integer; under {$R+} (rc) a
   value for a subrange is checked, as in an assignment. *)
and read fl (args : arg list) rc =
  List.iter
    (fun a ->
      let t = ty fl a.aexpr in
      match t with
      | TString { maxlen } ->
          let ad = address fl a.aexpr in
          rt_proc fl Rt.Read_str [ tw ad; imm_i maxlen ]
      | _ ->
          let routine = match base_of t with TChar -> Rt.Read_char | _ -> Rt.Read_int in
          let v = rt fl routine [] in
          if rc then range_check fl (tw v) t;
          store fl a.aexpr (tw v) t)
    args

(* Inc and Dec: x := x op step, loading and storing x once if it is in memory. *)
and increment fl (x : expr) op step =
  let t = ty fl x in
  match is_reg fl x with
  | Some r -> store fl x (tw (bin fl op (tw r) step)) t
  | None ->
      let b, o = place fl x in
      let old = tmp fl in
      emit fl (Q.Load { dst = old; base = b; off = o; width = width t });
      let nv = bin fl op (tw old) step in
      emit fl (Q.Store { base = b; off = o; src = tw nv; width = width t })

(* Statements. *)

let rec stmt fl (s : stmt) =
  match s.s with
  | Assign (tgt, v, rc) -> assign fl tgt v rc
  | CallStmt c -> ignore (value ~want_result:false fl c)
  | Compound ss -> List.iter (stmt fl) ss
  | If (c, th, el) -> (
      let bt = new_block fl in
      let join = new_block fl in
      let bf = match el with Some _ -> new_block fl | None -> join in
      cond fl c bt.id bf.id;
      start fl bt;
      stmt fl th;
      match el with
      | None -> jump_to fl join
      | Some el ->
          end_to fl join;
          start fl bf;
          stmt fl el;
          jump_to fl join)
  | While (c, b) ->
      let test = new_block fl in
      let body = new_block fl in
      let done_ = new_block fl in
      jump_to fl test;
      cond fl c body.id done_.id;
      start fl body;
      fl.loops <- (done_.id, test.id) :: fl.loops;
      stmt fl b;
      fl.loops <- List.tl fl.loops;
      jump_to fl test;
      start fl done_
  | Repeat (b, c) ->
      let body = new_block fl in
      let test = new_block fl in
      let done_ = new_block fl in
      jump_to fl body;
      fl.loops <- (done_.id, test.id) :: fl.loops;
      List.iter (stmt fl) b;
      fl.loops <- List.tl fl.loops;
      jump_to fl test;
      cond fl c done_.id body.id;
      start fl done_
  | For (var, lo, hi, down, body) -> for_ fl s var lo hi down body
  | Case (e, arms, el) -> case fl e arms el
  | With (recs, b) ->
      (* The record is found once: in `with p^ do`, p may change in the body. *)
      List.iteri
        (fun k r ->
          let a = address fl r in
          let d = tmp fl in
          emit fl (Q.Copy { dst = d; src = tw a });
          Hashtbl.replace fl.withs (s.sid, k) d)
        recs;
      stmt fl b
  | Empty -> ()

(* target := v: strings are copied by the runtime, other aggregates by copy_block. *)
and assign fl tgt v rc =
  let tt = ty fl tgt in
  match tt with
  | TString { maxlen } ->
      let src = string_addr fl v in
      let a = address fl tgt in
      rt_proc fl Rt.Str_assign [ tw a; imm_i maxlen; tw src ]
  | _ when is_scalar tt ->
      let x = (match tt with TSet _ -> set_value fl v tt | TReal -> real_value fl v | _ -> value fl v) in
      if rc then range_check fl x tt;
      store fl tgt x tt
  | _ ->
      let src = as_temp fl (match tt with TSet _ -> set_value fl v tt | _ -> value fl v) in
      let a = address fl tgt in
      copy_block fl a src tt

(* for v := lo to hi do body, as
     v := lo; if v > hi then goto done;
     body: <body>;  step: if v = hi then goto done;  incr: v := v + 1; goto body
   so that v never passes hi (no overflow at the type's last value). *)
and for_ fl s var lo hi down body =
  let v = Hashtbl.find (info fl).for_vars s.sid in
  let lo = value fl lo in
  let hi_e = hi in
  let hi = value fl hi in
  let hi =
    match hi with
    | _ when width v.vty = 1 && size_of (ty fl hi_e) <> 1 -> (
        (* The bound is converted to the control variable's type, as Turbo Pascal does. *)
        match hi with
        | Q.Imm n -> imm (Int64.logand n 255L)
        | _ -> tw (bin fl Q.AND hi (imm 255L)))
    | Q.Temp t ->
        (* the bound is evaluated once *)
        let d = tmp fl in
        emit fl (Q.Copy { dst = d; src = Q.Temp t });
        Q.Temp d
    | _ -> hi
  in
  store fl var lo v.vty;
  let bbody = new_block fl in
  let step = new_block fl in
  let incr = new_block fl in
  let done_ = new_block fl in
  let i = value fl var in
  fl.cur.term <- Q.Branch { rel = (if down then Q.LT else Q.GT); a = i; b = hi; then_ = done_.id; else_ = bbody.id };
  start fl bbody;
  fl.loops <- (done_.id, step.id) :: fl.loops;
  stmt fl body;
  fl.loops <- List.tl fl.loops;
  jump_to fl step;
  let i = value fl var in
  fl.cur.term <- Q.Branch { rel = Q.EQ; a = i; b = hi; then_ = done_.id; else_ = incr.id };
  start fl incr;
  store fl var (tw (bin fl (if down then Q.SUB else Q.ADD) i (imm 1L))) v.vty;
  fl.cur.term <- Q.Jump { target = bbody.id };
  start fl done_

(* case: for each arm, a test per label (a range is one unsigned compare)
   that jumps to the arm's body or to the next test; then the else part. *)
and case fl e arms el =
  let sel = as_temp fl (value fl e) in
  let done_ = new_block fl in
  List.iter
    (fun arm ->
      let body = new_block fl in
      let nxt = new_block fl in
      let n = List.length arm.labels in
      List.iteri
        (fun k (lo, hi) ->
          let miss = if k = n - 1 then nxt else new_block fl in
          let a = ordinal_value (Hashtbl.find (info fl).consts lo.eid) in
          (match hi with
           | None -> fl.cur.term <- Q.Branch { rel = Q.EQ; a = tw sel; b = imm a; then_ = body.id; else_ = miss.id }
           | Some hi ->
               let b = ordinal_value (Hashtbl.find (info fl).consts hi.eid) in
               let t = if a <> 0L then Q.Temp (bin fl Q.SUB (tw sel) (imm a)) else tw sel in
               fl.cur.term <- Q.Branch { rel = Q.LEU; a = t; b = imm (Int64.sub b a); then_ = body.id; else_ = miss.id });
          start fl miss)
        arm.labels;
      start fl body;
      stmt fl arm.body;
      fl.cur.term <- Q.Jump { target = done_.id };
      start fl nxt)
    arms;
  (match el with Some ss -> List.iter (stmt fl) ss | None -> ());
  jump_to fl done_

(* Whole routines: entry, parameters, body and exit. *)

(* The start of sable_main or U$init (appendix B §1.6):
     if U$inited <> 0 then return;  U$inited := 1;     (U$init only)
     V$init for each unit V in uses, in the order written *)
let init_units fl =
  let i = info fl in
  if i.unit <> "" then begin
    let flag = tmp fl in
    emit fl (Q.Addr { dst = flag; sym = i.unit ^ "$.inited" });
    let done_ = tmp fl in
    emit fl (Q.Load { dst = done_; base = flag; off = 0L; width = 1 });
    let first = new_block fl in
    fl.cur.term <- Q.Branch { rel = Q.NE; a = tw done_; b = imm 0L; then_ = fl.exit.id; else_ = first.id };
    start fl first;
    emit fl (Q.Store { base = flag; off = 0L; src = imm 1L; width = 1 })
  end;
  List.iter (fun label -> ignore (call fl ~result:false label [])) i.inits

(* Each parameter arrives in a temp; one that escapes is stored in its frame
   slot (a value aggregate is copied there), and the others stay in temps. *)
let bind_params fl =
  let ms = fl.ms and r = fl.r and f = fl.f in
  List.iter
    (fun (p : var_sym) ->
      let pt = tmp fl in
      f.params <- f.params @ [ pt ];
      if is_ref p then begin
        match Hashtbl.find_opt ms.var_slot p.vid with
        | Some s ->
            let a = slot_addr fl s in
            emit fl (Q.Store { base = a; off = 0L; src = tw pt; width = 8 });
            Hashtbl.replace fl.loc p.vid (Ref (Frame (s, r.level)))
        | None -> Hashtbl.replace fl.loc p.vid (Ref (Reg pt))
      end
      else
        match Hashtbl.find_opt ms.var_slot p.vid with
        | Some s ->
            Hashtbl.replace fl.loc p.vid (Frame (s, r.level));
            let dst = slot_addr fl s in
            if is_scalar p.vty then emit fl (Q.Store { base = dst; off = 0L; src = tw pt; width = width p.vty })
            else (
              match p.vty with
              | TString { maxlen } -> rt_proc fl Rt.Str_assign [ tw dst; imm_i maxlen; tw pt ]
              | _ -> copy_block fl dst pt p.vty)
        | None -> Hashtbl.replace fl.loc p.vid (Reg pt))
    r.params

(* Locals start as zero (a Sable rule), in a temp, a frame slot or static data.
   A string function's result is the caller's buffer, which starts empty. *)
let init_locals fl =
  let ms = fl.ms and r = fl.r in
  let locals = r.locals @ (match r.result_var with Some v -> [ v ] | None -> []) in
  List.iter
    (fun (v : var_sym) ->
      if v.vkind = Result && returns_string r then begin
        let s = Hashtbl.find ms.var_slot v.vid in
        let rp = match fl.result_ptr with Some p -> p | None -> assert false in
        let a = slot_addr fl s in
        emit fl (Q.Store { base = a; off = 0L; src = tw rp; width = 8 });
        Hashtbl.replace fl.loc v.vid (Ref (Frame (s, r.level)));
        (* the caller's buffer starts as the empty string *)
        emit fl (Q.Store { base = rp; off = 0L; src = imm 0L; width = 1 })
      end
      else if r.level = 0 && v.escapes then Hashtbl.replace fl.loc v.vid (Global (global_label v))
      else
        match Hashtbl.find_opt ms.var_slot v.vid with
        | Some s ->
            Hashtbl.replace fl.loc v.vid (Frame (s, r.level));
            let a = slot_addr fl s in
            if size_of v.vty <= 8 && is_scalar v.vty then
              emit fl (Q.Store { base = a; off = 0L; src = imm 0L; width = width v.vty })
            else (
              match inline_words v.vty with
              | Some n ->
                  for k = 0 to n - 1 do
                    emit fl (Q.Store { base = a; off = Int64.of_int (8 * k); src = imm 0L; width = 8 })
                  done
              | None -> rt_proc fl Rt.Memzero [ tw a; imm_i (size_of v.vty) ])
        | None ->
            let t = tmp fl in
            Hashtbl.replace fl.loc v.vid (Reg t);
            emit fl (Q.Copy { dst = t; src = imm 0L })   (* locals start as zero (a Sable rule) *))
    locals

(* Lower one routine to a Quad function: the entry (static link, parameters,
   locals, unit initialisation), the body, and the exit block that returns. *)
let run ms (r : routine_sym) : Q.function_ =
  (* with reals, temps 32..63 are the floating-point registers (doc/23-real.md) *)
  let fregs = ms.info.reals in
  let first_temp = if fregs then 64 else 32 in
  let f = Q.mk_function ~fregs ~name:r.label ~params:[] ~entry:0 ~next_temp:first_temp ~next_block:0 () in
  let cur = Q.new_block f in
  f.entry <- cur.id;
  let exit = Q.new_block f in
  let fl =
    { ms; r; f; cur; bodies = Hashtbl.create 64; loc = Hashtbl.create 32; loops = []; exit;
      withs = Hashtbl.create 8; result_ptr = None }
  in

  (* the frame slots this routine owns *)
  List.iter
    (fun (s, owner) -> if owner == r then Ordered_table.replace f.slots s (Hashtbl.find ms.slots s))
    (List.rev ms.slot_owner);

  (* the static link arrives in a temp; nested routines find it in a slot *)
  if has_link r then begin
    let l = tmp fl in
    f.link <- Some l;
    match Hashtbl.find_opt ms.link_slot r.rid with
    | Some s ->
        let a = slot_addr fl s in
        emit fl (Q.Store { base = a; off = 0L; src = tw l; width = 8 })
    | None -> ()
  end;

  (* a string function's hidden first parameter: where the result goes *)
  if returns_string r then begin
    let p = tmp fl in
    fl.result_ptr <- Some p;
    f.params <- f.params @ [ p ]
  end;
  bind_params fl;
  init_locals fl;
  List.iter (fun g -> Hashtbl.replace fl.loc g.vid (Global (global_label g))) ms.info.globals;
  (match ms.info.main with Some m when m == r -> init_units fl | _ -> ());

  (match r.body with Some b -> stmt fl b | None -> assert false);
  jump_to fl exit;

  (* a function returns its result variable *)
  (match r.result_var with
   | Some rv when not (returns_string r) -> exit.term <- Q.Ret { value = Some (read_var fl rv) }
   | _ -> exit.term <- Q.Ret { value = None });

  (* the bodies were collected reversed *)
  List.iter
    (fun (b : Q.block) ->
      match Hashtbl.find_opt fl.bodies b.id with Some l -> b.body <- List.rev l | None -> ())
    (Q.blocks f);
  f

(* The module: every routine and the global data. *)

type lowered = { m : Q.module_; exports : string list }

(* A frame slot or a data label for every variable that lives in memory, and
   a slot for the static link of each routine that has nested ones; then the
   typed constants as initialised data. *)
let allocate_storage ms =
  let info = ms.info in
  List.iter
    (fun (r : routine_sym) ->
      List.iter
        (fun (v : var_sym) ->
          if v.vkind = Param && is_ref v then begin
            if v.escapes then Hashtbl.replace ms.var_slot v.vid (new_slot ms r 8 8 v.vname)
          end
          else if r.level = 0 then begin
            if v.escapes then
              add_data ms
                { Q.label = global_label v; dsize = size_of v.vty; dalign = max (align_of v.vty) 8; init = None;
                  readonly = false }
          end
          else if v.escapes || (v.vkind = Result && returns_string r) then begin
            if v.vkind = Result && returns_string r then Hashtbl.replace ms.var_slot v.vid (new_slot ms r 8 8 "result")
            else Hashtbl.replace ms.var_slot v.vid (new_slot ms r (size_of v.vty) (align_of v.vty) v.vname)
          end)
        (r.locals @ r.params @ (match r.result_var with Some v -> [ v ] | None -> []));
      if has_link r && r.nested <> [] then Hashtbl.replace ms.link_slot r.rid (new_slot ms r 8 8 "link"))
    info.routines;
  List.iter
    (fun (v : var_sym) ->
      let init = match v.vinit with Some i -> i | None -> assert false in
      add_data ms
        { Q.label = global_label v; dsize = size_of v.vty; dalign = max (align_of v.vty) 8;
          init = Some (encode_init info init v.vty); readonly = false })
    info.globals

(* Lower a checked module: storage for the escaping variables and typed
   constants first, then one function per routine. *)
let lower_ex (info : info) : lowered =
  let ms =
    { info; data = []; strings = Hashtbl.create 16; nstrings = 0; slots = Hashtbl.create 32; slot_owner = [];
      var_slot = Hashtbl.create 32; link_slot = Hashtbl.create 8; next_slot = 1;
      prefix = (if info.unit <> "" then info.unit ^ "$" else ""); fsig = [] }
  in
  (* Every escaping variable gets its storage before any routine is lowered,
     because nested routines must know the slots of their parents. *)
  allocate_storage ms;
  let main = match info.main with Some m -> m | None -> assert false in
  let exports =
    if info.unit <> "" then begin
      (* the one-byte flag that makes U$init run once (appendix B §1.6) *)
      add_data ms { Q.label = info.unit ^ "$.inited"; dsize = 1; dalign = 1; init = None; readonly = false };
      main.label
      :: List.map (function ExRoutine r -> r.label | ExVar v -> global_label v) info.exports
    end
    else []
  in
  List.iter (fun r -> let a, res = signature r in sign ms r.label a res) info.routines;
  let funcs = List.map (run ms) info.routines in
  { m = { Q.functions = funcs; data = List.rev ms.data; main = main.label; exports; fsig = ms.fsig }; exports }

let lower info = (lower_ex info).m
