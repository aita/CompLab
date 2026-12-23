(* β簡約の戦略、完全展開、簡約グラフ。本：doc/lambda/02-confluence.md。 *)

open Debruijn

(* 1 歩で行ける項のすべて。左にある基から順に。Lean の [Step]。 *)
let rec steps = function
  | Var _ -> []
  | Lam (x, t) -> List.map (fun t -> Lam (x, t)) (steps t)
  | App (t, u) ->
    (match t with Lam (_, b) -> [ inst b u ] | _ -> [])
    @ List.map (fun t -> App (t, u)) (steps t)
    @ List.map (fun u -> App (t, u)) (steps u)

let app_left u = Option.map (fun t -> App (t, u))
let app_right t = Option.map (fun u -> App (t, u))
let or_else k = function None -> k () | some -> some

(* 正規順序：最左最外。λ の下にも入る。Lean の [normalStep]。 *)
let rec normal = function
  | Var _ -> None
  | Lam (x, t) -> Option.map (fun t -> Lam (x, t)) (normal t)
  | App (Lam (_, t), u) -> Some (inst t u)
  | App (t, u) -> app_left u (normal t) |> or_else (fun () -> app_right t (normal u))

(* 作用的順序：最左最内。λ の下にも入る。 *)
let rec applicative = function
  | Var _ -> None
  | Lam (x, t) -> Option.map (fun t -> Lam (x, t)) (applicative t)
  | App (t, u) ->
    app_left u (applicative t)
    |> or_else (fun () -> app_right t (applicative u))
    |> or_else (fun () -> match t with Lam (_, b) -> Some (inst b u) | _ -> None)

(* 名前呼び：正規順序から、λ の下と引数の中を除いたもの。 *)
let rec by_name = function
  | App (Lam (_, t), u) -> Some (inst t u)
  | App (t, u) -> app_left u (by_name t)
  | Var _ | Lam _ -> None

(* 値呼び：引数を値（λ）にしてから渡す。λ の下には入らない。TAPL 図 5-3。 *)
let rec by_value = function
  | App (Lam (_, t), (Lam _ as v)) -> Some (inst t v)
  | App ((Lam _ as t), u) -> app_right t (by_value u)
  | App (t, u) -> app_left u (by_value t)
  | Var _ | Lam _ -> None

let strategies =
  [ ("normal", normal); ("applicative", applicative); ("name", by_name); ("value", by_value) ]

type outcome = Stopped of t | Out_of_fuel of t

(* [limit] 歩まで進める。[each] は通った項を 1 つずつ受け取る。 *)
let run ?(each = ignore) ~limit step t =
  let rec go n t =
    each t;
    match step t with
    | None -> Stopped t
    | Some _ when n = limit -> Out_of_fuel t
    | Some t -> go (n + 1) t
  in
  go 0 t

(* 完全展開：いま見えている基を全部同時に潰す。Lean の [develop]。 *)
let rec develop = function
  | Var n -> Var n
  | Lam (x, t) -> Lam (x, develop t)
  | App (Lam (_, t), u) -> inst (develop t) (develop u)
  | App (t, u) -> App (develop t, develop u)

(* [t] から行ける項を幅優先でたどる。節点は見つけた順に並び、辺は行き先の番号の列。
   [limit] 個で打ち切る。最後の真偽値は、節点ごとにも全体でも、捨てた行き先があるかどうか。 *)
let graph ~limit t =
  let nodes = ref [ (0, t) ] and count = ref 1 and cut = ref false in
  let find u = List.find_opt (fun (_, v) -> equal u v) !nodes in
  let queue = Queue.create () in
  Queue.add (0, t) queue;
  let edges = ref [] in
  while not (Queue.is_empty queue) do
    let i, t = Queue.pop queue in
    let dropped = ref false in
    let visit u =
      match find u with
      | Some (j, _) -> Some j
      | None when !count >= limit -> cut := true; dropped := true; None
      | None ->
        let j = !count in
        incr count;
        nodes := (j, u) :: !nodes;
        Queue.add (j, u) queue;
        Some j
    in
    let next = List.sort_uniq compare (List.filter_map visit (steps t)) in
    edges := (i, t, next, !dropped) :: !edges
  done;
  (List.rev !edges, !cut)
