(* Property tests of the assembler and the linkers (QCheck).

   - li_sequence computes its value (a tiny RV64 model runs the words);
   - encode -> decode is the identity on every instruction form;
   - random instruction streams assemble to the same .text as GNU as/ld
     (batched; skipped when the GNU RISC-V binutils are not installed);
   - static linker invariants on random multi-object programs: segment
     alignment, every relocation resolved to its symbol, symbols where their
     contents are;
   - dynamic linker invariants on random libraries and executables: every
     PLT stub and GOT slot has its relocation, the .hash table finds every
     dynamic symbol.

   Running programs across shared libraries under qemu is in test_dynrun.ml. *)

open Sable_asm

let count n = match Sys.getenv_opt "QCHECK_COUNT" with Some c -> int_of_string c | None -> n

(* ------------------------------------------------------------ li_sequence *)

let boundary = [ 0L; 1L; -1L; 2047L; -2048L; 2048L; -2049L; 0x7fffffffL; -0x80000000L; 0x80000000L;
                 Int64.min_int; Int64.max_int; 0x123456789abcdef0L; 0xffffffff80000000L;
                 0x7ffffffffffff800L; 0x7fffffffffffffffL; 0x800L; 0xfffL; 0x1000L ]

let gen_i64 =
  QCheck.Gen.(oneof [
      oneofl boundary;
      map Int64.of_int (int_range (-5000) 5000);
      map (fun x -> Int64.of_int x) (int_range (-(1 lsl 33)) (1 lsl 33));
      ui64;
      map (fun (a, s) -> Int64.shift_left (Int64.of_int a) s) (pair (int_range (-4096) 4096) (int_range 0 62));
    ])

let li_computes =
  QCheck.Test.make ~name:"li_sequence computes its value" ~count:(count 5000)
    (QCheck.make ~print:(Printf.sprintf "0x%Lx") gen_i64)
    (fun v ->
       let rd = 10 in
       let words = Isa.li_sequence rd v in
       List.length words <= 8 && Decode.run_words words rd = v)

let li_assembles =
  QCheck.Test.make ~name:"li in the assembler = li_sequence" ~count:(count 500)
    (QCheck.make ~print:(Printf.sprintf "0x%Lx") gen_i64)
    (fun v ->
       let o = Assembler.assemble (Printf.sprintf "    li a5, %Ld\n    li a5, 0x%Lx\n" v v) in
       let words = Isa.li_sequence 15 v in
       let n = List.length words in
       let b = o.Assembler.sections.(Assembler.text) in
       Bytes.length b = 8 * n
       && List.for_all Fun.id
         (List.concat_map (fun base ->
              List.mapi (fun k w -> Elfbuf.get_u32 b (base + 4 * k) = w) words) [ 0; 4 * n ]))

(* --------------------------------------------------- encode/decode round trip *)

let reg = QCheck.Gen.int_range 0 31
let imm12 = QCheck.Gen.int_range (-2048) 2047
let pick l = QCheck.Gen.oneofl (List.map fst l)
let map4 f a b c d = QCheck.Gen.(map3 (fun x y (z, w) -> f x y z w) a b (pair c d))

let gen_instr : Decode.instr QCheck.Gen.t =
  let open QCheck.Gen in
  let open Decode in
  oneof [
    map4 (fun o a b c -> R (o, a, b, c)) (pick Isa.r_ops) reg reg reg;
    map4 (fun o a b c -> I (o, a, b, c)) (pick Isa.i_ops) reg reg imm12;
    (pick Isa.shifts >>= fun o ->
     let _, _, _, w = List.assoc o Isa.shifts in
     map3 (fun a b c -> Shift (o, a, b, c)) reg reg (int_range 0 ((1 lsl w) - 1)));
    map4 (fun o a b c -> Load (o, a, b, c)) (pick Isa.loads) reg reg imm12;
    map4 (fun o a b c -> Store (o, a, b, c)) (pick Isa.stores) reg reg imm12;
    map4 (fun o a b c -> Branch (o, a, b, 2 * c)) (pick Isa.branches) reg reg (int_range (-2048) 2047);
    map2 (fun a b -> Lui (a, b)) reg (int_range 0 0xFFFFF);
    map2 (fun a b -> Auipc (a, b)) reg (int_range 0 0xFFFFF);
    map2 (fun a b -> Jal (a, 2 * b)) reg (int_range (-(1 lsl 19)) ((1 lsl 19) - 1));
    map3 (fun a b c -> Jalr (a, b, c)) reg reg imm12;
    return Ecall; return Ebreak;
  ]

