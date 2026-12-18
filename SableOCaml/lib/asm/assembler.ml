(* The assembler: RISC-V assembly text to a relocatable object.

   Python counterpart: Sable/sable/asm/assembler.py.
   Book: Sable/doc/13-asm.md.
   Algorithm: a classic two-pass assembler (Levine, Linkers and Loaders, ch. 1).

   Two passes. The first reads each line, gives numeric local labels (1:, 1f,
   1b) unique names, handles the directives and fixes the size of every
   instruction -- the only instruction whose size depends on its operand is
   li, and its operand is a number, so sizes are known without knowing any
   address. The second encodes.

   Nothing that refers to a symbol is resolved here, not even a branch to the
   next line: each such reference becomes a relocation that the linker fills
   in once it has placed the sections.

   Operands are evaluated left to right except where noted, as the error
   messages (Python's) depend on which bad operand is found first. *)

exception Asm_error of int * string

(* An error in the current line: [Asm_error] once the line number is known. *)
exception Bad_line of string

let fail fmt = Printf.ksprintf (fun m -> raise (Bad_line m)) fmt

(* The four sections, by index. *)
let text = 0
let rodata = 1
let data = 2
let bss = 3
let section_names = [| ".text"; ".rodata"; ".data"; ".bss" |]

let section_index = function
  | ".text" -> Some text | ".rodata" -> Some rodata | ".data" -> Some data | ".bss" -> Some bss
  | _ -> None

type kind =
  | Branch | Jal | Call | Pcrel | Abs64 | Pc8 | Pc32 | Jump26 | Condbr19 | Adr_page | Add_lo12
  | Ldst64_lo12

(* A reference to [sym] + [addend] at offset [off] of section [sec], to be filled in by the
   linker. Made in pass 2 (and by Twopass); never changed after. *)
type reloc = {
  sec : int;
  off : int;
  kind : kind;
  sym : string;
  addend : int;
  rd : int;        (* for Call and Pcrel: the register of the pair; else 0 *)
}

(* A label: its name, section and offset in that section. Made when pass 1 reads it. *)
type symbol = { name : string; sec : int; off : int }

(* The result of assembling one source, built once at the end. *)
type obj = {
  machine : Sable_ir.Machine.t;
  sections : Bytes.t array;          (* by section; .bss's is empty *)
  bss_size : int;
  align : int array;                 (* by section: its least alignment *)
  symbols : symbol array;            (* in definition order *)
  symtab : (string, symbol) Hashtbl.t;  (* the same symbols, by name *)
  globals : string list;             (* in .globl order, without duplicates *)
  relocs : reloc array;              (* in the order they were made *)
}

let size o sec = if sec = bss then o.bss_size else Bytes.length o.sections.(sec)
let is_global o name = List.mem name o.globals
let find_symbol o name = Hashtbl.find_opt o.symtab name

(* Lexing: a line split into its label, mnemonic and operands. *)

let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '\011' || c = '\012'
let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
let is_letter c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')

(* the first index from [i] where [p] fails (or the length) *)
let rec skip p s i = if i < String.length s && p s.[i] then skip p s (i + 1) else i

let strip s =
  let i = skip is_space s 0 in
  let rec last j = if j >= i && is_space s.[j] then last (j - 1) else j in
  String.sub s i (last (String.length s - 1) - i + 1)

(* a double quote not escaped by a backslash *)
let is_quote s i = s.[i] = '"' && (i = 0 || s.[i - 1] <> '\\')

let strip_comment s =
  let rec go i quoted =
    if i = String.length s then s
    else
      let quoted = if is_quote s i then not quoted else quoted in
      if s.[i] = '#' && not quoted then String.sub s 0 i else go (i + 1) quoted
  in
  go 0 false

(* split at commas outside quotes; a comma with nothing after it leaves an empty
   last operand, which the caller rejects *)
let split_operands s =
  let n = String.length s in
  let piece a b = strip (String.sub s a (b - a)) in
  let rec go i start quoted acc =
    if i = n then
      let last = piece start n in
      List.rev (if last <> "" || acc <> [] then last :: acc else acc)
    else
      let quoted = if is_quote s i then not quoted else quoted in
      if s.[i] = ',' && not quoted then go (i + 1) (i + 1) quoted (piece start i :: acc)
      else go (i + 1) start quoted acc
  in
  go 0 0 false []

let parse_string s =
  let n = String.length s in
  if not (n >= 2 && s.[0] = '"' && s.[n - 1] = '"') then fail "string expected: %s" s;
  let out = Buffer.create n in
  let rec go i =
    if i < n - 1 then
      if s.[i] = '\\' && i + 1 < n - 1 then begin
        Buffer.add_char out
          (match s.[i + 1] with 'n' -> '\n' | 't' -> '\t' | 'r' -> '\r' | '0' -> '\000' | c -> c);
        go (i + 2)
      end else begin
        Buffer.add_char out s.[i];
        go (i + 1)
      end
  in
  go 1;
  Buffer.contents out

(* a decimal or 0x number, with an optional sign *)
let is_num s =
  let n = String.length s in
  let i = if n > 0 && (s.[0] = '+' || s.[0] = '-') then 1 else 0 in
  if n - i > 2 && s.[i] = '0' && s.[i + 1] = 'x' then skip is_hex s (i + 2) = n
  else n - i >= 1 && skip is_digit s i = n

let digit_value c = if is_digit c then Char.code c - 48 else Char.code (Char.lowercase_ascii c) - 87

(* the parts of a number literal (is_num): negative, base, digits *)
let literal s =
  let i = if s.[0] = '+' || s.[0] = '-' then 1 else 0 in
  let hex = String.length s - i > 2 && s.[i + 1] = 'x' in
  let start = if hex then i + 2 else i in
  (s.[0] = '-', (if hex then 16 else 10), String.sub s start (String.length s - start))

(* A number as Python's int(s, 0) reads it, wrapped to 64 bits; [exact] says
   whether it fits an OCaml int. *)
let number64 s =
  let s = strip s in
  if not (is_num s) then fail "number expected: %s" s;
  let neg, base, digits = literal s in
  if base = 10 && String.length digits > 1 && digits.[0] = '0'
     && String.exists (fun c -> c <> '0') digits then
    fail "invalid literal for int() with base 0: '%s'" s;
  let v, exact =
    String.fold_left (fun (v, exact) c ->
        (* OCaml ints hold 63 bits: stay below 2^61 to be safe *)
        (Int64.add (Int64.mul v (Int64.of_int base)) (Int64.of_int (digit_value c)),
         exact && Int64.compare v 0x0FFF_FFFF_FFFF_FFFFL <= 0))
      (0L, true) digits
  in
  let exact = exact && Int64.compare v 0L >= 0 && Int64.compare v 0x1FFF_FFFF_FFFF_FFFFL <= 0 in
  ((if neg then Int64.neg v else v), exact)

(* Python's str(int(s, 0)) of a number literal of any size *)
let big_decimal s =
  let neg, base, digits = literal (strip s) in
  (* little-endian limbs in base 10^4: limbs * base + d *)
  let mul_add limbs d =
    let rec go carry = function
      | [] -> if carry = 0 then [] else (carry mod 10000) :: go (carry / 10000) []
      | l :: rest -> let x = (l * base) + carry in (x mod 10000) :: go (x / 10000) rest
    in
    go d limbs
  in
  match List.rev (String.fold_left (fun limbs c -> mul_add limbs (digit_value c)) [] digits) with
  | [] -> "0"
  | top :: rest ->
      let b = Buffer.create 32 in
      if neg then Buffer.add_char b '-';
      Buffer.add_string b (string_of_int top);
      List.iter (Printf.bprintf b "%04d") rest;
      Buffer.contents b

(* A number that does not fit is clamped; Isa's messages print it as Python would. *)
let number s =
  match number64 s with
  | v, true -> Int64.to_int v
  | _, false ->
      let s' = strip s in
      let c = if String.length s' > 0 && s'.[0] = '-' then min_int else max_int in
      Isa.big_shown := Some (c, big_decimal s);
      c

(* Limits that keep absurd directives from exhausting memory (as Python's
   assembler.py): .p2align up to 2^16, .zero up to 1 TiB in .bss (only a
   size) and 256 MiB elsewhere (bytes). *)
let max_p2align = 16
let max_bss = 1 lsl 40
let max_zero = 1 lsl 28

(* the operand [k], as Python's IndexError has it *)
let operand args k =
  if k < Array.length args then args.(k) else fail "list index out of range"

(* a label (identifier or digits, then a colon) at the start of s, and where the rest begins *)
let match_label s =
  let st = skip is_space s 0 in
  let n = String.length s in
  let word c = is_digit c || is_letter c || c = '_' || c = '.' || c = '$' in
  let ending =
    if st < n && (is_letter s.[st] || s.[st] = '_' || s.[st] = '.' || s.[st] = '$') then
      Some (skip word s (st + 1))
    else if st < n && is_digit s.[st] then Some (skip is_digit s (st + 1))
    else None
  in
  match ending with
  | Some j when j < n && s.[j] = ':' -> Some (String.sub s st (j - st), j + 1)
  | _ -> None

let is_numeric_ref a =
  let n = String.length a in
  n >= 2 && (a.[n - 1] = 'f' || a.[n - 1] = 'b') && String.for_all is_digit (String.sub a 0 (n - 1))

(* Python's str.splitlines: lines end at \n, \r, \r\n, \v, \f, \x1c-\x1e,
   U+0085, U+2028 and U+2029 (UTF-8); no empty line after the last end. *)
let split_lines text =
  let n = String.length text in
  let at i c = i < n && text.[i] = c in
  let rec go start i acc =
    if i >= n then List.rev (if start < n then String.sub text start (n - start) :: acc else acc)
    else
      let eol =
        match text.[i] with
        | '\r' when at (i + 1) '\n' -> 2
        | '\n' | '\r' | '\x0b' | '\x0c' | '\x1c' | '\x1d' | '\x1e' -> 1
        | '\xc2' when at (i + 1) '\x85' -> 2
        | '\xe2' when i + 2 < n && at (i + 1) '\x80' && (at (i + 2) '\xa8' || at (i + 2) '\xa9') ->
          3
        | _ -> 0
      in
      if eol = 0 then go start (i + 1) acc
      else go (i + eol) (i + eol) (String.sub text start (i - start) :: acc)
  in
  go 0 0 []

(* Directives: sections, data, alignment and symbols. *)

type directive =
  | Switch of int                       (* .text .data .bss *)
  | Section                             (* .section NAME[, ...] *)
  | Globl                               (* .globl .global *)
  | Align of [ `Power | `Bytes ]        (* .p2align .align / .balign *)
  | Zero                                (* .zero .space *)
  | Int of int                          (* .byte .half .word .dword .quad: the width *)
  | Ascii of { nul : bool }             (* .ascii / .asciz .string *)

let directive_of_string = function
  | ".text" -> Some (Switch text)
  | ".data" -> Some (Switch data)
  | ".bss" -> Some (Switch bss)
  | ".section" -> Some Section
  | ".globl" | ".global" -> Some Globl
  | ".p2align" | ".align" -> Some (Align `Power)
  | ".balign" -> Some (Align `Bytes)
  | ".zero" | ".space" -> Some Zero
  | ".byte" -> Some (Int 1)
  | ".half" -> Some (Int 2)
  | ".word" -> Some (Int 4)
  | ".dword" | ".quad" -> Some (Int 8)
  | ".ascii" -> Some (Ascii { nul = false })
  | ".asciz" | ".string" -> Some (Ascii { nul = true })
  | _ -> None

(* Instructions: the mnemonics and how each is encoded. *)

(* An instruction's mnemonic. The base instructions carry their name, a key
   of Isa's tables; the pseudo-instructions that turn into a branch carry
   their own name and the branch's. *)
type mnemonic =
  | Op of string                        (* Isa.r_ops *)
  | Op_imm of string                    (* Isa.i_ops *)
  | Shift of string                     (* Isa.shifts *)
  | Load of string                      (* Isa.loads *)
  | Store of string                     (* Isa.stores *)
  | Br of string                        (* Isa.branches *)
  | Br_swapped of string * string       (* bgt a, b = blt b, a *)
  | Br_zero of string * string * bool
      (* beqz a = beq a, zero; true: zero first (blez a = bge zero, a) *)
  | Fp of string  (* the D extension's: Isa.fp_ops, fp_cmps, fp_sign, fp_others *)
  | Lui | Auipc | Jal_ | Jalr | Ecall | Ebreak | Nop | Li | Mv | Not | Neg
  | Seqz | Snez | Sltz | Sgtz | J | Ret | La | Lla | Call_ | Tail
  | Unknown of string

let mnemonic_name = function
  | Op n | Op_imm n | Shift n | Load n | Store n | Br n | Br_swapped (n, _) | Br_zero (n, _, _)
  | Fp n | Unknown n -> n
  | Lui -> "lui" | Auipc -> "auipc" | Jal_ -> "jal" | Jalr -> "jalr" | Ecall -> "ecall"
  | Ebreak -> "ebreak" | Nop -> "nop" | Li -> "li" | Mv -> "mv" | Not -> "not" | Neg -> "neg"
  | Seqz -> "seqz" | Snez -> "snez" | Sltz -> "sltz" | Sgtz -> "sgtz" | J -> "j" | Ret -> "ret"
  | La -> "la" | Lla -> "lla" | Call_ -> "call"
  | Tail -> "tail"

let others = [ Lui; Auipc; Jal_; Jalr; Ecall; Ebreak; Nop; Li; Mv; Not; Neg;
               Seqz; Snez; Sltz; Sgtz; J; Ret; La; Lla; Call_; Tail ]

let swapped = [ "bgt", "blt"; "ble", "bge"; "bgtu", "bltu"; "bleu", "bgeu" ]
let zero_branch = [ "beqz", ("beq", false); "bnez", ("bne", false); "bltz", ("blt", false);
                    "bgez", ("bge", false); "blez", ("bge", true); "bgtz", ("blt", true) ]

let mnemonic_of_string s =
  let in_table t = List.mem_assoc s t in
  if in_table Isa.r_ops then Op s
  else if in_table Isa.i_ops then Op_imm s
  else if in_table Isa.shifts then Shift s
  else if in_table Isa.loads then Load s
  else if in_table Isa.stores then Store s
  else if in_table Isa.fp_ops || in_table Isa.fp_sign || in_table Isa.fp_cmps
          || List.mem s Isa.fp_others then Fp s
  else if in_table Isa.branches then Br s
  else
    match List.assoc_opt s swapped, List.assoc_opt s zero_branch with
    | Some b, _ -> Br_swapped (s, b)
    | None, Some (b, zero_first) -> Br_zero (s, b, zero_first)
    | None, None ->
        Option.value ~default:(Unknown s) (List.find_opt (fun m -> mnemonic_name m = s) others)

(* the words of an instruction (pass 1) *)
let words mn args =
  match mn with
  | Li -> List.length (Isa.li_sequence 0 (fst (number64 (operand args 1))))
  | La | Lla | Call_ | Tail -> 2
  | _ -> 1

(* An instruction line of pass 1: where its words go, for pass 2 to encode. *)
type line = {
  no : int;                (* the line number in the source *)
  sec : int;               (* the section it is in (always .text) *)
  off : int;               (* its offset there *)
  mn : mnemonic;
  args : string array;     (* the operands, numeric references resolved before pass 2 *)
}

let reg s = match Isa.reg_of_name s with Some r -> r | None -> fail "not a register: %s" s

let freg s =
  match Isa.freg_of_name s with Some r -> r | None -> fail "not a floating-point register: %s" s

(** GNU as takes no operand past the [n] of a D-extension instruction, but a
    rounding mode if the instruction rounds ([rounds]). *)
let at_most name args n rounds =
  if Array.length args > n + Bool.to_int rounds then
    fail "too many operands: %s takes %d%s" name n (if rounds then " and a rounding mode" else "")

(* The rounding mode written as operand k, or dynamic. *)
let rounding args k =
  if Array.length args <= k then 7
  else
    match List.assoc_opt args.(k) Isa.rounding with
    | Some r -> r
    | None -> fail "not a rounding mode: %s" args.(k)

(* the operand without spaces must be OFF(REG); the register is read first *)
let mem s =
  let s = String.concat "" (String.split_on_char ' ' s) in
  let n = String.length s in
  let bad () = fail "memory operand expected: %s" s in
  if n < 3 || s.[n - 1] <> ')' then bad ();
  match String.rindex_opt s '(' with
  | None -> bad ()
  | Some p ->
      let r = String.sub s (p + 1) (n - p - 2) in
      if r = "" || not (String.for_all (fun c -> is_digit c || is_letter c || c = '_') r) then
        bad ();
      let base = reg r in
      let off = String.sub s 0 p in
      ((if off = "" then 0 else number off), base)

(* The symbol an instruction refers to, for a relocation: its kind, the
   symbol, and the register of a CALL or PCREL pair. *)
type reference = { kind : kind; sym : string; rd : int }

let refers kind sym rd = Some { kind; sym; rd }
let no_reference words = (words, None)

(* The D extension's loads, stores, square root, conversions and moves. *)
let encode_fp_move name args =
  let arg = operand args in
  let reg k = reg (arg k) and freg k = freg (arg k) in
  let r ~f3 ~f7 rd rs1 rs2 = no_reference [ Isa.r_type ~op:Isa.op_fp ~f3 ~f7 ~rd ~rs1 ~rs2 ] in
  at_most name args 2 (List.mem name Isa.fp_rounding);
  match name with
  | "fld" ->
    let off, rs1 = mem (arg 1) in
    no_reference [ Isa.i_type ~op:0x07 ~f3:3 ~rd:(freg 0) ~rs1 off ]
  | "fsd" ->
    let off, rs1 = mem (arg 1) in
    no_reference [ Isa.s_type ~op:0x27 ~f3:3 ~rs1 ~rs2:(freg 0) off ]
  | "fsqrt.d" ->
    let f3 = rounding args 2 in
    let rd = freg 0 in
    r ~f3 ~f7:0x2D rd (freg 1) 0
  | "fcvt.d.l" ->
    let f3 = rounding args 2 in
    let rd = freg 0 in
    r ~f3 ~f7:0x69 rd (reg 1) 2
  | "fcvt.l.d" ->
    let f3 = rounding args 2 in
    let rd = reg 0 in
    r ~f3 ~f7:0x61 rd (freg 1) 2
  | "fmv.x.d" ->
    let rd = reg 0 in
    r ~f3:0 ~f7:0x71 rd (freg 1) 0
  | _ (* fmv.d.x *) ->
    let rd = freg 0 in
    r ~f3:0 ~f7:0x79 rd (reg 1) 0

(* The D extension: arithmetic, sign injection, comparisons, then the rest.
   The registers are read in the order of the operands, so that the first
   bad one is the one reported. *)
let encode_fp name args =
  let arg = operand args in
  let reg k = reg (arg k) and freg k = freg (arg k) in
  let r ~f3 ~f7 rd rs1 rs2 = no_reference [ Isa.r_type ~op:Isa.op_fp ~f3 ~f7 ~rd ~rs1 ~rs2 ] in
  match
    ( List.assoc_opt name Isa.fp_ops,
      List.assoc_opt name Isa.fp_sign,
      List.assoc_opt name Isa.fp_cmps )
  with
  | Some (f7, f3), _, _ ->
    (* fadd.d and the like round; the sign injections do not *)
    let rounds = f3 = 7 in
    at_most name args 3 rounds;
    let f3 = if rounds then rounding args 3 else f3 in
    let rd = freg 0 in
    let rs1 = freg 1 in
    r ~f3 ~f7 rd rs1 (freg 2)
  | _, Some f3, _ ->
    at_most name args 2 false;
    let rd = freg 0 in
    let rs = freg 1 in
    r ~f3 ~f7:0x11 rd rs rs
  | _, _, Some f3 ->
    at_most name args 3 false;
    let rd = reg 0 in
    let rs1 = freg 1 in
    r ~f3 ~f7:0x51 rd rs1 (freg 2)
  | _ -> encode_fp_move name args

(* The pseudo-instructions of one register and one operand: [rd, rs] as one
   real instruction. *)
let encode_unary mn rd rs =
  let r ~f3 ~f7 ~rs1 ~rs2 = Isa.r_type ~op:Isa.op_reg ~f3 ~f7 ~rd ~rs1 ~rs2 in
  match mn with
  | Mv -> Isa.addi ~rd ~rs1:rs 0
  | Not -> Isa.i_type ~op:Isa.op_imm ~f3:4 ~rd ~rs1:rs (-1)
  | Neg -> r ~f3:0 ~f7:0x20 ~rs1:0 ~rs2:rs
  | Seqz -> Isa.i_type ~op:Isa.op_imm ~f3:3 ~rd ~rs1:rs 1
  | Snez -> r ~f3:3 ~f7:0 ~rs1:0 ~rs2:rs
  | Sltz -> r ~f3:2 ~f7:0 ~rs1:rs ~rs2:0
  | _ (* Sgtz *) -> r ~f3:2 ~f7:0 ~rs1:0 ~rs2:rs

(* Jumps, calls and the address of a symbol: their words and reference. *)
let encode_jump mn args =
  let arg = operand args in
  let reg k = reg (arg k) in
  match mn with
  | Jal_ ->
    let rd, target =
      if Array.length args = 1 then (1, arg 0)
      else
        let rd = reg 0 in
        (rd, arg 1)
    in
    ([ Isa.j_type ~op:Isa.op_jal ~rd 0 ], refers Jal target 0)
  | Jalr ->
    if Array.length args = 1 then
      no_reference [ Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:1 ~rs1:(reg 0) 0 ]
    else
      let off, rs1 = mem (arg 1) in
      no_reference [ Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:(reg 0) ~rs1 off ]
  | J -> ([ Isa.j_type ~op:Isa.op_jal ~rd:0 0 ], refers Jal (arg 0) 0)
  | Ret -> no_reference [ Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:0 ~rs1:1 0 ]
  | La | Lla ->
    let rd = reg 0 in
    ([ Isa.u_type ~op:Isa.op_auipc ~rd 0; Isa.addi ~rd ~rs1:rd 0 ], refers Pcrel (arg 1) rd)
  | Call_ ->
    ( [ Isa.u_type ~op:Isa.op_auipc ~rd:1 0; Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:1 ~rs1:1 0 ],
      refers Call (arg 0) 1 )
  | _ (* Tail *) ->
    ( [ Isa.u_type ~op:Isa.op_auipc ~rd:6 0; Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:0 ~rs1:6 0 ],
      refers Call (arg 0) 6 )

(* Conditional branches: the registers compared, then the target. *)
let encode_branch mn args =
  let arg = operand args in
  let reg k = reg (arg k) in
  let branch name ~rs1 ~rs2 target =
    ( [ Isa.b_type ~op:Isa.op_branch ~f3:(List.assoc name Isa.branches) ~rs1 ~rs2 0 ],
      refers Branch target 0 )
  in
  match mn with
  | Br name ->
    let rs1 = reg 0 in
    let rs2 = reg 1 in
    branch name ~rs1 ~rs2 (arg 2)
  | Br_swapped (_, name) ->
    let rs1 = reg 1 in
    let rs2 = reg 0 in
    branch name ~rs1 ~rs2 (arg 2)
  | Br_zero (_, name, zero_first) ->
    let r = reg 0 in
    if zero_first then branch name ~rs1:0 ~rs2:r (arg 1) else branch name ~rs1:r ~rs2:0 (arg 1)
  | _ -> assert false (* [encode] sends only branches here *)

(* The words of one instruction, and the reference it makes. *)
let encode mn args =
  let arg = operand args in
  let reg k = reg (arg k) in
  match mn with
  | Op name ->
    let op, f3, f7 = List.assoc name Isa.r_ops in
    let rd = reg 0 in
    let rs1 = reg 1 in
    no_reference [ Isa.r_type ~op ~f3 ~f7 ~rd ~rs1 ~rs2:(reg 2) ]
  | Op_imm name ->
    let op, f3 = List.assoc name Isa.i_ops in
    let rd = reg 0 in
    let rs1 = reg 1 in
    no_reference [ Isa.i_type ~op ~f3 ~rd ~rs1 (number (arg 2)) ]
  | Shift name ->
    let rd = reg 0 in
    let rs1 = reg 1 in
    no_reference [ Isa.shift name ~rd ~rs1 (number (arg 2)) ]
  (* loads and stores: the memory operand, then the register *)
  | Load name ->
    let off, rs1 = mem (arg 1) in
    no_reference [ Isa.i_type ~op:Isa.op_load ~f3:(List.assoc name Isa.loads) ~rd:(reg 0) ~rs1 off ]
  | Store name ->
    let off, rs1 = mem (arg 1) in
    let f3 = List.assoc name Isa.stores in
    no_reference [ Isa.s_type ~op:Isa.op_store ~f3 ~rs1 ~rs2:(reg 0) off ]
  | Fp name -> encode_fp name args
  | Br _ | Br_swapped _ | Br_zero _ -> encode_branch mn args
  | Lui ->
    let rd = reg 0 in
    no_reference [ Isa.u_type ~op:Isa.op_lui ~rd (number (arg 1)) ]
  | Auipc ->
    let rd = reg 0 in
    no_reference [ Isa.u_type ~op:Isa.op_auipc ~rd (number (arg 1)) ]
  | Ecall -> no_reference [ Isa.ecall ]
  | Ebreak -> no_reference [ Isa.ebreak ]
  | Nop -> no_reference [ Isa.nop ]
  | Li ->
    let rd = reg 0 in
    no_reference (Isa.li_sequence rd (fst (number64 (arg 1))))
  | Mv | Not | Neg | Seqz | Snez | Sltz | Sgtz ->
    let rd = reg 0 in
    no_reference [ encode_unary mn rd (reg 1) ]
  | Jal_ | Jalr | J | Ret | La | Lla | Call_ | Tail -> encode_jump mn args
  | Unknown name -> fail "unknown instruction %s" name

(* Pass 1 lays out every line; pass 2 writes the bytes and the relocations. *)

module Sset = Set.Make (String)

(* What pass 1 builds up: made by [fresh_state], mutated by every line read, then read by
   pass 2 and [assemble]. The lists are newest first. *)
type state = {
  bufs : Buffer.t array;               (* the bytes so far, by section (.bss's stays empty) *)
  align : int array;                   (* by section: its least alignment *)
  symtab : (string, symbol) Hashtbl.t; (* the labels, by name *)
  numeric : (string, (int * string) list) Hashtbl.t;
      (* 1: -> (instruction index, unique name), newest first *)
  mutable sec : int;                   (* the current section *)
  mutable bss_size : int;
  mutable symbols : symbol list;       (* the labels *)
  mutable globals : string list;       (* the names .globl exports *)
  mutable global_set : Sset.t;         (* the same, for the duplicate check *)
  mutable relocs : reloc list;         (* those pass 1 makes: symbols in .dword *)
  mutable lines : line list;           (* the instructions *)
  mutable nlines : int;                (* their number *)
  mutable counter : int;               (* makes numeric labels' names unique *)
}

let fresh_state () = {
  bufs = Array.init 4 (fun _ -> Buffer.create 256); align = Array.make 4 1;
  symtab = Hashtbl.create 64; numeric = Hashtbl.create 16;
  sec = text; bss_size = 0; symbols = []; globals = []; global_set = Sset.empty;
  relocs = []; lines = []; nlines = 0; counter = 0;
}

let here st = if st.sec = bss then st.bss_size else Buffer.length st.bufs.(st.sec)

let define_label st no name =
  let name =
    if String.for_all is_digit name then begin
      st.counter <- st.counter + 1;
      let uniq = Printf.sprintf ".L%s.%d" name st.counter in
      let prev = Option.value ~default:[] (Hashtbl.find_opt st.numeric name) in
      Hashtbl.replace st.numeric name ((st.nlines, uniq) :: prev);
      uniq
    end else name
  in
  if Hashtbl.mem st.symtab name then
    raise (Asm_error (no, Printf.sprintf "label %s defined twice" name));
  let sy = { name = name; sec = st.sec; off = here st } in
  Hashtbl.replace st.symtab name sy;
  st.symbols <- sy :: st.symbols

(* .p2align n and .align n (2^n bytes), .balign n (n bytes): padded with nops in .text. *)
let align_directive st unit arg0 =
  let buf = st.bufs.(st.sec) in
  let a = number arg0 in
  let ok =
    match unit with
    | `Bytes -> a >= 1 && a <= 1 lsl max_p2align && a land (a - 1) = 0
    | `Power -> a >= 0 && a <= max_p2align
  in
  if not ok then fail "bad alignment: %s (a power of two up to %d)" arg0 (1 lsl max_p2align);
  let n = if unit = `Bytes then a else 1 lsl a in
  st.align.(st.sec) <- max st.align.(st.sec) n;
  let pad = (((- here st) mod n) + n) mod n in
  if st.sec = bss then st.bss_size <- st.bss_size + pad
  else if st.sec = text && pad mod 4 = 0 then
    for _ = 1 to pad / 4 do Buffer.add_int32_le buf (Int32.of_int Isa.nop) done
  else Buffer.add_string buf (String.make pad '\000')

(* .byte, .half, .word, .dword: numbers, or a symbol's address (8 bytes) for the linker. *)
let data_directive st width args =
  let buf = st.bufs.(st.sec) in
  if st.sec = bss then fail "data in .bss";
  let le = Bytes.create 8 in
  List.iter (fun a ->
      if is_num a then begin
        Bytes.set_int64_le le 0 (fst (number64 a));
        Buffer.add_subbytes buf le 0 width
      end else if width = 8 then begin
        let r = { sec = st.sec; off = here st; kind = Abs64; sym = a; addend = 0; rd = 0 } in
        st.relocs <- r :: st.relocs;
        Buffer.add_string buf (String.make 8 '\000')
      end else fail "a symbol needs 8 bytes: %s" a) args

let directive st d args =
  let arg = operand (Array.of_list args) in
  let buf = st.bufs.(st.sec) in
  match d with
  | Switch sec -> st.sec <- sec
  | Section ->
      let name = List.hd (String.split_on_char ',' (arg 0)) in
      (match section_index name with Some i -> st.sec <- i | None -> fail "unknown section %s" name)
  | Globl ->
      List.iter (fun g ->
          if not (Sset.mem g st.global_set) then begin
            st.global_set <- Sset.add g st.global_set;
            st.globals <- g :: st.globals
          end) args
  | Align unit -> align_directive st unit (arg 0)
  | Zero ->
      let n = number (arg 0) in
      if n < 0 || n > (if st.sec = bss then max_bss else max_zero) then
        fail "bad size: %s (0 to %d in .bss, to %d elsewhere)" (arg 0) max_bss max_zero;
      if st.sec = bss then st.bss_size <- st.bss_size + n
      else Buffer.add_string buf (String.make n '\000')
  | Int width -> data_directive st width args
  | Ascii { nul } ->
      List.iter (fun a ->
          Buffer.add_string buf (parse_string a);
          if nul then Buffer.add_char buf '\000') args

let instruction st no op args =
  if st.sec <> text then fail "instruction outside .text";
  let args = Array.of_list args in
  let mn = mnemonic_of_string op in
  let size = 4 * words mn args in
  st.lines <- { no; sec = st.sec; off = here st; mn; args } :: st.lines;
  st.nlines <- st.nlines + 1;
  Buffer.add_string st.bufs.(st.sec) (String.make size '\000')

let pass1_line st no raw =
  let rec labels s =
    match match_label s with
    | None -> s
    | Some (name, e) ->
        define_label st no name;
        labels (strip (String.sub s e (String.length s - e)))
  in
  let s = labels (strip (strip_comment raw)) in
  if s <> "" then begin
    let op, rest =
      match String.index_opt s ' ' with
      | Some p -> (String.sub s 0 p, String.sub s (p + 1) (String.length s - p - 1))
      | None -> (s, "")
    in
    let args = split_operands (strip rest) in
    if List.mem "" args then fail "missing operand: %s" s;
    match directive_of_string op with
    | Some d -> directive st d args
    | None when String.length op > 0 && op.[0] = '.' -> fail "unknown directive %s" op
    | None -> instruction st no op args
  end

(* numeric labels: 1f is the next definition after the reference, 1b the last one before *)
let resolve_numeric st ln li a =
  if not (is_numeric_ref a) then a
  else
    let n = String.length a in
    let name = String.sub a 0 (n - 1) in
    let defs = Option.value ~default:[] (Hashtbl.find_opt st.numeric name) in   (* newest first *)
    let found =
      if a.[n - 1] = 'f' then
        List.fold_left (fun acc (at, u) -> if at > li then Some u else acc) None defs
      else List.find_map (fun (at, u) -> if at <= li then Some u else None) defs
    in
    match found with Some u -> u | None -> raise (Asm_error (ln.no, "no label " ^ a))

let assemble src =
  let st = fresh_state () in
  List.iteri (fun i raw ->
      let no = i + 1 in
      try pass1_line st no raw with
      | Bad_line m | Isa.Encode_error m -> raise (Asm_error (no, m)))
    (split_lines src);
  let lines =
    Array.mapi (fun li ln -> { ln with args = Array.map (resolve_numeric st ln li) ln.args })
      (Array.of_list (List.rev st.lines))
  in
  (* pass 2: encode *)
  let secs = Array.map Buffer.to_bytes st.bufs in
  let relocs =
    Array.fold_left (fun relocs ln ->
        let words, reference =
          try encode ln.mn ln.args with
          | Bad_line m | Isa.Encode_error m ->
              raise (Asm_error (ln.no, Printf.sprintf "%s %s: %s" (mnemonic_name ln.mn)
                                  (String.concat ", " (Array.to_list ln.args)) m))
        in
        List.iteri (fun k w -> Elfbuf.put_u32 secs.(ln.sec) (ln.off + (4 * k)) w) words;
        match reference with
        | None -> relocs
        | Some { kind; sym; rd } ->
          { sec = ln.sec; off = ln.off; kind; sym; addend = 0; rd } :: relocs)
      st.relocs lines
  in
  { machine = Sable_ir.Machine.Riscv64; sections = secs; bss_size = st.bss_size; align = st.align;
    symbols = Array.of_list (List.rev st.symbols); symtab = st.symtab;
    globals = List.rev st.globals; relocs = Array.of_list (List.rev relocs) }
