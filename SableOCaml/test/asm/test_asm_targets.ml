(* The AArch64 and x86-64 assembler (Twopass, A64, X64) and the linker for
   them, against GNU as and ld (skipped when those are not installed):

   - the runtimes (runtime/<target>/crt0.s, rt.s) assemble to the same .text
     as GNU as's, byte for byte but for the fields the linker fills in;
   - random instructions of the forms the encoders have, with labels and
     padding between them, assemble to the same .text as GNU's (GNU ld is
     told to put .text where Sable's linker does, so adrp's pages agree);
   - x86-64 jumps are short exactly when their label is in reach (-128..127);
   - what the linker refuses: objects of two machines, dynamic linking of
     AArch64 or x86-64 objects.

   Byte identity with Python Sable is test/identity/compare.sh. *)

open Sable_asm
module Machine = Sable_ir.Machine

let count n = match Sys.getenv_opt "QCHECK_COUNT" with Some c -> int_of_string c | None -> n

let prefix : Machine.t -> string = function Machine.Aarch64 -> "aarch64-linux-gnu-" | Machine.Riscv64 | Machine.X86_64 -> ""

let have_gnu t =
  Sys.command (Printf.sprintf "command -v %sas >/dev/null 2>&1 && %sas --version 2>/dev/null | grep -q '%s'"
                 (prefix t) (prefix t) (Machine.name t)) = 0

let temp_dir () =
  let f = Filename.temp_file "sable_asm" "" in
  Sys.remove f; Sys.mkdir f 0o755; f

let read_file f = In_channel.with_open_bin f In_channel.input_all
let write_file f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let text_of_elf data =
  let e = Elfread.parse data in
  match Elfread.section e ".text" with Some sh -> (sh.sh_addr, Elfread.section_data e sh) | None -> (0, "")

