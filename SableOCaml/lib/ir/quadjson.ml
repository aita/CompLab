(* Quad IR as JSON, in the format of Sable/lean/QUAD.md (port of quadjson.py).
   Operands are a temp (a JSON integer) or {"imm": v}.

   Python counterpart: Sable/sable/quadjson.py.
   Book: Sable/doc/03-quad.md; Sable/lean/QUAD.md. *)

open Quad

let int i = Json.Int (Int64.of_int i)
let opt f = function None -> Json.Null | Some x -> f x
let opnd = function Temp t -> int t | Imm v -> Json.Assoc [ ("imm", Json.Int v) ]
let str s = Json.String s
let o = opnd

let quad_json (q : quad) : Json.t =
  let k s rest = Json.Assoc (("k", str s) :: rest) in
  match q with
  | Bin { dst; op; a; b } -> k "bin" [ ("dst", int dst); ("op", str (spelling op)); ("a", o a); ("b", o b) ]
  | Copy { dst; src } -> k "copy" [ ("dst", int dst); ("src", o src) ]
  | Load { dst; base; off; width } ->
    k "load" [ ("dst", int dst); ("base", int base); ("off", Json.Int off); ("width", int width) ]
  | Store { base; off; src; width } ->
    k "store" [ ("base", int base); ("off", Json.Int off); ("src", o src); ("width", int width) ]
  | FrameAddr { dst; slot; base } -> k "frameaddr" [ ("dst", int dst); ("slot", opt int slot); ("base", opt int base) ]
  | Addr { dst; sym } -> k "addr" [ ("dst", int dst); ("sym", str sym) ]
  | Call { dst; fn; args; link } ->
    k "call" [ ("dst", opt int dst); ("fn", str fn); ("args", Json.List (List.map o args)); ("link", opt o link) ]
  | Check { code; rel; a; b } -> k "check" [ ("code", int code); ("rel", str (spelling rel)); ("a", o a); ("b", o b) ]
  | Phi p ->
    k "phi" [ ("dst", int p.pdst); ("args", Json.List (List.map (fun (b, v) -> Json.List [ int b; o v ]) p.pargs)) ]

let term_json (t : term) : Json.t =
  let k s rest = Json.Assoc (("k", str s) :: rest) in
  match t with
  | Branch { rel; a; b; then_; else_ } ->
    k "branch" [ ("rel", str (spelling rel)); ("a", o a); ("b", o b); ("then", int then_); ("else", int else_) ]
  | Jump { target } -> k "jump" [ ("target", int target) ]
  | Ret { value } -> k "ret" [ ("value", opt o value) ]

let module_json (m : module_) : Json.t =
  Json.Assoc
    ([ ("version", int 1);
      ("main", str m.main);
      ( "data",
        Json.List
          (List.map
             (fun d ->
               Json.Assoc
                 [ ("label", str d.label); ("size", int d.dsize); ("align", int d.dalign);
                   ( "init",
                     opt (fun s -> Json.List (List.init (String.length s) (fun i -> int (Char.code s.[i])))) d.init );
                   ("readonly", Json.Bool d.readonly) ])
             m.data) );
      ( "functions",
        Json.List
          (List.map
             (fun f ->
               Json.Assoc
                 ([ ("name", str f.name); ("params", Json.List (List.map int f.params)); ("link", opt int f.link);
                   ("entry", int f.entry); ("next_temp", int f.next_temp); ("next_block", int f.next_block) ]
                 @ (if f.fregs then [ ("fregs", Json.Bool true) ] else [])
                 @ [
                   ( "slots",
                     Json.List
                       (List.map
                          (fun (sid, (s : slot)) -> Json.List [ int sid; int s.size; int s.align; str s.name ])
                          (Ordered_table.bindings f.slots)) );
                   ( "blocks",
                     Json.List
                       (List.map
                          (fun b ->
                            Json.Assoc
                              [ ("id", int b.id);
                                ("phis", Json.List (List.map (fun p -> quad_json (Phi p)) b.phis));
                                ("body", Json.List (List.map quad_json b.body)); ("term", term_json b.term) ])
                          (blocks f)) ) ]))
             m.functions) ) ]
    (* reals (doc/23-real.md): the routines with real arguments or results; absent when none *)
    @ (if m.fsig = [] then []
       else
         [ ( "fsig",
             Json.Assoc
               (List.map
                  (fun (k, (a, r)) -> (k, Json.List [ Json.List (List.map (fun b -> Json.Bool b) a); Json.Bool r ]))
                  (List.sort (fun (a, _) (b, _) -> compare a b) m.fsig)) ) ]))

let to_string m = Json.to_string (module_json m)

(* Reading the JSON back into a module. *)

let read_opnd = function
  | Json.Int v -> Temp (Int64.to_int v)
  | j -> Imm (Json.to_wrapped_int64 (Json.member "imm" j))

let width j =
  match Json.to_int j with 1 | 8 as w -> w | w -> Json.error "width %d" w

let get_op j =
  let s = Json.to_string_v j in
  match op_of_spelling s with Some o -> o | None -> Json.error "unknown op %s" s