let roundtrip =
  QCheck.Test.make ~name:"decode (encode i) = i" ~count:(count 20000)
    (QCheck.make ~print:Decode.to_string gen_instr)
    (fun i -> Decode.decode (Decode.encode i) = Some i)

(* the assembler's text form of an instruction gives the same word *)
let text_form =
  QCheck.Test.make ~name:"assemble (to_string i) = encode i" ~count:(count 3000)
    (QCheck.make ~print:Decode.to_string gen_instr)
    (fun i ->
       match i with
       | Decode.Branch _ | Decode.Jal _ -> QCheck.assume_fail ()      (* those take labels *)
       | _ ->
           let o = Assembler.assemble ("    " ^ Decode.to_string i ^ "\n") in
           Elfbuf.get_u32 o.Assembler.sections.(Assembler.text) 0 = Decode.encode i)

(* ------------------------------------------------------- the same as GNU as *)

let gnu_prefix = Option.value (Sys.getenv_opt "SABLE_CROSS") ~default:"riscv64-linux-gnu-"

let have_gnu () = Sys.command (Printf.sprintf "command -v %sas >/dev/null 2>&1" gnu_prefix) = 0

let temp_dir () =
  let f = Filename.temp_file "sable_asm" "" in
  Sys.remove f; Sys.mkdir f 0o755; f

let read_file f = In_channel.with_open_bin f In_channel.input_all
let write_file f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let rn = Isa.regs

(* A random program: blocks of instructions with their own labels (so that
   branches stay within ±4 KiB), jumps and calls to any block. *)
let gen_program : string QCheck.Gen.t =
  let open QCheck.Gen in
  int_range 1 12 >>= fun nblocks ->
  let block b =
    int_range 1 30 >>= fun n ->
    let lab k = Printf.sprintf "B%d_%d" b k in
    let any_lab = map2 (fun b' k -> Printf.sprintf "B%d_%d" b' k) (int_range 0 (nblocks - 1)) (int_range 0 2) in
    let r = map (fun i -> rn.(i)) reg in
    let line =
      frequency [
        6, map (fun i -> Decode.to_string i) (gen_instr >>= fun i ->
            match i with Decode.Branch _ | Decode.Jal _ -> return (Decode.I ("addi", 1, 2, 3)) | _ -> return i);
        (* li to zero: GNU as adds a sext.w after lui zero, 0x80000 for -2^31 *)
        2, map2 (fun d v -> Printf.sprintf "li %s, %Ld" rn.(d) v)
          (int_range 1 31) gen_i64;
        2, map4 (fun o a c k -> Printf.sprintf "%s %s, %s, %s" o a c (lab k))
          (oneofl [ "beq"; "bne"; "blt"; "bge"; "bltu"; "bgeu"; "bgt"; "ble"; "bgtu"; "bleu" ]) r r (int_range 0 2);
        1, map3 (fun o a k -> Printf.sprintf "%s %s, %s" o a (lab k))
          (oneofl [ "beqz"; "bnez"; "bltz"; "bgez"; "blez"; "bgtz" ]) r (int_range 0 2);
        1, map (fun l -> "j " ^ l) any_lab;
        1, map2 (fun d l -> Printf.sprintf "jal %s, %s" d l) r any_lab;
        1, map (fun l -> "call " ^ l) any_lab;
        1, map (fun l -> "tail " ^ l) any_lab;
        1, map2 (fun d l -> Printf.sprintf "lla %s, %s" d l) r any_lab;
        1, map2 (fun o (a, c) -> Printf.sprintf "%s %s, %s" o a c)
          (oneofl [ "mv"; "not"; "neg"; "seqz"; "snez"; "sltz"; "sgtz" ]) (pair r r);
        1, oneofl [ "nop"; "ret"; "ecall"; "ebreak" ];
      ] in
    list_repeat n line >>= fun lines ->
    (* three labels per block, at random lines *)
    list_repeat 3 (int_range 0 n) >|= fun at ->
    let buf = Buffer.create 256 in
    List.iteri (fun i l ->
        List.iteri (fun k a -> if a = i then Buffer.add_string buf (lab k ^ ":\n")) at;
        Buffer.add_string buf ("    " ^ l ^ "\n")) lines;
    List.iteri (fun k a -> if a = n then Buffer.add_string buf (lab k ^ ":\n")) at;
    Buffer.contents buf
  in
  let rec blocks b = if b = nblocks then return [] else map2 List.cons (block b) (blocks (b + 1)) in
  blocks 0 >|= fun bs -> "    .text\n    .globl _start\n_start:\n" ^ String.concat "" bs

let text_of_elf file =
  let e = Elfread.parse file in
  match Elfread.section e ".text" with Some sh -> Elfread.section_data e sh | None -> ""

let same_as_gnu =
  QCheck.Test.make ~name:"random programs: .text identical to GNU as/ld" ~count:(count 100)
    (QCheck.make ~print:Fun.id gen_program)
    (fun src ->
       if not (have_gnu ()) then QCheck.assume_fail ()
       else begin
         let d = temp_dir () in
         let s = Filename.concat d "p.s" and o = Filename.concat d "p.o" and x = Filename.concat d "p" in
         write_file s src;
         let ok = Sys.command (Printf.sprintf "%sas -march=rv64im -mabi=lp64 -mno-relax -o %s %s && %sld --no-relax -o %s %s"
                                 gnu_prefix o s gnu_prefix x o) = 0 in
         let gnu = if ok then text_of_elf (read_file x) else "<GNU failed>" in
         let ours = text_of_elf (Dynamic.link [ Assembler.assemble src ]) in
         ignore (Sys.command ("rm -rf " ^ Filename.quote d));
         if ours <> gnu then begin
           let n = min (String.length ours) (String.length gnu) in
           let i = ref 0 in
           while !i < n && ours.[!i] = gnu.[!i] do incr i done;
           let i = !i land (lnot 3) in
           let word s = if i + 4 <= String.length s then Elfread.u32 s i else 0 in
           let show w = match Decode.decode w with Some d -> Decode.to_string d | None -> "?" in
           QCheck.Test.fail_reportf "differ at .text+0x%x (sizes %d, %d): ours %08x %s, GNU %08x %s" i
             (String.length ours) (String.length gnu) (word ours) (show (word ours)) (word gnu) (show (word gnu))
         end else true
       end)

(* -------------------------------------------------- static linker invariants *)

type ref_kind = Br | Jl | Cl | Pc

(* A random multi-object program, with what every reference must reach.
   Every referring instruction has a label x<i>_<n> of its own, so its
   address is in the symbol table. *)
type prog = {
  srcs : string list;
  refs : (string * ref_kind * string) list;     (* label of the instruction, kind, target *)
  abs : (string * string) list;                 (* label of a .dword, target *)
  ro : (string * string) list;                  (* .rodata label, its bytes *)
}

let gen_objects : prog QCheck.Gen.t =
  let open QCheck.Gen in
  int_range 1 5 >>= fun nobj ->
  let gen_obj i =
    let refs = ref [] and abs = ref [] and ro = ref [] and nx = ref 0 in
    let fresh () = incr nx; Printf.sprintf "x%d_%d" i !nx in
    int_range 0 40 >>= fun n ->
    list_repeat n (int_range 0 9) >>= fun choices ->
    list_repeat n (int_range 0 (nobj - 1)) >>= fun others ->
    list_repeat n (int_range 0 7) >>= fun locs ->
    int_range 0 4 >>= fun ro_align ->
    string_size ~gen:(map Char.chr (int_range 0 255)) (int_range 0 40) >>= fun ro_bytes ->
    int_range 0 4 >>= fun data_align ->
    int_range 0 3 >>= fun ndw ->
    int_range 0 200 >>= fun bss_n ->
    int_range 0 4 >>= fun bss_align ->
    let b = Buffer.create 1024 in
    let p fmt = Printf.bprintf b fmt in
    p "    .text\n";
    if i = 0 then p "    .globl _start\n_start:\n";
    p "    .globl f%d\nf%d:\n" i i;
    List.iteri (fun k c ->
        let j = List.nth others k and l = List.nth locs k in
        if k mod 5 = 0 then p "a%d_%d:\n" i (k / 5);
        let local_target () = Printf.sprintf "a%d_%d" i (min l ((n - 1) / 5)) in
        match c with
        | 0 | 1 -> p "    addi a0, a0, %d\n" k
        | 2 -> let x = fresh () in p "%s:\n    bnez a0, %s\n" x (local_target ()); refs := (x, Br, local_target ()) :: !refs
        | 3 -> let x = fresh () in p "%s:\n    j %s\n" x (local_target ()); refs := (x, Jl, local_target ()) :: !refs
        | 4 | 5 -> let x = fresh () in p "%s:\n    call f%d\n" x j; refs := (x, Cl, Printf.sprintf "f%d" j) :: !refs
        | 6 -> let x = fresh () in p "%s:\n    la t0, d%d\n" x j; refs := (x, Pc, Printf.sprintf "d%d" j) :: !refs
        | 7 -> let x = fresh () in p "%s:\n    la t1, r%d\n" x i; refs := (x, Pc, Printf.sprintf "r%d" i) :: !refs
        | 8 -> let x = fresh () in p "%s:\n    la t1, b%d\n" x i; refs := (x, Pc, Printf.sprintf "b%d" i) :: !refs
        | _ -> p "    li a1, %d\n" (k * 99991)) choices;
    p "    ret\n";
    p "    .section .rodata\n    .p2align %d\nr%d:\n" ro_align i;
    if ro_bytes <> "" then
      p "    .byte %s\n" (String.concat ", " (List.map (fun c -> string_of_int (Char.code c)) (List.of_seq (String.to_seq ro_bytes))));
    ro := (Printf.sprintf "r%d" i, ro_bytes) :: !ro;
    p "    .data\n    .p2align %d\n    .globl d%d\nd%d:\n    .byte 7\n    .p2align 3\n" data_align i i;
    for k = 1 to ndw do
      let y = Printf.sprintf "y%d_%d" i k in
      let t = if k mod 2 = 0 then Printf.sprintf "f%d" ((i + k) mod nobj) else Printf.sprintf "r%d" i in
      p "%s:\n    .dword %s\n" y t;
      abs := (y, t) :: !abs
    done;
    p "    .bss\n    .p2align %d\nb%d:\n    .zero %d\n" bss_align i bss_n;
    return (Buffer.contents b, !refs, !abs, !ro)
  in
  let rec objs i = if i = nobj then return [] else map2 List.cons (gen_obj i) (objs (i + 1)) in
  objs 0 >|= fun os ->
  { srcs = List.map (fun (s, _, _, _) -> s) os;
    refs = List.concat_map (fun (_, r, _, _) -> r) os;
    abs = List.concat_map (fun (_, _, a, _) -> a) os;
    ro = List.concat_map (fun (_, _, _, r) -> r) os }

let symaddr e =
  let h = Hashtbl.create 64 in
  List.iter (fun s -> if s.Elfread.st_name <> "" then Hashtbl.replace h s.Elfread.st_name s.Elfread.st_value)
    (Elfread.symtab e @ Elfread.dynsym e);
  fun n -> match Hashtbl.find_opt h n with Some a -> a | None -> failwith ("no symbol " ^ n)

(* what an instruction (pair) at [a] refers to *)
let target_of e a kind =
  let w = Elfread.read_word e a in
  match kind, Decode.decode w with
  | Br, Some (Decode.Branch (_, _, _, off)) -> a + off
  | Jl, Some (Decode.Jal (_, off)) -> a + off
  | (Cl | Pc), Some (Decode.Auipc (_, hi)) ->
      let lo = match Decode.decode (Elfread.read_word e (a + 4)) with
        | Some (Decode.Jalr (_, _, lo)) | Some (Decode.I ("addi", _, _, lo))
        | Some (Decode.Load ("ld", _, _, lo)) -> lo
        | _ -> failwith "second word" in
      a + Isa.sext (hi lsl 12) 32 + lo
  | _ -> failwith (Printf.sprintf "unexpected word %08x at 0x%x" w a)

let segments_ok e =
  let loads = List.filter (fun p -> p.Elfread.p_type = 1) e.Elfread.phdrs in
  let page = 0x1000 in
  List.for_all (fun p -> p.Elfread.p_offset mod page = p.Elfread.p_vaddr mod page && p.p_filesz <= p.p_memsz) loads
  && (match loads with
      | [ rx; rw ] ->
          rx.p_flags = 5 && rw.p_flags = 6
          && (rx.p_vaddr + rx.p_memsz - 1) / page < rw.p_vaddr / page
          (* every allocated section is inside the segment of its permissions *)
          && List.for_all (fun sh ->
              let open Elfread in
              sh.sh_flags land 2 = 0 || sh.sh_size = 0
              || (let seg = if sh.sh_flags land 1 <> 0 then rw else rx in
                  sh.sh_addr >= seg.p_vaddr && sh.sh_addr + sh.sh_size <= seg.p_vaddr + seg.p_memsz
                  && (sh.sh_type = 8 || sh.sh_offset - seg.p_offset = sh.sh_addr - seg.p_vaddr))) e.shdrs
      | _ -> false)

let static_invariants =
  QCheck.Test.make ~name:"static link: segments, relocations, symbols" ~count:(count 300)
    (QCheck.make ~print:(fun p -> String.concat "\n#----\n" p.srcs) gen_objects)
    (fun p ->
       let file = Dynamic.link (List.map Assembler.assemble p.srcs) in
       let e = Elfread.parse file in
       let sa = symaddr e in
       segments_ok e
       && e.e_entry = sa "_start"
       && List.for_all (fun (x, k, t) -> target_of e (sa x) k = sa t) p.refs
       && List.for_all (fun (y, t) ->
           match Elfread.offset_of_addr e (sa y) with
           | Some o -> Elfread.u64 file o = sa t
           | None -> false) p.abs
       && List.for_all (fun (r, bytes) ->
           bytes = "" || (match Elfread.offset_of_addr e (sa r) with
               | Some o -> String.sub file o (String.length bytes) = bytes
               | None -> false)) p.ro)

let contains s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  go 0

let out_of_reach () =
  let far = "    .globl _start\n_start:\n    beqz a0, far\n" ^ String.concat "" (List.init 1100 (fun _ -> "    nop\n"))
            ^ "far:\n    ret\n" in
  match Dynamic.link [ Assembler.assemble far ] with
  | _ -> false
  | exception Linker.Link_error m -> String.length m > 0 && contains m "out of reach"

(** The D extension as GNU as has it: a rounding mode written after fadd.d and
    the like goes in funct3; one operand too many is an error (Python's
    tests/test_asm.py has the same lines). *)
let fp_rounding () =
  let word line = Elfbuf.get_u32 (Assembler.assemble ("    " ^ line ^ "\n")).Assembler.sections.(Assembler.text) 0 in
  let rejected line = match Assembler.assemble ("    " ^ line ^ "\n") with
    | _ -> false
    | exception Assembler.Asm_error (_, m) -> contains m "too many operands" in
  List.for_all (fun (line, w) -> word line = w)
    [ "fadd.d fa0, fa1, fa2, rtz", 0x02C59553; "fsub.d ft0, ft1, ft2, rne", 0x0A208053;
      "fmul.d fa0, fa1, fa2, rmm", 0x12C5C553; "fdiv.d fa0, fa1, fa2, dyn", 0x1AC5F553;
      "fadd.d fa0, fa1, fa2", 0x02C5F553; "fsqrt.d fa0, fa1, rup", 0x5A05B553; "fcvt.l.d a0, fa0, rtz", 0xC2251553 ]
  && List.for_all rejected
    [ "fmv.d fa0, fa1, fa2"; "fsgnj.d fa0, fa1, fa2, rtz"; "feq.d a0, fa1, fa2, rtz"; "fmv.x.d a0, fa0, rtz";
      "fld fa0, 0(sp), 5"; "fadd.d fa0, fa1, fa2, rtz, rne"; "fsqrt.d fa0, fa1, rup, rtz" ]

(* ------------------------------------------------- dynamic linker invariants *)

(* Random libraries: lib k defines g<k>_<n> and calls / takes the address of
   functions and variables of the libraries before it. *)
let gen_dyn : (int * int list * (int * int * int) list) QCheck.Gen.t =
  let open QCheck.Gen in
  int_range 1 5 >>= fun nlib ->
  list_repeat nlib (int_range 1 4) >>= fun nfun ->
  list_repeat 30 (triple (int_range 0 (nlib - 1)) (int_range 0 (nlib - 1)) (int_range 0 2)) >|= fun calls ->
  (nlib, nfun, calls)

let dyn_sources (nlib, nfun, calls) =
  List.init nlib (fun k ->
      let b = Buffer.create 512 in
      let p fmt = Printf.bprintf b fmt in
      p "    .text\n";
      for n = 0 to List.nth nfun k - 1 do
        p "    .globl g%d_%d\ng%d_%d:\n" k n k n;
        List.iter (fun (a, t, how) ->
            if a = k && t < k then
              match how with
              | 0 -> p "    call g%d_0\n" t
              | 1 -> p "    la a0, v%d\n" t
              | _ -> p "    tail g%d_0\n" t) calls;
        p "    ret\n"
      done;
      p "    .data\n    .globl v%d\nv%d:\n    .dword g%d_0\n" k k k;
      if k > 0 then p "    .dword v%d\n" (k - 1);
      Buffer.contents b)

let dynamic_invariants =
  QCheck.Test.make ~name:"dynamic link: PLT/GOT/hash consistent" ~count:(count 100)
    (QCheck.make gen_dyn)
    (fun ((nlib, _, _) as g) ->
       let srcs = dyn_sources g in
       let libs = ref [] in
       let ok = ref true in
       List.iteri (fun k src ->
           let so = Dynamic.link ~dyn:(Dynamic.shared_library ~needed:!libs (Printf.sprintf "lib%d.so" k))
               [ Assembler.assemble src ] in
           let e = Elfread.parse so in
           let dsyms = Array.of_list (Elfread.dynsym e) in
           let jmp = Elfread.relas e ".rela.plt" and dynr = Elfread.relas e ".rela.dyn" in
           let got = Option.get (Elfread.section e ".got") in
           let in_got a = a >= got.sh_addr && a < got.sh_addr + got.sh_size in
           (* every jump slot and GOT relocation is in .got and names an undefined symbol *)
           ok := !ok && List.for_all (fun r -> r.Elfread.r_type = 5 && in_got r.r_offset
                                               && dsyms.(r.r_sym).st_shndx = 0) jmp;
           ok := !ok && List.for_all (fun r ->
               (r.Elfread.r_type = 3 && r.r_sym = 0) || (r.r_type = 2 && r.r_sym > 0)) dynr;
           (* the hash table finds every symbol *)
           let hash = Option.get (Elfread.section e ".hash") in
           let w k = Elfread.u32 so (hash.sh_offset + 4 * k) in
           let nb = w 0 and nc = w 1 in
           ok := !ok && nc = Array.length dsyms;
           Array.iteri (fun idx s ->
               if idx > 0 then begin
                 let rec find i = i <> 0 && (dsyms.(i).Elfread.st_name = s.Elfread.st_name || find (w (2 + nb + i))) in
                 ok := !ok && find (w (2 + Dynamic.elf_hash s.st_name mod nb))
               end) dsyms;
           (* every defined global is in .dynsym *)
           ok := !ok && List.for_all (fun n -> Array.exists (fun s -> s.Elfread.st_name = n && s.st_shndx <> 0) dsyms)
               [ Printf.sprintf "g%d_0" k; Printf.sprintf "v%d" k ];
           libs := !libs @ [ Dynamic.read_shared so (Printf.sprintf "lib%d.so" k) ]) srcs;
       ignore nlib;
       !ok)

let () =
  let unit_ok = out_of_reach () in
  if not unit_ok then (prerr_endline "FAIL: a far branch is not reported out of reach"; exit 1);
  if not (fp_rounding ()) then (prerr_endline "FAIL: a rounding mode or an extra operand of the D extension"; exit 1);
  exit (QCheck_base_runner.run_tests ~verbose:true
          ([ li_computes; li_assembles; roundtrip; text_form ]
           @ (if have_gnu () then [ same_as_gnu ] else (print_endline "GNU binutils not found: skipped"; []))
           @ [ static_invariants; dynamic_invariants ]))