(* GNU's .text of one source, linked with .text at [addr] *)
let gnu_text t src addr =
  let d = temp_dir () in
  let s = Filename.concat d "p.s" and o = Filename.concat d "p.o" and x = Filename.concat d "p" in
  write_file s src;
  let p = prefix t in
  let ok = Sys.command (Printf.sprintf "%sas -o %s %s && %sld -Ttext=0x%x -o %s %s 2>/dev/null" p o s p addr x o) = 0 in
  let r = if ok then snd (text_of_elf (read_file x)) else "<GNU failed>" in
  ignore (Sys.command ("rm -rf " ^ Filename.quote d));
  r

let compare_text t src =
  let addr, ours = text_of_elf (Dynamic.link [ Twopass.assemble src t ]) in
  let gnu = gnu_text t src addr in
  if ours = gnu then true
  else begin
    let n = min (String.length ours) (String.length gnu) in
    let i = ref 0 in
    while !i < n && ours.[!i] = gnu.[!i] do incr i done;
    QCheck.Test.fail_reportf "differ at .text+0x%x (sizes %d, %d)" !i (String.length ours) (String.length gnu)
  end

(* ------------------------------------------------------------ runtimes *)

(* GNU as's .text of [src] (an object: its references not filled in) *)
let gnu_object_text t src =
  let d = temp_dir () in
  let s = Filename.concat d "p.s" and o = Filename.concat d "p.o" in
  write_file s src;
  let ok = Sys.command (Printf.sprintf "%sas -o %s %s" (prefix t) o s) = 0 in
  let r = if ok then snd (text_of_elf (read_file o)) else "<GNU failed>" in
  ignore (Sys.command ("rm -rf " ^ Filename.quote d));
  r

(* The runtime, as objects: the same .text as GNU as's but for the fields of
   our relocations (GNU as fills in a branch within the file; Sable's
   assembler leaves every reference to the linker). *)
let runtime_same t =
  let src = Toolchain.target_runtime t in
  let o = Twopass.assemble src t in
  let ours = Bytes.copy o.sections.(Assembler.text) and gnu = Bytes.of_string (gnu_object_text t src) in
  if Bytes.length ours <> Bytes.length gnu then false
  else begin
    let mask at m =                       (* clear the bits of [m] in the word at [at], in both *)
      List.iter (fun b -> Elfbuf.put_u32 b at (Elfbuf.get_u32 b at land lnot m)) [ ours; gnu ] in
    Array.iter (fun (r : Assembler.reloc) ->
        if r.rsec = Assembler.text then
          match r.kind with
          | Pc8 -> Bytes.set ours r.roff '\000'; Bytes.set gnu r.roff '\000'
          | Pc32 -> Bytes.fill ours r.roff 4 '\000'; Bytes.fill gnu r.roff 4 '\000'
          | Jump26 -> mask r.roff 0x03FFFFFF
          | Condbr19 -> mask r.roff (0x7FFFF lsl 5)
          | Adr_page -> mask r.roff ((3 lsl 29) lor (0x7FFFF lsl 5))
          | Add_lo12 -> mask r.roff (0xFFF lsl 10)
          | _ -> ())
      o.relocs;
    Bytes.equal ours gnu
  end

(* ------------------------------------------------------ random programs *)

let labels = [ "L0"; "L1"; "L2"; "L3" ]

let program t (lines : string list QCheck.Gen.t) pad : string QCheck.Gen.t =
  let open QCheck.Gen in
  lines >>= fun body ->
  let n = List.length body in
  list_repeat 4 (int_range 0 n) >>= fun at ->
  list_repeat 2 (pair (int_range 0 n) pad) >>= fun zeros ->
  list_repeat 2 (pair (int_range 0 n) (int_range 1 5)) >|= fun aligns ->
  let buf = Buffer.create 1024 in
  if t = Machine.X86_64 then Buffer.add_string buf "    .intel_syntax noprefix\n";
  Buffer.add_string buf "    .text\n    .globl _start\n_start:\n";
  let here i =
    List.iteri (fun k a -> if a = i then Buffer.add_string buf (List.nth labels k ^ ":\n")) at;
    List.iter (fun (a, z) -> if a = i then Printf.bprintf buf "    .zero %d\n" z) zeros;
    List.iter (fun (a, p) -> if a = i then Printf.bprintf buf "    .p2align %d\n" p) aligns in
  List.iteri (fun i l -> here i; Buffer.add_string buf ("    " ^ l ^ "\n")) body;
  here n;
  Buffer.contents buf

let x86_line : string QCheck.Gen.t =
  let open QCheck.Gen in
  let r64 = oneofa X64.reg64 and r32 = oneofa X64.reg32 and r8 = oneofa X64.reg8 in
  let xmm = oneofa X64.xmm in
  let imm = oneof [ oneofl [ 0; 1; -1; 127; 128; -128; -129; 255; 256; 0x7fffffff; -0x80000000 ];
                    int_range (-0x80000000) 0x7fffffff ] in
  let disp = oneof [ oneofl [ 0; 1; -1; 127; 128; -128; -129; 4096 ]; int_range (-300) 300 ] in
  let mem size =
    r64 >>= fun base ->
    opt (pair (oneofl (List.filter (( <> ) "rsp") (Array.to_list X64.reg64))) (oneofl [ 1; 2; 4; 8 ])) >>= fun idx ->
    disp >>= fun d ->
    int_range 0 5 >>= fun rip ->
    oneofl labels >|= fun lab ->
    let disp = if d > 0 then Printf.sprintf " + %d" d else if d < 0 then Printf.sprintf " - %d" (-d) else "" in
    let inner =
      if rip = 0 then "rip + " ^ lab ^ disp
      else
        base ^ (match idx with Some (i, 1) -> " + " ^ i | Some (i, s) -> Printf.sprintf " + %s*%d" i s | None -> "")
        ^ disp in
    if size = "" then "[" ^ inner ^ "]" else size ^ " ptr [" ^ inner ^ "]" in
  let alu = oneofl [ "add"; "or"; "and"; "sub"; "xor"; "cmp" ] in
  let cc = oneofl (List.map fst X64.cc) in
  let sp = Printf.sprintf in
  oneof [
    map3 (fun o a b -> sp "%s %s, %s" o a b) alu r64 (oneof [ r64; mem "qword"; map string_of_int imm ]);
    map3 (fun o m b -> sp "%s %s, %s" o m b) alu (mem "qword") (oneof [ r64; map string_of_int imm ]);
    map3 (fun o a b -> sp "%s %s, %s" o a b) alu r32 (oneof [ r32; map string_of_int (int_range (-0x80000000) 0xffffffff) ]);
    map2 (fun a b -> sp "mov %s, %s" a b) r64 (oneof [ r64; mem "qword"; map string_of_int imm ]);
    map2 (fun m b -> sp "mov %s, %s" m b) (mem "qword") (oneof [ r64; map string_of_int imm ]);
    map2 (fun m b -> sp "mov %s, %s" m b) (oneof [ mem "byte"; r8 ]) (oneof [ r8; map string_of_int (int_range (-128) 255) ]);
    map2 (fun a b -> sp "movabs %s, %s" a b) r64 (map Int64.to_string ui64);
    map2 (fun a b -> sp "movzx %s, %s" a b) r32 (oneof [ r8; mem "byte" ]);
    map2 (fun a m -> sp "lea %s, %s" a m) r64 (mem "");
    map2 (fun a b -> sp "test %s, %s" a b) r64 (oneof [ r64; map string_of_int imm ]);
    map2 (fun o a -> sp "%s %s" o a) (oneofl [ "inc"; "dec"; "neg"; "not"; "idiv"; "div"; "imul" ]) (oneof [ r64; mem "qword" ]);
    map3 (fun a b i -> sp "imul %s, %s%s" a b (match i with Some i -> sp ", %d" i | None -> "")) r64 (oneof [ r64; mem "qword" ]) (opt imm);
    map3 (fun o a c -> sp "%s %s, %s" o a c) (oneofl [ "shl"; "shr"; "sar" ]) (oneof [ r64; r32 ])
      (oneof [ return "cl"; return "1"; map string_of_int (int_range 0 31) ]);
    map2 (fun o a -> sp "%s %s" o a) (oneofl [ "push"; "pop" ]) r64;
    map2 (fun c a -> sp "set%s %s" c a) cc r8;
    oneofl [ "cqo"; "ret"; "syscall"; "nop" ];
    map2 (fun j l -> sp "%s %s" j l) (oneof [ return "jmp"; map (( ^ ) "j") cc ]) (oneofl labels);
    map (fun l -> "call " ^ l) (oneofl labels);
    map3 (fun o m r -> sp "%s %s, %s" o m r) alu (mem "byte") r8;
    (* the reals' SSE2 instructions (doc/23-real.md) *)
    map3 (fun o a b -> sp "%s %s, %s" o a b)
      (oneofl [ "addsd"; "subsd"; "mulsd"; "divsd"; "sqrtsd"; "cmpeqsd"; "cmpltsd"; "cmplesd" ]) xmm (oneof [ xmm; mem "qword" ]);
    map3 (fun o a b -> sp "%s %s, %s" o a b) (oneofl [ "xorpd"; "andpd"; "movapd" ]) xmm (oneof [ xmm; mem "xmmword" ]);
    map3 (fun x m st -> if st then sp "movsd %s, %s" m x else sp "movsd %s, %s" x m) xmm (mem "qword") bool;
    map3 (fun x a k -> match k with
        | 0 -> sp "movq %s, %s" a x | 1 -> sp "movq %s, %s" x a | 2 -> sp "cvtsi2sd %s, %s" x a
        | _ -> sp "cvttsd2si %s, %s" a x) xmm r64 (int_range 0 3);
    map3 (fun x a m -> if a = "" then sp "cvtsi2sd %s, %s" x m else sp "cvttsd2si %s, %s" a m) xmm (oneofl [ ""; "rax"; "r9" ]) (mem "qword");
  ]

let a64_line : string QCheck.Gen.t =
  let open QCheck.Gen in
  let xr = map (Printf.sprintf "x%d") (int_range 0 30) in
  let xz = oneof [ xr; return "xzr" ] in
  let wr = oneof [ map (Printf.sprintf "w%d") (int_range 0 30); return "wzr" ] in
  let dr = map (Printf.sprintf "d%d") (int_range 0 31) in
  let cond = oneofl [ "eq"; "ne"; "hs"; "lo"; "mi"; "pl"; "vs"; "vc"; "hi"; "ls"; "ge"; "lt"; "gt"; "le" ] in
  (* a bitmask immediate: a rotated run of ones in an element, repeated *)
  let bitmask =
    oneofl [ 2; 4; 8; 16; 32; 64 ] >>= fun size ->
    int_range 1 (size - 1) >>= fun ones ->
    int_range 0 (size - 1) >|= fun r ->
    let mask = if size = 64 then -1L else Int64.pred (Int64.shift_left 1L size) in
    let run = Int64.pred (Int64.shift_left 1L ones) in
    let e = Int64.logand (Int64.logor (Int64.shift_right_logical run r) (Int64.shift_left run (size - r))) mask in
    let v = ref 0L in
    for k = 0 to (64 / size) - 1 do v := Int64.logor !v (Int64.shift_left e (k * size)) done;
    Printf.sprintf "0x%Lx" !v in
  let sp = Printf.sprintf in
  oneof [
    (oneofl [ "add"; "sub"; "adds"; "subs" ] >>= fun op ->
     oneof [ int_range 0 4095; map (fun x -> x lsl 12) (int_range 1 4095); int_range (-4095) (-1) ] >>= fun v ->
     bool >>= fun s -> bool >>= fun s2 -> xr >>= fun d -> xr >|= fun n ->
     let s = s && (op = "add" || op = "sub") in
     sp "%s %s, %s, #%d" op (if s && s2 then "sp" else d) (if s then "sp" else n) v);
    map3 (fun (op, d) (n, m) sh -> sp "%s %s, %s, %s%s" op d n m (if sh > 0 then sp ", lsl #%d" sh else ""))
      (pair (oneofl [ "add"; "sub"; "adds"; "subs" ]) xr) (pair xz xz) (int_range 0 63);
    map3 (fun op d m -> sp "%s %s, sp, %s" op d m) (oneofl [ "add"; "sub" ]) (oneof [ xr; return "sp" ]) xr;
    map3 (fun (op, d) n b -> sp "%s %s, %s, #%s" op d n b) (pair (oneofl [ "and"; "orr"; "eor"; "ands" ]) xr) xz bitmask;
    map3 (fun op d (n, m) -> sp "%s %s, %s, %s" op d n m)
      (oneofl [ "and"; "orr"; "eor"; "ands"; "bic"; "orn"; "eon"; "bics" ]) xr (pair xz xz);
    map2 (fun d v -> sp "mov %s, #%s" d v) xr
      (oneof [ map2 (fun x s -> Int64.to_string (Int64.shift_left (Int64.of_int x) s)) (int_range 0 0xFFFF) (oneofl [ 0; 16; 32; 48 ]);
               map (fun x -> string_of_int (lnot (x lsl 16))) (int_range 0 0xFFFF);
               map string_of_int (int_range (-65536) 65535) ]);
    map3 (fun (op, d) v s -> sp "%s %s, #%d, lsl #%d" op d v s) (pair (oneofl [ "movz"; "movn"; "movk" ]) xr)
      (int_range 0 0xFFFF) (oneofl [ 0; 16; 32; 48 ]);
    map3 (fun (op, d) n m -> sp "%s %s, %s, %s" op d n m) (pair (oneofl [ "lsl"; "lsr"; "asr" ]) xr) xr
      (oneof [ xz; map (sp "#%d") (int_range 0 63) ]);
    map3 (fun (op, d) n m -> sp "%s %s, %s, %s" op d n m) (pair (oneofl [ "mul"; "sdiv"; "udiv" ]) xr) xz xz;
    map3 (fun (op, d) (n, m) a -> sp "%s %s, %s, %s, %s" op d n m a) (pair (oneofl [ "madd"; "msub" ]) xr) (pair xr xz) xz;
    map3 (fun (op, d) (n, m) c -> sp "%s %s, %s, %s, %s" op d n m c)
      (pair (oneofl [ "csel"; "csinc"; "csinv"; "csneg" ]) xr) (pair xz xz) cond;
    map2 (fun d c -> sp "cset %s, %s" d c) xr cond;
    map3 (fun op n m -> sp "%s %s, %s" op n m) (oneofl [ "cmp"; "cmn" ]) (oneof [ xr; return "sp" ])
      (oneof [ map (sp "#%d") (int_range 0 4095); map (sp "#-%d") (int_range 0 4095); xz ]);
    (oneofl [ "ldr"; "str"; "ldrb"; "strb" ] >>= fun op ->
     (if op = "ldr" || op = "str" then xz else wr) >>= fun t ->
     oneof [ xr; return "sp" ] >>= fun base ->
     int_range 0 4 >>= fun mode ->
     int_range 0 4095 >>= fun u -> int_range (-256) 255 >>= fun i -> xz >|= fun m ->
     match mode with
     | 0 -> sp "%s %s, [%s, #%d]" op t base (u * if op = "ldr" || op = "str" then 8 else 1)
     | 1 -> sp "%s %s, [%s, #%d]" op t base i
     | 2 -> sp "%s %s, [%s, #%d]!" op t base i
     | 3 -> sp "%s %s, [%s], #%d" op t base i
     | _ -> sp "%s %s, [%s, %s]" op t base m);
    map3 (fun op t (n, i) -> sp "%s %s, [%s, #%d]" op t n i) (oneofl [ "ldur"; "stur" ]) xz (pair xr (int_range (-256) 255));
    (oneofl [ "ldp"; "stp" ] >>= fun op -> pair xz xz >>= fun (a, b) -> int_range (-64) 63 >>= fun o -> xr >>= fun n ->
     let o = o * 8 in
     oneofl [ sp "[sp, #%d]" o; sp "[sp, #%d]!" o; sp "[sp], #%d" o; sp "[%s, #%d]" n o ] >|= fun f ->
     sp "%s %s, %s, %s" op a b f);
    map2 (fun b l -> sp "%s %s" b l) (oneofl [ "b"; "bl"; "b.eq"; "b.ne"; "b.lt"; "b.ge"; "b.hi"; "b.ls" ]) (oneofl labels);
    map3 (fun op d l -> sp "%s %s, %s" op d l) (oneofl [ "cbz"; "cbnz" ]) xr (oneofl labels);
    map2 (fun d l -> sp "adrp %s, %s\n    add %s, %s, :lo12:%s" d l d d l) xr (oneofl labels);
    (xr >>= fun d -> xz >>= fun m -> oneofl [ "ret"; "nop"; "svc #0"; sp "neg %s, %s" d m; sp "mov %s, %s" d m; "ret x3" ]);
    (* the reals' instructions (doc/23-real.md) *)
    (dr >>= fun a -> dr >>= fun b -> dr >>= fun c -> xr >>= fun x -> xz >>= fun z ->
     oneofl [ sp "fadd %s, %s, %s" a b c; sp "fsub %s, %s, %s" a b c; sp "fmul %s, %s, %s" a b c;
              sp "fdiv %s, %s, %s" a b c; sp "fneg %s, %s" a b; sp "fabs %s, %s" a b; sp "fsqrt %s, %s" a b;
              sp "fmov %s, %s" a b; sp "fcmp %s, %s" a b; sp "scvtf %s, %s" a z; sp "fcvtzs %s, %s" x a;
              sp "fmov %s, %s" a z; sp "fmov %s, %s" z a ]);
    (oneofl [ "ldr"; "str" ] >>= fun op -> dr >>= fun t -> oneof [ xr; return "sp" ] >>= fun base ->
     int_range 0 5 >>= fun mode -> int_range 0 4095 >>= fun u -> int_range (-256) 255 >>= fun i -> xr >>= fun m ->
     oneofl [ 0; 3 ] >|= fun sh ->
     match mode with
     | 0 -> sp "%s %s, [%s, #%d]" op t base (u * 8)
     | 1 -> sp "%s %s, [%s, #%d]" op t base i
     | 2 -> sp "%s %s, [%s, #%d]!" op t base i
     | 3 -> sp "%s %s, [%s], #%d" op t base i
     | 4 -> sp "%s %s, [%s, %s, lsl #%d]" op t base m sh
     | _ -> sp "%s %s, [%s, %s]" op t base m);
    map3 (fun op t (n, i) -> sp "%s %s, [%s, #%d]" op t n i) (oneofl [ "ldur"; "stur" ]) dr (pair xr (int_range (-256) 255));
  ]

let random_same t lines pad =
  QCheck.Test.make ~name:(Machine.name t ^ ": random instructions: .text identical to GNU as/ld") ~count:(count 100)
    (QCheck.make ~print:Fun.id (program t QCheck.Gen.(list_size (int_range 1 40) lines) pad))
    (compare_text t)

(* --------------------------------------------------------- unit checks *)

let size_of t src = String.length (snd (text_of_elf (Dynamic.link [ Twopass.assemble src t ])))

let relaxation () =
  let jmp z = Printf.sprintf "    .intel_syntax noprefix\n    .globl _start\n_start:\n    jmp 1f\n    .zero %d\n1:  ret\n" z in
  let back z = Printf.sprintf "    .intel_syntax noprefix\n    .globl _start\n_start:\n1:  .zero %d\n    jmp 1b\n" z in
  size_of Machine.X86_64 (jmp 127) = 2 + 127 + 1 && size_of Machine.X86_64 (jmp 128) = 5 + 128 + 1
  && size_of Machine.X86_64 (back 126) = 126 + 2 && size_of Machine.X86_64 (back 127) = 127 + 5

(* the reproducers of a review, each against what GNU as 2.42 and ld do *)
let program_text t src = snd (text_of_elf (Dynamic.link [ Twopass.assemble src t ]))
let x86_text src = Bytes.to_string (Twopass.assemble ("    .intel_syntax noprefix\n" ^ src) Machine.X86_64).sections.(Assembler.text)
let hex s = String.concat "" (List.init (String.length s) (fun k -> Printf.sprintf "%02x" (Char.code s.[k])))

let relax_larger = "_start:\n jne L1\n .p2align 3\n jb L1\n je L1\n jmp L0\nL0:\n je L1\n .zero 115\n jg L1\n .p2align 4\nL1:\n"
let relax_smaller =
  "_start:\nL7:\nL4:\nL2:\nL3:\n .zero 127\n jg L2\n .zero 122\n nop\n jmp L6\nL1:\n .p2align 3\n je L2\n"
  ^ " .zero 105\n nop\n jb L4\n jmp L2\n jne L1\n je L3\n jmp L6\n .zero 3\n nop\n jmp L7\n jmp L3\nL6:\n"

let reproducers () =
  let x86 src = program_text Machine.X86_64 ("    .intel_syntax noprefix\n    .globl _start\n" ^ src) in
  let fails src = match Twopass.assemble src Machine.Aarch64 with _ -> false | exception Assembler.Asm_error _ -> true in
  let nop11 = "66662e0f1f840000000000" in
  (* jumps across alignments: as long as GNU's, neither more nor fewer (as + ld --no-relax, MD5 of .text) *)
  Digest.to_hex (Digest.string (x86 relax_larger)) = "8c323645e3e043bbc3a1d19c9f61dc50"
  && Digest.to_hex (Digest.string (x86 relax_smaller)) = "c1ead16f943d6e70729d5a2a1111194d"
  (* an AArch64 object whose .text is not whole words: the next one's code still starts on a word *)
  && (let odd = Twopass.assemble "    .text\n    .byte 1\n" Machine.Aarch64 in
      let main = Twopass.assemble "    .globl _start\n_start:\n    mov x0, #7\n    mov x8, #93\n    svc #0\n" Machine.Aarch64 in
      let e = Elfread.parse (Dynamic.link [ odd; main ]) in
      e.Elfread.e_entry mod 4 = 0)
  (* .bss is counted, not allocated *)
  && (Twopass.assemble "    .globl _start\n_start:\n    ret\n    .bss\n    .zero 0x10000000000\n" Machine.X86_64).bss_size = 1 lsl 40
  && hex (x86_text "    add\t rax, 1\n    .byte\t 1\n") = "4883c00101"
  && hex (x86_text "    mov al, 5\n    mov sil, 1\n    mov r9b, 255\n") = "b00540b60141b1ff"
  (* padding: after data, and from 88 bytes on *)
  && hex (x86_text "    push rcx\n    .zero 0\n    .p2align 2\n") = "51906690"
  && hex (x86_text "    push rcx\n    .byte\n    .p2align 2\n") = "510f1f00"
  && hex (x86_text (String.concat "" (List.init 40 (fun _ -> "    nop\n")) ^ "    .p2align 7\n"))
     = String.concat "" (List.init 40 (fun _ -> "90")) ^ "eb56" ^ String.concat "" (List.init 7 (fun _ -> nop11)) ^ "660f1f840000000000"
  && hex (x86_text (String.concat "" (List.init 126 (fun _ -> "    nop\n")) ^ "    .p2align 8\n"))
     = String.concat "" (List.init 126 (fun _ -> "90")) ^ "e97d000000" ^ String.concat "" (List.init 11 (fun _ -> nop11)) ^ "0f1f4000"
  && hex (Bytes.to_string (Twopass.assemble "    ret\n    .byte 1\n    .p2align 4\n" Machine.Aarch64).sections.(Assembler.text))
     = "c0035fd6" ^ "01000000" ^ "1f2003d5" ^ "1f2003d5"
  && hex (Bytes.to_string (Twopass.assemble "    ldrb w0, [x1, x2, lsl #0]\n" Machine.Aarch64).sections.(Assembler.text)) = "20786238"
  (* refused, as by GNU as, rather than turned into another instruction *)
  && List.for_all fails
       [ "mov x0, #0x1ffffffffffffffff"; "mov x0, #0x10000000000000000"; "and x0, x1, #0x10000000000000001";
         "br"; "blr"; "tst x0"; "add x0, x0, :lo12:foo, lsl #12"; "sub x0, x0, :lo12:foo"; "cset x0, al";
         "csetm x0, nv"; "ldur x0, [x1, x2]"; "ldur x0, [x1, #8]!"; "ldur x0, [x1], #8" ]

(* x86-64 lines GNU as 2.42 assembles to these bytes, or refuses (None); the
   same table as GNU_TABLE in Sable/tests/test_asm_targets.py *)
let x86_gnu_table = [
  "inc [rax]", None; "dec [rbx+8]", None; "neg [rax]", None; "not [rax]", None; "mul [rax]", None;
  "div [rax]", None; "idiv [rax]", None; "imul [rax]", None; "mov [rax], 1", None; "add [rbx+8], 5", None;
  "cmp [rax], -1", None; "test [rax], 5", None; "shl [rax], 1", None; "shr [rax], cl", None; "sar [rax], 3", None;
  "movzx eax, [rax]", None; "movzx rax, [rax]", None; "cvtsi2sd xmm0, [rax]", None; "mov [rax], rbx", Some "488918";
  "mov rbx, [rax]", Some "488b18"; "mov [rax], bl", Some "8818"; "mov [rax], ebx", Some "8918";
  "add [rbx], rax", Some "480103"; "cmp [rbx], al", Some "3803"; "test [rax], rax", Some "488500";
  "imul rax, [rbx], 5", Some "486b0305"; "imul rax, [rbx]", Some "480faf03"; "jmp [rax]", Some "ff20";
  "call [rax]", Some "ff10"; "sete [rax]", Some "0f9400"; "movsd xmm0, [rax]", Some "f20f1000";
  "movsd [rax], xmm0", Some "f20f1100"; "xorpd xmm0, [rax]", Some "660f5700";
  "cvttsd2si rax, [rax]", Some "f2480f2c00"; "lea rax, [rax]", Some "488d00"; "inc qword ptr [rax]", Some "48ff00";
  "inc byte ptr [rax]", Some "fe00"; "mov dword ptr [rax], 1", Some "c70001000000"; "shl rax, -1", None;
  "shl rax, -128", None; "shr eax, -1", None; "sar qword ptr [rax], -1", None; "sal rax, -1", None;
  "shl rax, 256", None; "rol rax, -129", None; "ror eax, 256", None; "shl rax, 255", Some "48c1e0ff";
  "shr eax, 64", Some "c1e840"; "sar qword ptr [rax], 3", Some "48c13803"; "rol rax, -1", Some "48c1c0ff";
  "ror eax, -128", Some "c1c880"; "rol qword ptr [rax], 255", Some "48c100ff"; "ret", Some "c3";
  "ret 0", Some "c20000"; "ret 5", Some "c20500"; "ret 65535", Some "c2ffff"; "ret -1", Some "c2ffff";
  "ret -32768", Some "c20080"; "ret 65536", None; "ret -32769", None; "add rax, 0x80000000", None;
  "add rax, -0x80000001", None; "add rax, 0xffffffff80000000", Some "480500000080";
  "add rax, 0xffffffff7fffffff", None; "imul rax, rbx, 0x80000000", None; "test rax, 0x80000000", None;
  "mov qword ptr [rax], 0x80000000", None; "mov qword ptr [rax], -0x80000001", None;
  "add eax, 0xffffffff", Some "83c0ff"; "mov rax, 0x10000000000000000", None; "mov rax, [rbx + 0x80000000]", None;
  "mov rax, [rbx - 0x80000000]", Some "488b8300000080";
]

(* x86-64 lines refused, and a part of the message, as test_x86_errors *)
let x86_errors = [
  "mov rax, [rbx + rsp*2]", "bad memory"; "frob rax", "unknown instruction"; "add rax, ebx", "no form";
  "mov eax, 0x100000000", "immediate 4294967296 out of range for mov"; "lea rax, [rip + 5]", "bad memory";
  "addsd xmm0, rax", "no form"; "mov rax, xmm0", "no form"; "movsd xmm0, byte ptr [rax]", "no form";
  "inc [rax]", "ambiguous operand size for inc: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "dec [rax]", "ambiguous operand size for dec: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "not [rax]", "ambiguous operand size for not: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "neg [rax]", "ambiguous operand size for neg: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "mul [rax]", "ambiguous operand size for mul: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "div [rax]", "ambiguous operand size for div: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "idiv [rax]", "ambiguous operand size for idiv: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "imul [rax]", "ambiguous operand size for imul: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "mov [rax], 1", "ambiguous operand size for mov: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "add [rbx+8], 5", "ambiguous operand size for add: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "mov [rax], 0x80000000", "ambiguous operand size for mov: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "test [rax], 5", "ambiguous operand size for test: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "shl [rax], 1", "ambiguous operand size for shl: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "sar [rax], cl", "ambiguous operand size for sar: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "movzx eax, [rax]", "ambiguous operand size for movzx: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "cvtsi2sd xmm0, [rax]", "ambiguous operand size for cvtsi2sd: give the memory operand a size (byte ptr, dword ptr, qword ptr)";
  "shl rax, -1", "immediate -1 out of range for shl"; "shr eax, -128", "immediate -128 out of range for shr";
  "sar qword ptr [rax], 256", "immediate 256 out of range for sar"; "rol rax, -129", "immediate -129";
  "ret 65536", "immediate 65536 out of range for ret"; "ret -32769", "immediate -32769 out of range for ret";
  "add rax, 0x80000000", "immediate 2147483648 out of range for add";
  "imul rax, rbx, -0x80000001", "immediate -2147483649 out of range for imul";
  "mov qword ptr [rax], 0x80000000", "immediate 2147483648 out of range for mov";
  "mov al, 256", "immediate 256 out of range for mov"; "cmp byte ptr [rax], -129", "immediate -129";
  "mov rax, 0x10000000000000000", "immediate 18446744073709551616 out of range for mov"; "call 5", "no form";
  "push [rax]", "no form";
]

let has_sub s sub =
  let n = String.length sub in
  let rec go i = i + n <= String.length s && (String.sub s i n = sub || go (i + 1)) in
  go 0

(* the table's bytes, or an error where GNU as refuses the line; and the
   errors' messages *)
let x86_as_gnu () =
  let asm l = match x86_text ("    " ^ l ^ "\n") with t -> Ok (hex t) | exception Assembler.Asm_error (_, m) -> Error m in
  List.for_all (fun (l, want) ->
      let r = asm l in
      let ok = match want, r with None, Error _ -> true | Some h, Ok h' -> h = h' | _ -> false in
      if not ok then Printf.printf "x86 table: %s\n" l;
      ok) x86_gnu_table
  && List.for_all (fun (l, msg) ->
      let ok = match asm l with Error m -> has_sub m msg | Ok _ -> false in
      if not ok then Printf.printf "x86 error: %s\n" l;
      ok) x86_errors

(* GNU as says what the table says (each line assembled alone) *)
let x86_table_is_gnus () =
  let dir = temp_dir () in
  List.for_all (fun (l, want) ->
      write_file (Filename.concat dir "a.s") ("    .intel_syntax noprefix\n    " ^ l ^ "\n");
      let run c = Sys.command (c ^ " </dev/null >/dev/null 2>&1") = 0 in
      let q = Filename.quote in
      let o = Filename.concat dir "a.o" and b = Filename.concat dir "a.bin" in
      let ok = match want with
        | None -> not (run (Printf.sprintf "as -o %s %s" (q o) (q (Filename.concat dir "a.s"))))
        | Some h ->
            run (Printf.sprintf "as -o %s %s" (q o) (q (Filename.concat dir "a.s")))
            && run (Printf.sprintf "objcopy -O binary -j .text %s %s" (q o) (q b))
            && hex (read_file b) = h in
      if not ok then Printf.printf "GNU disagrees with the table: %s\n" l;
      ok) x86_gnu_table

let refusals () =
  let x = Twopass.assemble "    .intel_syntax noprefix\n    .globl _start\n_start:\n    ret\n" Machine.X86_64 in
  let a = Twopass.assemble "    .globl _start\n_start:\n    ret\n" Machine.Aarch64 in
  let fails f = match f () with _ -> false | exception Linker.Link_error _ -> true in
  fails (fun () -> Dynamic.link [ x; a ])
  && fails (fun () -> Dynamic.link ~dyn:(Dynamic.executable []) [ x ])

let () =
  let ok = ref true in
  let check name b = if not b then (Printf.printf "FAIL: %s\n" name; ok := false) in
  check "x86-64 jumps relax at -128..127" (relaxation ());
  check "the reproducers of a review behave as GNU as and ld" (reproducers ());
  check "the linker refuses mixed machines and non-RISC-V dynamic linking" (refusals ());
  check "x86-64: GNU's bytes, or an error where GNU as refuses the line" (x86_as_gnu ());
  if have_gnu Machine.X86_64 then check "x86-64: the table is what GNU as says" (x86_table_is_gnus ());
  let tests =
    List.concat_map (fun (t, line, pad) ->
        if have_gnu t then begin
          check (Machine.name t ^ " runtime") (runtime_same t);
          [ random_same t line pad ]
        end else (Printf.printf "GNU binutils for %s not found: skipped\n" (Machine.name t); []))
      [ Machine.X86_64, x86_line, QCheck.Gen.int_range 1 200;
        Machine.Aarch64, a64_line, QCheck.Gen.map (fun v -> 4 * v) (QCheck.Gen.int_range 1 50) ] in
  let r = QCheck_base_runner.run_tests ~verbose:true tests in
  exit (if !ok then r else 1)
