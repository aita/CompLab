open QCheck.Gen

type features = { arrays : bool; loops : bool; directives : bool }

(* A scalar in scope: its name, C type, and whether it may be assigned. *)
type var = { name : string; ty : string; mut : bool }

type env = { vars : var list; arr : (string * string * int) option; feats : features;
             fresh : int ref }

let types = [ ("u1", 1); ("u3", 3); ("u8", 8); ("u12", 12); ("u16", 16); ("u32", 32);
              ("i2", 2); ("i5", 5); ("i8", 8); ("i13", 13); ("i16", 16); ("i32", 32);
              ("int", 32); ("unsigned", 32); ("uint8_t", 8); ("int16_t", 16); ("bool", 1) ]

let gen_type = oneofl types
let unsigned_types = [ ("u4", 4); ("u8", 8); ("u16", 16); ("u31", 31); ("unsigned", 32) ]

let fresh env p = incr env.fresh; Printf.sprintf "%s%d" p !(env.fresh)

let rec expr env d : string t =
  let leaf = oneof [
      map string_of_int (int_range 0 100);
      map (fun v -> v.name) (oneofl env.vars) ] in
  if d = 0 then leaf
  else
    let sub = expr env (d - 1) in
    frequency [
      (3, leaf);
      (4, map3 (fun a op b -> Printf.sprintf "(%s %s %s)" a op b) sub
           (oneofl [ "+"; "-"; "*"; "&"; "|"; "^" ]) sub);
      (2, map3 (fun (t, _) a b -> Printf.sprintf "((%s)(%s) %s)" t a b) gen_type sub
           (oneofl [ ""; "" ]));
      (2, map3 (fun ((t, _), op) a b -> Printf.sprintf "((%s)(%s) %s (%s)(%s))" t a op t b)
           (pair gen_type (oneofl [ "<"; "<="; ">"; ">="; "=="; "!=" ])) sub sub);
      (1, map3 (fun (t, _) a b -> Printf.sprintf "((%s)(%s) / ((%s)(%s) | 1))" t a t b)
           (oneofl unsigned_types) sub sub);
      (1, map3 (fun (t, _) a b -> Printf.sprintf "((%s)(%s) %% ((%s)(%s) | 1))" t a t b)
           (oneofl unsigned_types) sub sub);
      (1, (oneofl unsigned_types >>= fun (t, w) ->
           map3 (fun a op k -> Printf.sprintf "((%s)(%s) %s %d)" t a op k) sub
             (oneofl [ "<<"; ">>" ]) (int_range 0 (w - 1))));
      (1, map2 (fun op a -> Printf.sprintf "(%s%s)" op a) (oneofl [ "-"; "~"; "!" ]) sub);
      (1, map3 (Printf.sprintf "(%s ? %s : %s)") sub sub sub);
      (1, map3 (fun a op b -> Printf.sprintf "(%s %s %s)" a op b) sub (oneofl [ "&&"; "||" ]) sub);
      (2, match env.arr with
        | Some (a, _, n) -> map (fun i -> Printf.sprintf "%s[(%s) & %d]" a i (n - 1)) sub
        | None -> leaf);
    ]

let cast_to v e = Printf.sprintf "(%s)(%s)" v.ty e

let assign env d =
  let targets = List.filter (fun v -> v.mut) env.vars in
  let scalar = map2 (fun v e -> Printf.sprintf "%s = %s;" v.name (cast_to v e))
      (oneofl targets) (expr env d) in
  match env.arr with
  | Some (a, t, n) when env.feats.arrays ->
      frequency [ (3, scalar);
                  (1, map2 (fun i e -> Printf.sprintf "%s[(%s) & %d] = (%s)(%s);" a i (n - 1) t e)
                       (expr env d) (expr env d)) ]
  | _ -> scalar

let indent s = String.concat "\n" (List.map (fun l -> "  " ^ l) (String.split_on_char '\n' s))
let block l = String.concat "\n" l

