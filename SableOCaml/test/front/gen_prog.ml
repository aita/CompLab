(* Random well-typed programs, as source text: every expression is generated
   for a type, from the variables and routines declared for it, so the
   semantic analysis must accept every one. They need not terminate: they are
   only compiled. *)

let rint st n = Random.State.int st n
let pick st l = List.nth l (rint st (List.length l))
let chance st n = rint st n = 0

type ty = Int | Chr | Bool | Str | Small | Color | Arr | Rec | Set | Ptr

(* The variables in scope, by type; v.(k) holds names. *)
type scope = {
  vars : (ty * string) list;
  assignable : (ty * string) list;     (* not const parameters *)
  funcs : (string * ty list * ty) list;  (* name, value parameter types, result *)
  procs : (string * ty list) list;
  loop : bool;
  ints : string list;                   (* integer variables usable as for counters *)
}

let globals =
  [ (Int, "i"); (Int, "j"); (Int, "k"); (Chr, "c"); (Chr, "d"); (Bool, "b"); (Str, "s"); (Str, "t");
    (Small, "sm"); (Color, "col"); (Arr, "arr"); (Rec, "r"); (Set, "st"); (Ptr, "p") ]

let lit st = function
  | Int -> string_of_int (rint st 1000)
  | Chr -> pick st [ "'a'"; "'Z'"; "#65"; "' '"; "''''" ]
  | Bool -> pick st [ "true"; "false" ]
  | Str -> pick st [ "'hello'"; "''"; "'it''s'"; "'x' + 'yz'" ]
  | Small -> string_of_int (rint st 10)
  | Color -> pick st [ "Red"; "Green"; "Blue" ]
  | Set -> pick st [ "[]"; "[1, 3]"; "[0..5, 9]" ]
  | Ptr -> "nil"
  | Arr | Rec -> assert false

let var_of sc st t = match List.filter (fun (u, _) -> u = t) sc.vars with [] -> None | l -> Some (snd (pick st l))

let rec expr sc st d t : string =
  let sub t' = "(" ^ expr sc st (d - 1) t' ^ ")" in
  let leaf () =
    match var_of sc st t with
    | Some v when chance st 2 -> v
    | _ -> (match t with Arr | Rec -> (match var_of sc st t with Some v -> v | None -> assert false) | _ -> lit st t)
  in
  if d <= 0 then leaf ()
  else
    match t with
    | Int -> (
        match rint st 16 with
        | 0 -> sub Int ^ " + " ^ sub Int
        | 1 -> "(" ^ sub Int ^ " - " ^ sub Int ^ ")"
        | 2 -> "(" ^ sub Int ^ ") * " ^ sub Int
        | 3 -> sub Int ^ " div " ^ pick st [ "7"; "k"; "(i or 1)" ]
        | 4 -> sub Int ^ " mod " ^ pick st [ "3"; "j" ]
        | 5 -> "Ord(" ^ sub (pick st [ Chr; Bool; Color; Int ]) ^ ")"
        | 6 -> "Length(" ^ sub Str ^ ")"
        | 7 -> "Abs(" ^ sub Int ^ ")"
        | 8 -> "arr[" ^ pick st [ "1"; "5"; "i" ] ^ "]"
        | 9 -> "r.n"
        | 10 -> "-" ^ sub Int
        | 11 -> "Sqr(" ^ sub Int ^ ") shl 2"
        | 12 -> (match List.filter (fun (_, _, r) -> r = Int) sc.funcs with [] -> leaf () | l -> call sc st d (pick st l))
        | 13 -> "Pos(" ^ sub Str ^ ", " ^ sub Str ^ ")"
        | 14 -> "SizeOf(Rec) + High(arr) + Low(Small)"
        | _ -> sub Small)
    | Small -> leaf ()
    | Chr -> (
        match rint st 7 with
        | 0 -> "Chr(" ^ sub Int ^ ")"
        | 1 -> "UpCase(" ^ sub Chr ^ ")"
        | 2 -> "s[" ^ pick st [ "1"; "i" ] ^ "]"
        | 3 -> "r.ch"
        | 4 -> "Succ(" ^ sub Chr ^ ")"
        | _ -> leaf ())
    | Bool -> (
        match rint st 12 with
        | 0 -> sub Int ^ " < " ^ sub Int
        | 1 -> sub Int ^ " = " ^ sub Int
        | 2 -> "(" ^ sub Bool ^ ") and (" ^ sub Bool ^ ")"
        | 3 -> "(" ^ sub Bool ^ ") or (" ^ sub Bool ^ ")"
        | 4 -> "not " ^ (match var_of sc st Bool with Some v -> v | None -> "true")
        | 5 -> "Odd(" ^ sub Int ^ ")"
        | 6 -> sub Small ^ " in " ^ sub Set
        | 7 -> sub Str ^ " <> " ^ sub Str
        | 8 -> sub Chr ^ " >= " ^ sub Chr
        | 9 -> "p = nil"
        | 10 -> sub Color ^ " < " ^ sub Color
        | _ -> leaf ())
    | Str -> (
        match rint st 5 with
        | 0 -> sub Str ^ " + " ^ sub Str
        | 1 -> "Copy(" ^ sub Str ^ ", " ^ sub Int ^ ", " ^ sub Int ^ ")"
        | 2 -> sub Str ^ " + " ^ sub Chr
        | 3 -> (match List.filter (fun (_, _, r) -> r = Str) sc.funcs with [] -> leaf () | l -> call sc st d (pick st l))
        | _ -> leaf ())
    | Color -> (match rint st 3 with 0 -> "Succ(Red)" | 1 -> "Color(" ^ string_of_int (rint st 3) ^ ")" | _ -> leaf ())
    | Set -> (match rint st 3 with 0 -> sub Set ^ " + " ^ sub Set | 1 -> sub Set ^ " * [" ^ sub Small ^ "]" | _ -> leaf ())
    | Ptr -> leaf ()
    | Arr | Rec -> leaf ()

