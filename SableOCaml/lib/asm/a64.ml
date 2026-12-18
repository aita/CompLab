(* AArch64 instruction encodings: the subset Sable's emitter and runtime
   write. A port of Sable/sable/asm/a64.py, which explains the immediates
   (bitmask, move-wide, scaled and unscaled offsets) and GNU as's aliases.

   Python counterpart: Sable/sable/asm/a64.py.
   Book: Sable/doc/13-asm.md, Sable/doc/18-targets.md. *)

open Insn

let nop = 0xD503201F

let word_bytes w = String.init 4 (fun k -> Char.chr ((w lsr (8 * k)) land 0xFF))

(* padding in code: zeros up to a whole word, then nops, as GNU as pads *)
let fill n =
  String.make (n mod 4) '\000' ^ String.concat "" (List.init (n / 4) (fun _ -> word_bytes nop))

let cond =
  [ "eq", 0; "ne", 1; "cs", 2; "hs", 2; "cc", 3; "lo", 3; "mi", 4; "pl", 5; "vs", 6; "vc", 7;
    "hi", 8; "ls", 9; "ge", 10; "lt", 11; "gt", 12; "le", 13; "al", 14; "nv", 15 ]

(* Operands: registers, immediates, shifts, conditions and memory references, parsed from the
   text. *)

let zr = 31 and sp = 32

let xreg s =
  match s with
  | "xzr" -> Some zr | "sp" -> Some sp | "fp" -> Some 29 | "lr" -> Some 30
  | _ ->
      let n = String.length s in
      if n >= 2 && n <= 3 && s.[0] = 'x' && String.for_all is_digit (String.sub s 1 (n - 1))
         && not (n = 3 && s.[1] = '0') then
        let v = int_of_string (String.sub s 1 (n - 1)) in if v <= 30 then Some v else None
      else None

let wreg s =
  match s with
  | "wzr" -> Some zr | "wsp" -> Some sp
  | _ ->
      if String.length s >= 2 && s.[0] = 'w' then xreg ("x" ^ String.sub s 1 (String.length s - 1))
      else None

