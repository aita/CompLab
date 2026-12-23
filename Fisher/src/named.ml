(* 名前つきのラムダ項。人が読み書きする形。本：doc/lambda/01-subst.md §1〜2。 *)

type t = Var of string | Lam of string * t | App of t * t

module S = Set.Make (String)

let rec free = function
  | Var x -> S.singleton x
  | Lam (x, t) -> S.remove x (free t)
  | App (t, u) -> S.union (free t) (free u)

(* [x] に似た、[avoid] にない名前。末尾の数字を付け替える。 *)
let fresh avoid x =
  let n = ref (String.length x) in
  while !n > 1 && x.[!n - 1] >= '0' && x.[!n - 1] <= '9' do decr n done;
  let base = String.sub x 0 !n in
  let rec go i =
    let y = base ^ string_of_int i in
    if S.mem y avoid then go (i + 1) else y
  in
  if S.mem x avoid then go 1 else x

(* 間違った代入。束縛のしかたを見ないので、変数が捕獲される。本で比べるためだけにある。 *)
let rec subst_naive x s = function
  | Var y -> if x = y then s else Var y
  | Lam (y, t) -> Lam (y, if x = y then t else subst_naive x s t)
  | App (t, u) -> App (subst_naive x s t, subst_naive x s u)

(* 捕獲を避ける代入 [x := s]t。 *)
let rec subst x s = function
  | Var y -> if x = y then s else Var y
  | App (t, u) -> App (subst x s t, subst x s u)
  | Lam (y, t) as whole ->
    let ft = free t in
    if x = y || not (S.mem x ft) then whole
    else
      let fs = free s in
      if S.mem y fs then
        let y' = fresh (S.add x (S.union fs ft)) y in
        Lam (y', subst x s (subst y (Var y') t))
      else Lam (y, subst x s t)

let rec to_string = function
  | Lam _ as t ->
    let rec binders acc = function
      | Lam (x, t) -> binders (x :: acc) t
      | body -> (List.rev acc, body)
    in
    let xs, body = binders [] t in
    "λ" ^ String.concat " " xs ^ ". " ^ to_string body
  | App (t, u) ->
    let left = match t with Lam _ -> paren t | _ -> to_string t in
    let right = match u with Var _ -> to_string u | _ -> paren u in
    left ^ " " ^ right
  | Var x -> x

and paren t = "(" ^ to_string t ^ ")"
