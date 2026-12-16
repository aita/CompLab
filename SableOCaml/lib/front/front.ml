(* The front end as a whole: source text to Quad IR (Sable/sable/driver.py).

   [compile_string] compiles one program held in a string. [compile_program]
   compiles a source file together with every unit it uses (appendix B §1):
   one Quad module per unit and one for the program. *)

open Source
module Q = Sable_ir.Quad

let internal exn = "internal error: " ^ Printexc.to_string exn

(* One module from several, for the interpreter (Python's driver.merge).
   Labels are already distinct; frame slots are numbered per module, so each
   module's are moved past the previous ones'. The input modules are changed. *)
let merge ?(main = "sable_main") (modules : Q.module_ list) : Q.module_ =
  let module OT = Sable_ir.Ordered_table in
  let move b (f : Q.function_) =
    if b = 0 then f
    else begin
      let slots = OT.create () in
      OT.iter (fun s v -> OT.replace slots (s + b) v) f.slots;
      List.iter
        (fun (blk : Q.block) ->
          List.iter (function Q.FrameAddr ({ slot = Some s; _ } as r) -> r.slot <- Some (s + b) | _ -> ()) blk.body)
        (Q.blocks f);
      { f with slots }
    end
  in
  (* base: the slots of the modules before; top: the highest slot of this one *)
  let _, parts =
    List.fold_left_map
      (fun base (m : Q.module_) ->
        let top = List.fold_left (fun top (f : Q.function_) -> List.fold_left max top (OT.keys f.slots)) 0 m.functions in
        (base + top, (List.map (move base) m.functions, m.data)))
      0 modules
  in
  (* fsig: Python's dict.update, module after module *)
  let fsig =
    List.fold_left
      (fun acc (m : Q.module_) ->
        List.fold_left
          (fun acc (k, v) ->
            if List.mem_assoc k acc then List.map (fun (k', v') -> if k' = k then (k, v) else (k', v')) acc
            else acc @ [ (k, v) ])
          acc m.fsig)
      [] modules
  in
  { Q.functions = List.concat_map fst parts; data = List.concat_map snd parts; main; exports = []; fsig }

(* ------------------------------------------------------------------ paths *)

(* Python's pathlib spelling of a path: no "." components, no doubled or
   trailing "/". *)
let norm_path (p : string) : string =
  let abs = String.length p > 0 && p.[0] = '/' in
  let parts = List.filter (fun s -> s <> "" && s <> ".") (String.split_on_char '/' p) in
  let s = String.concat "/" parts in
  if abs then "/" ^ s else if s = "" then "." else s

let parent (p : string) : string =
  let p = norm_path p in
  match String.rindex_opt p '/' with
  | Some 0 -> "/"
  | Some i -> String.sub p 0 i
  | None -> "."

let join d f = norm_path (if d = "/" then "/" ^ f else d ^ "/" ^ f)

let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () -> really_input_string ic (in_channel_length ic))

let is_file p = Sys.file_exists p && not (Sys.is_directory p)

(* ------------------------------------------------------------------ units *)

(* A diagnostic and the file its positions are in. *)
exception Located of string * (pos * string) list

(* The positions of a diagnostic that has no file yet are in [path]. *)
let at path f = try f () with Compile_error ds -> raise (Located (path, ds))

type unit_state = {
  ast : Ast.unit_;
  upath : string;
  checker : Semant.checker;
  sym : Semant.unit_sym;
}

(* One module of a compilation: the program, or one unit. *)
type part = {
  name : string;                 (* as declared in its 'program' or 'unit' heading *)
  path : string;
  is_unit : bool;
  uses : string list;            (* the units it uses (a unit: its interface's), in order *)
  info : Semant.info;
  lowered : Lower.lowered;
}

(* A part checked but not lowered yet: every part is checked before any is
   lowered, as in Python. *)
type checked = { cinfo : Semant.info; finish : Lower.lowered -> part }

let checked ~name ~path ~is_unit ~uses info =
  { cinfo = info; finish = (fun lowered -> { name; path; is_unit; uses; info; lowered }) }

(* The units of one compilation, each read once (appendix B §1.2-1.3). *)
type units = {
  include_ : string list;
  full : bool;                   (* false: used units are read up to "implementation" *)
  tables : Semant.info;          (* the side tables all modules share *)
  loaded : (string, unit_state) Hashtbl.t;
  mutable order : unit_state list;   (* reversed: each after the units it uses *)
  mutable stack : Ast.name list;     (* reversed: the units whose interfaces are being read *)
}

let rec loader us where : Semant.loader = fun n -> load us n where

and load us (n : Ast.name) where : Semant.unit_sym =
  let stack = List.rev us.stack in
  if List.exists (fun (u : Ast.name) -> u.id = n.id) stack then begin
    let rec drop = function (u : Ast.name) :: r when u.id <> n.id -> drop r | l -> l in
    let cycle = drop stack in
    let names = List.map (fun (u : Ast.name) -> u.text) cycle @ [ (List.hd cycle).text ] in
    raise (error n.npos ("circular unit reference: " ^ String.concat " -> " names))
  end;
  match Hashtbl.find_opt us.loaded n.id with
  | Some u -> u.sym
  | None ->
      let fname = n.id ^ ".pas" in
      let path =
        match List.find_opt (fun d -> is_file (join d fname)) (where :: us.include_) with
        | Some d -> join d fname
        | None -> raise (error n.npos (Printf.sprintf "unit '%s' not found" n.text))
      in
      let text = read_file path in
      if not (String.is_valid_utf_8 text) then
        raise (error n.npos (Printf.sprintf "cannot read %s: not a UTF-8 text file" fname));
      let ast = at path (fun () -> Parser.parse_comp_unit ~iface_only:(not us.full) text) in
      match ast with
      | Ast.Program _ -> raise (error n.npos (Printf.sprintf "%s is a program, not unit '%s'" fname n.text))
      | Ast.Unit u ->
          if u.uname.id <> n.id then
            raise (error n.npos (Printf.sprintf "%s declares unit '%s', not '%s'" fname u.uname.text n.text));
          (interface us u path).sym

and interface us (ast : Ast.unit_) path : unit_state =
  us.stack <- ast.uname :: us.stack;
  let ch = Semant.new_checker ~info:(Semant.share us.tables) ~load:(loader us (parent path)) () in
  let sym =
    Fun.protect ~finally:(fun () -> us.stack <- List.tl us.stack)
      (fun () -> at path (fun () -> Semant.unit_interface ch ast))
  in
  let u = { ast; upath = path; checker = ch; sym } in
  Hashtbl.replace us.loaded ast.uname.id u;
  us.order <- u :: us.order;
  u

let uses_of us (names : Ast.name list) =
  List.filter_map
    (fun (n : Ast.name) -> Option.map (fun u -> u.sym.Semant.uname) (Hashtbl.find_opt us.loaded n.id))
    names

let implementation us (u : unit_state) : checked =
  let info = at u.upath (fun () -> Semant.unit_implementation u.checker u.ast) in
  checked ~name:u.ast.uname.text ~path:u.upath ~is_unit:true ~uses:(uses_of us u.ast.iuses) info

(* SysReal (runtime/sysreal.pas), checked and lowered as a unit of this
   compilation: the routines that every module using Real calls. *)
let real_unit us : part =
  match Parser.parse_comp_unit Sysreal_src.text with
  | Ast.Unit u ->
      let c = implementation us (interface us u "sysreal.pas") in
      c.finish (Lower.lower_ex c.cinfo)
  | Ast.Program _ -> assert false

let new_units ?(search = []) ?(full = true) () =
  { include_ = List.map norm_path search; full; tables = Semant.new_info (); loaded = Hashtbl.create 8; order = [];
    stack = [] }

(* Check and lower a source file: a program with every unit it uses, directly
   or not, or a unit. The first part is the file's own; the units follow,
   each after the units it uses. With [full] false (sablec -c) the units
   used are read only up to "implementation" and only the file's own part
   is returned, as Python's front_file(full=False). *)
let front_file ?(search = []) ?(full = true) (path : string) : part list =
  let path = norm_path path in
  let us = new_units ~search ~full () in
  let ast = at path (fun () -> Parser.parse_comp_unit (read_file path)) in
  let parts =
    match ast with
    | Ast.Unit u ->
        let root = implementation us (interface us u path) in
        let rest = if full then List.filter (fun x -> x.ast != u) (List.rev us.order) else [] in
        root :: List.map (implementation us) rest
    | Ast.Program p ->
        let ch = Semant.new_checker ~info:(Semant.share us.tables) ~load:(loader us (parent path)) () in
        let info = at path (fun () -> Semant.program_with ch p) in
        let root = checked ~name:p.pname ~path ~is_unit:false ~uses:(uses_of us p.uses) info in
        root :: List.map (implementation us) (if full then List.rev us.order else [])
  in
  let parts = List.map (fun c -> c.finish (Lower.lower_ex c.cinfo)) parts in
  (* a module that uses Real uses SysReal; it uses no unit, so it comes first
     after the root (units come after the units they use: link_dynamic) *)
  if full && List.exists (fun p -> p.info.Semant.reals) parts
     && not (List.exists (fun p -> p.name = Semant.real_unit) parts) then begin
    let parts = List.map (fun p -> if p.info.Semant.reals then { p with uses = p.uses @ [ Semant.real_unit ] } else p) parts in
    match parts with
    | root :: rest -> root :: real_unit us :: rest
    | [] -> parts
  end
  else parts

let format_located path ds =
  String.concat "\n" (List.map (fun (p, m) -> Printf.sprintf "%s:%s: %s" path (show_pos p) m) ds)

(* Every module of a program, the program's first and then each unit after
   the units it uses (Python's order), or the diagnostics as Python prints
   them: "path:line:col: message", the path being the file they are in. *)
let compile_program_ex ?(full = true) ~(search : string list) (path : string) : (part list, string) result =
  match front_file ~search ~full path with
  | parts -> Ok parts
  | exception Located (p, ds) -> Error (format_located p ds)
  | exception Compile_error ds -> Error (format_located (norm_path path) ds)
  | exception Sys_error m -> Error m
  | exception (Stack_overflow | Out_of_memory as e) -> raise e
  | exception e -> Error (internal e)

let lowered p = p.lowered

let compile_program ~(search : string list) (path : string) : ((string * Q.module_) list, string) result =
  Result.map (List.map (fun p -> (p.name, (lowered p).m))) (compile_program_ex ~search path)

(* ------------------------------------------------------------ one string *)

let front_string (text : string) : Semant.info * Lower.lowered =
  let prog = Parser.parse text in
  let info = Semant.check prog in
  (info, Lower.lower_ex info)

(* The Quad module of a program, or its diagnostics as Python prints them
   ("line:col: message", one per line, sorted). *)
let compile_string (text : string) : (Q.module_, string) result =
  match front_string text with
  | info, l ->
      (* a program that uses Real comes with SysReal, merged into its module *)
      if info.Semant.reals then Ok (merge [ l.m; (real_unit (new_units ())).lowered.m ]) else Ok l.m
  | exception Compile_error ds -> Error (format_diags ds)
  | exception (Stack_overflow | Out_of_memory as e) -> raise e
  | exception e -> Error (internal e)

