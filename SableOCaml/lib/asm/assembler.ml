(* The assembler: RISC-V assembly text to a relocatable object.

   Two passes. The first reads each line, gives numeric local labels (1:, 1f,
   1b) unique names, handles the directives and fixes the size of every
   instruction -- the only instruction whose size depends on its operand is
   li, and its operand is a number, so sizes are known without knowing any
   address. The second encodes.

   Nothing that refers to a symbol is resolved here, not even a branch to the
   next line: each such reference becomes a relocation that the linker fills
   in once it has placed the sections. *)

exception Asm_error of int * string

let error_message = function
  | Asm_error (line, msg) -> Printf.sprintf "line %d: %s" line msg
  | e -> Printexc.to_string e

(* The four sections, by index. *)
let text = 0
let rodata = 1
let data = 2
let bss = 3
let section_names = [| ".text"; ".rodata"; ".data"; ".bss" |]

let section_index = function
  | ".text" -> Some 0 | ".rodata" -> Some 1 | ".data" -> Some 2 | ".bss" -> Some 3 | _ -> None

type kind = BRANCH | JAL | CALL | PCREL | ABS64

let kind_name = function
  | BRANCH -> "BRANCH" | JAL -> "JAL" | CALL -> "CALL" | PCREL -> "PCREL" | ABS64 -> "ABS64"

type reloc = {
  rsec : int;
  roff : int;
  kind : kind;
  sym : string;
  addend : int;
  rd : int;          (* for CALL and PCREL: the register of the pair *)
}

type symbol = { sname : string; ssec : int; soff : int }

type obj = {
  sections : Bytes.t array;          (* .bss is always empty *)
  bss_size : int;
  align : int array;
  symbols : symbol array;            (* in definition order *)
  symtab : (string, symbol) Hashtbl.t;
  globals : string list;             (* in .globl order, without duplicates *)
  relocs : reloc array;              (* in the order they were made *)
}

let size o sec = if sec = bss then o.bss_size else Bytes.length o.sections.(sec)
let is_global o name = List.mem name o.globals
let find_symbol o name = Hashtbl.find_opt o.symtab name

(* ------------------------------------------------------------------ lexing *)

let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '\011' || c = '\012'

let strip s =
  let n = String.length s in
  let i = ref 0 and j = ref (n - 1) in
  while !i < n && is_space s.[!i] do incr i done;
  while !j >= !i && is_space s.[!j] do decr j done;
  String.sub s !i (!j - !i + 1)

let strip_comment s =
  let b = Buffer.create (String.length s) in
  let q = ref false in
  (try
     String.iteri (fun i c ->
         if c = '"' && (i = 0 || s.[i - 1] <> '\\') then q := not !q;
         if c = '#' && not !q then raise Exit;
         Buffer.add_char b c) s
   with Exit -> ());
  Buffer.contents b

let split_operands s =
  let parts = ref [] and cur = Buffer.create 16 and q = ref false in
  String.iteri (fun i c ->
      if c = '"' && (i = 0 || s.[i - 1] <> '\\') then q := not !q;
      if c = ',' && not !q then begin
        parts := strip (Buffer.contents cur) :: !parts;
        Buffer.clear cur
      end else Buffer.add_char cur c) s;
  let last = strip (Buffer.contents cur) in
  List.rev (if last <> "" then last :: !parts else !parts)

let parse_string s =
  let n = String.length s in
  if not (n >= 2 && s.[0] = '"' && s.[n - 1] = '"') then
    invalid_arg ("string expected: " ^ s);
  let body = String.sub s 1 (n - 2) in
  let out = Buffer.create n in
  let m = String.length body in
  let i = ref 0 in
  while !i < m do
    let c = body.[!i] in
    if c = '\\' && !i + 1 < m then begin
      (match body.[!i + 1] with
       | 'n' -> Buffer.add_char out '\n'
       | 't' -> Buffer.add_char out '\t'
       | 'r' -> Buffer.add_char out '\r'
       | '0' -> Buffer.add_char out '\000'
       | c -> Buffer.add_char out c);
      i := !i + 2
    end else begin
      Buffer.add_char out c;
      incr i
    end
  done;
  Buffer.contents out