type item = Q of quad | T of term

let read_item (j : Json.t) : item =
  let m k = Json.member k j in
  let i k = Json.to_int (m k) in
  let o k = read_opnd (m k) in
  let oi k = Json.to_option Json.to_int (m k) in
  match Json.to_string_v (m "k") with
  | "bin" -> Q (Bin { dst = i "dst"; op = get_op (m "op"); a = o "a"; b = o "b" })
  | "copy" -> Q (Copy { dst = i "dst"; src = o "src" })
  | "load" -> Q (Load { dst = i "dst"; base = i "base"; off = Json.to_wrapped_int64 (m "off"); width = width (m "width") })
  | "store" -> Q (Store { base = i "base"; off = Json.to_wrapped_int64 (m "off"); src = o "src"; width = width (m "width") })
  | "frameaddr" -> Q (FrameAddr { dst = i "dst"; slot = oi "slot"; base = oi "base" })
  | "addr" -> Q (Addr { dst = i "dst"; sym = Json.to_string_v (m "sym") })
  | "call" ->
    Q (Call { dst = oi "dst"; fn = Json.to_string_v (m "fn");
              args = List.map read_opnd (Json.to_list (m "args"));
              link = Json.to_option read_opnd (m "link") })
  | "check" -> Q (Check { code = i "code"; rel = get_op (m "rel"); a = o "a"; b = o "b" })
  | "phi" ->
    let args =
      List.map
        (fun p -> match Json.to_list p with [ b; v ] -> (Json.to_int b, read_opnd v) | _ -> Json.error "phi arg")
        (Json.to_list (m "args"))
    in
    (* like a Python dict: a repeated key keeps its first position, last value *)
    let p = { pdst = i "dst"; pargs = [] } in
    List.iter (fun (b, v) -> phi_set p b v) args;
    Q (Phi p)
  | "branch" -> T (Branch { rel = get_op (m "rel"); a = o "a"; b = o "b"; then_ = i "then"; else_ = i "else" })
  | "jump" -> T (Jump { target = i "target" })
  | "ret" -> T (Ret { value = Json.to_option read_opnd (m "value") })
  | k -> Json.error "unknown quad kind %s" k

let read_quad j = match read_item j with Q q -> q | T _ -> Json.error "terminator in a block body"
let read_term j = match read_item j with T t -> t | Q _ -> Json.error "a block must end in a terminator"

let read_module (j : Json.t) : module_ =
  if Json.member_opt "version" j <> Some (Json.Int 1L) then Json.error "Quad JSON version must be 1";
  let data =
    List.map
      (fun d ->
        let m k = Json.member k d in
        { label = Json.to_string_v (m "label"); dsize = Json.to_int (m "size"); dalign = Json.to_int (m "align");
          init =
            Json.to_option
              (fun l -> String.of_seq (List.to_seq (List.map (fun x -> Char.chr (Json.to_int x land 255)) (Json.to_list l))))
              (m "init");
          readonly = (match Json.member_opt "readonly" d with Some v -> Json.to_bool v | None -> false) })
      (Json.to_list (Json.member "data" j))
  in
  let functions =
    List.map
      (fun fj ->
        let m k = Json.member k fj in
        let f =
          mk_function ~name:(Json.to_string_v (m "name")) ~params:(List.map Json.to_int (Json.to_list (m "params")))
            ~link:(Json.to_option Json.to_int (m "link")) ~entry:(Json.to_int (m "entry"))
            ~next_temp:(Json.to_int (m "next_temp")) ~next_block:(Json.to_int (m "next_block"))
            ~fregs:(match Json.member_opt "fregs" fj with Some v -> Json.to_bool v | None -> false) ()
        in
        List.iter
          (fun bj ->
            let bm k = Json.member k bj in
            let id = Json.to_int (bm "id") in
            let phis =
              List.map (fun p -> match read_quad p with Phi p -> p | _ -> Json.error "not a phi") (Json.to_list (bm "phis"))
            in
            let body = List.map read_quad (Json.to_list (bm "body")) in
            Ordered_table.replace f.blocks id { id; phis; body; term = read_term (bm "term") })
          (Json.to_list (m "blocks"));
        List.iter
          (fun s ->
            match Json.to_list s with
            | [ sid; size; align; name ] ->
              Ordered_table.replace f.slots (Json.to_int sid)
                { size = Json.to_int size; align = Json.to_int align; name = Json.to_string_v name }
            | _ -> Json.error "bad slot")
          (Json.to_list (m "slots"));
        f)
      (Json.to_list (Json.member "functions" j))
  in
  let fsig =
    match Json.member_opt "fsig" j with
    | None -> []
    | Some (Json.Assoc l) ->
      List.map
        (fun (k, v) ->
          match Json.to_list v with
          | [ a; r ] -> (k, (List.map Json.to_bool (Json.to_list a), Json.to_bool r))
          | _ -> Json.error "bad fsig")
        l
    | Some _ -> Json.error "bad fsig"
  in
  { functions; data; main = Json.to_string_v (Json.member "main" j); exports = []; fsig }

let of_string s = read_module (Json.parse s)
