open Cdfg

let norm width signed v =
  let m = if width >= 63 then v else v land ((1 lsl width) - 1) in
  if signed && width < 63 && m land (1 lsl (width - 1)) <> 0 then m - (1 lsl width) else m

let at (d : value) v = norm d.width d.signed v

let bin op d (a : value) va vb =
  match op with
  | Add -> at d (va + vb)
  | Sub -> at d (va - vb)
  | Mul -> at d (va * vb)
  | Div -> if vb = 0 then 0 else at d (va / vb)
  | Mod -> if vb = 0 then at d va else at d (va mod vb)
  | Shl -> if vb < 0 || vb >= a.width then 0 else at d (va lsl vb)
  | Shr -> if vb < 0 || vb >= a.width then (if va < 0 then at d (-1) else 0) else at d (va asr vb)
  | And -> at d (va land vb)
  | Or -> at d (va lor vb)
  | Xor -> at d (va lxor vb)
  | Eq -> Bool.to_int (va = vb)
  | Ne -> Bool.to_int (va <> vb)
  | Lt -> Bool.to_int (va < vb)
  | Le -> Bool.to_int (va <= vb)

let not_ d va = at d (lnot va)
let ext d va = at d va