let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')

(* a decimal or 0x number, with an optional sign *)
let is_num s =
  let n = String.length s in
  let i = if n > 0 && (s.[0] = '+' || s.[0] = '-') then 1 else 0 in
  if n - i > 2 && s.[i] = '0' && s.[i + 1] = 'x' then begin
    let ok = ref true in
    for k = i + 2 to n - 1 do if not (is_hex s.[k]) then ok := false done;
    !ok
  end else if n - i >= 1 then begin
    let ok = ref true in
    for k = i to n - 1 do if not (is_digit s.[k]) then ok := false done;
    !ok
  end else false

(* A number as Python's int(s, 0) reads it, wrapped to 64 bits; [exact] says
   whether it fits an OCaml int. *)
let number64 s : int64 * bool =
  let s = strip s in
  if not (is_num s) then invalid_arg ("number expected: " ^ s);
  let neg = s.[0] = '-' in
  let i = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in
  let hex = String.length s - i > 2 && s.[i + 1] = 'x' in
  let digits = String.sub s (if hex then i + 2 else i) (String.length s - (if hex then i + 2 else i)) in
  if (not hex) && String.length digits > 1 && digits.[0] = '0'
     && String.exists (fun c -> c <> '0') digits then
    invalid_arg (Printf.sprintf "invalid literal for int() with base 0: '%s'" s);
  let base = if hex then 16L else 10L in
  let v = ref 0L and exact = ref true in
  String.iter (fun c ->
      let d = if is_digit c then Char.code c - 48
        else (Char.code (Char.lowercase_ascii c) - 87) in
      let nv = Int64.add (Int64.mul !v base) (Int64.of_int d) in
      (* OCaml ints hold 63 bits: stay below 2^61 to be safe *)
      if Int64.compare !v 0x0FFF_FFFF_FFFF_FFFFL > 0 then exact := false;
      v := nv) digits;
  if Int64.compare !v 0L < 0 || Int64.compare !v 0x1FFF_FFFF_FFFF_FFFFL > 0 then exact := false;
  ((if neg then Int64.neg !v else !v), !exact)

