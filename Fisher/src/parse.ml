(* 手書きの再帰下降パーサ。

     file ::= item*
     item ::= name "=" term ";" | term ";"
     term ::= ("\\" | "λ") name+ "." term | atom+ [λ項]
     atom ::= name | "(" term ")"                      -- から行末までは注釈 *)

exception Error of int * string (* 行と理由 *)

type token = Name of string | Lambda | Dot | Open | Close | Equal | Semi | Eof
type item = Define of string * Named.t | Eval of Named.t

let tokenize src =
  let n = String.length src in
  let is_name c =
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_' || c = '\''
  in
  let rec go line i acc =
    let one tok = go line (i + 1) ((tok, line) :: acc) in
    if i >= n then List.rev ((Eof, line) :: acc)
    else
      match src.[i] with
      | '\n' -> go (line + 1) (i + 1) acc
      | ' ' | '\t' | '\r' -> go line (i + 1) acc
      | '-' when i + 1 < n && src.[i + 1] = '-' ->
        let j = Option.value (String.index_from_opt src i '\n') ~default:n in
        go line j acc
      | '\\' -> one Lambda
      | '\xce' when i + 1 < n && src.[i + 1] = '\xbb' -> go line (i + 2) ((Lambda, line) :: acc)
      | '.' -> one Dot
      | '(' -> one Open
      | ')' -> one Close
      | '=' -> one Equal
      | ';' -> one Semi
      | c when is_name c ->
        let j = ref i in
        while !j < n && is_name src.[!j] do incr j done;
        go line !j ((Name (String.sub src i (!j - i)), line) :: acc)
      | c -> raise (Error (line, Printf.sprintf "unexpected character %C" c))
  in
  go 1 0 []

let fail line what = raise (Error (line, "expected " ^ what))

let rec term = function
  | (Lambda, _) :: ts -> binders [] ts
  | ts ->
    let t, ts = atom ts in
    args t ts

and binders xs = function
  | (Name x, _) :: ts -> binders (x :: xs) ts
  | (Dot, _) :: ts when xs <> [] ->
    let t, ts = term ts in
    (List.fold_left (fun t x -> Named.Lam (x, t)) t xs, ts)
  | (_, line) :: _ -> fail line (if xs = [] then "a variable after λ" else "a variable or '.'")
  | [] -> assert false

and args t = function
  | (Name _, _) :: _ | (Open, _) :: _ as ts ->
    let u, ts = atom ts in
    args (Named.App (t, u)) ts
  | (Lambda, _) :: _ as ts ->
    let u, ts = term ts in
    (Named.App (t, u), ts)
  | ts -> (t, ts)

and atom = function
  | (Name x, _) :: ts -> (Named.Var x, ts)
  | (Open, _) :: ts -> (
    match term ts with
    | t, (Close, _) :: ts -> (t, ts)
    | _, (_, line) :: _ -> fail line "')'"
    | _, [] -> assert false)
  | (_, line) :: _ -> fail line "a term"
  | [] -> assert false

(* 最後の ';' は省ける。 *)
let file src =
  let finish item = function
    | (Semi, _) :: ts -> (item, ts)
    | (Eof, _) :: _ as ts -> (item, ts)
    | (_, line) :: _ -> fail line "';'"
    | [] -> assert false
  in
  let rec go acc = function
    | [ (Eof, _) ] -> List.rev acc
    | (Name x, line) :: (Equal, _) :: ts ->
      let t, ts = term ts in
      next acc line (finish (Define (x, t)) ts)
    | (_, line) :: _ as ts ->
      let t, ts = term ts in
      next acc line (finish (Eval t) ts)
    | [] -> assert false
  and next acc line (item, ts) = go ((line, item) :: acc) ts in
  go [] (tokenize src)
