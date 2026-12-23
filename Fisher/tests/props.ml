(* 乱数で作った項についての性質。種は固定なので、結果はいつも同じ。 *)

open Lambda

let rng = Random.State.make [| 20 |]
let int n = Random.State.int rng n
let names = [| "x"; "y"; "z" |]
let name () = names.(int 3)

(* 名前を 3 つしか使わないので、隠蔽と捕獲がよく起きる。 *)
let rec term size =
  if size <= 1 then Named.Var (name ())
  else if int 5 < 2 then Named.Lam (name (), term (size - 1))
  else
    let k = 1 + int (size - 1) in
    Named.App (term k, term (size - k))

let ctx = Array.to_list names
let db = Debruijn.of_named ctx

let check title n prop =
  let informative = ref 0 in
  for i = 1 to n do
    let t = term (1 + int 12) in
    match prop t with
    | Some true -> incr informative
    | None -> ()
    | Some false ->
      Printf.printf "FAILED %s, case %d: %s\n" title i (Named.to_string t);
      exit 1
  done;
  if !informative * 10 < n then (Printf.printf "TOO FEW CASES %s: %d\n" title !informative; exit 1);
  Printf.printf "ok %s\n" title

let normal_form step t =
  let rec go n t =
    if n = 0 then None
    else match step t with None -> Some t | Some t -> go (n - 1) t
  in
  go 60 t

let () =
  check "to_named then of_named is the identity" 20000 (fun t ->
      let d = db t in
      Some (Debruijn.equal d (db (Debruijn.to_named ctx d))));
  check "printing then parsing is the identity" 20000 (fun t ->
      match Parse.file (Named.to_string t) with
      | [ (_, Parse.Eval u) ] -> Some (t = u)
      | _ -> Some false);
  check "named and de Bruijn substitution agree" 20000 (fun b ->
      let s = term (1 + int 6) and x = name () in
      let d = Debruijn.of_named (x :: ctx) b in
      Some (Debruijn.equal (Debruijn.inst d (db s)) (db (Named.subst x s b))));
  check "every way to a normal form gives the same one" 20000 (fun t ->
      let t = db t in
      match normal_form Reduce.normal t with
      | None -> None
      | Some n ->
        let agrees u =
          match normal_form Reduce.normal u with None -> true | Some m -> Debruijn.equal n m
        in
        let same = List.for_all agrees (Reduce.develop t :: Reduce.steps t) in
        let other =
          match normal_form Reduce.applicative t with
          | None -> true
          | Some m -> Debruijn.equal n m
        in
        Some (same && other));
  check "each strategy takes a beta step, and stops where it should" 20000 (fun t ->
      let t = db t in
      let all = Reduce.steps t in
      let valid (_, step) =
        match step t with None -> true | Some u -> List.exists (Debruijn.equal u) all
      in
      let full step = step t <> None || all = [] in
      Some
        (List.for_all valid Reduce.strategies && full Reduce.normal && full Reduce.applicative));
  (* 素朴な代入は、同じ試験に落ちなければならない。 *)
  let wrong = ref 0 in
  for _ = 1 to 20000 do
    let b = term (1 + int 12) and s = term (1 + int 6) and x = name () in
    if not (Debruijn.equal (db (Named.subst_naive x s b)) (db (Named.subst x s b))) then incr wrong
  done;
  print_endline (if !wrong > 0 then "ok naive substitution is caught" else "FAILED naive substitution");
  if !wrong = 0 then exit 1
