(* Dynamic linking: executables that ld-sable.so loads, and the shared
   libraries they need (Sable doc/B-units-dynlink.md §2).

   The objects are the same as for a static link; what changes is what
   happens to a reference whose symbol is in another file:

     CALL, JAL      to this file's .plt stub, which jumps through a GOT slot
     PCREL (la)     auipc rd + addi rd, rd, lo becomes auipc rd + ld rd, lo(rd):
                    it reads the address from a GOT slot
     ABS64          an R_RISCV_64 dynamic relocation at the place
     BRANCH         an error

   In a shared library an ABS64 to its own symbol becomes R_RISCV_RELATIVE.
   References inside a file are resolved here, as in a static link (a shared
   library's references to its own exports too: -Bsymbolic).

     PT_LOAD R X   ELF header, program headers, .interp (executable only),
                   .dynsym .dynstr .hash .rela.dyn .rela.plt .plt .text .rodata
     PT_LOAD RW    (next page) .dynamic .got .data .bss

   The layout follows the Python linker (Sable/sable/asm/dynamic.py) choice
   for choice, so that the two write the same bytes. *)

open Assembler
open Linker

let default_interp = "/usr/lib/sable/ld-sable.so"

let et_exec = 2 and et_dyn = 3
let pt_load = 1 and pt_dynamic = 2 and pt_interp = 3 and pt_phdr = 6
let pf_x = 1 and pf_w = 2 and pf_r = 4
let sht_progbits = 1 and sht_symtab = 2 and sht_strtab = 3 and sht_rela = 4 and sht_hash = 5
let sht_dynamic = 6 and sht_nobits = 8 and sht_dynsym = 11
let shf_write = 1 and shf_alloc = 2 and shf_execinstr = 4 and shf_info_link = 0x40
let stb_global = 1
let stt_notype = 0 and stt_object = 1 and stt_func = 2
let r_riscv_64 = 2 and r_riscv_relative = 3 and r_riscv_jump_slot = 5
let dt_null = 0 and dt_needed = 1 and dt_pltrelsz = 2 and dt_hash = 4 and dt_strtab = 5
let dt_symtab = 6 and dt_rela = 7 and dt_relasz = 8 and dt_relaent = 9 and dt_strsz = 10
let dt_syment = 11 and dt_soname = 14 and dt_pltrel = 20 and dt_jmprel = 23 and dt_runpath = 29
let dt_flags = 30 and dt_flags_1 = 0x6FFFFFFB
let df_bind_now = 8 and df_1_now = 1

let plt_stub = 16                 (* bytes per PLT stub *)
(* GNU's lazy-binding PLT0: unused here (ebreaks), but objdump counts the stubs from after it *)
let plt_header = 32
let stt_section = 3
let t1 = 6 and t3 = 28            (* the stub's registers; t2 is the static link *)

(* What linking against a shared library needs from it: its name and what it defines. *)
type shared_lib = { soname : string; defines : (string, unit) Hashtbl.t }

type dynamic = {
  shared : bool;                  (* a shared library (ET_DYN), else an executable *)
  needed : shared_lib list;       (* DT_NEEDED, in this order *)
  interp : string;                (* PT_INTERP (executables) *)
  runpath : string list;          (* DT_RUNPATH, joined with ':' *)
  dsoname : string option;        (* DT_SONAME (shared libraries) *)
}

let executable ?(interp = default_interp) ?(runpath = [ "$ORIGIN" ]) needed =
  { shared = false; needed; interp; runpath; dsoname = None }

let shared_library ?(runpath = [ "$ORIGIN" ]) ?(needed = []) soname =
  { shared = true; needed; interp = default_interp; runpath; dsoname = Some soname }

(* The SysV ELF hash (the same function is in ldsable.s), in 32-bit arithmetic. *)
let elf_hash (name : string) =
  let h = ref 0 in
  String.iter (fun c ->
      h := ((!h lsl 4) + Char.code c) land 0xFFFF_FFFF;
      let g = !h land 0xF000_0000 in
      if g <> 0 then h := !h lxor (g lsr 24);
      h := !h land (lnot g) land 0xFFFF_FFFF) name;
  !h

(* The smallest prime that is at least n. *)
let nbucket_for n =
  let is_prime k =
    let rec go d = d * d > k || (k mod d <> 0 && go (d + 1)) in
    go 2 in
  let k = ref (max n 2) in
  while not (is_prime !k) do incr k done;
  !k

(* ------------------------------------------------------------ reading a .so *)

let basename f = match String.rindex_opt f '/' with Some i -> String.sub f (i + 1) (String.length f - i - 1) | None -> f

(* The SONAME (or else the file's name) and the defined dynamic symbols of a shared library. *)
let read_shared (data : string) (filename : string) : shared_lib =
  let bad () = fail "%s: not a RISC-V shared object" filename in
  if String.length data < 64 || String.sub data 0 4 <> "\x7fELF" || data.[4] <> '\002' then bad ();
  if String.get_uint16_le data 16 <> et_dyn || String.get_uint16_le data 18 <> 243 then bad ();
  let e = try Elfread.parse data with _ -> bad () in
  let defines = Hashtbl.create 64 in
  let soname = ref (basename filename) in
  let shdrs = Array.of_list e.Elfread.shdrs in
  let cstr sec off = Elfread.cstring data (shdrs.(sec).Elfread.sh_offset + off) in
  Array.iter (fun (sh : Elfread.shdr) ->
      if sh.sh_type = sht_dynsym then
        for k = 1 to sh.sh_size / 24 - 1 do
          let o = sh.sh_offset + 24 * k in
          if String.get_uint16_le data (o + 6) <> 0 then
            Hashtbl.replace defines (cstr sh.sh_link (Elfread.u32 data o)) ()
        done
      else if sh.sh_type = sht_dynamic then
        for k = 0 to sh.sh_size / 16 - 1 do
          let o = sh.sh_offset + 16 * k in
          if Elfread.u64 data o = dt_soname then soname := cstr sh.sh_link (Elfread.u64 data (o + 8))
        done) shdrs;
  { soname = !soname; defines }

(* ------------------------------------------------------------------ linking *)

type dyn_reloc = { dplace : int; dkind : int; dsym : string; daddend : int }

let writable r place =
  if r.rsec <> data then
    fail "%s: a dynamic relocation at 0x%x would be in %s, which is not writable (put the .dword in .data)"
      r.sym place section_names.(r.rsec)

let section_indices shared =
  let names = (if shared then [] else [ ".interp" ])
              @ [ ".dynsym"; ".dynstr"; ".hash"; ".rela.dyn"; ".rela.plt"; ".plt"; ".text"; ".rodata";
                  ".dynamic"; ".got"; ".data"; ".bss"; ".symtab"; ".strtab"; ".shstrtab" ] in
  List.mapi (fun k n -> (n, k + 1)) names

(* The section a label at address a is in (for .symtab), as the static linker finds it. *)
let section_at lay a =
  if a >= addr_of lay ".bss" then ".bss" else if a >= addr_of lay ".data" then ".data"
  else if a >= addr_of lay ".rodata" then ".rodata" else ".text"

(* An ordered list without duplicates. *)
module Olist = struct
  type t = { h : (string, int) Hashtbl.t; mutable l : string list; mutable n : int }
  let create () = { h = Hashtbl.create 16; l = []; n = 0 }
  let add t s = if not (Hashtbl.mem t.h s) then (Hashtbl.replace t.h s t.n; t.n <- t.n + 1; t.l <- s :: t.l)
  let mem t s = Hashtbl.mem t.h s
  let index t s = Hashtbl.find t.h s
  let to_list t = List.rev t.l
end

let write_dynamic_elf ~shared ~base ~lay ~(content : (string * string) list) ~table ~entry ~phnum =
  let ad = addr_of lay and sz = size_of lay in
  let off s = ad s - base in
  let end_data = off ".data" + sz ".data" in
  let blob = Bytes.make end_data '\000' in
  List.iter (fun (s, b) -> Elfbuf.blit_string blob (off s) b) content;
  let idx = section_indices shared in
  let ix n = List.assoc n idx in
  let strtab = Elfbuf.strtab () and symtab = Elfbuf.create () in
  Elfbuf.zeros symtab 24;
  (* first, a section symbol for .plt (STB_LOCAL, STT_SECTION), so that objdump
     calls the unused header <.plt> *)
  if sz ".plt" > 0 then
    Elfbuf.sym symtab ~name:0 ~info:stt_section ~other:0 ~shndx:(ix ".plt") ~value:(ad ".plt") ~size:0;
  let nlocal = Elfbuf.length symtab / 24 in
  List.iter (fun (name, a) ->
      let n = Elfbuf.add_str strtab name in
      Elfbuf.sym symtab ~name:n ~info:(stb_global lsl 4) ~other:0 ~shndx:(ix (section_at lay a)) ~value:a ~size:0)
    (List.stable_sort (fun (_, a) (_, b) -> compare a b) table);
  let b = Elfbuf.create () in
  Buffer.add_bytes b blob;
  Elfbuf.align b 8;
  let symtab_off = Elfbuf.length b in
  Buffer.add_buffer b symtab;
  let strtab_off = Elfbuf.length b in
  let strtab_s = Elfbuf.contents strtab in
  Elfbuf.bytes b strtab_s;
  let shstr = Elfbuf.strtab () in
  let sname = List.map (fun (n, _) -> (n, Elfbuf.add_str shstr n)) idx in
  let shstr_s = Elfbuf.contents shstr in
  let shstr_off = Elfbuf.length b in
  Elfbuf.bytes b shstr_s;
  Elfbuf.align b 8;
  let shoff = Elfbuf.length b in
  let a_ = shf_alloc and w_ = shf_write and x_ = shf_execinstr in
  (* name -> type, flags, link, info, align, entsize *)
  let kinds = [
    ".interp", (sht_progbits, a_, "", 0, 1, 0);
    ".dynsym", (sht_dynsym, a_, ".dynstr", 1, 8, 24);
    ".dynstr", (sht_strtab, a_, "", 0, 1, 0);
    ".hash", (sht_hash, a_, ".dynsym", 0, 8, 4);
    ".rela.dyn", (sht_rela, a_, ".dynsym", 0, 8, 24);
    ".rela.plt", (sht_rela, a_ lor shf_info_link, ".dynsym", ix ".got", 8, 24);
    ".plt", (sht_progbits, a_ lor x_, "", 0, 16, 16);
    ".text", (sht_progbits, a_ lor x_, "", 0, 4, 0);
    ".rodata", (sht_progbits, a_, "", 0, 8, 0);
    ".dynamic", (sht_dynamic, a_ lor w_, ".dynstr", 0, 8, 16);
    ".got", (sht_progbits, a_ lor w_, "", 0, 8, 8);
    ".data", (sht_progbits, a_ lor w_, "", 0, 8, 0);
    ".bss", (sht_nobits, a_ lor w_, "", 0, 8, 0);
  ] in
  Elfbuf.zeros b 64;
  let nsh = ref 1 in
  List.iter (fun (n, _) ->
      match List.assoc_opt n kinds with
      | None -> ()
      | Some (typ, flags, link, info, align, entsize) ->
          let o = if n <> ".bss" then off n else end_data in
          Elfbuf.shdr b ~name:(List.assoc n sname) ~typ ~flags ~addr:(ad n) ~offset:o ~size:(sz n)
            ~link:(if link = "" then 0 else ix link) ~info ~align ~entsize ();
          incr nsh) idx;
  Elfbuf.shdr b ~name:(List.assoc ".symtab" sname) ~typ:sht_symtab ~flags:0 ~addr:0 ~offset:symtab_off
    ~size:(Elfbuf.length symtab) ~link:(ix ".strtab") ~info:nlocal ~align:8 ~entsize:24 ();
  Elfbuf.shdr b ~name:(List.assoc ".strtab" sname) ~typ:sht_strtab ~flags:0 ~addr:0 ~offset:strtab_off
    ~size:(String.length strtab_s) ~align:1 ();
  Elfbuf.shdr b ~name:(List.assoc ".shstrtab" sname) ~typ:sht_strtab ~flags:0 ~addr:0 ~offset:shstr_off
    ~size:(String.length shstr_s) ~align:1 ();
  let nsh = !nsh + 3 in
  let h = Elfbuf.create () in
  Elfbuf.ehdr h ~typ:(if shared then et_dyn else et_exec) ~entry ~phoff:64 ~shoff ~phnum ~shnum:nsh
    ~shstrndx:(ix ".shstrtab");
  let rx_end = off ".rodata" + sz ".rodata" in
  let rw_file = end_data - off ".dynamic" in
  let rw_mem = ad ".bss" + sz ".bss" - ad ".dynamic" in
  if not shared then begin
    Elfbuf.phdr h ~typ:pt_phdr ~flags:pf_r ~offset:64 ~vaddr:(base + 64) ~filesz:(56 * phnum)
      ~memsz:(56 * phnum) ~align:8;
    Elfbuf.phdr h ~typ:pt_interp ~flags:pf_r ~offset:(off ".interp") ~vaddr:(ad ".interp")
      ~filesz:(sz ".interp") ~memsz:(sz ".interp") ~align:1
  end;
  Elfbuf.phdr h ~typ:pt_load ~flags:(pf_r lor pf_x) ~offset:0 ~vaddr:base ~filesz:rx_end ~memsz:rx_end ~align:page;
  Elfbuf.phdr h ~typ:pt_load ~flags:(pf_r lor pf_w) ~offset:(off ".dynamic") ~vaddr:(ad ".dynamic")
    ~filesz:rw_file ~memsz:rw_mem ~align:page;
  Elfbuf.phdr h ~typ:pt_dynamic ~flags:(pf_r lor pf_w) ~offset:(off ".dynamic") ~vaddr:(ad ".dynamic")
    ~filesz:(sz ".dynamic") ~memsz:(sz ".dynamic") ~align:8;
  let res = Buffer.to_bytes b in
  Elfbuf.blit_string res 0 (Buffer.contents h);
  Bytes.to_string res

let link_dynamic ?(entry = "_start") (objs : obj list) (dyn : dynamic) : string =
  let objs = Array.of_list objs in
  let base = if dyn.shared then 0 else Linker.base in
  (* 1. which references go to another file, and what each needs *)
  let probe = place objs 0 [ ".text"; ".rodata"; ".data"; ".bss" ] [] in
  let exported, _ = symbols objs probe.part in
  let provided s = List.exists (fun l -> Hashtbl.mem l.defines s) dyn.needed in
  let plt = Olist.create () and got = Olist.create () and undefined = Olist.create () in
  Array.iteri (fun i o ->
      Array.iter (fun r ->
          if lookup objs probe.part exported i r.sym = None then begin
            if (not dyn.shared) && not (provided r.sym) then fail "undefined symbol %s" r.sym;
            if r.kind = BRANCH then fail "branch to symbol in another object: %s" r.sym;
            if r.kind = PCREL then begin
              let w2 = Elfbuf.get_u32 o.sections.(r.rsec) (r.roff + 4) in
              if w2 land 0x707F <> 0x0013 then
                fail "%s is in another object: only la (auipc+addi) can refer to it" r.sym
            end;
            (match r.kind with
             | CALL | JAL -> Olist.add plt r.sym
             | PCREL -> Olist.add got r.sym
             | _ -> ());
            Olist.add undefined r.sym
          end) o.relocs) objs;
  let plt_l = Olist.to_list plt and got_l = Olist.to_list got in
  let nplt = List.length plt_l and ngot = List.length got_l in
  let defined =
    if dyn.shared then
      List.map fst (List.sort (fun (n1, a1) (n2, a2) -> compare (a1, n1) (a2, n2))
                      (Hashtbl.fold (fun n a acc -> (n, a) :: acc) exported []))
    else [] in
  (* 2. the dynamic symbol table, its strings, the hash table *)
  let dynsyms = Olist.to_list undefined @ defined in
  let dynstr = Elfbuf.strtab () in
  List.iter (fun s -> ignore (Elfbuf.intern dynstr s)) dynsyms;
  let tags = ref (List.map (fun l -> (dt_needed, Elfbuf.intern dynstr l.soname)) dyn.needed) in
  if dyn.runpath <> [] then tags := !tags @ [ (dt_runpath, Elfbuf.intern dynstr (String.concat ":" dyn.runpath)) ];
  if dyn.shared then
    tags := !tags @ [ (dt_soname, Elfbuf.intern dynstr (Option.value dyn.dsoname ~default:"a.so")) ];
  let dynstr_s = Elfbuf.contents dynstr in
  let nchain = 1 + List.length dynsyms in
  let nbucket = nbucket_for nchain in
  let abs_dyn = ref [] in
  Array.iteri (fun i o ->
      Array.iter (fun r ->
          if r.kind = ABS64 && (dyn.shared || lookup objs probe.part exported i r.sym = None) then
            abs_dyn := (i, r) :: !abs_dyn) o.relocs) objs;
  let n_rela = ngot + List.length !abs_dyn in
  let n_dynamic = List.length !tags + 14 in
  let interp = dyn.interp ^ "\000" in
  let synth = [
    ".interp", (String.length interp, 1);
    ".dynsym", (24 * nchain, 8);
    ".dynstr", (String.length dynstr_s, 1);
    ".hash", (4 * (2 + nbucket + nchain), 8);
    ".rela.dyn", (24 * n_rela, 8);
    ".rela.plt", (24 * nplt, 8);
    ".plt", ((if nplt > 0 then plt_header + plt_stub * nplt else 0), 16);
    ".dynamic", (16 * n_dynamic, 8);
    ".got", (8 * (nplt + ngot), 8);
  ] in
  let order = (if dyn.shared then [] else [ ".interp" ])
              @ [ ".dynsym"; ".dynstr"; ".hash"; ".rela.dyn"; ".rela.plt"; ".plt"; ".text"; ".rodata";
                  new_page; ".dynamic"; ".got"; ".data"; ".bss" ] in
  let phnum = if dyn.shared then 3 else 5 in
  let lay = place objs (base + 64 + 56 * phnum) order synth in
  let ad = addr_of lay in
  let exported, table = symbols objs lay.part in
  let slot s = ad ".got" + 8 * Olist.index plt s in
  let gslot s = ad ".got" + 8 * (nplt + Olist.index got s) in
  let stub s = ad ".plt" + plt_header + plt_stub * Olist.index plt s in
  (* 3. relocation *)
  let rela = ref [] in
  Array.iteri (fun i o ->
      Array.iter (fun r ->
          if r.rsec = bss then fail "relocation in .bss";
          let p = lay.part.(i).(r.rsec) + r.roff in
          let buf = lay.out.(r.rsec) and at = p - ad section_names.(r.rsec) in
          match lookup objs lay.part exported i r.sym with
          | Some target ->
              patch buf at r.kind p (target + r.addend) r.sym;
              if r.kind = ABS64 && dyn.shared then begin
                rela := { dplace = p; dkind = r_riscv_relative; dsym = ""; daddend = target + r.addend } :: !rela;
                writable r p
              end
          | None ->
              match r.kind with
              | CALL | JAL -> patch buf at r.kind p (stub r.sym) r.sym
              | PCREL ->
                  let w2 = Elfbuf.get_u32 buf (at + 4) in
                  Elfbuf.put_u32 buf (at + 4) ((w2 land (lnot 0x707F)) lor 0x3003);
                  patch buf at r.kind p (gslot r.sym) r.sym
              | _ ->
                  writable r p;
                  rela := { dplace = p; dkind = r_riscv_64; dsym = r.sym; daddend = r.addend } :: !rela)
        o.relocs) objs;
  let rela = List.map (fun s -> { dplace = gslot s; dkind = r_riscv_64; dsym = s; daddend = 0 }) got_l
             @ List.rev !rela in
  let rela = List.stable_sort (fun a b ->
      compare (a.dkind <> r_riscv_relative, a.dplace) (b.dkind <> r_riscv_relative, b.dplace)) rela in
  assert (List.length rela = n_rela);
  let jmprel = List.map (fun s -> { dplace = slot s; dkind = r_riscv_jump_slot; dsym = s; daddend = 0 }) plt_l in
  (* 4. the linker's own sections *)
  let symidx = Hashtbl.create 64 in
  List.iteri (fun k s -> Hashtbl.replace symidx s (k + 1)) dynsyms;
  let sec_index = section_indices dyn.shared in
  let dsb = Elfbuf.create () in
  Elfbuf.zeros dsb 24;
  List.iter (fun s ->
      let name = Elfbuf.intern dynstr s in
      match Hashtbl.find_opt exported s with
      | Some a ->
          let sec =
            let o = List.find (fun o -> is_global o s) (Array.to_list objs) in
            (Option.get (find_symbol o s)).ssec in
          let typ = if sec = text then stt_func else stt_object in
          Elfbuf.sym dsb ~name ~info:((stb_global lsl 4) lor typ) ~other:0
            ~shndx:(List.assoc section_names.(sec) sec_index) ~value:a ~size:0
      | None ->
          Elfbuf.sym dsb ~name ~info:((stb_global lsl 4) lor stt_notype) ~other:0 ~shndx:0 ~value:0 ~size:0)
    dynsyms;
  let bucket = Array.make nbucket 0 and chain = Array.make nchain 0 in
  List.iteri (fun k0 s ->
      let k = k0 + 1 in
      let h = elf_hash s mod nbucket in
      chain.(k) <- bucket.(h);
      bucket.(h) <- k) dynsyms;
  let hb = Elfbuf.create () in
  Elfbuf.u32 hb nbucket; Elfbuf.u32 hb nchain;
  Array.iter (Elfbuf.u32 hb) bucket; Array.iter (Elfbuf.u32 hb) chain;
  let rela_bytes rs =
    let b = Elfbuf.create () in
    List.iter (fun d ->
        Elfbuf.u64 b d.dplace;
        Elfbuf.u64 b ((if d.dsym <> "" then Hashtbl.find symidx d.dsym lsl 32 else 0) lor d.dkind);
        Elfbuf.u64 b d.daddend) rs;
    Buffer.contents b in
  let stubs = Elfbuf.create () in
  if nplt > 0 then for _ = 1 to plt_header / 4 do Elfbuf.u32 stubs 0x00100073 done;
  List.iter (fun s ->
      let hi, lo = Isa.hi_lo (slot s - stub s) in
      List.iter (Elfbuf.u32 stubs)
        [ Isa.u_type 0x17 t3 hi; Isa.i_type 0x03 3 t3 t3 lo; Isa.i_type 0x67 0 t1 t3 0; Isa.i_type 0x13 0 0 0 0 ])
    plt_l;
  let tags = !tags @ [
      (dt_hash, ad ".hash"); (dt_strtab, ad ".dynstr"); (dt_symtab, ad ".dynsym");
      (dt_strsz, String.length dynstr_s); (dt_syment, 24);
      (dt_rela, ad ".rela.dyn"); (dt_relasz, 24 * n_rela); (dt_relaent, 24);
      (dt_jmprel, ad ".rela.plt"); (dt_pltrelsz, 24 * nplt); (dt_pltrel, dt_rela);
      (dt_flags, df_bind_now); (dt_flags_1, df_1_now); (dt_null, 0) ] in
  assert (List.length tags = n_dynamic);
  let db = Elfbuf.create () in
  List.iter (fun (t, v) -> Elfbuf.u64 db t; Elfbuf.u64 db v) tags;
  let content =
    (if dyn.shared then [] else [ ".interp", interp ])
    @ [ ".dynstr", dynstr_s; ".dynsym", Buffer.contents dsb; ".hash", Buffer.contents hb;
        ".rela.dyn", rela_bytes rela; ".rela.plt", rela_bytes jmprel; ".plt", Buffer.contents stubs;
        ".got", String.make (8 * (nplt + ngot)) '\000'; ".dynamic", Buffer.contents db;
        ".text", Bytes.to_string lay.out.(text); ".rodata", Bytes.to_string lay.out.(rodata);
        ".data", Bytes.to_string lay.out.(data) ] in
  List.iter (fun (s, b) -> assert (String.length b = size_of lay s)) content;
  let e_entry =
    match Hashtbl.find_opt exported entry with
    | Some e -> e
    | None -> if dyn.shared then 0 else fail "no entry point: %s is not exported" entry in
  write_dynamic_elf ~shared:dyn.shared ~base ~lay ~content ~table ~entry:e_entry ~phnum

(* the one entry point: static unless [dyn] is given *)
let link ?entry ?dyn objs =
  match dyn with
  | None -> Linker.link_static ?entry objs
  | Some d -> link_dynamic ?entry objs d
