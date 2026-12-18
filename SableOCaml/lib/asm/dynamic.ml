(* Dynamic linking: executables that ld-sable.so loads, and the shared
   libraries they need (Sable doc/B-units-dynlink.md §2).

   Python counterpart: Sable/sable/asm/dynamic.py.
   Book: Sable/doc/15-dynlink.md, Sable/doc/B-units-dynlink.md §2.
   Algorithm: the System V ABI: GOT, PLT, .dynamic, SysV hash.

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

   The layout follows the Python linker  choice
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

module Sset = Set.Make (String)

(* What linking against a shared library needs from it: its name and what it defines. *)
type shared_lib = { soname : string; defines : Sset.t }

type dynamic = {
  shared : bool;                  (* a shared library (ET_DYN), else an executable *)
  needed : shared_lib list;       (* DT_NEEDED, in this order *)
  interp : string;                (* PT_INTERP (executables) *)
  runpath : string list;          (* DT_RUNPATH, joined with ':' *)
  soname : string option;        (* DT_SONAME (shared libraries) *)
}

let executable ?(interp = default_interp) ?(runpath = [ "$ORIGIN" ]) needed =
  { shared = false; needed; interp; runpath; soname = None }

let shared_library ?(runpath = [ "$ORIGIN" ]) ?(needed = []) soname =
  { shared = true; needed; interp = default_interp; runpath; soname = Some soname }

(* The SysV ELF hash (the same function is in ldsable.s), in 32-bit arithmetic. *)
let elf_hash name =
  String.fold_left (fun h c ->
      let h = ((h lsl 4) + Char.code c) land 0xFFFF_FFFF in
      let g = h land 0xF000_0000 in
      let h = if g <> 0 then h lxor (g lsr 24) else h in
      h land lnot g land 0xFFFF_FFFF)
    0 name

(* The smallest prime that is at least n. *)
let nbucket_for n =
  let is_prime k =
    let rec go d = d * d > k || (k mod d <> 0 && go (d + 1)) in
    go 2 in
  let rec from k = if is_prime k then k else from (k + 1) in
  from (max n 2)

(* f k acc for k = lo .. hi *)
let fold_range lo hi f acc =
  let rec go k acc = if k > hi then acc else go (k + 1) (f k acc) in
  go lo acc

(* Reading the symbols a shared object exports. *)

let basename f =
  match String.rindex_opt f '/' with
  | Some i -> String.sub f (i + 1) (String.length f - i - 1)
  | None -> f

(* The SONAME (or else the file's name) and the defined dynamic symbols of a
   shared library. A file whose headers cannot be read is a Link_error; what
   lies beyond them is read as it comes (a bad offset is an Invalid_argument). *)
let read_shared data filename =
  let bad () = fail "%s: not a RISC-V shared object" filename in
  if String.length data < 64 || String.sub data 0 4 <> "\x7fELF" || data.[4] <> '\002' then bad ();
  if String.get_uint16_le data 16 <> et_dyn || String.get_uint16_le data 18 <> Elfbuf.em_riscv then
    bad ();
  let e = match Elfread.of_string data with Ok e -> e | Error _ -> bad () in
  let shdrs = Array.of_list e.shdrs in
  let cstr sec off = Elfread.cstring data (shdrs.(sec).sh_offset + off) in
  let read (soname, defines) (sh : Elfread.shdr) =
    if sh.sh_type = sht_dynsym then
      (soname, fold_range 1 (sh.sh_size / 24 - 1) (fun k defines ->
           let o = sh.sh_offset + (24 * k) in
           if String.get_uint16_le data (o + 6) = 0 then defines
           else
             let name = Elfread.u32 data o in
             Sset.add (cstr sh.sh_link name) defines) defines)
    else if sh.sh_type = sht_dynamic then
      (fold_range 0 (sh.sh_size / 16 - 1) (fun k soname ->
           let o = sh.sh_offset + (16 * k) in
           if Elfread.u64 data o <> dt_soname then soname
           else
             let name = Elfread.u64 data (o + 8) in
             cstr sh.sh_link name) soname, defines)
    else (soname, defines)
  in
  let soname, defines = Array.fold_left read (basename filename, Sset.empty) shdrs in
  { soname; defines }

(* Linking dynamically: PLT stubs, GOT slots, dynamic relocations and sections. *)

type dyn_reloc = { place : int; r_type : int; sym : string; addend : int }

let writable (r : reloc) place =
  if r.sec <> data then
    fail "%s: a dynamic relocation at 0x%x would be in %s, which is not writable \
          (put the .dword in .data)"
      r.sym place section_names.(r.sec)

(* the sections in the file's order, from 1 (0 is the null header) *)
let section_indices shared =
  let sections =
    Section.((if shared then [] else [ Interp ])
             @ [ Dynsym; Dynstr; Hash; Rela_dyn; Rela_plt; Plt; Text; Rodata;
                 Dynamic; Got; Data; Bss; Symtab; Strtab; Shstrtab ])
  in
  List.mapi (fun k s -> (s, k + 1)) sections

(* The section a label at address a is in (for .symtab), as the static linker finds it. *)
let section_at lay a =
  Section.(if a >= addr_of lay Bss then Bss else if a >= addr_of lay Data then Data
           else if a >= addr_of lay Rodata then Rodata else Text)

type header = {
  typ : int;
  flags : int;
  link : Section.t option;
  info : int;
  align : int;
  entsize : int;
}

(* .symtab and .strtab: a section symbol for .plt, then the labels by
   address; the symbols, the strings, and the number of local symbols. *)
let dynamic_symtab ix lay table =
  let ad = addr_of lay and sz = size_of lay in
  let strtab = Elfbuf.strtab () and symtab = Elfbuf.create () in
  Elfbuf.zeros symtab 24;
  (* first, a section symbol for .plt (STB_LOCAL, STT_SECTION), so that objdump
     calls the unused header <.plt> *)
  if sz Plt > 0 then
    Elfbuf.sym symtab ~name:0 ~info:stt_section ~other:0 ~shndx:(ix Section.Plt) ~value:(ad Plt)
      ~size:0;
  let nlocal = Elfbuf.length symtab / 24 in
  List.iter
    (fun (name, a) ->
      let n = Elfbuf.add_str strtab name in
      Elfbuf.sym symtab ~name:n ~info:(stb_global lsl 4) ~other:0 ~shndx:(ix (section_at lay a))
        ~value:a ~size:0)
    (by_address table);
  (symtab, Elfbuf.contents strtab, nlocal)

(* The section header of each loaded section; None for the others. *)
let header_of ix : Section.t -> header option =
  let a_ = shf_alloc and w_ = shf_write and x_ = shf_execinstr in
  let header typ flags ?link ?(info = 0) align entsize =
    Some { typ; flags; link; info; align; entsize }
  in
  function
  | Interp -> header sht_progbits a_ 1 0
  | Dynsym -> header sht_dynsym a_ ~link:Dynstr ~info:1 8 24
  | Dynstr -> header sht_strtab a_ 1 0
  | Hash -> header sht_hash a_ ~link:Dynsym 8 4
  | Rela_dyn -> header sht_rela a_ ~link:Dynsym 8 24
  | Rela_plt -> header sht_rela (a_ lor shf_info_link) ~link:Dynsym ~info:(ix Section.Got) 8 24
  | Plt -> header sht_progbits (a_ lor x_) 16 16
  | Text -> header sht_progbits (a_ lor x_) 4 0
  | Rodata -> header sht_progbits a_ 8 0
  | Dynamic -> header sht_dynamic (a_ lor w_) ~link:Dynstr 8 16
  | Got -> header sht_progbits (a_ lor w_) 8 8
  | Data -> header sht_progbits (a_ lor w_) 8 0
  | Bss -> header sht_nobits (a_ lor w_) 8 0
  | Symtab | Strtab | Shstrtab -> None

(* The section headers of the loaded sections, after the null one. *)
let loaded_section_headers b idx sname lay ~base ~end_data =
  let ad = addr_of lay and sz = size_of lay in
  let ix s = List.assoc s idx in
  Elfbuf.zeros b 64;
  List.iter
    (fun (s, _) ->
      Option.iter
        (fun h ->
          Elfbuf.shdr b ~name:(List.assoc s sname) ~typ:h.typ ~flags:h.flags ~addr:(ad s)
            ~offset:(if s <> Section.Bss then ad s - base else end_data) ~size:(sz s)
            ~link:(Option.fold ~none:0 ~some:ix h.link) ~info:h.info ~align:h.align
            ~entsize:h.entsize ())
        (header_of ix s))
    idx

(* The program headers: PT_PHDR and PT_INTERP (executables), the two PT_LOADs
   and PT_DYNAMIC. *)
let dynamic_program_headers h ~shared ~base lay ~end_data ~phnum =
  let ad = addr_of lay and sz = size_of lay in
  let off s = ad s - base in
  let rx_end = off Rodata + sz Rodata in
  let rw_file = end_data - off Dynamic in
  let rw_mem = ad Bss + sz Bss - ad Dynamic in
  if not shared then begin
    Elfbuf.phdr h ~typ:pt_phdr ~flags:pf_r ~offset:64 ~vaddr:(base + 64) ~filesz:(56 * phnum)
      ~memsz:(56 * phnum) ~align:8;
    Elfbuf.phdr h ~typ:pt_interp ~flags:pf_r ~offset:(off Interp) ~vaddr:(ad Interp)
      ~filesz:(sz Interp) ~memsz:(sz Interp) ~align:1
  end;
  Elfbuf.phdr h ~typ:pt_load ~flags:(pf_r lor pf_x) ~offset:0 ~vaddr:base ~filesz:rx_end
    ~memsz:rx_end ~align:page;
  Elfbuf.phdr h ~typ:pt_load ~flags:(pf_r lor pf_w) ~offset:(off Dynamic) ~vaddr:(ad Dynamic)
    ~filesz:rw_file ~memsz:rw_mem ~align:page;
  Elfbuf.phdr h ~typ:pt_dynamic ~flags:(pf_r lor pf_w) ~offset:(off Dynamic) ~vaddr:(ad Dynamic)
    ~filesz:(sz Dynamic) ~memsz:(sz Dynamic) ~align:8

(* The file: the loaded image, then .symtab, .strtab, .shstrtab and the
   section headers; the ELF and program headers at the start. *)
let write_dynamic_elf ~shared ~base ~lay ~content ~table ~entry ~phnum =
  let off s = addr_of lay s - base in
  let end_data = off Data + size_of lay Data in
  let blob = Bytes.make end_data '\000' in
  List.iter (fun (s, b) -> Elfbuf.blit_string blob (off s) b) content;
  let idx = section_indices shared in
  let ix s = List.assoc s idx in
  let symtab, strtab_s, nlocal = dynamic_symtab ix lay table in
  let b = Elfbuf.create () in
  Buffer.add_bytes b blob;
  Elfbuf.align b 8;
  let symtab_off = Elfbuf.length b in
  Buffer.add_buffer b symtab;
  let strtab_off = Elfbuf.length b in
  Elfbuf.bytes b strtab_s;
  let shstr = Elfbuf.strtab () in
  let sname = List.map (fun (s, _) -> (s, Elfbuf.add_str shstr (Section.name s))) idx in
  let shstr_s = Elfbuf.contents shstr in
  let shstr_off = Elfbuf.length b in
  Elfbuf.bytes b shstr_s;
  Elfbuf.align b 8;
  let shoff = Elfbuf.length b in
  loaded_section_headers b idx sname lay ~base ~end_data;
  Elfbuf.shdr b ~name:(List.assoc Section.Symtab sname) ~typ:sht_symtab ~flags:0 ~addr:0
    ~offset:symtab_off ~size:(Elfbuf.length symtab) ~link:(ix Strtab) ~info:nlocal ~align:8
    ~entsize:24 ();
  Elfbuf.shdr b ~name:(List.assoc Section.Strtab sname) ~typ:sht_strtab ~flags:0 ~addr:0
    ~offset:strtab_off ~size:(String.length strtab_s) ~align:1 ();
  Elfbuf.shdr b ~name:(List.assoc Section.Shstrtab sname) ~typ:sht_strtab ~flags:0 ~addr:0
    ~offset:shstr_off ~size:(String.length shstr_s) ~align:1 ();
  let h = Elfbuf.create () in
  Elfbuf.ehdr h ~typ:(if shared then et_dyn else et_exec) ~entry ~phoff:64 ~shoff ~phnum
    ~shnum:(List.length idx + 1) ~shstrndx:(ix Shstrtab);
  dynamic_program_headers h ~shared ~base lay ~end_data ~phnum;
  let res = Buffer.to_bytes b in
  Elfbuf.blit_string res 0 (Buffer.contents h);
  Bytes.to_string res

(* every relocation of every object, with the object's number *)
let iter_relocs f (objs : obj array) = Array.iteri (fun i o -> Array.iter (f i o) o.relocs) objs

(* The references of the objects to symbols in another file, in the order of
   their first reference; the values are their indices. *)
type external_refs = {
  plt : int Ordered.t;  (** symbols called through the PLT *)
  got : int Ordered.t;  (** symbols whose address is loaded from the GOT *)
  undefined : int Ordered.t;  (** every external symbol, for .dynsym *)
}

(* Step 1: which references go to another file, and what each needs. *)
let external_references objs dyn ~elsewhere =
  let provided s = List.exists (fun l -> Sset.mem s l.defines) dyn.needed in
  let ext = { plt = Ordered.create (); got = Ordered.create (); undefined = Ordered.create () } in
  let add t s = if not (Ordered.mem t s) then Ordered.replace t s (Ordered.length t) in
  let reference i (o : obj) (r : reloc) =
    if elsewhere i r then begin
      if (not dyn.shared) && not (provided r.sym) then fail "undefined symbol %s" r.sym;
      if r.kind = Branch then fail "branch to symbol in another object: %s" r.sym;
      if r.kind = Pcrel then begin
        let w2 = Elfbuf.get_u32 o.sections.(r.sec) (r.off + 4) in
        if w2 land 0x707F <> 0x0013 then
          fail "%s is in another object: only la (auipc+addi) can refer to it" r.sym
      end;
      (match r.kind with
       | Call | Jal -> add ext.plt r.sym
       | Pcrel -> add ext.got r.sym
       | Branch | Abs64 -> ()
       | Pc8 | Pc32 | Jump26 | Condbr19 | Adr_page | Add_lo12 | Ldst64_lo12 ->
         assert false (* RISC-V only *));
      add ext.undefined r.sym
    end
  in
  iter_relocs reference objs;
  ext

(* The tags of .dynamic that depend on the file: DT_NEEDED, DT_RUNPATH, DT_SONAME. *)
let file_tags dyn dynstr =
  let needed =
    List.map (fun (l : shared_lib) -> (dt_needed, Elfbuf.intern dynstr l.soname)) dyn.needed
  in
  let runpath =
    if dyn.runpath = [] then []
    else [ (dt_runpath, Elfbuf.intern dynstr (String.concat ":" dyn.runpath)) ]
  in
  let soname =
    if dyn.shared then
      [ (dt_soname, Elfbuf.intern dynstr (Option.value dyn.soname ~default:"a.so")) ]
    else []
  in
  needed @ runpath @ soname

(* The DT_ tags of .dynamic that every file has (and DT_NULL), after those of [file_tags]. *)
let fixed_tags = 14

(* Where the PLT stubs and GOT slots of the external symbols are. *)
type indirect = {
  slot : string -> int;  (** PLT symbol -> its GOT slot *)
  gslot : string -> int;  (** GOT symbol -> its GOT slot *)
  stub : string -> int;  (** PLT symbol -> its stub *)
}

(* Step 3: relocation; the dynamic relocations of .rela.dyn, the GOT's first,
   then the R_RISCV_RELATIVEs, by place. *)
let relocate objs lay exported ~shared ext ind =
  let rela = ref [] in
  let relocate_one i _ (r : reloc) =
    if r.sec = bss then fail "relocation in .bss";
    let place, at = place_of lay i r in
    let buf = out lay r.sec in
    match lookup objs (part lay) exported i r.sym with
    | Some target ->
      let target = target + r.addend in
      patch buf ~at r.kind ~place ~target r.sym;
      if r.kind = Abs64 && shared then begin
        rela := { place; r_type = r_riscv_relative; sym = ""; addend = target } :: !rela;
        writable r place
      end
    | None -> (
      match r.kind with
      | Call | Jal -> patch buf ~at r.kind ~place ~target:(ind.stub r.sym) r.sym
      | Pcrel ->
        (* addi rd, rd, lo becomes ld rd, lo(rd) *)
        let w2 = Elfbuf.get_u32 buf (at + 4) in
        Elfbuf.put_u32 buf (at + 4) ((w2 land lnot 0x707F) lor 0x3003);
        patch buf ~at r.kind ~place ~target:(ind.gslot r.sym) r.sym
      | Branch | Abs64 ->
        writable r place;
        rela := { place; r_type = r_riscv_64; sym = r.sym; addend = r.addend } :: !rela
      | Pc8 | Pc32 | Jump26 | Condbr19 | Adr_page | Add_lo12 | Ldst64_lo12 ->
        assert false (* RISC-V only *))
  in
  iter_relocs relocate_one objs;
  let got_relocs =
    List.map
      (fun s -> { place = ind.gslot s; r_type = r_riscv_64; sym = s; addend = 0 })
      (Ordered.keys ext.got)
  in
  let relative_first d = (d.r_type <> r_riscv_relative, d.place) in
  got_relocs @ List.rev !rela
  |> List.stable_sort (fun a b -> compare (relative_first a) (relative_first b))

(* .rela.dyn or .rela.plt. *)
let rela_section rs symidx =
  let b = Elfbuf.create () in
  List.iter
    (fun d ->
      Elfbuf.u64 b d.place;
      Elfbuf.u64 b ((if d.sym <> "" then Hashtbl.find symidx d.sym lsl 32 else 0) lor d.r_type);
      Elfbuf.u64 b d.addend)
    rs;
  Buffer.contents b

(* .dynamic: the file's tags, then the fixed ones. *)
let dynamic_section names lay ~strsz ~n_rela ~nplt =
  let ad = addr_of lay in
  let tags =
    names
    @ [ (dt_hash, ad Hash); (dt_strtab, ad Dynstr); (dt_symtab, ad Dynsym); (dt_strsz, strsz);
        (dt_syment, 24); (dt_rela, ad Rela_dyn); (dt_relasz, 24 * n_rela); (dt_relaent, 24);
        (dt_jmprel, ad Rela_plt); (dt_pltrelsz, 24 * nplt); (dt_pltrel, dt_rela);
        (dt_flags, df_bind_now); (dt_flags_1, df_1_now); (dt_null, 0) ]
  in
  let db = Elfbuf.create () in
  List.iter
    (fun (t, v) ->
      Elfbuf.u64 db t;
      Elfbuf.u64 db v)
    tags;
  Buffer.contents db

(* .dynsym: the external symbols (undefined), then the exported ones. *)
let dynsym_section objs dynsyms dynstr exported sec_index =
  let dsb = Elfbuf.create () in
  Elfbuf.zeros dsb 24;
  let add s =
    let name = Elfbuf.intern dynstr s in
    match Hashtbl.find_opt exported s with
    | Some a ->
      let o = Option.get (Array.find_opt (fun o -> is_global o s) objs) in
      let sec = (Option.get (find_symbol o s)).sec in
      let typ = if sec = text then stt_func else stt_object in
      Elfbuf.sym dsb ~name ~info:((stb_global lsl 4) lor typ) ~other:0
        ~shndx:(List.assoc (Section.of_obj sec) sec_index) ~value:a ~size:0
    | None ->
      Elfbuf.sym dsb ~name ~info:((stb_global lsl 4) lor stt_notype) ~other:0 ~shndx:0 ~value:0
        ~size:0
  in
  List.iter add dynsyms;
  Buffer.contents dsb

(* .hash: the SysV hash table of .dynsym. *)
let hash_section dynsyms nbucket =
  let nchain = 1 + List.length dynsyms in
  let bucket = Array.make nbucket 0 and chain = Array.make nchain 0 in
  List.iteri
    (fun k0 s ->
      let k = k0 + 1 in
      let h = elf_hash s mod nbucket in
      chain.(k) <- bucket.(h);
      bucket.(h) <- k)
    dynsyms;
  let hb = Elfbuf.create () in
  Elfbuf.u32 hb nbucket;
  Elfbuf.u32 hb nchain;
  Array.iter (Elfbuf.u32 hb) bucket;
  Array.iter (Elfbuf.u32 hb) chain;
  Buffer.contents hb

(* .plt: the unused lazy-binding header, then a stub per symbol that jumps
   through its GOT slot. *)
let plt_section plt_l ind =
  let stubs = Elfbuf.create () in
  if plt_l <> [] then for _ = 1 to plt_header / 4 do Elfbuf.u32 stubs Isa.ebreak done;
  let stub s =
    let hi, lo = Isa.hi_lo (ind.slot s - ind.stub s) in
    List.iter (Elfbuf.u32 stubs)
      [ Isa.u_type ~op:Isa.op_auipc ~rd:t3 hi; Isa.i_type ~op:Isa.op_load ~f3:3 ~rd:t3 ~rs1:t3 lo;
        Isa.i_type ~op:Isa.op_jalr ~f3:0 ~rd:t1 ~rs1:t3 0; Isa.nop ]
  in
  List.iter stub plt_l;
  Buffer.contents stubs

(* The sizes and alignments of the linker's own sections. *)
let synthetic_sizes ~interp ~nchain ~dynstr_size ~nbucket ~n_rela ~nplt ~n_dynamic ~ngot =
  Section.
    [ (Interp, (String.length interp, 1));
      (Dynsym, (24 * nchain, 8));
      (Dynstr, (dynstr_size, 1));
      (Hash, (4 * (2 + nbucket + nchain), 8));
      (Rela_dyn, (24 * n_rela, 8));
      (Rela_plt, (24 * nplt, 8));
      (Plt, ((if nplt > 0 then plt_header + (plt_stub * nplt) else 0), 16));
      (Dynamic, (16 * n_dynamic, 8));
      (Got, (8 * (nplt + ngot), 8)) ]

(* The order of the sections in memory: the read-only and executable ones,
   then on a new page the writable ones. *)
let section_order shared =
  (if shared then [] else [ Place Section.Interp ])
  @ List.map (fun s -> Place s)
      Section.[ Dynsym; Dynstr; Hash; Rela_dyn; Rela_plt; Plt; Text; Rodata ]
  @ New_page :: List.map (fun s -> Place s) Section.[ Dynamic; Got; Data; Bss ]

(* A shared object exports every symbol it defines, ordered by address and then name. *)
let exported_names exported =
  Hashtbl.fold (fun n a acc -> (n, a) :: acc) exported []
  |> List.sort (fun (n1, a1) (n2, a2) -> compare (a1, n1) (a2, n2))
  |> List.map fst

(* Step 2's strings: their sizes are known before the final layout. *)
type dynamic_strings = {
  dynsyms : string list;  (** the external symbols, then the exported ones *)
  dynstr : Elfbuf.strtab;
  tags : (int * int) list;  (** [file_tags] *)
  dynstr_bytes : string;
}

let dynamic_strings dyn ext ~defined =
  let dynsyms = Ordered.keys ext.undefined @ defined in
  let dynstr = Elfbuf.strtab () in
  List.iter (fun s -> ignore (Elfbuf.intern dynstr s)) dynsyms;
  let tags = file_tags dyn dynstr in
  { dynsyms; dynstr; tags; dynstr_bytes = Elfbuf.contents dynstr }

(* The ABS64 relocations the loader must fill: all of them in a shared object. *)
let loader_abs64_count objs dyn ~elsewhere =
  let n = ref 0 in
  iter_relocs
    (fun i _ (r : reloc) -> if r.kind = Abs64 && (dyn.shared || elsewhere i r) then incr n)
    objs;
  !n

(* Step 4: the bytes of every loaded section, the linker's own ones included. *)
let section_contents objs dyn lay strings exported ext ind ~interp ~nbucket ~rela ~n_dynamic =
  let plt_l = Ordered.keys ext.plt in
  let nplt = List.length plt_l and ngot = List.length (Ordered.keys ext.got) in
  let jmprel =
    List.map
      (fun s -> { place = ind.slot s; r_type = r_riscv_jump_slot; sym = s; addend = 0 }) plt_l
  in
  let symidx = Hashtbl.create 64 in
  List.iteri (fun k s -> Hashtbl.replace symidx s (k + 1)) strings.dynsyms;
  let dynamic_s =
    dynamic_section strings.tags lay ~strsz:(String.length strings.dynstr_bytes)
      ~n_rela:(List.length rela) ~nplt
  in
  assert (String.length dynamic_s = 16 * n_dynamic);
  (if dyn.shared then [] else [ (Section.Interp, interp) ])
  @ Section.
      [ (Dynstr, strings.dynstr_bytes);
        (Dynsym,
         dynsym_section objs strings.dynsyms strings.dynstr exported
           (section_indices dyn.shared));
        (Hash, hash_section strings.dynsyms nbucket);
        (Rela_dyn, rela_section rela symidx);
        (Rela_plt, rela_section jmprel symidx);
        (Plt, plt_section plt_l ind);
        (Got, String.make (8 * (nplt + ngot)) '\000');
        (Dynamic, dynamic_s);
        (Text, Bytes.to_string (out lay text));
        (Rodata, Bytes.to_string (out lay rodata));
        (Data, Bytes.to_string (out lay data)) ]

(** A dynamic executable or a shared library, in the four steps above. *)
let link_dynamic ?(entry = "_start") (objs : obj list) (dyn : dynamic) =
  let objs = Array.of_list objs in
  let base = if dyn.shared then 0 else Linker.base in
  (* addresses do not matter yet *)
  let probe = place objs ~start:0 [ Place Text; Place Rodata; Place Data; Place Bss ] in
  let exported, _ = symbols objs (part probe) in
  let elsewhere i (r : reloc) = lookup objs (part probe) exported i r.sym = None in
  let ext = external_references objs dyn ~elsewhere in
  let nplt = List.length (Ordered.keys ext.plt) and ngot = List.length (Ordered.keys ext.got) in
  let defined = if dyn.shared then exported_names exported else [] in
  let strings = dynamic_strings dyn ext ~defined in
  let nchain = 1 + List.length strings.dynsyms in
  let nbucket = nbucket_for nchain in
  (* .rela.dyn: one per GOT address slot, one per ABS64 that the loader must fill *)
  let n_rela = ngot + loader_abs64_count objs dyn ~elsewhere in
  let n_dynamic = List.length strings.tags + fixed_tags in
  let interp = dyn.interp ^ "\000" in
  let synth =
    synthetic_sizes ~interp ~nchain ~dynstr_size:(String.length strings.dynstr_bytes) ~nbucket
      ~n_rela ~nplt ~n_dynamic ~ngot
  in
  let phnum = if dyn.shared then 3 else 5 in
  let lay = place objs ~start:(base + 64 + (56 * phnum)) ~synth (section_order dyn.shared) in
  let ad = addr_of lay in
  let exported, table = symbols objs (part lay) in
  let ind =
    { slot = (fun s -> ad Got + (8 * Ordered.find ext.plt s));
      gslot = (fun s -> ad Got + (8 * (nplt + Ordered.find ext.got s)));
      stub = (fun s -> ad Plt + plt_header + (plt_stub * Ordered.find ext.plt s)) }
  in
  (* Step 3: relocation. *)
  let rela = relocate objs lay exported ~shared:dyn.shared ext ind in
  assert (List.length rela = n_rela);
  let content =
    section_contents objs dyn lay strings exported ext ind ~interp ~nbucket ~rela ~n_dynamic
  in
  List.iter (fun (s, b) -> assert (String.length b = size_of lay s)) content;
  let e_entry =
    match Hashtbl.find_opt exported entry with
    | Some e -> e
    | None -> if dyn.shared then 0 else fail "no entry point: %s is not exported" entry
  in
  write_dynamic_elf ~shared:dyn.shared ~base ~lay ~content ~table ~entry:e_entry ~phnum

(* the one entry point: static unless [dyn] is given *)
let link ?entry ?dyn objs =
  match dyn with
  | None -> Linker.link_static ?entry objs
  | Some d ->
      if (Linker.machine_of (Array.of_list objs)).arch <> Sable_ir.Machine.Riscv64 then
        fail "dynamic linking is RISC-V only (ld-sable.so is RISC-V code)";
      link_dynamic ?entry objs d