and call sc st d (name, params, _) =
  if params = [] then name
  else name ^ "(" ^ String.concat ", " (List.map (fun t -> expr sc st (d - 1) t) params) ^ ")"

let designator sc st t =
  match t with
  | Int -> pick st ([ "arr[2]"; "r.n"; "p^.n" ] @ List.filter_map (fun (u, v) -> if u = Int then Some v else None) sc.assignable)
  | Chr -> pick st ([ "r.ch"; "s[1]" ] @ List.filter_map (fun (u, v) -> if u = Chr then Some v else None) sc.assignable)
  | _ -> (
      match List.filter (fun (u, _) -> u = t) sc.assignable with
      | [] -> "i"
      | l -> snd (pick st l))

let rec stmt sc st d ind : string =
  let nl = "\n" ^ String.make (2 * ind) ' ' in
  let e t = expr sc st (rint st 3) t in
  let sub () = stmt sc st (d - 1) (ind + 1) in
  let assign () =
    let t = pick st [ Int; Int; Chr; Bool; Str; Small; Color; Set; Ptr; Arr; Rec ] in
    match t with
    | Int | Chr -> designator sc st t ^ " := " ^ e t
    | _ -> (
        match List.filter (fun (u, _) -> u = t) sc.assignable with
        | [] -> "i := 1"
        | l -> snd (pick st l) ^ " := " ^ e t)
  in
  if d <= 0 then
    match rint st 8 with
    | 0 -> "WriteLn(" ^ e Int ^ ", ' ', " ^ e Bool ^ ", " ^ e Str ^ ":5, " ^ e Chr ^ ")"
    | 1 -> "Inc(" ^ designator sc st Int ^ (if chance st 2 then ", " ^ e Int else "") ^ ")"
    | 2 -> (match sc.procs with [] -> assign () | l -> call sc st 1 (let n, ps = pick st l in (n, ps, Int)))
    | 3 -> "Str(" ^ e Int ^ ", s)"
    | 4 -> "begin New(p); p^.n := " ^ e Int ^ "; Dispose(p) end"
    | 5 when sc.loop -> pick st [ "Break"; "Continue" ]
    | 6 -> "begin Read(i, c); ReadLn end"
    | _ -> assign ()
  else
    match rint st 9 with
    | 0 -> "if " ^ e Bool ^ " then" ^ nl ^ "  " ^ sub () ^ (if chance st 2 then nl ^ "else" ^ nl ^ "  " ^ sub () else "")
    | 1 -> "while " ^ e Bool ^ " do" ^ nl ^ "  " ^ stmt { sc with loop = true } st (d - 1) (ind + 1)
    | 2 ->
        "repeat" ^ nl ^ "  " ^ stmt { sc with loop = true } st (d - 1) (ind + 1) ^ nl ^ "until " ^ e Bool
    | 3 -> (
        match sc.ints with
        | [] -> sub ()
        | v :: rest ->
            "for " ^ v ^ " := " ^ e Int ^ (if chance st 2 then " to " else " downto ") ^ e Int ^ " do" ^ nl ^ "  "
            ^ stmt { sc with loop = true; ints = rest } st (d - 1) (ind + 1))
    | 4 ->
        "case " ^ e Int ^ " of" ^ nl ^ "  1: " ^ sub () ^ ";" ^ nl ^ "  2, 4..6: " ^ sub () ^ ";" ^ nl
        ^ (if chance st 2 then "else " ^ sub () ^ nl else "") ^ "end"
    | 5 -> "with r do" ^ nl ^ "  begin n := " ^ e Int ^ "; ch := " ^ e Chr ^ " end"
    | 6 -> "begin" ^ nl ^ "  " ^ sub () ^ ";" ^ nl ^ "  " ^ sub () ^ nl ^ "end"
    | _ -> stmt sc st 0 ind

