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

type isa = {
  machine : Machine.t;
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
      { machine = Aarch64;
        comment = "//";
        line_comment = "#";
        split = A64.split;
        parse = A64.parse;
        fill = (fun n _ -> A64.fill n);
        widths = [ ".byte", 1; ".hword", 2; ".short", 2; ".half", 2; ".2byte", 2; ".word", 4; ".long", 4;
                   ".4byte", 4; ".dword", 8; ".xword", 8; ".quad", 8; ".8byte", 8 ];
        align_is_p2 = true;
        ignored = [];
        short = 127 }
  | X86_64 ->
      { machine = X86_64;
        comment = "#";
        line_comment = "";
        split = split_plain;
        parse = X64.parse;
        fill = X64.pad;
        widths = [ ".byte", 1; ".word", 2; ".short", 2; ".value", 2; ".2byte", 2; ".long", 4; ".int", 4;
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

type line = { no : int; op : string; mutable args : string array; mutable insn : Insn.t option }

type item =
  | Lbl of string
  | Data of string * (int * string) list      (* bytes, (offset, symbol) of 8-byte references *)
  | Space of int
  | Align of int
  | Line of line

type macro = { params : string list; mutable body : string list (* newest first *) }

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
      Buffer.add_string b (match List.assoc_opt name vals with Some v -> v | None -> String.sub s !i (!j - !i));
      i := !j
    end else (Buffer.add_char b s.[!i]; incr i)
  done;
  Buffer.contents b

let is_numeric_ref a =
  let n = String.length a in
  n >= 2 && (a.[n - 1] = 'f' || a.[n - 1] = 'b') && String.for_all Insn.is_digit (String.sub a 0 (n - 1))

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
    Array.iteri (fun k it -> match it with Lbl name -> Hashtbl.replace label_at name k | _ -> ()) items;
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
                  else if !stretch < 0 || (!stretch > 0 && region.(j) = region.(k)) then Some (old.(j) + !stretch)
                  else if !stretch > 0 && old.(j) < address then None    (* unknown yet: keep the size *)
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

let assemble src machine =
  let m = isa machine in
  let items = Array.init 4 (fun _ -> ref []) in       (* newest first *)
  let add sec it = items.(sec) := it :: !(items.(sec)) in
  let where = Hashtbl.create 64 in
  let sec = ref text in
  let numeric = Hashtbl.create 16 and counter = ref 0 in
  let lines = ref [] and nlines = ref 0 in
  let refs = ref [] in
  let macros = Hashtbl.create 4 in
  let recording = ref None in
  let globals = ref [] in
  let align = Array.make 4 1 in
  let all = split_lines src in
  let work = ref (List.mapi (fun i raw -> (i + 1, raw)) all) in
  let expansions = ref 0 in
  let err no msg = raise (Asm_error (no, msg)) in
  while !work <> [] do
    let no, raw = List.hd !work in
    work := List.tl !work;
    let s = strip (strip_comment raw m.comment) in
    if m.line_comment <> "" && starts_with s m.line_comment then ()
    else match !recording with
    | Some (name, mac) ->
        let first = match String.split_on_char ' ' (String.map (fun c -> if is_space c then ' ' else c) s)
                          |> List.filter (( <> ) "") with w :: _ -> w | [] -> "" in
        if first = ".endm" then (Hashtbl.replace macros name mac; recording := None)
        else mac.body <- s :: mac.body
    | None ->
        let rec labels s =
          match match_label s with
          | None -> s
          | Some (name, e) ->
              let name =
                if String.for_all Insn.is_digit name then begin
                  incr counter;
                  let uniq = Printf.sprintf ".L%s.%d" name !counter in
                  Hashtbl.replace numeric name ((!nlines, uniq) :: Option.value ~default:[] (Hashtbl.find_opt numeric name));
                  uniq
                end else name in
              if Hashtbl.mem where name then err no (Printf.sprintf "label %s defined twice" name);
              Hashtbl.replace where name !sec;
              add !sec (Lbl name);
              labels (strip (String.sub s e (String.length s - e)))
        in
        let s = labels s in
        if s <> "" then begin
          let op, rest = match String.index_opt s ' ' with
            | Some p -> (String.sub s 0 p, String.sub s (p + 1) (String.length s - p - 1))
            | None -> (s, "") in
          let op = strip op and rest = strip rest in
          let args = if op <> "" && op.[0] = '.' then split_plain rest else m.split rest in
          if List.mem "" args then err no ("missing operand: " ^ s);
          let arg k = match List.nth_opt args k with Some a -> a | None -> raise (Bad_line "list index out of range") in
          try
            if Hashtbl.mem macros op then begin
              incr expansions;
              if !expansions > max_expansions then raise (Bad_line "too many macro expansions");
              let mac = Hashtbl.find macros op in
              if List.length args <> List.length mac.params then
                raise (Bad_line (Printf.sprintf "macro %s takes %d arguments" op (List.length mac.params)));
              let vals = List.combine mac.params args in
              work := List.map (fun b -> (no, substitute vals b)) (List.rev mac.body) @ !work
            end else if op = ".macro" then begin
              match split_words rest with
              | name :: params ->
                  let starts_ok c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' || c = '.' in
                  let ok = name <> "" && starts_ok name.[0]
                           && String.for_all (fun c -> X64.is_word c && c <> '$') name in
                  if not ok then raise (Bad_line ("bad macro name " ^ name));
                  recording := Some (name, { params = List.filter (( <> ) "") params; body = [] })
              | [] -> raise (Bad_line "bad macro name ")
            end
            else if op = ".text" then sec := text
            else if op = ".data" then sec := data
            else if op = ".bss" then sec := bss
            else if op = ".section" then begin
              let name = strip (List.hd (String.split_on_char ',' (arg 0))) in
              match section_index name with
              | Some i -> sec := i
              | None -> err no ("unknown section " ^ name)
            end
            else if op = ".globl" || op = ".global" then
              List.iter (fun g -> if not (List.mem g !globals) then globals := g :: !globals) args
            else if op = ".p2align" || op = ".align" || op = ".balign" then begin
              let a = number (arg 0) in
              let p2 = op = ".p2align" || (op = ".align" && m.align_is_p2) in
              let ok = if p2 then a >= 0 && a <= max_p2align
                else a >= 1 && a <= 1 lsl max_p2align && a land (a - 1) = 0 in
              if not ok then raise (Bad_line (Printf.sprintf "bad alignment: %s (a power of two up to %d)" (arg 0) (1 lsl max_p2align)));
              let n = if p2 then 1 lsl a else a in
              align.(!sec) <- max align.(!sec) n;
              add !sec (Align n)
            end
            else if op = ".zero" || op = ".space" then begin
              let n = number (arg 0) in
              if n < 0 || n > (if !sec = bss then max_bss else max_zero) then
                raise (Bad_line (Printf.sprintf "bad size: %s (0 to %d in .bss, to %d elsewhere)" (arg 0) max_bss max_zero));
              add !sec (Space n)
            end
            else if List.mem_assoc op m.widths then begin
              if !sec = bss then err no "data in .bss";
              let width = List.assoc op m.widths in
              let buf = Buffer.create 16 and drefs = ref [] in
              List.iter (fun a ->
                  if is_num (strip a) then begin
                    let le = Bytes.create 8 in
                    Bytes.set_int64_le le 0 (fst (number64 a));
                    Buffer.add_subbytes buf le 0 width
                  end else if width = 8 then begin
                    drefs := (Buffer.length buf, a) :: !drefs;
                    Buffer.add_string buf (String.make 8 '\000')
                  end else err no ("a symbol needs 8 bytes: " ^ a)) args;
              if args <> [] then add !sec (Data (Buffer.contents buf, List.rev !drefs))   (* .byte alone is nothing *)
            end
            else if op = ".ascii" || op = ".asciz" || op = ".string" then begin
              if !sec = bss then err no "data in .bss";
              List.iter (fun a -> add !sec (Data (parse_string a ^ (if op <> ".ascii" then "\000" else ""), []))) args
            end
            else if List.mem op m.ignored then ()
            else if op <> "" && op.[0] = '.' then err no ("unknown directive " ^ op)
            else begin
              if !sec <> text then err no "instruction outside .text";
              List.iteri (fun k a -> if is_numeric_ref a then refs := (!nlines, k, a) :: !refs) args;
              let ln = { no; op; args = Array.of_list args; insn = None } in
              lines := ln :: !lines;
              incr nlines;
              add !sec (Line ln)
            end
          with Bad_line msg | Insn.Bad msg | Isa.Encode_error msg -> err no msg
        end
  done;
  (match !recording with
   | Some (name, _) -> err (List.length all) (Printf.sprintf ".macro %s without .endm" name)
   | None -> ());
  let lines = Array.of_list (List.rev !lines) in
  List.iter (fun (li, k, a) ->
      let n = String.length a in
      let name = String.sub a 0 (n - 1) in
      let defs = Option.value ~default:[] (Hashtbl.find_opt numeric name) in     (* newest first *)
      let found =
        if a.[n - 1] = 'f' then List.fold_left (fun acc (at, u) -> if at > li then Some u else acc) None defs
        else List.find_map (fun (at, u) -> if at <= li then Some u else None) defs in
      match found with
      | Some u -> lines.(li).args.(k) <- u
      | None -> err lines.(li).no ("no label " ^ a))
    (List.rev !refs);
  Array.iter (fun ln ->
      try ln.insn <- Some (m.parse ln.op (Array.to_list ln.args)) with
      | Insn.Bad msg | Bad_line msg | Isa.Encode_error msg ->
          err ln.no (Printf.sprintf "%s %s: %s" ln.op (String.concat ", " (Array.to_list ln.args)) msg))
    lines;
  (* pass 2 *)
  let symbols = ref [] and symtab = Hashtbl.create 64 and relocs = ref [] in
  let sections = Array.make 4 Bytes.empty and bss_size = ref 0 in
  for s = 0 to 3 do
    let its = Array.of_list (List.rev !(items.(s))) in
    let long = relax its where s m.short in
    let pos, size, _ = layout its long in
    let out = Buffer.create (if s = bss then 0 else size) in
    let after_data = ref false in       (* the last item that took room was data, not an instruction *)
    Array.iteri (fun k it ->
        match it with
        | Lbl name ->
            let sy = { sname = name; ssec = s; soff = pos.(k) } in
            symbols := sy :: !symbols;
            Hashtbl.replace symtab name sy
        | Data (d, drefs) ->
            if s <> bss then Buffer.add_string out d;
            after_data := true;                   (* even .ascii "", as GNU as *)
            List.iter (fun (off, sym) ->
                relocs := { rsec = s; roff = pos.(k) + off; kind = Abs64; sym; addend = 0; rd = 0 } :: !relocs) drefs
        | Space n ->
            if s <> bss then Buffer.add_string out (String.make n '\000');
            after_data := true                    (* even .zero 0 *)
        | Align a ->
            let pad = (((- pos.(k)) mod a) + a) mod a in
            if s <> bss then Buffer.add_string out (if s = text then m.fill pad !after_data else String.make pad '\000')
        | Line { insn = Some i; _ } ->
            let c = i.encode long.(k) in
            Buffer.add_string out c.data;
            after_data := false;
            List.iter (fun (f : Insn.fixup) ->
                relocs := { rsec = s; roff = pos.(k) + f.foff; kind = f.fkind; sym = f.fsym; addend = f.faddend; rd = 0 }
                          :: !relocs) c.fixups
        | Line _ -> assert false)
      its;
    if s = bss then bss_size := size else sections.(s) <- Buffer.to_bytes out
  done;
  { machine; sections; bss_size = !bss_size; align; symbols = Array.of_list (List.rev !symbols); symtab;
    globals = List.rev !globals; relocs = Array.of_list (List.rev !relocs) }
