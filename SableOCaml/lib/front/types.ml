(* Pascal types, their sizes, and assignment compatibility.

   Python counterpart: Sable/sable/types.py.
   Book: Sable/doc/02-semant.md.

   Python compares types by identity, which is Turbo Pascal's name
   equivalence: two array types declared separately are different types even
   if they look the same. Here a type is an OCaml value and identity is
   physical equality [==]: every constructed type is a fresh heap block, and
   the predefined scalar types are constant constructors (singletons). *)

let int_min = Int64.min_int
let int_max = Int64.max_int

type ty =
  | TInt
  | TBool
  | TChar
  | TReal                 (* IEEE 754 binary64 *)
  | TNil
  | TError                (* the type of an expression that already had an error *)
  | TEnum of { ename : string; members : string list }
  | TSub of { base : ty; lo : int64; hi : int64; sname : string }
  | TArray of { index : ty; elem : ty; aname : string }
  | TRecord of { mutable fields : (string * (int * ty)) list; mutable size : int; rname : string;
                mutable ralign : int }
      (* ralign: the largest alignment of a field, kept (computed from the
         fields at each use, records of records took time exponential in
         their nesting) *)
  | TSet of { sbase : ty; setname : string }
  | TPointer of { mutable target : ty option; pname : string }   (* None until resolved *)
  | TString of { maxlen : int }

let byte = TSub { base = TInt; lo = 0L; hi = 255L; sname = "Byte" }
let string255 = TString { maxlen = 255 }

let is_ordinal = function TInt | TBool | TChar | TEnum _ | TSub _ -> true | _ -> false

let rec base_of = function TSub { base; _ } -> base_of base | t -> t

(* Python raises TypeError on a type that is not ordinal; that is a crash
   there, and (0, 0) here (as in the Lean port). *)
let bounds = function
  | TInt -> (int_min, int_max)
  | TBool -> (0L, 1L)
  | TChar -> (0L, 255L)
  | TEnum { members; _ } -> (0L, Int64.of_int (List.length members - 1))
  | TSub { lo; hi; _ } -> (lo, hi)
  | _ -> (0L, 0L)

let is_small_set = function
  | TSet { sbase; _ } ->
      let lo, hi = bounds sbase in
      Int64.compare lo 0L >= 0 && Int64.compare hi 63L <= 0
  | _ -> false

let is_scalar t =
  match t with
  | TSet _ -> is_small_set t
  | TReal | TPointer _ | TNil | TError -> true
  | _ -> is_ordinal t

let rec size_of t =
  match t with
  | TInt | TReal | TPointer _ | TNil | TError -> 8
  | TBool | TChar -> 1
  | TEnum { members; _ } -> if List.length members <= 256 then 1 else 8
  | TSub { lo; hi; _ } -> if Int64.compare lo 0L >= 0 && Int64.compare hi 255L <= 0 then 1 else 8
  | TSet _ -> if is_small_set t then 8 else 32
  | TString { maxlen } -> maxlen + 1
  | TArray { index; elem; _ } ->
      let lo, hi = bounds index in
      Int64.to_int (Int64.add (Int64.sub hi lo) 1L) * size_of elem
  | TRecord { size; _ } -> size

let rec align_of t =
  match t with
  | TArray { elem; _ } -> align_of elem
  | TRecord { ralign; _ } -> ralign
  | TString _ -> 1
  | TSet _ -> 8
  | _ -> size_of t

let rec show t =
  match t with
  | TInt -> "Integer"
  | TBool -> "Boolean"
  | TChar -> "Char"
  | TReal -> "Real"
  | TEnum { ename = n; _ } when n <> "" -> n
  | TSub { sname = n; _ } when n <> "" -> n
  | TArray { aname = n; _ } when n <> "" -> n
  | TRecord { rname = n; _ } when n <> "" -> n
  | TSet { setname = n; _ } when n <> "" -> n
  | TPointer { pname = n; _ } when n <> "" -> n
  (* what ['a'] and ['a'..'z'] are sets of *)
  | TSub { base = TChar; lo = 0L; hi = 255L; _ } -> "Char"
  | TSub { lo; hi; _ } -> Printf.sprintf "%Ld..%Ld" lo hi
  | TArray { index; elem; _ } -> Printf.sprintf "array[%s] of %s" (show index) (show elem)
  | TRecord _ -> "record"
  | TSet { sbase; _ } -> "set of " ^ show sbase
  | TPointer { target; _ } -> "^" ^ (match target with Some tt -> show tt | None -> "?")
  | TString { maxlen } -> if maxlen = 255 then "string" else Printf.sprintf "string[%d]" maxlen
  | TNil -> "nil"
  | TError -> "<error>"
  | TEnum _ -> "?"

(* Python's [type(t)]. *)
let kind = function
  | TInt -> 0 | TBool -> 1 | TChar -> 2 | TNil -> 3 | TError -> 4 | TEnum _ -> 5 | TSub _ -> 6
  | TArray _ -> 7 | TRecord _ -> 8 | TSet _ -> 9 | TPointer _ -> 10 | TString _ -> 11 | TReal -> 12

let is_real = function TReal -> true | _ -> false
(* an integer (or a subrange of one) or a real: an operand of + - * / *)
let is_numeric t = match base_of t with TInt | TReal -> true | _ -> false

let is_enum = function TEnum _ -> true | _ -> false
let is_error = function TError -> true | _ -> false
let is_string = function TString _ -> true | _ -> false

let same_ordinal_family a b =
  let ba = base_of a and bb = base_of b in
  kind ba = kind bb && ((not (is_enum ba)) || ba == bb)

let assignable dst src =
  if is_error dst || is_error src then true
  else if dst == src then true
  else if is_ordinal dst && is_ordinal src then same_ordinal_family dst src
  else
    match dst, src with
    | TReal, _ -> (match base_of src with TReal | TInt -> true | _ -> false)
    | TString _, (TString _ | TChar) -> true
    | TString _, TSub _ -> (match base_of src with TChar -> true | _ -> false)
    | TString _, _ -> false
    | TPointer _, TNil -> true
    | TPointer { target = dt; _ }, TPointer { target = st; _ } ->
        (match st, dt with None, _ | _, None -> true | Some s, Some d -> s == d)
    | TPointer _, _ -> false
    | TSet { sbase = db; _ }, TSet { sbase = sb; _ } -> sb == TError || same_ordinal_family db sb
    | _ -> false
