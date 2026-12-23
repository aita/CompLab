exception Undefined of string

let undefined fmt = Printf.ksprintf (fun s -> raise (Undefined s)) fmt

let divide op (t : Ty.t) a b =
  if b = 0 then undefined "division by zero";
  let lo, _ = Ty.range t in
  if t.signed && a = lo && b = -1 then undefined "signed overflow in %s / -1" (Ty.show t);
  match op with Ast.Div -> a / b | _ -> a mod b

let arith op t a b =
  let r =
    match op with
    | Ast.Add -> a + b
    | Sub -> a - b
    | Mul -> a * b
    | Div | Mod -> divide op t a b
    | Band -> a land b
    | Bor -> a lor b
    | Bxor -> a lxor b
    | _ -> invalid_arg "Ops.arith"
  in
  Ty.convert t r

let shift op (t : Ty.t) a n =
  if n < 0 || n >= t.width then
    undefined "shift by %d of a %d-bit value (%s)" n t.width (Ty.show t);
  match op with
  | Ast.Shl -> Ty.convert t (a lsl n)
  | Shr -> a asr n
  | _ -> invalid_arg "Ops.shift"

let compare op a b =
  let r =
    match op with
    | Ast.Lt -> a < b | Le -> a <= b | Gt -> a > b | Ge -> a >= b | Eq -> a = b | Ne -> a <> b
    | _ -> invalid_arg "Ops.compare"
  in
  if r then 1 else 0

let unary op t a =
  match op with
  | Ast.Neg -> Ty.convert t (-a)
  | Bnot -> Ty.convert t (lnot a)
  | Lnot -> if a = 0 then 1 else 0
  | Plus -> a
