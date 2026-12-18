(* x86-64 instruction encodings: the subset Sable's emitter and runtime write
   (Intel syntax). A port of Sable/sable/asm/x64.py, which explains the
   format: [REX] opcode [ModRM [SIB] [disp]] [imm]. The encodings are a table
   (forms): for each mnemonic, its operand forms in the order GNU as prefers
   them; the first that matches is used (for the forms of the table, the
   bytes GNU as writes). A memory operand of no stated width that no register
   operand gives a width is ambiguous, and an immediate out of its field's
   range is an error, as in GNU as.

   Python counterpart: Sable/sable/asm/x64.py.
   Book: Sable/doc/13-asm.md, Sable/doc/18-targets.md. *)

open Insn

let reg64 = [| "rax"; "rcx"; "rdx"; "rbx"; "rsp"; "rbp"; "rsi"; "rdi";
               "r8"; "r9"; "r10"; "r11"; "r12"; "r13"; "r14"; "r15" |]
let reg32 = [| "eax"; "ecx"; "edx"; "ebx"; "esp"; "ebp"; "esi"; "edi";
               "r8d"; "r9d"; "r10d"; "r11d"; "r12d"; "r13d"; "r14d"; "r15d" |]
let reg8 = [| "al"; "cl"; "dl"; "bl"; "spl"; "bpl"; "sil"; "dil";
              "r8b"; "r9b"; "r10b"; "r11b"; "r12b"; "r13b"; "r14b"; "r15b" |]

(* the SSE2 registers of the reals (doc/23-real.md): width 128 *)
let xmm = Array.init 16 (Printf.sprintf "xmm%d")

(* a register name: (number, width) *)
let reg_of s =
  (* the number of [s] among the names of one width *)
  let find names width =
    let rec go i =
      if i >= Array.length names then None
      else if names.(i) = s then Some (i, width)
      else go (i + 1)
    in
    go 0
  in
  List.find_map (fun (names, width) -> find names width)
    [ (reg64, 64); (reg32, 32); (reg8, 8); (xmm, 128) ]

