(* The assembler for AArch64 and x86-64: assembly text to a relocatable object.
   A port of Sable/sable/asm/twopass.py, which explains the passes: read the
   lines into items (labels, data, alignments, instructions; macros expanded),
   lay them out, growing the x86-64 jumps that do not reach until none grows
   (gas's passes, so that the jumps are the size GNU as makes them),
   then encode, every reference to a symbol a relocation.

   Python counterpart: Sable/sable/asm/twopass.py.
   Book: Sable/doc/13-asm.md, Sable/doc/18-targets.md.
   Algorithm: two passes, with jump relaxation as GNU as does it. *)

open Assembler
module Machine = Sable_ir.Machine

(* What differs between the two assembly languages: one value per machine, built by [isa]. *)
type isa = {
  comment : string;                       (* what starts a comment *)
  line_comment : string;                  (* starts a comment at the start of a line only *)
  split : string -> string list;          (* operands *)
  parse : string -> string list -> Insn.t;
  fill : int -> bool -> string;           (* n bytes of padding in code, after data or not *)
  widths : (string * int) list;           (* data directives -> bytes *)
  align_is_p2 : bool;                     (* .align n means 2**n (else n bytes) *)
  ignored : string list;                  (* directives that change nothing here *)
  short : int;                            (* a short jump reaches -(short + 1)..short *)
}

(* operands split at commas outside brackets and strings *)
let split_plain s =
  let out = ref [] (* newest first *) in
  let cur = Buffer.create 16 in
  let depth = ref 0 in
  let in_string = ref false in
  let finish () =
    out := strip (Buffer.contents cur) :: !out;
    Buffer.clear cur in
  String.iteri (fun i c ->
      if c = '"' && (i = 0 || s.[i - 1] <> '\\') then in_string := not !in_string;
      if not !in_string then begin
        if c = '[' then incr depth;
        if c = ']' then decr depth
      end;
      if c = ',' && !depth = 0 && not !in_string then finish ()
      else Buffer.add_char cur c) s;
  if strip (Buffer.contents cur) <> "" || !out <> [] then finish ();
  List.rev !out

let isa : Machine.t -> isa = function
  | Aarch64 ->
      { comment = "//";
        line_comment = "#";
        split = A64.split;
        parse = A64.parse;
        fill = (fun n _ -> A64.fill n);
        widths =
          [ ".byte", 1; ".hword", 2; ".short", 2; ".half", 2; ".2byte", 2; ".word", 4; ".long", 4;
            ".4byte", 4; ".dword", 8; ".xword", 8; ".quad", 8; ".8byte", 8 ];
        align_is_p2 = true;
        ignored = [];
        short = 127 }
  | X86_64 ->
      { comment = "#";
        line_comment = "";
        split = split_plain;
        parse = X64.parse;
        fill = X64.pad;
        widths =
          [ ".byte", 1; ".word", 2; ".short", 2; ".value", 2; ".2byte", 2; ".long", 4; ".int", 4;
            ".4byte", 4; ".quad", 8; ".8byte", 8 ];
        align_is_p2 = false;
        ignored = [ ".intel_syntax" ];
        short = 127 }
  | Riscv64 -> invalid_arg "no assembler for riscv64"

let strip_comment s start =
  let n = String.length s and k = String.length start in
  let rec go i q =
    if i >= n then s
    else
      let q = if s.[i] = '"' && (i = 0 || s.[i - 1] <> '\\') then not q else q in
      if (not q) && i + k <= n && String.sub s i k = start then String.sub s 0 i else go (i + 1) q
  in
  go 0 false

let starts_with s p = String.length s >= String.length p && String.sub s 0 (String.length p) = p

(* The lines of a program: what each holds and where it goes. *)

(* An instruction line, made by pass 1 ([instruction]); [insn] is filled in once, when [read]
   parses the lines, after the numeric labels are resolved in [args]. *)
type line = {
  no : int;                      (** the line number in the source *)
  op : string;                   (** the mnemonic *)
  args : string array;           (** the operands, as written (numeric references resolved) *)
  mutable insn : Insn.t option;  (** the parsed instruction *)
}

type item =
  | Lbl of string
  | Data of string * (int * string) list      (* bytes, (offset, symbol) of 8-byte references *)
  | Space of int
  | Align of int
  | Line of line

(* A macro: made by .macro, its body grows line by line until .endm. *)
type macro = {
  params : string list;
  mutable body : string list;  (** the lines, newest first *)
}

let max_expansions = 10000

let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '\011' || c = '\012'

(* re.split(r"[\s,]+", s) *)
let split_words s =
  let parts = ref [] and cur = Buffer.create 8 in
  let flush () = parts := Buffer.contents cur :: !parts; Buffer.clear cur in
  let i = ref 0 and n = String.length s in
  while !i < n do
    if is_space s.[!i] || s.[!i] = ',' then begin
      flush ();
      while !i < n && (is_space s.[!i] || s.[!i] = ',') do incr i done
    end else (Buffer.add_char cur s.[!i]; incr i)
  done;
  flush ();
  List.rev !parts

(* \\(\w+) replaced by the macro's arguments *)
let substitute vals s =
  let b = Buffer.create (String.length s) and n = String.length s in
  let w c = Insn.is_digit c || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' in
  let i = ref 0 in
  while !i < n do
    if s.[!i] = '\\' && !i + 1 < n && w s.[!i + 1] then begin
      let j = ref (!i + 1) in
      while !j < n && w s.[!j] do incr j done;
      let name = String.sub s (!i + 1) (!j - !i - 1) in
       let value =
         match List.assoc_opt name vals with Some v -> v | None -> String.sub s !i (!j - !i)
       in
       Buffer.add_string b value;
      i := !j
    end else (Buffer.add_char b s.[!i]; incr i)
  done;
  Buffer.contents b

let is_numeric_ref a =
  let n = String.length a in
  n >= 2 && (a.[n - 1] = 'f' || a.[n - 1] = 'b')
  && String.for_all Insn.is_digit (String.sub a 0 (n - 1))

let layout items long =
  let n = Array.length items in
  let pos = Array.make n 0 and labels = Hashtbl.create 64 in
  let at = ref 0 in
  Array.iteri (fun k it ->
      pos.(k) <- !at;
      match it with
      | Lbl name -> Hashtbl.replace labels name !at
      | Data (d, _) -> at := !at + String.length d
      | Space s -> at := !at + s
      | Align a -> at := !at + ((((- !at) mod a) + a) mod a)
      | Line { insn = Some i; _ } -> at := !at + i.size long.(k)
      | Line _ -> assert false)
    items;
  (pos, !at, labels)

(* Which jumps are long: those to another section or another file from the
   start, then those found out of reach, pass after pass, as gas finds them.
   Each pass walks the items in order with the stretch (how much the items
   before have grown in this pass; an alignment can also shrink). A jump
   measures from the end of its one-byte opcode to its label and is short while
   that is in -short..short + 1. A label before the jump has its new offset; a
   label after it its old one, plus the stretch if the stretch is negative or no
   alignment lies between; and if that leaves a forward label behind the jump,
   the jump keeps its size for this pass. *)
let relax items where sec short =
  let n = Array.length items in
  let long = Array.make n true in
  let near = Array.make n None in
  Array.iteri (fun k it ->
      match it with
      | Line { insn = Some { target = Some t; _ }; _ } when Hashtbl.find_opt where t = Some sec ->
          long.(k) <- false;
          near.(k) <- Some t
      | _ -> ())
    items;
  if Array.for_all (( = ) None) near then long
  else begin
    let label_at = Hashtbl.create 64 in
    Array.iteri
      (fun k it -> match it with Lbl name -> Hashtbl.replace label_at name k | _ -> ())
      items;
    let region = Array.make n 0 and r = ref 0 in           (* alignments before each item *)
    Array.iteri (fun k it -> region.(k) <- !r; match it with Align _ -> incr r | _ -> ()) items;
    let modp a m = ((a mod m) + m) mod m in
    let rec pass old =
      let next = Array.make n 0 in
      let stretch = ref 0 and grown = ref false in
      Array.iteri (fun k it ->
          next.(k) <- old.(k) + !stretch;
          let growth = match it, near.(k) with
            | Align a, _ -> modp (- next.(k)) a - modp (- old.(k)) a
            | Line { insn = Some i; _ }, Some t when not long.(k) ->
                let j = Hashtbl.find label_at t in
                let address = next.(k) + 1 in                (* after the opcode *)
                let target =
                  if j <= k then Some next.(j)
                  else if !stretch < 0 || (!stretch > 0 && region.(j) = region.(k)) then
                    Some (old.(j) + !stretch)
                  (* unknown yet: keep the size *)
                  else if !stretch > 0 && old.(j) < address then None
                  else Some old.(j) in
                (match target with
                 | Some t when t - address < - short || t - address > short + 1 ->
                     long.(k) <- true; i.size true - i.size false
                 | _ -> 0)
            | _ -> 0 in
          if growth <> 0 then (stretch := !stretch + growth; grown := true))
        items;
      if !grown then pass next
    in
    let old, _, _ = layout items long in
    pass old;
    long
  end

(* Section: pass 1, the reader.  Labels, directives and macros make the
   items of each section; instructions are parsed at the end, once [1f] and
   [1b] are known (Python's Reader). *)

(* An operand [1f] or [1b] of an instruction, to resolve once every label is known. *)
type numeric_ref = {
  line_index : int;  (** the instruction's index among the lines *)
  operand : int;     (** which operand of it *)
  text : string;     (** as written: "1f" or "1b" *)
}

(* The macros: those defined so far, and the one being recorded. *)
type macros = {
  defs : (string, macro) Hashtbl.t;
  mutable recording : (string * macro) option;  (** between .macro and .endm *)
  mutable expansions : int;                     (** how many calls so far (a loop would not end) *)
}

(* The state of pass 1, made by [new_reader] for one source and mutated by every line read;
   the passes after it read [items], [where], [align], [globals]. *)
type reader = {
  isa : isa;
  items : item list array;  (** per section, newest first *)
  where : (string, int) Hashtbl.t;  (** label -> its section *)
  mutable sec : int;        (** the current section *)
  numeric : (string, (int * string) list) Hashtbl.t;
      (** "1" -> (instruction index, unique name), newest first *)
  mutable counter : int;    (** makes the numeric labels' names unique *)
  mutable lines : line list;  (** the instructions, newest first *)
  mutable nlines : int;       (** their number *)
  mutable refs : numeric_ref list;  (** newest first *)
  macros : macros;
  mutable globals : string list;  (** newest first *)
  align : int array;        (** per section: its least alignment *)
  mutable work : (int * string) list;  (** the lines still to read, the next first *)
}

let new_reader isa =
  { isa; items = Array.make 4 []; where = Hashtbl.create 64; sec = text;
    numeric = Hashtbl.create 16; counter = 0; lines = []; nlines = 0; refs = [];
    macros = { defs = Hashtbl.create 4; recording = None; expansions = 0 };
    globals = []; align = Array.make 4 1; work = [] }

let add r it = r.items.(r.sec) <- it :: r.items.(r.sec)
let err no msg = raise (Asm_error (no, msg))

(* The first word of a line. *)
let first_word s =
  match
    String.split_on_char ' ' (String.map (fun c -> if is_space c then ' ' else c) s)
    |> List.filter (( <> ) "")
  with
  | w :: _ -> w
  | [] -> ""

(* Define the labels at the start of [s]; the rest of the line.  A numeric
   label gets a unique name. *)
let rec define_labels r no s =
  match match_label s with
  | None -> s
  | Some (name, e) ->
    let name =
      if String.for_all Insn.is_digit name then begin
        r.counter <- r.counter + 1;
        let uniq = Printf.sprintf ".L%s.%d" name r.counter in
        let earlier = Option.value ~default:[] (Hashtbl.find_opt r.numeric name) in
        Hashtbl.replace r.numeric name ((r.nlines, uniq) :: earlier);
        uniq
      end
      else name
    in
    if Hashtbl.mem r.where name then err no (Printf.sprintf "label %s defined twice" name);
    Hashtbl.replace r.where name r.sec;
    add r (Lbl name);
    define_labels r no (strip (String.sub s e (String.length s - e)))

(* A macro's body, its parameters replaced, goes before the next line. *)
let expand r no op args =
  r.macros.expansions <- r.macros.expansions + 1;
  if r.macros.expansions > max_expansions then raise (Bad_line "too many macro expansions");
  let mac = Hashtbl.find r.macros.defs op in
  if List.length args <> List.length mac.params then
    raise (Bad_line (Printf.sprintf "macro %s takes %d arguments" op (List.length mac.params)));
  let vals = List.combine mac.params args in
  r.work <- List.map (fun b -> (no, substitute vals b)) (List.rev mac.body) @ r.work

(* [.macro name params]: the lines up to [.endm] are its body. *)
let start_macro r rest =
  match split_words rest with
  | name :: params ->
    let starts_ok c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' || c = '.' in
    let ok =
      name <> "" && starts_ok name.[0] && String.for_all (fun c -> X64.is_word c && c <> '$') name
    in
    if not ok then raise (Bad_line ("bad macro name " ^ name));
    r.macros.recording <- Some (name, { params = List.filter (( <> ) "") params; body = [] })
  | [] -> raise (Bad_line "bad macro name ")

(* [.p2align], [.align] or [.balign]. *)
let align_directive r op arg0 =
  let a = number arg0 in
  let p2 = op = ".p2align" || (op = ".align" && r.isa.align_is_p2) in
  let ok =
    if p2 then a >= 0 && a <= max_p2align
    else a >= 1 && a <= 1 lsl max_p2align && a land (a - 1) = 0
  in
  if not ok then
    raise
      (Bad_line
         (Printf.sprintf "bad alignment: %s (a power of two up to %d)" arg0 (1 lsl max_p2align)));
  let n = if p2 then 1 lsl a else a in
  r.align.(r.sec) <- max r.align.(r.sec) n;
  add r (Align n)

(* [.zero n] or [.space n]. *)
let zero_directive r arg0 =
  let n = number arg0 in
  if n < 0 || n > (if r.sec = bss then max_bss else max_zero) then
    raise
      (Bad_line
         (Printf.sprintf "bad size: %s (0 to %d in .bss, to %d elsewhere)" arg0 max_bss max_zero));
  add r (Space n)

(* A data directive of the machine's widths: numbers, or symbols' addresses in 8 bytes. *)
let data_directive r no op args =
  if r.sec = bss then err no "data in .bss";
  let width = List.assoc op r.isa.widths in
  let buf = Buffer.create 16 and drefs = ref [] in
  let add_value a =
    if is_num (strip a) then begin
      let le = Bytes.create 8 in
      Bytes.set_int64_le le 0 (fst (number64 a));
      Buffer.add_subbytes buf le 0 width
    end
    else if width = 8 then begin
      drefs := (Buffer.length buf, a) :: !drefs;
      Buffer.add_string buf (String.make 8 '\000')
    end
    else err no ("a symbol needs 8 bytes: " ^ a)
  in
  List.iter add_value args;
  (* .byte alone is nothing, not even data before an alignment *)
  if args <> [] then add r (Data (Buffer.contents buf, List.rev !drefs))

(* An instruction, parsed later; its [1f] and [1b] operands are noted. *)
let instruction r no op args =
  if r.sec <> text then err no "instruction outside .text";
  List.iteri
    (fun k a ->
      if is_numeric_ref a then
        r.refs <- { line_index = r.nlines; operand = k; text = a } :: r.refs)
    args;
  let ln = { no; op; args = Array.of_list args; insn = None } in
  r.lines <- ln :: r.lines;
  r.nlines <- r.nlines + 1;
  add r (Line ln)

(* A macro call, a directive or an instruction. *)
let statement r no op rest args =
  let arg k =
    match List.nth_opt args k with Some a -> a | None -> raise (Bad_line "list index out of range")
  in
  if Hashtbl.mem r.macros.defs op then expand r no op args
  else if op = ".macro" then start_macro r rest
  else if op = ".text" then r.sec <- text
  else if op = ".data" then r.sec <- data
  else if op = ".bss" then r.sec <- bss
  else if op = ".section" then begin
    let name = strip (List.hd (String.split_on_char ',' (arg 0))) in
    match section_index name with Some i -> r.sec <- i | None -> err no ("unknown section " ^ name)
  end
  else if op = ".globl" || op = ".global" then
    List.iter (fun g -> if not (List.mem g r.globals) then r.globals <- g :: r.globals) args
  else if op = ".p2align" || op = ".align" || op = ".balign" then align_directive r op (arg 0)
  else if op = ".zero" || op = ".space" then zero_directive r (arg 0)
  else if List.mem_assoc op r.isa.widths then data_directive r no op args
  else if op = ".ascii" || op = ".asciz" || op = ".string" then begin
    if r.sec = bss then err no "data in .bss";
    let terminator = if op <> ".ascii" then "\000" else "" in
    List.iter (fun a -> add r (Data (parse_string a ^ terminator, []))) args
  end
  else if List.mem op r.isa.ignored then ()
  else if op <> "" && op.[0] = '.' then err no ("unknown directive " ^ op)
  else instruction r no op args

(* One line: its labels, then its directive or instruction; inside a macro
   definition, a line of its body. *)
let read_line r no raw =
  let s = strip (strip_comment raw r.isa.comment) in
  if r.isa.line_comment <> "" && starts_with s r.isa.line_comment then ()
  else
    match r.macros.recording with
    | Some (name, mac) ->
      if first_word s = ".endm" then begin
        Hashtbl.replace r.macros.defs name mac;
        r.macros.recording <- None
      end
      else mac.body <- s :: mac.body
    | None ->
      let s = define_labels r no s in
      if s <> "" then begin
        let op, rest =
          match String.index_opt s ' ' with
          | Some p -> (String.sub s 0 p, String.sub s (p + 1) (String.length s - p - 1))
          | None -> (s, "")
        in
        let op = strip op and rest = strip rest in
        let args = if op <> "" && op.[0] = '.' then split_plain rest else r.isa.split rest in
        (* "a,,b" or "a," (GNU as: missing operand) *)
        if List.mem "" args then err no ("missing operand: " ^ s);
        try statement r no op rest args
        with Bad_line msg | Insn.Bad msg | Isa.Encode_error msg -> err no msg
      end

(* Each [1f] or [1b] operand becomes the unique name of the nearest label
   [1] after or before its instruction. *)
let resolve_numeric_labels r (lines : line array) =
  let resolve { line_index = li; operand = k; text = a } =
    let n = String.length a in
    let name = String.sub a 0 (n - 1) in
    let defs = Option.value ~default:[] (Hashtbl.find_opt r.numeric name) in  (* newest first *)
    let found =
      if a.[n - 1] = 'f' then
        List.fold_left (fun acc (at, u) -> if at > li then Some u else acc) None defs
      else List.find_map (fun (at, u) -> if at <= li then Some u else None) defs
    in
    match found with
    | Some u -> lines.(li).args.(k) <- u
    | None -> err lines.(li).no ("no label " ^ a)
  in
  List.iter resolve (List.rev r.refs)

(* Read every line of [src], then parse the instructions. *)
let read r src =
  let all = split_lines src in
  r.work <- List.mapi (fun i raw -> (i + 1, raw)) all;
  while r.work <> [] do
    let no, raw = List.hd r.work in
    r.work <- List.tl r.work;
    read_line r no raw
  done;
  (match r.macros.recording with
   | Some (name, _) -> err (List.length all) (Printf.sprintf ".macro %s without .endm" name)
   | None -> ());
  let lines = Array.of_list (List.rev r.lines) in
  resolve_numeric_labels r lines;
  let parse ln =
    try ln.insn <- Some (r.isa.parse ln.op (Array.to_list ln.args))
    with Insn.Bad msg | Bad_line msg | Isa.Encode_error msg ->
      err ln.no (Printf.sprintf "%s %s: %s" ln.op (String.concat ", " (Array.to_list ln.args)) msg)
  in
  Array.iter parse lines

(* Section: passes 2 and 3, layout and encoding. *)

(* What the encoding of the sections collects: made in [assemble], filled by [encode_section]
   once per section, and then copied into the object. *)
type encoded = {
  mutable symbols : symbol list;  (** newest first *)
  symtab : (string, symbol) Hashtbl.t;
  mutable relocs : reloc list;  (** newest first *)
  sections : bytes array;       (** by section; each is set when that section is encoded *)
  mutable bss_size : int;
}

(* Section [s]: lay it out (relaxing jumps), then encode it into [out]. *)
let encode_section (enc : encoded) m (its : item array) where s =
  let long = relax its where s m.short in
  let pos, size, _ = layout its long in
  let out = Buffer.create (if s = bss then 0 else size) in
  let add_reloc off kind sym addend =
    enc.relocs <- { sec = s; off; kind; sym; addend; rd = 0 } :: enc.relocs
  in
  (* the last item that took room was data, not an instruction *)
  let after_data = ref false in
  let encode k = function
    | Lbl name ->
      let sy = { name; sec = s; off = pos.(k) } in
      enc.symbols <- sy :: enc.symbols;
      Hashtbl.replace enc.symtab name sy
    | Data (d, drefs) ->
      if s <> bss then Buffer.add_string out d;
      after_data := true;  (* even .ascii "", as GNU as *)
      List.iter (fun (off, sym) -> add_reloc (pos.(k) + off) Abs64 sym 0) drefs
    | Space n ->
      if s <> bss then Buffer.add_string out (String.make n '\000');
      after_data := true  (* even .zero 0 *)
    | Align a ->
      let pad = ((-pos.(k) mod a) + a) mod a in
      if s <> bss then
        Buffer.add_string out (if s = text then m.fill pad !after_data else String.make pad '\000')
    | Line { insn = Some i; _ } ->
      let c = i.encode long.(k) in
      Buffer.add_string out c.data;
      after_data := false;
      List.iter
        (fun (f : Insn.fixup) -> add_reloc (pos.(k) + f.off) f.kind f.sym f.addend)
        c.fixups
    | Line _ -> assert false
  in
  Array.iteri encode its;
  if s = bss then enc.bss_size <- size else enc.sections.(s) <- Buffer.to_bytes out

(** AArch64 or x86-64 assembly text to an object. *)
let assemble src machine =
  let m = isa machine in
  let r = new_reader m in
  read r src;
  let enc =
    { symbols = []; symtab = Hashtbl.create 64; relocs = []; sections = Array.make 4 Bytes.empty;
      bss_size = 0 }
  in
  for s = 0 to 3 do
    encode_section enc m (Array.of_list (List.rev r.items.(s))) r.where s
  done;
  { machine; sections = enc.sections; bss_size = enc.bss_size; align = r.align;
    symbols = Array.of_list (List.rev enc.symbols); symtab = enc.symtab;
    globals = List.rev r.globals; relocs = Array.of_list (List.rev enc.relocs) }