(* d: a d register, 0..31 (the reals' registers, doc/23-real.md) *)
type reg = {
  num : int;   (* the register number, 0..31 *)
  w : bool;    (* a w register (32 bits) *)
  d : bool;    (* a d register (floating point) *)
}

let dreg s =
  let n = String.length s in
  if n >= 2 && n <= 3 && s.[0] = 'd' && String.for_all is_digit (String.sub s 1 (n - 1))
     && not (n = 3 && s.[1] = '0')
  then let v = int_of_string (String.sub s 1 (n - 1)) in if v <= 31 then Some v else None
  else None

type operand =
  | Reg of reg
  | Imm of imm
  | Mem of int * [ `Imm of imm | `Reg of reg * int option | `Lo12 of string ] * bool
      (* base, offset (index, lsl #n; :lo12:sym), pre-index *)
  | Shift of int                                        (* lsl #n *)
  | Lo12 of string
  | Sym of string
  | Cond of int

let strip = X64.strip

let split s =
  let out = ref [] and cur = Buffer.create 16 and depth = ref 0 in
  String.iter (fun c ->
      if c = '[' then incr depth;
      if c = ']' then decr depth;
      if c = ',' && !depth = 0 then (out := strip (Buffer.contents cur) :: !out; Buffer.clear cur)
      else Buffer.add_char cur c) s;
  if strip (Buffer.contents cur) <> "" || !out <> [] then
    out := strip (Buffer.contents cur) :: !out;
  List.rev !out

let is_word c = X64.is_word c

let is_space c = X64.is_space c

let rec operand s =
  let s = strip s in
  match xreg s with
  | Some r -> Reg { num = r; w = false; d = false }
  | None ->
      match wreg s with
      | Some r -> Reg { num = r; w = true; d = false }
      | None ->
      match dreg s with
      | Some r -> Reg { num = r; w = false; d = true }
      | None ->
          let num = if s <> "" && s.[0] = '#' then String.sub s 1 (String.length s - 1) else s in
          if is_number num then begin
            let i = parse_imm num in
            (* not truncated *)
            if not (in64 i) then fail "immediate %s does not fit in 64 bits" (show i);
            Imm i
          end
          else if s <> "" && s.[0] = '[' then memory s
          else if String.length s > 3 && String.sub s 0 3 = "lsl" && is_space s.[3] then
            let r = strip (String.sub s 3 (String.length s - 3)) in
            let r = if r <> "" && r.[0] = '#' then String.sub r 1 (String.length r - 1) else r in
            if r <> "" && String.for_all is_digit r && not (String.length r > 1 && r.[0] = '0')
            then Shift (int_of_string r)
            else fail "bad operand: %s" s
          else if String.length s > 6 && String.sub s 0 6 = ":lo12:"
                  && X64.is_symbol (String.sub s 6 (String.length s - 6)) then
            Lo12 (String.sub s 6 (String.length s - 6))
          else match List.assoc_opt s cond with
            | Some c -> Cond c
            | None -> if X64.is_symbol s then Sym s else fail "bad operand: %s" s

(* \[\s*(\w+)\s*(?:,\s*([^\]]+?))?\s*\](!?) *)
and memory s =
  let bad () = fail "bad memory operand: %s" s in
  let n = String.length s in
  let pre = n > 0 && s.[n - 1] = '!' in
  let body = if pre then String.sub s 0 (n - 1) else s in
  let m = String.length body in
  if m < 2 || body.[m - 1] <> ']' || String.contains (String.sub body 1 (m - 2)) ']' then bad ();
  let inner = String.sub body 1 (m - 2) in
  let base_s, off = match String.index_opt inner ',' with
    | Some p ->
        let after = String.sub inner (p + 1) (String.length inner - p - 1) in
        (strip (String.sub inner 0 p), Some (strip after))
    | None -> (strip inner, None) in
  if base_s = "" || not (String.for_all (fun c -> is_word c && c <> '.' && c <> '$') base_s) then
    bad ();
  let base = match xreg base_s with Some b when b <> zr -> b | _ -> bad () in
  match off with
  | None -> if pre then bad () else Mem (base, `Imm (parse_imm "0"), false)
  | Some "" -> bad ()
  | Some o ->
      let word w = w <> "" && String.for_all (fun c -> is_word c && c <> '.' && c <> '$') w in
      (* an index register, shifted: (\w+) , lsl #n, with no leading zero in n *)
      let shifted = match String.index_opt o ',' with
        | None -> None
        | Some p ->
            let l = strip (String.sub o 0 p)
            and r = strip (String.sub o (p + 1) (String.length o - p - 1)) in
            if word l && String.length r > 3 && String.sub r 0 3 = "lsl" && is_space r.[3] then
              let d = strip (String.sub r 3 (String.length r - 3)) in
              let d = if d <> "" && d.[0] = '#' then String.sub d 1 (String.length d - 1) else d in
              if d <> "" && String.for_all is_digit d && not (String.length d > 1 && d.[0] = '0')
              then Some (l, d)
              else None
            else None in
      let index r = (not r.w) && (not r.d) && r.num <> sp && not pre in
      match shifted with
      | Some (l, d) ->
          (match operand l, int_of_string_opt d with
           | Reg r, Some k when index r && k <= 63 -> Mem (base, `Reg (r, Some k), false)
           | _ -> bad ())
      | None ->
          match operand o with
          | Imm i -> Mem (base, `Imm i, pre)
          | Lo12 sym when not pre -> Mem (base, `Lo12 sym, false)
          | Reg r when index r -> Mem (base, `Reg (r, None), false)
          | _ -> bad ()

(* Encoding: each instruction's fields packed into one 32-bit word. *)

let field v bits signed what =
  let lo, hi =
    if signed then (- (1 lsl (bits - 1)), (1 lsl (bits - 1)) - 1) else (0, (1 lsl bits) - 1)
  in
  if v < lo || v > hi then fail "%s %d does not fit in %d bits" what v bits;
  v land ((1 lsl bits) - 1)

(* an immediate as an int, for the fields that hold small ones *)
let small what bits i =
  match to_int i with Some v -> v | None -> fail "%s %s does not fit in %d bits" what (show i) bits

(* (N, immr, imms) of a logical immediate *)
let bitmask (u : Int64.t) =
  if u = 0L || u = (-1L) then None
  else begin
    let low v k = if k = 64 then v else Int64.logand v (Int64.sub (Int64.shift_left 1L k) 1L) in
    let size = ref 64 and stop = ref false in
    while !size > 2 && not !stop do
      let half = !size / 2 in
      if low (Int64.shift_right_logical u half) half <> low u half then stop := true
      else size := half
    done;
    let size = !size in
    let e = low u size in
    let ones = ref 0 in
    for k = 0 to size - 1 do
      if Int64.logand (Int64.shift_right_logical e k) 1L = 1L then incr ones
    done;
    let run = Int64.sub (Int64.shift_left 1L !ones) 1L in
    let rot r =
      let left = if r = 0 then 0L else Int64.shift_left run (size - r) in
      low (Int64.logor (Int64.shift_right_logical run r) left) size
    in
    let rec find r = if r >= size then None else if rot r = e then Some r else find (r + 1) in
    match find 0 with
    | None -> None
    | Some r -> Some ((if size = 64 then 1 else 0), r, ((- size) lsl 1) land 0x3F lor (!ones - 1))
  end

(* (imm16, hw) if u is 16 bits at a shift of 0, 16, 32 or 48 *)
let wide (u : Int64.t) =
  let rec go hw =
    if hw = 4 then None
    else if Int64.logand u (Int64.lognot (Int64.shift_left 0xFFFFL (16 * hw))) = 0L then
      Some (Int64.to_int (Int64.logand (Int64.shift_right_logical u (16 * hw)) 0xFFFFL), hw)
    else go (hw + 1) in
  go 0

let rd ?(sp_ok = false) r =
  if r.d then fail "a d register where an x register is wanted";
  if (r.num = sp && not sp_ok) || (r.num = zr && sp_ok) then
    fail "sp and xzr are not interchangeable here";
  if r.num = sp || r.num = zr then 31 else r.num

let xr n = { num = n; w = false; d = false }

let addsub = [ "add", 0x00000000; "adds", 0x20000000; "sub", 0x40000000; "subs", 0x60000000 ]
let addsub_imm = 0x91000000 and addsub_shift = 0x8B000000 and addsub_ext = 0x8B206000
let logic = [ "and", 0x00000000; "orr", 0x20000000; "eor", 0x40000000; "ands", 0x60000000 ]
let logic_imm = 0x92000000 and logic_shift = 0x8A000000 and logic_not = 0x00200000
let negated = [ "bic", "and"; "orn", "orr"; "eon", "eor"; "bics", "ands" ]
let move_wide = [ "movn", 0x92800000; "movz", 0xD2800000; "movk", 0xF2800000 ]
let dp2 =
  let base =
    [ "udiv", 0x9AC00800; "sdiv", 0x9AC00C00; "lslv", 0x9AC02000; "lsrv", 0x9AC02400;
      "asrv", 0x9AC02800; "rorv", 0x9AC02C00 ] in
  (* each shift by register also under its name without the v *)
  let without_v (k, v) =
    if k.[String.length k - 1] = 'v' then Some (String.sub k 0 (String.length k - 1), v) else None
  in
  base @ List.filter_map without_v base
let dp3 = [ "madd", 0x9B000000; "msub", 0x9B008000 ]
let csel = [ "csel", 0x9A800000; "csinc", 0x9A800400; "csinv", 0xDA800000; "csneg", 0xDA800400 ]
let ldst =
  [ "ldr", (3, 1); "str", (3, 0); "ldrb", (0, 1); "strb", (0, 0); "ldrh", (1, 1); "strh", (1, 0);
    "ldur", (3, 1); "stur", (3, 0); "ldurb", (0, 1); "sturb", (0, 0) ]
let ldst_uimm = 0x39000000 and ldst_imm9 = 0x38000000 and ldst_reg = 0x38206800
let pair_ops = [ "stp", 0xA8000000; "ldp", 0xA8400000 ]
let branch = [ "b", 0x14000000; "bl", 0x94000000 ]
let cbz = [ "cbz", 0xB4000000; "cbnz", 0xB5000000 ]
let bcond = 0x54000000
let br = [ "br", 0xD61F0000; "blr", 0xD63F0000; "ret", 0xD65F0000 ]
(* the scalar double instructions (type 01): two sources, one source, compare, conversions *)
let fp2 = [ "fmul", 0x1E600800; "fdiv", 0x1E601800; "fadd", 0x1E602800; "fsub", 0x1E603800 ]
let fp1 = [ "fabs", 0x1E60C000; "fneg", 0x1E614000; "fsqrt", 0x1E61C000 ]
let fcmp = 0x1E602000 and fmov_d = 0x1E604000 and scvtf = 0x9E620000 and fcvtzs = 0x9E780000
and fmov_to_d = 0x9E670000 and fmov_to_x = 0x9E660000
let ldst_fp = 1 lsl 26  (* V: a load or store of a SIMD&FP register *)

let regs ops n =
  if List.length ops < n then fail "register operands expected";
  List.init n (fun k ->
      match List.nth ops k with Reg r -> r | _ -> fail "register operands expected")

let x_only rs =
  if List.exists (fun r -> r.w) rs then fail "w registers are only for byte loads and stores";
  if List.exists (fun r -> r.d) rs then fail "a d register where an x register is wanted"

(* a d register's number *)
let fd r = if not r.d then fail "a d register expected" else r.num

let shift_of ops k =
  if List.length ops = k then 0
  else match List.nth ops k with
    | Shift a when List.length ops = k + 1 -> field a 6 false "shift"
    | _ -> fail "lsl #n expected"

let code w = { data = word_bytes w; fixups = [] }

let add_sub name d n o rest =
  x_only [ d; n ];
  let s_form = name.[String.length name - 1] = 's' in
  match o with
  | Lo12 sym ->
      if name <> "add" || rest <> [] then fail ":lo12: is only for add, without a shift";
      let w =
        addsub_imm lor List.assoc name addsub lor (rd ~sp_ok:true n lsl 5)
        lor rd ~sp_ok:(not s_form) d
      in
      let fixup = { off = 0; kind = Assembler.Add_lo12; sym = sym; addend = 0 } in
      { data = word_bytes w; fixups = [ fixup ] }
  | Imm i ->
      let sh = if rest <> [] then shift_of rest 0 else 0 in
      if sh <> 0 && sh <> 12 then fail "the shift of an add immediate is 0 or 12";
      (* add #-n is sub #n, as GNU as reads it; then a multiple of 4096 is shifted.
         On the literal, so that a value of any size is reported as Python does. *)
      let name, i =
        if i.neg && (not (is_zero i)) && rest = [] then
          ((match name with "add" -> "sub" | "sub" -> "add" | "adds" -> "subs" | _ -> "adds"),
           parse_imm ("0x" ^ digits_in 16 i))
        else (name, i) in
      let hex = digits_in 16 i in
      let len = String.length hex in
      let i, sh =
        if sh = 0 && (not i.neg) && len > 3 && String.sub hex (len - 3) 3 = "000" then
          (parse_imm ("0x" ^ String.sub hex 0 (len - 3)), 12)
        else (i, sh) in
      let v = small "immediate" 12 i in
      code (addsub_imm lor List.assoc name addsub lor ((if sh = 12 then 1 else 0) lsl 22)
            lor (field v 12 false "immediate" lsl 10) lor (rd ~sp_ok:true n lsl 5)
            lor rd ~sp_ok:(not s_form) d)
  | Reg m ->
      x_only [ m ];
      if n.num = sp || (d.num = sp && not s_form) then begin
        if rest <> [] then fail "no shift with sp";
        code (addsub_ext lor List.assoc name addsub lor (rd m lsl 16) lor (rd ~sp_ok:true n lsl 5)
              lor rd ~sp_ok:(not s_form) d)
      end else
        code (addsub_shift lor List.assoc name addsub lor (rd m lsl 16) lor (shift_of rest 0 lsl 10)
              lor (rd n lsl 5) lor rd d)
  | _ -> fail "bad operand"

let logical name d n o rest =
  x_only [ d; n ];
  match List.assoc_opt name negated with
  | Some base ->
      (match o with
       | Reg m ->
           logic_shift lor logic_not lor List.assoc base logic lor (rd m lsl 16)
           lor (shift_of rest 0 lsl 10) lor (rd n lsl 5) lor rd d
       | _ -> fail "register expected")
  | None ->
      match o with
      | Imm i ->
          (match bitmask (bits i) with
           | Some (nb, immr, imms) when rest = [] ->
               logic_imm lor List.assoc name logic lor (nb lsl 22) lor (immr lsl 16)
               lor (imms lsl 10) lor (rd n lsl 5) lor rd ~sp_ok:(name <> "ands") d
           | _ -> fail "%s is not a bitmask immediate" (show_hex i))
      | Reg m ->
          x_only [ m ];
          logic_shift lor List.assoc name logic lor (rd m lsl 16) lor (shift_of rest 0 lsl 10)
          lor (rd n lsl 5) lor rd d
      | _ -> fail "bad operand"

let move_wide_ name d i rest =
  x_only [ d ];
  let sh = if rest <> [] then shift_of rest 0 else 0 in
  if sh mod 16 <> 0 then fail "the shift of a move-wide immediate is 0, 16, 32 or 48";
  List.assoc name move_wide lor ((sh / 16) lsl 21)
  lor (field (small "immediate" 16 i) 16 false "immediate" lsl 5) lor rd d

let mov d o =
  x_only [ d ];
  match o with
  | Reg m ->
      x_only [ m ];
      if d.num = sp || m.num = sp then addsub_imm lor (rd ~sp_ok:true m lsl 5) lor rd ~sp_ok:true d
      else logic_shift lor List.assoc "orr" logic lor (rd m lsl 16) lor (zr lsl 5) lor rd d
  | Imm i ->
      let u = bits i in
      (match wide u with
       | Some (v, hw) -> List.assoc "movz" move_wide lor (hw lsl 21) lor (v lsl 5) lor rd d
       | None ->
           match wide (Int64.lognot u) with
           | Some (v, hw) -> List.assoc "movn" move_wide lor (hw lsl 21) lor (v lsl 5) lor rd d
           | None ->
               match bitmask u with
               | Some (nb, immr, imms) ->
                   logic_imm lor List.assoc "orr" logic lor (nb lsl 22) lor (immr lsl 16)
                   lor (imms lsl 10) lor (zr lsl 5) lor rd ~sp_ok:true d
               | None -> fail "mov #%s: not one instruction (use movz and movk)" (show i))
  | _ -> fail "bad operand"

let load_store name t ops =
  let size, opc = List.assoc name ldst in
  (* a d register: the same, with V *)
  let t, v =
    if t.d && size = 3 then (xr t.num, ldst_fp)
    else begin
      if t.w <> (size < 3) || t.num = sp || t.d then
        fail "%s takes %s register" name (if size < 3 then "a w" else "an x");
      (t, 0)
    end in
  match ops with
  | Mem (base, off, pre) :: post ->
      let unscaled =
        String.length name >= 4 && (String.sub name 0 4 = "ldur" || String.sub name 0 4 = "stur")
      in
      if unscaled && (post <> [] || pre || (match off with `Imm _ -> false | _ -> true)) then
        fail "%s takes [base, #imm] only" name;
      let common =
        v lor (size lsl 30) lor (opc lsl 22) lor (rd ~sp_ok:true (xr base) lsl 5) lor rd t
      in
      (match off with
       | `Lo12 _ -> fail ":lo12: in a load or store is for 8 bytes, as ldr and str"
       | _ -> ());
      (match post, off with
       | [ Imm p ], `Imm o when is_zero o && not pre ->
           ldst_imm9 lor common lor (field (small "offset" 9 p) 9 true "offset" lsl 12)
           lor (1 lsl 10)
       | _ :: _, _ -> fail "bad post-index"
       | [], `Reg (m, sh) ->
           (* S (bit 12): index << size *)
           (match sh with
            | Some sh when sh <> 0 && sh <> size ->
                fail "%s scales its index by lsl #%d, not #%d" name size sh
            | _ -> ());
           (* an index written with lsl #0 on a byte access still sets S, as in GNU as *)
           ldst_reg lor common lor (rd m lsl 16) lor (if sh = Some size then 1 lsl 12 else 0)
       | [], `Lo12 _ -> assert false
       | [], `Imm o ->
           let o = small "offset" 9 o in
           if pre then ldst_imm9 lor common lor (field o 9 true "offset" lsl 12) lor (3 lsl 10)
           else
             let scale = 1 lsl size in
             if (not unscaled) && o >= 0 && o mod scale = 0 && o / scale < 4096 then
               ldst_uimm lor common lor ((o / scale) lsl 10)
             else ldst_imm9 lor common lor (field o 9 true "offset" lsl 12))
  | _ -> fail "memory operand expected"

let pair name t1 t2 ops =
  x_only [ t1; t2 ];
  match ops with
  | Mem (base, `Imm o, pre) :: post ->
      let mode, off =
        match post with
        | [ Imm p ] when is_zero o && not pre -> (1, small "offset" 7 p)
        | [] -> ((if pre then 3 else 2), small "offset" 7 o)
        | _ -> fail "bad post-index" in
      if off mod 8 <> 0 then fail "a pair's offset is a multiple of 8";
      List.assoc name pair_ops lor (mode lsl 23) lor (field (off / 8) 7 true "offset" lsl 15)
      lor (rd t2 lsl 10) lor (rd ~sp_ok:true (xr base) lsl 5) lor rd t1
  | _ -> fail "memory operand expected"

let branch_to w kind = function
  | Sym s -> { data = word_bytes w; fixups = [ { off = 0; kind = kind; sym = s; addend = 0 } ] }
  | _ -> fail "label expected"

(* The operands from the k-th on. *)
let drop k ops = List.filteri (fun i _ -> i >= k) ops

let is_imm = function Imm _ -> true | _ -> false
let is_cond = function Cond _ -> true | _ -> false

(* [lsl], [lsr] or [asr] by a constant, as the bitfield moves they alias. *)
let shift_imm op d s i =
  x_only [ d; s ];
  let sh = field (small "shift" 6 i) 6 false "shift" in
  let immr, imms = if op = "lsl" then ((((-sh) mod 64) + 64) mod 64, 63 - sh) else (sh, 63) in
  let base = if op = "asr" then 0x93400000 else 0xD3400000 in
  code (base lor (immr lsl 16) lor (imms lsl 10) lor (rd s lsl 5) lor rd d)

(* Additions, subtractions, logical operations, moves and shifts. *)
let encode_data_processing op ops =
  let n = List.length ops and nth k = List.nth ops k in
  let two_regs () = match regs ops 2 with [ d; s ] -> (d, s) | _ -> assert false in
  let one_reg () = match regs ops 1 with [ d ] -> d | _ -> assert false in
  if List.mem_assoc op addsub && n >= 3 then
    let d, s = two_regs () in
    Some (add_sub op d s (nth 2) (drop 3 ops))
  else if (op = "cmp" || op = "cmn") && n >= 2 then
    let s = one_reg () in
    Some (add_sub (if op = "cmp" then "subs" else "adds") (xr zr) s (nth 1) (drop 2 ops))
  else if (List.mem_assoc op logic || List.mem_assoc op negated) && n >= 3 then
    let d, s = two_regs () in
    Some (code (logical op d s (nth 2) (drop 3 ops)))
  else if op = "tst" && n >= 2 then
    let s = one_reg () in
    Some (code (logical "ands" (xr zr) s (nth 1) (drop 2 ops)))
  else if (op = "neg" || op = "negs" || op = "mvn") && n = 2 then
    let d, m = two_regs () in
    if op = "mvn" then Some (code (logical "orn" d (xr zr) (Reg m) []))
    else Some (add_sub (if op = "neg" then "sub" else "subs") d (xr zr) (Reg m) [])
  else if op = "mov" && n = 2 then
    let d = one_reg () in
    Some (code (mov d (nth 1)))
  else if List.mem_assoc op move_wide && n >= 2 && is_imm (nth 1) then
    match (regs ops 1, nth 1) with
    | [ d ], Imm i -> Some (code (move_wide_ op d i (drop 2 ops)))
    | _ -> assert false
  else if (op = "lsl" || op = "lsr" || op = "asr") && n = 3 && is_imm (nth 2) then
    match (regs ops 2, nth 2) with [ d; s ], Imm i -> Some (shift_imm op d s i) | _ -> assert false
  else None

(* Divisions, multiplications and conditional selects. *)
let encode_multiply_select op ops =
  let n = List.length ops and nth k = List.nth ops k in
  let three_regs () = match regs ops 3 with [ d; s; m ] -> (d, s, m) | _ -> assert false in
  if List.mem_assoc op dp2 && n = 3 then begin
    let d, s, m = three_regs () in
    x_only [ d; s; m ];
    Some (code (List.assoc op dp2 lor (rd m lsl 16) lor (rd s lsl 5) lor rd d))
  end
  else if List.mem_assoc op dp3 && n = 4 then
    match regs ops 4 with
    | [ d; s; m; a ] ->
      x_only [ d; s; m; a ];
      Some (code (List.assoc op dp3 lor (rd m lsl 16) lor (rd a lsl 10) lor (rd s lsl 5) lor rd d))
    | _ -> assert false
  else if op = "mul" && n = 3 then begin
    let d, s, m = three_regs () in
    x_only [ d; s; m ];
    Some (code (List.assoc "madd" dp3 lor (rd m lsl 16) lor (zr lsl 10) lor (rd s lsl 5) lor rd d))
  end
  else if List.mem_assoc op csel && n = 4 && is_cond (nth 3) then
    match (regs ops 3, nth 3) with
    | [ d; s; m ], Cond c ->
      x_only [ d; s; m ];
      Some (code (List.assoc op csel lor (rd m lsl 16) lor (c lsl 12) lor (rd s lsl 5) lor rd d))
    | _ -> assert false
  else if (op = "cset" || op = "csetm") && n = 2 && is_cond (nth 1) then
    match (regs ops 1, nth 1) with
    | [ d ], Cond c ->
      x_only [ d ];
      (* no inverse *)
      if c >= 14 then fail "%s takes a condition other than al and nv" op;
      let base = List.assoc (if op = "cset" then "csinc" else "csinv") csel in
      Some (code (base lor (zr lsl 16) lor ((c lxor 1) lsl 12) lor (zr lsl 5) lor rd d))
    | _ -> assert false
  else None

(* [ldr t, [base, :lo12:sym]]: 8 bytes, the offset left to the linker. *)
let load_store_lo12 op (t : reg) base sym n =
  if n <> 2 || (op <> "ldr" && op <> "str") || t.w || t.num = sp then
    fail ":lo12: in a load or store is for 8 bytes, as ldr and str";
  let w =
    ldst_uimm lor (if t.d then ldst_fp else 0) lor (3 lsl 30) lor (snd (List.assoc op ldst) lsl 22)
    lor (rd ~sp_ok:true (xr base) lsl 5)
    lor if t.d then t.num else rd t
  in
  let fixup = { off = 0; kind = Assembler.Ldst64_lo12; sym = sym; addend = 0 } in
  { data = word_bytes w; fixups = [ fixup ] }

(* Loads, stores, pairs and [adrp]. *)
let encode_memory op ops =
  let n = List.length ops and nth k = List.nth ops k in
  if List.mem_assoc op ldst && (n = 2 || n = 3) then
    match (regs ops 1, nth 1) with
    | [ t ], Mem (base, `Lo12 sym, _) -> Some (load_store_lo12 op t base sym n)
    | [ t ], _ -> Some (code (load_store op t (drop 1 ops)))
    | _ -> assert false
  else if List.mem_assoc op pair_ops && (n = 3 || n = 4) then
    match regs ops 2 with [ t1; t2 ] -> Some (code (pair op t1 t2 (drop 2 ops))) | _ -> assert false
  else if op = "adrp" && n = 2 && (match nth 1 with Sym _ -> true | _ -> false) then
    match (regs ops 1, nth 1) with
    | [ d ], Sym s ->
      x_only [ d ];
      Some
        { data = word_bytes (0x90000000 lor rd d);
          fixups = [ { off = 0; kind = Assembler.Adr_page; sym = s; addend = 0 } ] }
    | _ -> assert false
  else None

(* The floating-point instructions. *)
let encode_fp op ops =
  let n = List.length ops in
  let two_regs () = match regs ops 2 with [ d; s ] -> (d, s) | _ -> assert false in
  if List.mem_assoc op fp2 && n = 3 then
    match regs ops 3 with
    | [ d; s; m ] -> Some (code (List.assoc op fp2 lor (fd m lsl 16) lor (fd s lsl 5) lor fd d))
    | _ -> assert false
  else if List.mem_assoc op fp1 && n = 2 then
    let d, s = two_regs () in
    Some (code (List.assoc op fp1 lor (fd s lsl 5) lor fd d))
  else if op = "fcmp" && n = 2 then
    let s, m = two_regs () in
    Some (code (fcmp lor (fd m lsl 16) lor (fd s lsl 5)))
  else if op = "fmov" && n = 2 then
    (* d <- d, d <- x (xzr too), x <- d *)
    let d, s = two_regs () in
    if d.d && s.d then Some (code (fmov_d lor (fd s lsl 5) lor fd d))
    else if d.d then begin
      x_only [ s ];
      Some (code (fmov_to_d lor (rd s lsl 5) lor fd d))
    end
    else begin
      x_only [ d ];
      Some (code (fmov_to_x lor (fd s lsl 5) lor rd d))
    end
  else if op = "scvtf" && n = 2 then begin
    let d, s = two_regs () in
    x_only [ s ];
    Some (code (scvtf lor (rd s lsl 5) lor fd d))
  end
  else if op = "fcvtzs" && n = 2 then begin
    let d, s = two_regs () in
    x_only [ d ];
    Some (code (fcvtzs lor (fd s lsl 5) lor rd d))
  end
  else None

(* Branches, [svc] and [nop]. *)
let encode_control op ops =
  let n = List.length ops and nth k = List.nth ops k in
  let condition =
    if String.length op > 2 && String.sub op 0 2 = "b." then
      List.assoc_opt (String.sub op 2 (String.length op - 2)) cond
    else None
  in
  if List.mem_assoc op branch && n = 1 then
    Some (branch_to (List.assoc op branch) Assembler.Jump26 (nth 0))
  else if condition <> None && n = 1 then
    Some (branch_to (bcond lor Option.get condition) Assembler.Condbr19 (nth 0))
  else if List.mem_assoc op cbz && n = 2 then
    match regs ops 1 with
    | [ t ] ->
      x_only [ t ];
      Some (branch_to (List.assoc op cbz lor rd t) Assembler.Condbr19 (nth 1))
    | _ -> assert false
  else if List.mem_assoc op br && (n = 1 || (op = "ret" && n = 0)) then
    let r = if n = 1 then List.hd (regs ops 1) else xr 30 in
    Some (code (List.assoc op br lor (rd r lsl 5)))
  else if op = "svc" && n = 1 && is_imm (nth 0) then
    match nth 0 with
    | Imm i ->
        Some (code (0xD4000001 lor (field (small "immediate" 16 i) 16 false "immediate" lsl 5)))
    | _ -> assert false
  else if op = "nop" && n = 0 then Some (code nop)
  else None

(* One instruction: the first group that knows the mnemonic and operands. *)
let encode op ops =
  let groups =
    [ encode_data_processing; encode_multiply_select; encode_memory; encode_fp; encode_control ]
  in
  match List.find_map (fun group -> group op ops) groups with
  | Some c -> c
  | None -> fail "unknown instruction or operands: %s" op

let parse op args =
  let c = encode op (List.map operand args) in
  { target = None; size = (fun _ -> 4); encode = (fun _ -> c) }

let patch buf at kind ~place ~target =
  let w = Elfbuf.get_u32 buf at in
  let off = target - place in
  let w =
    match kind with
    | Assembler.Jump26 ->
        if off land 3 <> 0 then fail "branch target not word-aligned";
        (w land lnot 0x03FFFFFF) lor field (off asr 2) 26 true "branch offset"
    | Assembler.Condbr19 ->
        if off land 3 <> 0 then fail "branch target not word-aligned";
        (w land lnot (0x7FFFF lsl 5)) lor (field (off asr 2) 19 true "branch offset" lsl 5)
    | Assembler.Adr_page ->
        let pages = field ((target asr 12) - (place asr 12)) 21 true "page offset" in
        (w land lnot ((3 lsl 29) lor (0x7FFFF lsl 5))) lor ((pages land 3) lsl 29)
        lor ((pages lsr 2) lsl 5)
    | Assembler.Add_lo12 -> (w land lnot (0xFFF lsl 10)) lor ((target land 0xFFF) lsl 10)
    | Assembler.Ldst64_lo12 ->
        if target land 7 <> 0 then
          fail "the target of an 8-byte :lo12: load or store is not 8-byte aligned";
        (w land lnot (0xFFF lsl 10)) lor (((target land 0xFFF) lsr 3) lsl 10)
    | _ -> fail "unknown relocation"
  in
  Elfbuf.put_u32 buf at (w land 0xFFFFFFFF)
