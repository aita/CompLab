(* The front end's tests: QCheck properties and fixed cases.

   Properties:
   - lexer round trip: random tokens printed, lexed, compared (with positions);
   - parser round trip: random ASTs printed, parsed, compared up to positions;
   - semant on random well-typed programs never fails, and is deterministic;
   - on random garbage the front end returns Error, never raises.
   Fixed cases: every example compiles; the diagnostics of bad/*.pas and
   units/NAME/ are those recorded from Python (the .err files that
   collect_bad.py writes). *)

open Sable_front
module Q = Sable_ir.Quad

let count = try int_of_string (Sys.getenv "FRONT_COUNT") with _ -> 300

(* ------------------------------------------------------- lexer round trip *)

type gtok = { want : Lexer.tok; text : string }

let gen_token st : gtok =
  let rint n = Random.State.int st n in
  match rint 7 with
  | 0 ->
      let rec ident () =
        let n = 1 + rint 8 in
        let s = String.init n (fun k ->
          let c = rint (if k = 0 then 53 else 63) in
          if c < 26 then Char.chr (97 + c) else if c < 52 then Char.chr (65 + c - 26) else if c = 52 then '_'
          else Char.chr (48 + c - 53)) in
        if Lexer.Kw.of_string (String.lowercase_ascii s) <> None then ident () else s
      in
      let s = ident () in
      { want = Lexer.IDENT (String.lowercase_ascii s); text = s }
  | 1 ->
      let k = List.nth Lexer.Kw.all (rint (List.length Lexer.Kw.all)) in
      let s = String.map (fun c -> if rint 2 = 0 then Char.uppercase_ascii c else c) (Lexer.Kw.to_string k) in
      { want = Lexer.KEYWORD k; text = s }
  | 2 -> (
      let v = if rint 2 = 0 then Int64.of_int (rint 1000) else Random.State.int64 st Int64.max_int in
      match rint 4 with
      | 0 -> { want = Lexer.INT (Some v); text = Printf.sprintf "$%Lx" v }
      | 1 -> { want = Lexer.INT None; text = "9223372036854775808" ^ string_of_int (rint 100) }
      | 2 -> { want = Lexer.INT (Some v); text = "000" ^ Int64.to_string v }
      | _ -> { want = Lexer.INT (Some v); text = Int64.to_string v })
  | 3 ->
      let n = rint 6 in
      let s = String.init n (fun _ -> Char.chr (rint 256)) in
      let text =
        if rint 3 = 0 && s <> "" then
          String.concat "" (List.map (fun c -> Printf.sprintf "#$%x" (Char.code c)) (List.init n (String.get s)))
        else Ast_print.str_lit s
      in
      { want = Lexer.STRING s; text }
  | 4 | 5 ->
      let s = List.nth Lexer.Sym.all (rint (List.length Lexer.Sym.all)) in
      { want = Lexer.SYM s; text = Lexer.Sym.to_string s }
  | _ ->
      let d = List.nth [ "R+"; "R-"; "I+"; "R+,Q-"; "" ] (rint 5) in
      { want = Lexer.DIRECTIVE d; text = "{$" ^ d ^ "}" }

let gen_sep st =
  match Random.State.int st 6 with
  | 0 -> "\n"
  | 1 -> "\t"
  | 2 -> " { a comment } "
  | 3 -> " (* another\n one *) "
  | _ -> " "

let lexer_round_trip =
  let gen st =
    let n = Random.State.int st 30 in
    List.init n (fun _ -> (gen_token st, gen_sep st))
  in
  let print l = String.concat "" (List.map (fun (t, s) -> t.text ^ s) l) in
  QCheck.Test.make ~count ~name:"lexer round trip" (QCheck.make ~print gen) (fun l ->
      let text = print l in
      (* where each token starts *)
      let line = ref 1 and col = ref 1 in
      let advance s = String.iter (fun c -> if c = '\n' then (incr line; col := 1) else incr col) s in
      let expected =
        List.map
          (fun (t, s) ->
            let p = { Source.line = !line; col = !col } in
            advance t.text;
            advance s;
            (t.want, t.text, p))
          l
      in
      let got = Lexer.lex text in
      let got_main = List.filter (fun (t : Lexer.token) -> t.tok <> Lexer.EOF) got in
      List.length got = List.length l + 1
      && List.for_all2
           (fun (w, tx, p) (t : Lexer.token) -> t.tok = w && t.text = tx && t.pos = p)
           expected got_main)

(* ------------------------------------------------------ parser round trip *)

let parser_round_trip =
  let gen st = (Gen_ast.program st, Random.State.bits st) in
  let print (p, seed) =
    Ast_print.program ~hex:(fun v -> Int64.to_int (Int64.rem v 3L) = seed mod 3) p
  in
  QCheck.Test.make ~count ~name:"parser round trip (programs)" (QCheck.make ~print gen) (fun ((p, _) as x) ->
      let text = print x in
      match Parser.parse text with
      | q -> Gen_ast.norm_program q = Gen_ast.norm_program p
      | exception Source.Compile_error ds -> QCheck.Test.fail_reportf "%s" (Source.format_diags ds))

let unit_round_trip =
  let gen st = Gen_ast.unit_ st in
  let print u = Ast_print.unit_ u in
  QCheck.Test.make ~count ~name:"parser round trip (units)" (QCheck.make ~print gen) (fun u ->
      match Parser.parse_comp_unit (print u) with
      | Ast.Unit v -> Gen_ast.norm_unit v = Gen_ast.norm_unit u
      | Ast.Program _ -> false
      | exception Source.Compile_error ds -> QCheck.Test.fail_reportf "%s" (Source.format_diags ds))

(* ------------------------------------------ well-typed programs are accepted *)

let well_typed =
  QCheck.Test.make ~count ~name:"semant accepts well-typed programs, deterministically"
    (QCheck.make ~print:Fun.id Gen_prog.program) (fun src ->
      match Front.compile_string src, Front.compile_string src with
      | Ok a, Ok b -> Sable_ir.Quadjson.to_string a = Sable_ir.Quadjson.to_string b
      | Error e, _ | _, Error e -> QCheck.Test.fail_reportf "%s" e)

(* ------------------------------------------------------- garbage is refused *)

let examples =
  let dir = "../../examples" in
  if Sys.file_exists dir then
    Sys.readdir dir |> Array.to_list |> List.filter (fun f -> Filename.check_suffix f ".pas") |> List.sort compare
    |> List.map (fun f -> (f, Front.read_file (Filename.concat dir f)))
  else []

let no_exception src =
  match Front.compile_string src with
  | Ok _ -> true
  | Error e ->
      if String.length e >= 14 && String.sub e 0 14 = "internal error" then QCheck.Test.fail_reportf "%s" e else true
  | exception e -> QCheck.Test.fail_reportf "raised %s" (Printexc.to_string e)

let garbage_bytes =
  QCheck.Test.make ~count ~name:"random bytes: an Error, never an exception"
    QCheck.(string_gen_of_size Gen.(0 -- 200) Gen.char) (fun s ->
      match Front.compile_string s with
      | Ok _ -> false
      | Error _ -> no_exception s
      | exception e -> QCheck.Test.fail_reportf "raised %s" (Printexc.to_string e))

let vocabulary =
  List.map Lexer.Kw.to_string Lexer.Kw.all @ List.map Lexer.Sym.to_string Lexer.Sym.all @ [ "x"; "y"; "Integer"; "Char"; "string"; "1"; "$ff"; "'s'"; "#65"; "WriteLn"; "{$R+}"; "nil"; "true" ]

let garbage_tokens =
  let gen st = String.concat " " (List.init (Random.State.int st 60) (fun _ -> List.nth vocabulary (Random.State.int st (List.length vocabulary)))) in
  QCheck.Test.make ~count ~name:"random tokens: no exception" (QCheck.make ~print:Fun.id gen) (fun s ->
      (match Front.compile_string s with Ok _ -> () | Error _ -> ());
      no_exception s && no_exception ("program p; begin " ^ s ^ " end."))

(* An example with a few tokens deleted, duplicated or swapped. *)
let mutated =
  let gen st =
    let _, text = List.nth examples (Random.State.int st (List.length examples)) in
    let toks = Array.of_list (String.split_on_char ' ' text) in
    let n = Array.length toks in
    for _ = 1 to 1 + Random.State.int st 4 do
      let i = Random.State.int st n and j = Random.State.int st n in
      match Random.State.int st 3 with
      | 0 -> toks.(i) <- ""
      | 1 -> toks.(i) <- toks.(j)
      | _ -> let t = toks.(i) in toks.(i) <- toks.(j); toks.(j) <- t
    done;
    String.concat " " (Array.to_list toks)
  in
  QCheck.Test.make ~count ~name:"mutated examples: no exception" (QCheck.make ~print:Fun.id gen) no_exception

(* ---------------------------------------------------------- fixed cases *)

let failures = ref 0

let check name ok detail =
  if not ok then begin
    incr failures;
    Printf.printf "FAIL %s\n%s\n" name detail
  end

let fixed () =
  let n = ref 0 in
  List.iter
    (fun (f, text) ->
      incr n;
      match Front.compile_string text with
      | Ok _ -> ()
      | Error e -> check ("example " ^ f) false e)
    examples;
  (* the diagnostics Python gave, recorded next to each bad program *)
  let golden dir =
    if Sys.file_exists dir then
      Sys.readdir dir |> Array.to_list |> List.filter (fun f -> Filename.check_suffix f ".pas") |> List.sort compare
      |> List.iter (fun f ->
             let path = Filename.concat dir f in
             let errf = Filename.chop_suffix path ".pas" ^ ".err" in
             if Sys.file_exists errf then begin
               incr n;
               let want = String.trim (Front.read_file errf) in
               let got =
                 match Front.compile_program ~search:[] path with
                 | Ok _ -> ""
                 | Error e -> e
               in
               check path (got = want) (Printf.sprintf "want:\n%s\ngot:\n%s" want got)
             end)
  in
  golden "bad";
  if Sys.file_exists "units" then
    Sys.readdir "units" |> Array.to_list |> List.sort compare
    |> List.iter (fun d ->
           let dir = Filename.concat "units" d in
           let errf = Filename.concat dir "main.err" in
           if Sys.file_exists errf then begin
             incr n;
             let inc = Filename.concat dir "inc" in
             let search = if Sys.file_exists inc then [ inc ] else [] in
             (* args: "-I D" pairs, D relative to the directory *)
             let args = Filename.concat dir "args" in
             let search =
               if not (Sys.file_exists args) then search
               else
                 let rec go = function
                   | "-I" :: d :: r -> Filename.concat dir d :: go r
                   | _ :: r -> go r
                   | [] -> []
                 in
                 search
                 @ go (String.split_on_char ' ' (String.trim (Front.read_file args)) |> List.filter (( <> ) ""))
             in
             let want = String.trim (Front.read_file errf) in
             let got = match Front.compile_program ~search (Filename.concat dir "main.pas") with Ok _ -> "" | Error e -> e in
             check dir (got = want) (Printf.sprintf "want:\n%s\ngot:\n%s" want got)
           end);
  Printf.printf "fixed cases: %d run, %d failed\n" !n !failures

let () =
  fixed ();
  let props =
    [ lexer_round_trip; parser_round_trip; unit_round_trip; well_typed; garbage_bytes; garbage_tokens ]
    @ if examples <> [] then [ mutated ] else []
  in
  let r = QCheck_base_runner.run_tests ~verbose:true props in
  exit (if r <> 0 || !failures > 0 then 1 else 0)