let rec stmt env d : string t =
  if d = 0 then assign env 2
  else
    frequency [
      (4, assign env 3);
      (2, map3 (fun c a b -> Printf.sprintf "if (%s) {\n%s\n} else {\n%s\n}" c (indent a)
          (indent b))
           (expr env 2) (stmts env (d - 1)) (stmts env (d - 1)));
      ((if env.feats.loops then 2 else 0), for_loop env d);
      ((if env.feats.loops then 1 else 0), while_loop env d);
      (1, map2 (fun (t, _) e ->
           let n = fresh env "t" in
           Printf.sprintf "%s %s = (%s)(%s);\n%s = (%s)(%s + 1);" t n t e n t n) gen_type
               (expr env 2));
    ]

and stmts env d = map block (list_size (int_range 1 3) (stmt env d))

and for_loop env d =
  return () >>= fun () ->
  let i = fresh env "k" in
  let env' = { env with vars = { name = i; ty = "int"; mut = false } :: env.vars } in
  let pragma = if env.feats.directives then
      oneofl [ ""; "#pragma tayra unroll\n"; "#pragma tayra unroll factor=2\n";
               "#pragma tayra pipeline II=1\n"; "#pragma tayra pipeline II=2\n";
               "#pragma tayra pipeline II=1\n" ] else return "" in
  map3 (fun n p body -> Printf.sprintf "for (int %s = 0; %s < %d; %s++) {\n%s%s\n}" i i n i p
           (indent body)) (int_range 0 4) pragma (stmts env' (d - 1))

and while_loop env d =
  return () >>= fun () ->
  let w = fresh env "w" in
  map2 (fun n body ->
      Printf.sprintf "int %s = 0;\nwhile (%s < %d) {\n%s\n  %s = %s + 1;\n}" w w n
          (indent body) w w)
    (int_range 0 4) (stmts env (d - 1))

let gen feats =
  list_size (int_range 1 3) gen_type >>= fun ptys ->
  gen_type >>= fun (rty, _) ->
  let params = List.mapi (fun k (t, _) -> { name = Printf.sprintf "p%d" k; ty = t;
                                            mut = true }) ptys in
  list_size (int_range 1 3) gen_type >>= fun ltys ->
  let locals = List.mapi (fun k (t, _) -> { name = Printf.sprintf "v%d" k; ty = t;
                                            mut = true }) ltys in
  (if feats.arrays then map (fun (t, _) -> Some ("arr", t, 8)) gen_type else return None)
  >>= fun arr ->
  let env = { vars = params @ locals; arr; feats; fresh = ref 0 } in
  list_size (int_range 1 3) (expr { env with vars = params; arr = None } 2) >>= fun inits ->
  stmts env 3 >>= fun body ->
  (if feats.directives then
     oneofl [ ""; "#pragma tayra resource add=1\n"; "#pragma tayra resource add=1 cmp=1\n";
              "#pragma tayra resource mul=2 add=2\n"; "#pragma tayra clock ns=2\n";
              "#pragma tayra clock ns=40\n"; "#pragma tayra resource cmp=1 mul=1 div=1\n" ]
   else return "") >>= fun fpragma ->
  expr env 2 >>= fun result ->
  let decls = List.mapi (fun k v ->
      Printf.sprintf "%s %s = (%s)(%s);" v.ty v.name v.ty
        (List.nth inits (k mod List.length inits))) locals in
  let arr_param = match arr with Some (a, t, n) -> [ Printf.sprintf "%s %s[%d]" t a n ] | None ->
      [] in
  let sig_ = String.concat ", " (List.map (fun v -> v.ty ^ " " ^ v.name) params @ arr_param) in
  let tests = String.concat " " (List.map (fun v -> v.name ^ "=rand") params
                                 @ (match arr with Some _ -> [ "arr=rand" ] | None -> [])) in
  return (Printf.sprintf "#include \"tayra.h\"\n//! test %s\n//! test %s\n%s f(%s) {\n%s%s\n%s\n\
    \  return (%s)(%s);\n}\n"
            tests tests rty sig_ fpragma (indent (block decls)) (indent body) rty result)