let body sc st d = "begin\n  " ^ String.concat ";\n  " (List.init (1 + rint st 4) (fun _ -> stmt sc st d 1)) ^ "\nend"

let tyname = function
  | Int -> "Integer" | Chr -> "Char" | Bool -> "Boolean" | Str -> "string" | Small -> "Small"
  | Color -> "Color" | Arr -> "Vec" | Rec -> "Rec" | Set -> "Bits" | Ptr -> "PRec"

let program st : string =
  let base = { vars = globals; assignable = globals; funcs = []; procs = []; loop = false; ints = [ "i"; "j"; "k" ] } in
  let routines = Buffer.create 256 in
  let sc = ref base in
  for n = 1 to rint st 4 do
    let is_fn = chance st 2 in
    let params = List.init (rint st 3) (fun k -> (pick st [ Int; Chr; Bool; Str ], Printf.sprintf "a%d" k, pick st [ ""; ""; "const "; "var " ])) in
    let result = pick st [ Int; Str; Bool ] in
    let name = Printf.sprintf "%s%d" (if is_fn then "F" else "P") n in
    let pvars = List.map (fun (t, v, _) -> (t, v)) params in
    let passign = List.filter_map (fun (t, v, m) -> if m = "const " then None else Some (t, v)) params in
    let local = [ (Int, "loc"); (Str, "ls") ] in
    let inner =
      { !sc with vars = pvars @ local @ !sc.vars; assignable = passign @ local @ !sc.assignable;
        ints = [ "loc" ]; loop = false }
    in
    let body_text = body inner st 2 in
    let body_text =
      if is_fn then
        String.sub body_text 0 (String.length body_text - 4) ^ ";\n  " ^ name ^ " := " ^ expr inner st 2 result ^ "\nend"
      else body_text
    in
    Buffer.add_string routines
      (Printf.sprintf "%s %s%s%s;\nvar loc: Integer; ls: string;\n%s;\n\n" (if is_fn then "function" else "procedure") name
         (if params = [] then ""
          else "(" ^ String.concat "; " (List.map (fun (t, v, m) -> m ^ v ^ ": " ^ tyname t) params) ^ ")")
         (if is_fn then ": " ^ tyname result else "")
         body_text);
    (* var parameters need variables: give only value-mode parameter types to calls *)
    let ptys = List.map (fun (t, _, m) -> if m = "var " then None else Some t) params in
    if List.for_all (fun x -> x <> None) ptys then begin
      let ptys = List.filter_map Fun.id ptys in
      if is_fn then sc := { !sc with funcs = (name, ptys, result) :: !sc.funcs }
      else sc := { !sc with procs = (name, ptys) :: !sc.procs }
    end
  done;
  Printf.sprintf
    "program G;\n{$R%s}\ntype\n  Small = 0..9;\n  Color = (Red, Green, Blue);\n  Vec = array[1..5] of Integer;\n  Rec = record n: Integer; ch: Char; ok: Boolean end;\n  Bits = set of 0..31;\n  PRec = ^Rec;\nconst Lim = 10; Greeting: string[10] = 'hi'; Tab: array[1..3] of Integer = (1, 2, 3);\nvar i, j, k: Integer; c, d: Char; b: Boolean; s, t: string; sm: Small; col: Color;\n  arr: Vec; r: Rec; st: Bits; p: PRec;\n\n%s%s.\n"
    (if chance st 2 then "+" else "-") (Buffer.contents routines) (body !sc st 3)