(* condition codes, in Python's dict order *)
let cc =
  [ "o", 0; "no", 1; "b", 2; "c", 2; "nae", 2; "ae", 3; "nb", 3; "nc", 3; "e", 4; "z", 4;
    "ne", 5; "nz", 5; "be", 6; "na", 6; "a", 7; "nbe", 7; "s", 8; "ns", 9; "p", 10; "pe", 10;
    "np", 11; "po", 11; "l", 12; "nge", 12; "ge", 13; "nl", 13; "le", 14; "ng", 14; "g", 15;
    "nle", 15 ]

(* bytes from their hex digits: "0f1f" is "\x0f\x1f" *)
let hex h =
  let byte k = Char.chr (int_of_string ("0x" ^ String.sub h (2 * k) 2)) in
  String.init (String.length h / 2) byte

(* GNU as's no-ops, one of each length up to 11 *)
let nops =
  Array.map hex
    [| ""; "90"; "6690"; "0f1f00"; "0f1f4000"; "0f1f440000"; "660f1f440000"; "0f1f8000000000";
       "0f1f840000000000"; "660f1f840000000000"; "662e0f1f840000000000"; "66662e0f1f840000000000" |]

(* n bytes of no-ops, [longest] at a time: 11 as GNU as pads code, 10 as GNU ld pads between
   objects *)
let fill ?(longest = 11) n =
  let b = Buffer.create n in
  let rec go n =
    if n > longest then begin
      Buffer.add_string b nops.(longest);
      go (n - longest)
    end
    else Buffer.add_string b nops.(n)
  in
  go n;
  Buffer.contents b

let link_fill n = fill ~longest:10 n

(* what GNU as writes for an alignment in code, n bytes: a one-byte nop first
   when data came before it, and a jump over the rest from 88 bytes on *)
let rec pad n after_data =
  if after_data && n > 0 then "\x90" ^ pad (n - 1) false
  else if n < 88 then fill n
  else if n - 2 <= 127 then String.make 1 '\xeb' ^ String.make 1 (Char.chr (n - 2)) ^ fill (n - 2)
  else
    let le = Bytes.create 4 in
    Bytes.set_int32_le le 0 (Int32.of_int (n - 5));
    "\xe9" ^ Bytes.to_string le ^ fill (n - 5)

(* Operands: registers, memory references, immediates and symbols, parsed
   from the text. *)

(* A memory operand [sym + disp(base, index, scale)], made by the operand parser. *)
type mem = {
  base : int option;      (* register number *)
  index : int option;     (* register number *)
  scale : int;            (* 1, 2, 4 or 8 *)
  disp : int;
  sym : string option;    (* a symbol the displacement refers to (rip-relative) *)
  width : int option;     (* the size written before it (byte ptr, ...), in bytes *)
}

type operand = Reg of int * int | Mem of mem | Imm of imm | Sym of string

let is_space c = c = ' ' || c = '\t' || c = '\r' || c = '\n' || c = '\011' || c = '\012'
let strip s =
  let n = String.length s in
  let i = ref 0 and j = ref (n - 1) in
  while !i < n && is_space s.[!i] do incr i done;
  while !j >= !i && is_space s.[!j] do decr j done;
  String.sub s !i (!j - !i + 1)

let is_word c =
  is_digit c || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' || c = '.' || c = '$'

(* [A-Za-z_.$][\w.$]* *)
let is_symbol s = s <> "" && (not (is_digit s.[0])) && String.for_all is_word s

let fits v bits = v >= - (1 lsl (bits - 1)) && v < 1 lsl (bits - 1)

(* The signed terms inside a memory operand's brackets: ([+-]?)\s*([^+-]+), repeatedly. *)
let memory_terms inner =
  let terms = ref [] and i = ref 0 and m = String.length inner in
  while !i < m do
    let sign =
      if inner.[!i] = '+' || inner.[!i] = '-' then (let c = inner.[!i] in incr i; Some c)
      else None
    in
    while !i < m && is_space inner.[!i] do incr i done;
    let st = !i in
    while !i < m && inner.[!i] <> '+' && inner.[!i] <> '-' do incr i done;
    if !i > st then terms := (sign, strip (String.sub inner st (!i - st))) :: !terms
  done;
  List.rev !terms

(* A number term, with its sign. *)
let displacement sign t =
  let v =
    match to_int (parse_imm t) with
    | Some v -> v
    | None ->
        fail "displacement %s%s does not fit in 32 bits" (if sign = Some '-' then "-" else "")
          (show (parse_imm t))
  in
  if sign = Some '-' then - v else v

(* The scale of an index register: reg*1, *2, *4 or *8. *)
let scale_of = function
  | None -> 1
  | Some x ->
      (match int_of_string_opt (strip x) with
       | Some v when List.mem v [ 1; 2; 4; 8 ] -> v
       | _ -> fail "bad scale: %s" x)

(* [base + index*scale + disp] or [rip + sym + disp], of [width] if stated. *)
let memory s width =
  let bad () = fail "bad memory operand: %s" s in
  let n = String.length s in
  if n < 2 || s.[n - 1] <> ']' then bad ();
  let regs = ref [] and disp = ref 0 and sym = ref None and rip = ref false in
  let register_term t =
    let r, sc =
      match String.index_opt t '*' with
      | Some p -> (strip (String.sub t 0 p), Some (String.sub t (p + 1) (String.length t - p - 1)))
      | None -> (t, None)
    in
    if r = "rip" && sc = None && !regs = [] && not !rip then rip := true
    else
      match reg_of r with
      | Some (num, 64) -> regs := (num, scale_of sc) :: !regs
      | _ -> if !rip && !sym = None && is_symbol t then sym := Some t else bad ()
  in
  List.iter
    (fun (sign, t) ->
      if is_number t then disp := !disp + displacement sign t
      else begin
        if sign = Some '-' then bad ();
        register_term t
      end)
    (memory_terms (String.sub s 1 (n - 2)));
  let regs = List.rev !regs in
  if !rip then begin
    if regs <> [] || !sym = None then bad ();
    Mem { base = None; index = None; scale = 1; disp = !disp; sym = !sym; width }
  end else begin
    (* the register with a scale is the index *)
    let regs = match regs with [ (a, sa); b ] when sa <> 1 -> [ b; (a, sa) ] | r -> r in
    match regs with
    | [ (b, 1) ] -> Mem { base = Some b; index = None; scale = 1; disp = !disp; sym = None; width }
    | [ (b, 1); (x, sc) ] when x <> 4 ->
        Mem { base = Some b; index = Some x; scale = sc; disp = !disp; sym = None; width }
    | _ -> bad ()
  end

let operand s =
  let s = strip s in
  let width_of = function
    | "byte" -> Some 8
    | "word" -> Some 16
    | "dword" -> Some 32
    | "qword" -> Some 64
    | "xmmword" -> Some 128
    | _ -> None in
  (* (byte|word|dword|qword|xmmword)\s+ptr\s*(\[.*\]) *)
  let ptr =
    match String.index_opt s ' ', String.index_opt s '\t' with
    | None, None -> None
    | a, b ->
        let p =
          match a, b with Some a, Some b -> min a b | Some a, None -> a | None, Some b -> b | _ -> 0
        in
        match width_of (String.sub s 0 p) with
        | None -> None
        | Some w ->
            let rest = strip (String.sub s p (String.length s - p)) in
            if String.length rest > 3 && String.sub rest 0 3 = "ptr"
               && (is_space rest.[3] || rest.[3] = '[') then
              let m = strip (String.sub rest 3 (String.length rest - 3)) in
              if m <> "" && m.[0] = '[' && m.[String.length m - 1] = ']' then Some (w, m) else None
            else None
  in
  match ptr with
  | Some (w, m) -> memory m (Some w)
  | None ->
      if s <> "" && s.[0] = '[' then memory s None
      else match reg_of s with
        | Some (r, w) -> Reg (r, w)
        | None ->
            if is_number s then Imm (parse_imm s)
            else if is_symbol s then Sym s
            else fail "bad operand: %s" s

(* Encoding: REX prefix, opcode, ModRM, SIB, displacement and immediate. *)

let le v n = String.init n (fun k -> Char.chr ((v asr (8 * k)) land 0xFF))
let le64 v n =
  String.init n (fun k ->
      Char.chr (Int64.to_int (Int64.logand (Int64.shift_right_logical v (8 * k)) 0xFFL)))

let scale_bits = function 1 -> 0 | 2 -> 1 | 4 -> 2 | _ -> 3

(* ModRM, then SIB and displacement: the REX bits R, X and B they need, their
   bytes, and the symbol of a [rip + sym] *)
let modrm reg rm =
  let r = (reg lsr 3) land 1 in
  match rm with
  | Reg (n, _) ->
      ((r lsl 2) lor (n lsr 3), le (0xC0 lor ((reg land 7) lsl 3) lor (n land 7)) 1, None)
  | Mem { base = None; disp; sym; _ } ->
      (* the linker adds disp to the PC32 addend *)
      if not (fits disp 32) then fail "displacement %d does not fit in 32 bits" disp;
      (r lsl 2, le (((reg land 7) lsl 3) lor 5) 1 ^ le 0 4, sym)
  | Mem { base = Some base; index; scale; disp; _ } ->
      let md, d =
        if disp = 0 && base land 7 <> 5 then (0, "")
        else if fits disp 8 then (1, le disp 1)
        else if fits disp 32 then (2, le disp 4)
        else fail "displacement %d does not fit in 32 bits" disp in
      let b = base lsr 3 in
      (match index with
       | None when base land 7 <> 4 ->
           let modrm = (md lsl 6) lor ((reg land 7) lsl 3) lor (base land 7) in
           ((r lsl 2) lor b, le modrm 1 ^ d, None)
       | _ ->
           let x = (Option.value index ~default:0) lsr 3 in
           let sib =
             (scale_bits scale lsl 6) lor (((Option.value index ~default:4) land 7) lsl 3)
             lor (base land 7)
           in
           let modrm = (md lsl 6) lor ((reg land 7) lsl 3) lor 4 in
           ((r lsl 2) lor (x lsl 1) lor b, le modrm 1 ^ le sib 1 ^ d, None))
  | _ -> assert false

let instruction ?rm ?opreg ?(regs = []) ?(prefix = "") opcode w reg imm =
  let rex = ref (if w then 8 else 0) and tail = ref "" and sym = ref None and opcode = ref opcode in
  (match rm, opreg with
   | Some rm, _ ->
       let bits, t, s = modrm reg rm in
       rex := !rex lor bits; tail := t; sym := s
   | None, Some r ->
       rex := !rex lor (r lsr 3);
       let o = !opcode in
       let last = String.length o - 1 in
       opcode := String.sub o 0 last ^ le (Char.code o.[last] + (r land 7)) 1
   | None, None -> ());
  let byte_reg = List.exists (function Reg (n, 8) -> n >= 4 && n < 8 | _ -> false) regs in
  (* an SSE2 instruction's mandatory prefix comes before REX *)
  let head = prefix ^ (if !rex <> 0 || byte_reg then le (0x40 lor !rex) 1 else "") ^ !opcode in
  (* [rip + sym + disp]: the field holds sym + disp - (the end of the instruction) *)
  let disp = match rm with Some (Mem m) -> m.disp | _ -> 0 in
  let fix = match !sym with
    | Some s ->
        let addend = disp - (4 + String.length imm) in
        [ { off = String.length head + 1; kind = Assembler.Pc32; sym = s; addend = addend } ]
    | None -> [] in
  { data = head ^ !tail ^ imm; fixups = fix }

(* The form table: every mnemonic's encodings, in GNU as's order of preference. *)

type how = MR | RM | M | RMI | O | I | Z | J | C

(* What an operand of a form may be. The table below writes the kinds as
   Intel's manual does ("rm64", "i8"...); [kind_of_string] reads them. *)
type kind =
  | Register of int        (* r64, r32, r8: a register of this width *)
  | Reg_or_mem of int      (* rm64, rm32, rm8: a register or memory of this width; memory of
                              no stated width only when a Register operand of this width gives
                              it ([sized]) *)
  | Reg_or_mem_only of int (* rm64u, rm8u: the same, but memory of no stated width is of this width:
                              the instruction has no other (jmp and call; setcc) *)
  | Memory                 (* m: memory of any width (lea) *)
  | Xmm                    (* x: an SSE2 register *)
  | Xmm_or_mem of int      (* xm64, xm128: an SSE2 register or memory of this width *)
  | Fixed of int * int     (* rax, eax, al, cl: this register (number, width) *)
  | Signed of int          (* i8, i32: a signed immediate of this many bits *)
  | Sext8                  (* d8: a 32-bit immediate whose sign extension fits 8 bits *)
  | Unsigned of int        (* u8, u16, u32: an immediate of this many bits, either sign *)
  | Count8                 (* c8: a shift count of shl, shr, sar: 0 to 255 *)
  | Imm64                  (* i64: any 64-bit immediate *)
  | One                    (* one: the immediate 1 *)
  | Rel                    (* rel: a jump target *)

let kind_of_string = function
  | "r64" -> Register 64
  | "r32" -> Register 32
  | "r8" -> Register 8
  | "rm64" -> Reg_or_mem 64
  | "rm32" -> Reg_or_mem 32
  | "rm8" -> Reg_or_mem 8
  | "rm64u" -> Reg_or_mem_only 64
  | "rm8u" -> Reg_or_mem_only 8
  | "m" -> Memory
  | "x" -> Xmm
  | "xm64" -> Xmm_or_mem 64
  | "xm128" -> Xmm_or_mem 128
  | "rax" -> Fixed (0, 64)
  | "eax" -> Fixed (0, 32)
  | "al" -> Fixed (0, 8)
  | "cl" -> Fixed (1, 8)
  | "i8" -> Signed 8
  | "i32" -> Signed 32
  | "d8" -> Sext8
  | "u8" -> Unsigned 8
  | "u16" -> Unsigned 16
  | "c8" -> Count8
  | "u32" -> Unsigned 32
  | "i64" -> Imm64
  | "one" -> One
  | "rel" -> Rel
  | k -> invalid_arg ("X64.kind_of_string " ^ k)

(* One encoding of a mnemonic: its operands' kinds, how the operands are
   encoded, the opcode bytes, REX.W, the ModRM digit, the size of the
   immediate, and for a jump the opcode of its long form. *)
type form = {
  kinds : kind list;
  how : how;
  opcode : string;
  w : bool;         (* REX.W *)
  digit : int;      (* the ModRM reg field when it is an opcode extension *)
  isize : int;      (* the immediate's size in bytes *)
  near : string;
  prefix : string;  (* SSE2: the mandatory prefix (66, F2) *)
  suffix : string;  (* cmpeqsd and the like: the predicate, an immediate byte *)
}


let f ?(w = false) ?(digit = 0) ?(imm = 0) ?(near = "") ?(prefix = "") ?(suffix = "") kinds how
    opcode =
  let kinds = if kinds = "" then [] else List.map kind_of_string (String.split_on_char ',' kinds) in
  { kinds; how; opcode = hex opcode; w; digit; isize = imm; near = hex near; prefix = hex prefix;
    suffix = hex suffix }

let h2 n = Printf.sprintf "%02x" n

let forms : (string, form list) Hashtbl.t = Hashtbl.create 128

let () =
  let add name fs = Hashtbl.replace forms name fs in
  List.iter (fun (name, d) ->
      add name [
        f "rm64,i8" M "83" ~w:true ~digit:d ~imm:1; f "rax,i32" I (h2 ((8 * d) + 5)) ~w:true ~imm:4;
        f "rm64,i32" M "81" ~w:true ~digit:d ~imm:4;
        f "rm32,d8" M "83" ~digit:d ~imm:1; f "eax,u32" I (h2 ((8 * d) + 5)) ~imm:4;
        f "rm32,u32" M "81" ~digit:d ~imm:4;
        f "al,u8" I (h2 ((8 * d) + 4)) ~imm:1; f "rm8,u8" M "80" ~digit:d ~imm:1;
        f "rm64,r64" MR (h2 ((8 * d) + 1)) ~w:true; f "r64,rm64" RM (h2 ((8 * d) + 3)) ~w:true;
        f "rm32,r32" MR (h2 ((8 * d) + 1)); f "r32,rm32" RM (h2 ((8 * d) + 3));
        f "rm8,r8" MR (h2 (8 * d)); f "r8,rm8" RM (h2 ((8 * d) + 2)) ])
    [ "add", 0; "or", 1; "and", 4; "sub", 5; "xor", 6; "cmp", 7 ];
  add "mov" [
    f "rm64,r64" MR "89" ~w:true; f "r64,rm64" RM "8b" ~w:true;
    f "rm32,r32" MR "89"; f "r32,rm32" RM "8b";
    f "rm8,r8" MR "88"; f "r8,rm8" RM "8a";
    f "r32,u32" O "b8" ~imm:4; f "rm64,i32" M "c7" ~w:true ~imm:4;
    f "r64,i64" O "b8" ~w:true ~imm:8; f "rm32,u32" M "c7" ~imm:4; f "r8,u8" O "b0" ~imm:1;
    f "rm8,u8" M "c6" ~imm:1 ];
  add "movabs" [ f "r64,i64" O "b8" ~w:true ~imm:8 ];
  add "movzx" [ f "r32,rm8" RM "0fb6"; f "r64,rm8" RM "0fb6" ~w:true ];
  add "lea" [ f "r64,m" RM "8d" ~w:true ];
  add "test" [
    f "rax,i32" I "a9" ~w:true ~imm:4; f "rm64,i32" M "f7" ~w:true ~imm:4;
    f "eax,u32" I "a9" ~imm:4; f "rm32,u32" M "f7" ~imm:4;
    f "rm64,r64" MR "85" ~w:true; f "rm32,r32" MR "85"; f "rm8,r8" MR "84" ];
  List.iter (fun (name, d) ->
      add name
        [ f "rm64" M "ff" ~w:true ~digit:d; f "rm32" M "ff" ~digit:d; f "rm8" M "fe" ~digit:d ])
    [ "inc", 0; "dec", 1 ];
  List.iter (fun (name, d) ->
      add name [ f "rm64" M "f7" ~w:true ~digit:d; f "rm32" M "f7" ~digit:d ])
    [ "not", 2; "neg", 3; "mul", 4; "div", 6; "idiv", 7 ];
  add "imul" [
    f "rm64" M "f7" ~w:true ~digit:5; f "r64,rm64" RM "0faf" ~w:true;
    f "r64,rm64,i8" RMI "6b" ~w:true ~imm:1; f "r64,rm64,i32" RMI "69" ~w:true ~imm:4 ];
  List.iter (fun (name, d) ->
      (* GNU as refuses a negative count of shl, shr, sar; rol and ror take -128 to 255 *)
      let c = if name = "rol" || name = "ror" then "u8" else "c8" in
      add name [
        f "rm64,one" M "d1" ~w:true ~digit:d; f ("rm64," ^ c) M "c1" ~w:true ~digit:d ~imm:1;
        f "rm64,cl" M "d3" ~w:true ~digit:d;
        f "rm32,one" M "d1" ~digit:d; f ("rm32," ^ c) M "c1" ~digit:d ~imm:1;
        f "rm32,cl" M "d3" ~digit:d ])
    [ "rol", 0; "ror", 1; "shl", 4; "sal", 4; "shr", 5; "sar", 7 ];
  add "push" [ f "r64" O "50" ];
  add "pop" [ f "r64" O "58" ];
  List.iter (fun (c, n) ->
      add ("set" ^ c) [ f "rm8u" M (Printf.sprintf "0f%02x" (0x90 + n)) ];
      add ("j" ^ c) [ f "rel" J (h2 (0x70 + n)) ~near:(Printf.sprintf "0f%02x" (0x80 + n)) ]) cc;
  add "jmp" [ f "rel" J "eb" ~near:"e9"; f "rm64u" M "ff" ~digit:4 ];
  add "call" [ f "rel" C "e8"; f "rm64u" M "ff" ~digit:2 ];
  add "ret" [ f "" Z "c3"; f "u16" I "c2" ~imm:2 ];
  List.iter (fun (name, op) -> add name [ f "" Z op ])
    [ "cqo", "4899"; "cdq", "99"; "syscall", "0f05"; "nop", "90"; "leave", "c9"; "ud2", "0f0b";
      "hlt", "f4" ];
  (* SSE2 scalar doubles (doc/23-real.md): xmm, xmm/m64 (RM), with a mandatory prefix *)
  List.iter (fun (name, op) -> add name [ f "x,xm64" RM op ~prefix:"f2" ])
    [ "addsd", "0f58"; "subsd", "0f5c"; "mulsd", "0f59"; "divsd", "0f5e"; "sqrtsd", "0f51" ];
  List.iter (fun (name, pred) -> add name [ f "x,xm64" RM "0fc2" ~prefix:"f2" ~suffix:pred ])
    [ "cmpeqsd", "00"; "cmpltsd", "01"; "cmplesd", "02" ];
  List.iter (fun (name, op) -> add name [ f "x,xm128" RM op ~prefix:"66" ])
    [ "xorpd", "0f57"; "andpd", "0f54" ];
  add "movapd" [ f "x,xm128" RM "0f28" ~prefix:"66" ];
  add "movsd" [ f "x,xm64" RM "0f10" ~prefix:"f2"; f "xm64,x" MR "0f11" ~prefix:"f2" ];
  add "movq" [ f "r64,x" MR "0f7e" ~w:true ~prefix:"66"; f "x,r64" RM "0f6e" ~w:true ~prefix:"66" ];
  add "cvtsi2sd" [ f "x,rm64" RM "0f2a" ~w:true ~prefix:"f2" ];
  add "cvttsd2si" [ f "r64,xm64" RM "0f2c" ~w:true ~prefix:"f2" ]

(* sign-extend the low [b] bits *)
let sext64 v b =
  if b = 64 then v
  else Int64.shift_right (Int64.shift_left v (64 - b)) (64 - b)

let fits64 v bits = Int64.compare v (Int64.neg (Int64.shift_left 1L (bits - 1))) >= 0
                    && Int64.compare v (Int64.shift_left 1L (bits - 1)) < 0

(* Whether an operand is of a kind. *)
let matches kind o =
  match kind, o with
  | Register w, Reg (_, w') -> w = w'
  | (Reg_or_mem w | Reg_or_mem_only w), Reg (_, w') -> w = w'
  | (Reg_or_mem w | Reg_or_mem_only w), Mem m ->
      (match m.width with None -> true | Some w' -> w = w')
  | Memory, Mem _ -> true
  | Xmm, Reg (_, w) -> w = 128
  | Xmm_or_mem _, Reg (_, w) -> w = 128
  | Xmm_or_mem w, Mem m -> (match m.width with None -> true | Some w' -> w = w')
  | Fixed (n, w), Reg (n', w') -> n = n' && w = w'
  | Signed b, Imm i -> in64 i && fits64 (bits i) b
  | Sext8, Imm i -> between i 32 && fits64 (sext64 (bits i) 32) 8
  | Unsigned b, Imm i -> between i b
  | Count8, Imm i ->
      (not i.huge) && ((not i.neg) || is_zero i) && Int64.unsigned_compare i.mag 256L < 0
  | Imm64, Imm i -> in64 i
  | One, Imm i -> (not i.huge) && (not i.neg) && i.mag = 1L
  | Rel, Sym _ -> true
  | _ -> false

(* the kinds of immediates (One aside: 1 fits every one of them) *)
let is_immediate = function Signed _ | Sext8 | Unsigned _ | Count8 | Imm64 -> true | _ -> false

(* Whether every memory operand of no stated width that the form takes as
   rm64 (rm32, rm8) gets its width from an r64 (r32, r8) operand, as in
   mov [rax], rbx; in inc [rax], mov [rax], 1, movzx eax, [rax] or
   shl [rax], cl nothing does, and GNU as calls the size ambiguous. *)
let sized form ops =
  List.for_all2 (fun k o -> match k, o with
      | Reg_or_mem w, Mem { width = None; _ } -> List.mem (Register w) form.kinds
      | _ -> true) form.kinds ops

let encode form ops long =
  let ops = Array.of_list ops in
  let imm =
    if form.isize > 0 then
      (match ops.(Array.length ops - 1) with
       | Imm i -> le64 (bits i) form.isize
       | _ -> assert false)
    else form.suffix
  in
  let regs = List.filter (function Reg _ -> true | _ -> false) (Array.to_list ops) in
  let num = function Reg (n, _) -> n | _ -> assert false in
  match form.how with
  | MR -> instruction ~rm:ops.(0) ~regs ~prefix:form.prefix form.opcode form.w (num ops.(1)) imm
  | RM | RMI ->
      instruction ~rm:ops.(1) ~regs ~prefix:form.prefix form.opcode form.w (num ops.(0)) imm
  | M -> instruction ~rm:ops.(0) ~regs form.opcode form.w form.digit imm
  | O -> instruction ~opreg:(num ops.(0)) ~regs form.opcode form.w 0 imm
  | I -> instruction form.opcode form.w 0 imm
  | Z -> { data = form.opcode; fixups = [] }
  | J ->
      let s = match ops.(0) with Sym s -> s | _ -> assert false in
      if long then
        let fixup =
          { off = String.length form.near; kind = Assembler.Pc32; sym = s; addend = -4 }
        in
        { data = form.near ^ le 0 4; fixups = [ fixup ] }
      else
        let fixup = { off = 1; kind = Assembler.Pc8; sym = s; addend = -1 } in
        { data = form.opcode ^ "\000"; fixups = [ fixup ] }
  | C ->
      let s = match ops.(0) with Sym s -> s | _ -> assert false in
      let fixup = { off = 1; kind = Assembler.Pc32; sym = s; addend = -4 } in
      { data = form.opcode ^ le 0 4; fixups = [ fixup ] }

let parse op args =
  match Hashtbl.find_opt forms op with
  | None -> fail "unknown instruction %s" op
  | Some fs ->
      let ops = List.map operand args in
      let n = List.length ops in
      let fs = List.filter (fun fm -> List.length fm.kinds = n) fs in
      let takes ?(any_imm = false) fm =
        let is_imm = function Imm _ -> true | _ -> false in
        List.for_all2 (fun k o -> matches k o || (any_imm && is_immediate k && is_imm o))
          fm.kinds ops in
      match List.find_opt (fun fm -> takes fm && sized fm ops) fs with
      | None ->
          if List.exists (fun fm -> takes fm) fs then
            fail "ambiguous operand size for %s: give the memory operand a size \
                  (byte ptr, dword ptr, qword ptr)" op
          else if List.exists (fun fm -> takes ~any_imm:true fm) fs then
            let imm = List.find_map (function Imm i -> Some i | _ -> None) ops |> Option.get in
            fail "immediate %s out of range for %s" (show imm) op
          else fail "no form of the instruction takes these operands"
      | Some fm ->
          (* a displacement out of range: an error of this line, now *)
          ignore (encode fm ops false);
          let target = match fm.how, ops with J, [ Sym s ] -> Some s | _ -> None in
          let size long = if fm.how = J then (if long then 1 + String.length fm.near + 3 else 2)
            else String.length (encode fm ops long).data in
          { target; size; encode = encode fm ops }

let patch buf at kind value =
  match kind with
  | Assembler.Pc8 ->
      if not (fits value 8) then fail "jump offset %d does not fit in 8 bits" value;
      Bytes.set buf at (Char.chr (value land 0xFF))
  | Assembler.Pc32 ->
      if not (fits value 32) then fail "offset %d does not fit in 32 bits" value;
      Bytes.blit_string (le value 4) 0 buf at 4
  | _ -> fail "unknown relocation"
