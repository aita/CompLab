(* de Bruijn 項。TAPL 6 章の定義をそのまま写した。本：doc/lambda/01-subst.md §3〜4。
   Lean の `tapl_beta`（lean/Fisher/Lambda/Subst.lean）が、[inst] が正しい代入であることを示す。 *)

(* [Lam] の文字列は、もとの名前を印字のために覚えているだけで、意味を持たない。 *)
type t = Var of int | Lam of string * t | App of t * t

(* 名前を無視した等しさ。名前つきの項の α同値にあたる。 *)
let rec equal a b =
  match (a, b) with
  | Var m, Var n -> m = n
  | Lam (_, a), Lam (_, b) -> equal a b
  | App (a, a'), App (b, b') -> equal a b && equal a' b'
  | _ -> false

(* [c] 以上の変数に [d] を足す。 *)
let rec shift d c = function
  | Var k -> Var (if k < c then k else k + d)
  | Lam (x, t) -> Lam (x, shift d (c + 1) t)
  | App (t, u) -> App (shift d c t, shift d c u)

(* [j ↦ s]t *)
let rec subst j s = function
  | Var k -> if k = j then s else Var k
  | Lam (x, t) -> Lam (x, subst (j + 1) (shift 1 0 s) t)
  | App (t, u) -> App (subst j s t, subst j s u)

(* (λ. t) s が簡約される先。 *)
let inst t s = shift (-1) 0 (subst 0 (shift 1 0 s) t)

(* 番号 [n] の変数が [t] に自由に現れるか。 *)
let rec occurs n = function
  | Var k -> k = n
  | Lam (_, t) -> occurs (n + 1) t
  | App (t, u) -> occurs n t || occurs n u

(* 名前つきの項との往復。[ctx] は変数の名前を内側から並べたもの。 *)

let rec of_named ctx = function
  | Named.Var x ->
    let rec index i = function
      | [] -> invalid_arg ("Debruijn.of_named: " ^ x)
      | y :: ys -> if x = y then i else index (i + 1) ys
    in
    Var (index 0 ctx)
  | Named.Lam (x, t) -> Lam (x, of_named (x :: ctx) t)
  | Named.App (t, u) -> App (of_named ctx t, of_named ctx u)

(* 覚えていた名前は、本体に自由に現れる外側の変数とぶつかるときだけ付け替える。 *)
let rec to_named ctx = function
  | Var k -> Named.Var (List.nth ctx k)
  | App (t, u) -> Named.App (to_named ctx t, to_named ctx u)
  | Lam (x, t) ->
    let used = List.filteri (fun i _ -> occurs (i + 1) t) ctx in
    let x = Named.fresh (Named.S.of_list used) x in
    Named.Lam (x, to_named (x :: ctx) t)

let rec to_string = function
  | Var k -> string_of_int k
  | Lam (_, t) -> "λ. " ^ to_string t
  | App (t, u) ->
    let left = match t with Lam _ -> paren t | _ -> to_string t in
    let right = match u with Var _ -> to_string u | _ -> paren u in
    left ^ " " ^ right

and paren t = "(" ^ to_string t ^ ")"