(* Python's str(int(s, 0)) of a number literal of any size *)
let big_decimal s =
  let s = strip s in
  let neg = s.[0] = '-' in
  let i = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in
  let hex = String.length s - i > 2 && s.[i + 1] = 'x' in
  let base = if hex then 16 else 10 in
  let limbs = ref [] in          (* little-endian, base 10^4 *)
  String.iteri (fun k c ->
      if k >= (if hex then i + 2 else i) then begin
        let d = if is_digit c then Char.code c - 48 else Char.code (Char.lowercase_ascii c) - 87 in
        let carry = ref d in
        limbs := List.map (fun l -> let x = l * base + !carry in carry := x / 10000; x mod 10000) !limbs;
        while !carry > 0 do limbs := !limbs @ [ !carry mod 10000 ]; carry := !carry / 10000 done
      end) s;
  match List.rev !limbs with
  | [] -> "0"
  | top :: rest -> (if neg then "-" else "") ^ string_of_int top ^ String.concat "" (List.map (Printf.sprintf "%04d") rest)

(* A number that does not fit is clamped; Isa's messages print it as Python would. *)
let number s : int =
  let v, exact = number64 s in
  if exact then Int64.to_int v
  else begin
    let c = if String.length (strip s) > 0 && (strip s).[0] = '-' then min_int else max_int in
    Isa.big_shown := Some (c, big_decimal s);
    c
  end

(* Limits that keep absurd directives from exhausting memory (as Python's
   assembler.py): .p2align up to 2^16, .zero up to 1 TiB in .bss (only a
   size) and 256 MiB elsewhere (bytes). *)
let max_p2align = 16
let max_bss = 1 lsl 40
let max_zero = 1 lsl 28

type line = { no : int; lsec : int; loff : int; op : string; args : string array }

(* ------------------------------------------------------------- the passes *)

let instr_words op args =
  match op with
  | "li" -> List.length (Isa.li_sequence 0 (fst (number64 args.(1))))
  | "la" | "call" | "tail" | "lla" -> 2
  | _ -> 1

let reg s =
  match Isa.reg_of_name s with Some r -> r | None -> invalid_arg ("not a register: " ^ s)

(* the operand without spaces must be OFF(REG) *)
let mem s =
  let s = String.concat "" (String.split_on_char ' ' s) in
  let n = String.length s in
  let fail () = invalid_arg ("memory operand expected: " ^ s) in
  if n < 3 || s.[n - 1] <> ')' then fail ();
  match String.rindex_opt s '(' with
  | None -> fail ()
  | Some p ->
      let r = String.sub s (p + 1) (n - p - 2) in
      if r = "" || not (String.for_all (fun c -> is_digit c || c = '_' ||
                                                 (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) r)
      then fail ();
      let off = String.sub s 0 p in
      ((if off = "" then 0 else number off), reg r)

let swapped = [ "bgt", "blt"; "ble", "bge"; "bgtu", "bltu"; "bleu", "bgeu" ]
let zero_branch = [ "beqz", ("beq", false); "bnez", ("bne", false); "bltz", ("blt", false);
                    "bgez", ("bge", false); "blez", ("bge", true); "bgtz", ("blt", true) ]

let encode (ln : line) (relocs : reloc list ref) : int list =
  let op = ln.op and a = ln.args in
  let reloc kind sym rd =
    relocs := { rsec = ln.lsec; roff = ln.loff; kind; sym; addend = 0; rd } :: !relocs in
  match List.assoc_opt op Isa.r_ops with
  | Some (o, f3, f7) -> let r0 = reg a.(0) in let r1 = reg a.(1) in [ Isa.r_type o f3 f7 r0 r1 (reg a.(2)) ]
  | None ->
  match List.assoc_opt op Isa.i_ops with
  | Some (o, f3) -> let r0 = reg a.(0) in let r1 = reg a.(1) in [ Isa.i_type o f3 r0 r1 (number a.(2)) ]
  | None ->
  if List.mem_assoc op Isa.shifts then
    let r0 = reg a.(0) in let r1 = reg a.(1) in [ Isa.shift op r0 r1 (number a.(2)) ]
  else match List.assoc_opt op Isa.loads with
  | Some f3 -> let off, base = mem a.(1) in [ Isa.i_type 0x03 f3 (reg a.(0)) base off ]
  | None ->
  match List.assoc_opt op Isa.stores with
  | Some f3 -> let off, base = mem a.(1) in [ Isa.s_type 0x23 f3 base (reg a.(0)) off ]
  | None ->
  if List.mem_assoc op Isa.branches || List.mem_assoc op swapped || List.mem_assoc op zero_branch
  then begin
    let op, r1, r2, target =
      match List.assoc_opt op swapped, List.assoc_opt op zero_branch with
      | Some op', _ -> let r1 = reg a.(1) in let r2 = reg a.(0) in (op', r1, r2, a.(2))
      | None, Some (op', swap) ->
          let r1, r2 = if swap then (0, reg a.(0)) else (reg a.(0), 0) in
          (op', r1, r2, a.(1))
      | None, None -> let r1 = reg a.(0) in let r2 = reg a.(1) in (op, r1, r2, a.(2))
    in
    reloc BRANCH target 0;
    [ Isa.b_type 0x63 (List.assoc op Isa.branches) r1 r2 0 ]
  end else
    match op with
    | "lui" -> let r0 = reg a.(0) in [ Isa.u_type 0x37 r0 (number a.(1)) ]
    | "auipc" -> let r0 = reg a.(0) in [ Isa.u_type 0x17 r0 (number a.(1)) ]
    | "jal" ->
        let rd, target = if Array.length a = 1 then (1, a.(0)) else let r = reg a.(0) in (r, a.(1)) in
        reloc JAL target 0;
        [ Isa.j_type 0x6F rd 0 ]
    | "jalr" ->
        if Array.length a = 1 then [ Isa.i_type 0x67 0 1 (reg a.(0)) 0 ]
        else let off, base = mem a.(1) in [ Isa.i_type 0x67 0 (reg a.(0)) base off ]
    | "ecall" -> [ 0x00000073 ]
    | "ebreak" -> [ 0x00100073 ]
    | "nop" -> [ Isa.i_type 0x13 0 0 0 0 ]
    | "li" -> let r0 = reg a.(0) in Isa.li_sequence r0 (fst (number64 a.(1)))
    | "mv" -> let r0 = reg a.(0) in [ Isa.i_type 0x13 0 r0 (reg a.(1)) 0 ]
    | "not" -> let r0 = reg a.(0) in [ Isa.i_type 0x13 4 r0 (reg a.(1)) (-1) ]
    | "neg" -> let r0 = reg a.(0) in [ Isa.r_type 0x33 0 0x20 r0 0 (reg a.(1)) ]
    | "seqz" -> let r0 = reg a.(0) in [ Isa.i_type 0x13 3 r0 (reg a.(1)) 1 ]
    | "snez" -> let r0 = reg a.(0) in [ Isa.r_type 0x33 3 0 r0 0 (reg a.(1)) ]
    | "sltz" -> let r0 = reg a.(0) in [ Isa.r_type 0x33 2 0 r0 (reg a.(1)) 0 ]
    | "sgtz" -> let r0 = reg a.(0) in [ Isa.r_type 0x33 2 0 r0 0 (reg a.(1)) ]
    | "j" -> reloc JAL a.(0) 0; [ Isa.j_type 0x6F 0 0 ]
    | "ret" -> [ Isa.i_type 0x67 0 0 1 0 ]
    | "la" | "lla" ->
        let rd = reg a.(0) in
        reloc PCREL a.(1) rd;
        [ Isa.u_type 0x17 rd 0; Isa.i_type 0x13 0 rd rd 0 ]
    | "call" -> reloc CALL a.(0) 1; [ Isa.u_type 0x17 1 0; Isa.i_type 0x67 0 1 1 0 ]
    | "tail" -> reloc CALL a.(0) 6; [ Isa.u_type 0x17 6 0; Isa.i_type 0x67 0 0 6 0 ]
    | _ -> invalid_arg ("unknown instruction " ^ op)

(* a label (identifier or digits, then a colon) at the start of s, and where the rest begins *)
let match_label s =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && is_space s.[!i] do incr i done;
  let st = !i in
  let word c = is_digit c || c = '_' || c = '.' || c = '$'
               || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') in
  if st < n && (s.[st] = '_' || s.[st] = '.' || s.[st] = '$'
                || (s.[st] >= 'a' && s.[st] <= 'z') || (s.[st] >= 'A' && s.[st] <= 'Z')) then begin
    let j = ref (st + 1) in
    while !j < n && word s.[!j] do incr j done;
    if !j < n && s.[!j] = ':' then Some (String.sub s st (!j - st), !j + 1) else None
  end else if st < n && is_digit s.[st] then begin
    let j = ref (st + 1) in
    while !j < n && is_digit s.[!j] do incr j done;
    if !j < n && s.[!j] = ':' then Some (String.sub s st (!j - st), !j + 1) else None
  end else None

let is_numeric_ref a =
  let n = String.length a in
  n >= 2 && (a.[n - 1] = 'f' || a.[n - 1] = 'b')
  && String.for_all is_digit (String.sub a 0 (n - 1))

(* Python's str.splitlines: lines end at \n, \r, \r\n, \v, \f, \x1c-\x1e,
   U+0085, U+2028 and U+2029 (UTF-8); no empty line after the last end. *)
let split_lines text =
  let n = String.length text in
  let lines = ref [] and start = ref 0 and i = ref 0 in
  let cut len = lines := String.sub text !start (!i - !start) :: !lines; i := !i + len; start := !i in
  while !i < n do
    match text.[!i] with
    | '\r' when !i + 1 < n && text.[!i + 1] = '\n' -> cut 2
    | '\n' | '\r' | '\x0b' | '\x0c' | '\x1c' | '\x1d' | '\x1e' -> cut 1
    | '\xc2' when !i + 1 < n && text.[!i + 1] = '\x85' -> cut 2
    | '\xe2' when !i + 2 < n && text.[!i + 1] = '\x80' && (text.[!i + 2] = '\xa8' || text.[!i + 2] = '\xa9') -> cut 3
    | _ -> incr i
  done;
  if !start < n then lines := String.sub text !start (n - !start) :: !lines;
  List.rev !lines

let assemble (src : string) : obj =
  let bufs = Array.init 4 (fun _ -> Buffer.create 256) in
  let bss_size = ref 0 in
  let align = Array.make 4 1 in
  let symtab = Hashtbl.create 64 in
  let symbols = ref [] in
  let globals = ref [] in
  let relocs = ref [] in
  let sec = ref text in
  let lines = ref [] and nlines = ref 0 in
  let numeric : (string, (int * string) list) Hashtbl.t = Hashtbl.create 16 in
  let counter = ref 0 in
  let pending = ref [] in
  let here () = if !sec = bss then !bss_size else Buffer.length bufs.(!sec) in
  List.iteri (fun idx raw ->
      let no = idx + 1 in
      let s = ref (strip (strip_comment raw)) in
      let continue = ref true in
      while !continue do
        match match_label !s with
        | None -> continue := false
        | Some (name, e) ->
            let name =
              if String.for_all is_digit name then begin
                incr counter;
                let uniq = Printf.sprintf ".L%s.%d" name !counter in
                let prev = Option.value ~default:[] (Hashtbl.find_opt numeric name) in
                Hashtbl.replace numeric name (prev @ [ (!nlines, uniq) ]);
                uniq
              end else name in
            if Hashtbl.mem symtab name then
              raise (Asm_error (no, Printf.sprintf "label %s defined twice" name));
            let sy = { sname = name; ssec = !sec; soff = here () } in
            Hashtbl.replace symtab name sy;
            symbols := sy :: !symbols;
            s := strip (String.sub !s e (String.length !s - e))
      done;
      let s = !s in
      if s <> "" then begin
        let op, rest = match String.index_opt s ' ' with
          | Some p -> (String.sub s 0 p, String.sub s (p + 1) (String.length s - p - 1))
          | None -> (s, "") in
        let args = split_operands (strip rest) in
        let arg k = match List.nth_opt args k with Some a -> a | None -> invalid_arg "list index out of range" in
        try
          match op with
          | ".text" -> sec := text
          | ".data" -> sec := data
          | ".bss" -> sec := bss
          | ".section" ->
              let name = List.hd (String.split_on_char ',' (arg 0)) in
              (match section_index name with
               | Some i -> sec := i
               | None -> raise (Asm_error (no, "unknown section " ^ name)))
          | ".globl" | ".global" ->
              List.iter (fun g -> if not (List.mem g !globals) then globals := !globals @ [ g ]) args
          | ".p2align" | ".align" | ".balign" ->
              let a = number (arg 0) in
              if not (if op = ".balign" then a >= 1 && a <= 1 lsl max_p2align && a land (a - 1) = 0
                      else a >= 0 && a <= max_p2align) then
                invalid_arg (Printf.sprintf "bad alignment: %s (a power of two up to %d)" (arg 0) (1 lsl max_p2align));
              let n = if op = ".balign" then a else 1 lsl a in
              align.(!sec) <- max align.(!sec) n;
              let pad = ((- here ()) mod n + n) mod n in
              if !sec = bss then bss_size := !bss_size + pad
              else if !sec = text && pad mod 4 = 0 then
                for _ = 1 to pad / 4 do Buffer.add_string bufs.(!sec) "\x13\x00\x00\x00" done
              else Buffer.add_string bufs.(!sec) (String.make pad '\000')
          | ".zero" | ".space" ->
              let n = number (arg 0) in
              if n < 0 || n > (if !sec = bss then max_bss else max_zero) then
                invalid_arg (Printf.sprintf "bad size: %s (0 to %d in .bss, to %d elsewhere)" (arg 0) max_bss max_zero);
              if !sec = bss then bss_size := !bss_size + n
              else Buffer.add_string bufs.(!sec) (String.make n '\000')
          | ".byte" | ".half" | ".word" | ".dword" | ".quad" ->
              if !sec = bss then raise (Asm_error (no, "data in .bss"));
              let width = match op with ".byte" -> 1 | ".half" -> 2 | ".word" -> 4 | _ -> 8 in
              List.iter (fun a ->
                  if is_num a then begin
                    let v, _ = number64 a in
                    for k = 0 to width - 1 do
                      Buffer.add_char bufs.(!sec)
                        (Char.chr (Int64.to_int (Int64.logand (Int64.shift_right_logical v (8 * k)) 0xFFL)))
                    done
                  end else if width = 8 then begin
                    relocs := { rsec = !sec; roff = here (); kind = ABS64; sym = a; addend = 0; rd = 0 } :: !relocs;
                    Buffer.add_string bufs.(!sec) (String.make 8 '\000')
                  end else raise (Asm_error (no, "a symbol needs 8 bytes: " ^ a))) args
          | ".ascii" | ".asciz" | ".string" ->
              List.iter (fun a ->
                  Buffer.add_string bufs.(!sec) (parse_string a);
                  if op <> ".ascii" then Buffer.add_char bufs.(!sec) '\000') args
          | _ when String.length op > 0 && op.[0] = '.' ->
              raise (Asm_error (no, "unknown directive " ^ op))
          | _ ->
              if !sec <> text then raise (Asm_error (no, "instruction outside .text"));
              let args = Array.of_list args in
              let sz = 4 * instr_words op args in
              Array.iteri (fun k a -> if is_numeric_ref a then pending := (!nlines, k, a) :: !pending) args;
              lines := { no; lsec = !sec; loff = here (); op; args } :: !lines;
              incr nlines;
              Buffer.add_string bufs.(!sec) (String.make sz '\000')
        with
        | Invalid_argument m | Failure m ->
            raise (Asm_error (no, if m = "index out of bounds" then "list index out of range" else m))
        | Isa.Encode_error m -> raise (Asm_error (no, m))
      end) (split_lines src);
  let lines = Array.of_list (List.rev !lines) in
  (* numeric labels: 1f is the next definition after the reference, 1b the last one before *)
  List.iter (fun (li, k, r) ->
      let name = String.sub r 0 (String.length r - 1) and d = r.[String.length r - 1] in
      let defs = Option.value ~default:[] (Hashtbl.find_opt numeric name) in
      let cand = List.filter_map (fun (at, u) ->
          if (d = 'f' && at > li) || (d = 'b' && at <= li) then Some u else None) defs in
      match cand with
      | [] -> raise (Asm_error (lines.(li).no, "no label " ^ r))
      | c :: _ ->
          lines.(li).args.(k) <- (if d = 'f' then c else List.nth cand (List.length cand - 1)))
    (List.rev !pending);
  (* pass 2: encode *)
  let secs = Array.map Buffer.to_bytes bufs in
  Array.iter (fun ln ->
      let words =
        try encode ln relocs with
        | Invalid_argument m | Failure m | Isa.Encode_error m ->
            let m = if m = "index out of bounds" then "list index out of range" else m in
            raise (Asm_error (ln.no, Printf.sprintf "%s %s: %s" ln.op
                                 (String.concat ", " (Array.to_list ln.args)) m))
        | Not_found ->
            raise (Asm_error (ln.no, Printf.sprintf "%s %s: not found" ln.op
                                 (String.concat ", " (Array.to_list ln.args))))
      in
      List.iteri (fun k w -> Bytes.set_int32_le secs.(ln.lsec) (ln.loff + 4 * k) (Int32.of_int w)) words)
    lines;
  { sections = secs; bss_size = !bss_size; align;
    symbols = Array.of_list (List.rev !symbols); symtab;
    globals = !globals; relocs = Array.of_list (List.rev !relocs) }
