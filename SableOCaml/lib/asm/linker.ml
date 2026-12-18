(* The static linker: relocatable objects to a static ELF64 executable for
   RISC-V, AArch64 or x86-64 (the objects' machine).

   Python counterpart: Sable/sable/asm/linker.py.
   Book: Sable/doc/13-asm.md.
   Algorithm: Levine, Linkers and Loaders, ch. 2-4, 7.

   1. Layout. The sections of the same name from every object are laid end to
      end, each object's part aligned as that object asked. .text and .rodata
      go in one read-and-execute segment, .data and .bss in one read-write
      segment that starts on a new page (at the same offset within it).
   2. Symbols. A label is local to its object unless .globl exports it. A
      reference is looked up in its own object first, then among the exported
      symbols of all objects.
   3. Relocation. Each reference is filled in with the distance from the
      instruction to the symbol, and its range is checked.

   What depends on the machine is a [machine]: the ELF machine number, where
   the image goes, the page size, how .text is aligned and padded. Dynamic
   linking (dynamic.ml) is RISC-V only.

   [place], [symbols], [lookup] and [patch] are shared with the dynamic
   linker (dynamic.ml). *)

open Assembler
module Machine = Sable_ir.Machine

exception Link_error of string

let base = 0x10000
let page = 0x1000

let fail fmt = Printf.ksprintf (fun s -> raise (Link_error s)) fmt

(* One per target machine: a constant of [machines]. *)
type machine = {
  arch : Machine.t;
  elf_machine : int;           (* e_machine *)
  base : int;                  (* the address of the image *)
  page : int;                  (* the page size *)
  code_align : int;            (* .text's least alignment *)
  fill : int -> string;        (* n bytes of padding in .text *)
  insn_align : int;
      (* each object's .text's least alignment: where an instruction can start *)
}

let nop_bytes = String.init 4 (fun k -> Char.chr ((Isa.nop lsr (8 * k)) land 0xFF))

let machines = [
  { arch = Riscv64; elf_machine = 243; base; page; code_align = 4; insn_align = 4;
    (* zeros up to the next word, then no-ops, as GNU as pads *)
    fill =
      (fun n ->
        String.make (n mod 4) '\000' ^ String.concat "" (List.init (n / 4) (fun _ -> nop_bytes)))
  };
  { arch = Aarch64; elf_machine = 183; base = 0x400000; page = 0x10000; code_align = 4;
    insn_align = 4; fill = A64.fill };
  { arch = X86_64; elf_machine = 62; base = 0x400000; page = 0x1000; code_align = 16;
    insn_align = 1; fill = X64.link_fill };
]

let machine_of (objs : obj array) =
  let names =
    List.sort_uniq compare
      (Array.to_list (Array.map (fun (o : obj) -> Machine.name o.machine) objs))
  in
  match names with
  | [] -> List.hd machines
  | [ n ] -> List.find (fun m -> Machine.name m.arch = n) machines
  | _ -> fail "objects for different machines: %s" (String.concat ", " names)

let round_up v a = (v + a - 1) / a * a

module Section = struct
  type t =
    | Interp | Dynsym | Dynstr | Hash | Rela_dyn | Rela_plt | Plt | Text | Rodata
    | Dynamic | Got | Data | Bss | Symtab | Strtab | Shstrtab

  let name = function
    | Interp -> ".interp" | Dynsym -> ".dynsym" | Dynstr -> ".dynstr" | Hash -> ".hash"
    | Rela_dyn -> ".rela.dyn" | Rela_plt -> ".rela.plt" | Plt -> ".plt" | Text -> ".text"
    | Rodata -> ".rodata" | Dynamic -> ".dynamic" | Got -> ".got" | Data -> ".data" | Bss -> ".bss"
    | Symtab -> ".symtab" | Strtab -> ".strtab" | Shstrtab -> ".shstrtab"

  (* the objects' sections, by Assembler's numbers *)
  let of_obj = function 0 -> Text | 1 -> Rodata | 2 -> Data | _ -> Bss

  let obj_index = function
    | Text -> Some Assembler.text | Rodata -> Some Assembler.rodata | Data -> Some Assembler.data
    | Bss -> Some Assembler.bss | _ -> None
end

module Smap = Map.Make (struct type t = Section.t let compare = compare end)

type slot = Place of Section.t | New_page

(* Where everything goes: made by [place], then only read. *)
type layout = {
  addr : int Smap.t;        (* a section's address *)
  size : int Smap.t;        (* a section's size *)
  out : Bytes.t array;      (* by object section: the objects' bytes, concatenated *)
  part : int array array;   (* [part.(i).(s)]: where object i's section s starts in [out.(s)] *)
}

let out lay sec = lay.out.(sec)
let part lay = lay.part
let addr_of lay s = Smap.find s lay.addr
let size_of lay s = Smap.find s lay.size

let place (objs : obj array) ~start ?(synth = []) order =
  let mach = machine_of objs in
  let part = Array.map (fun _ -> Array.make 4 0) objs in
  let out = Array.init 4 (fun _ -> Buffer.create 1024) in
  (* object i's part of [sec], after [size] bytes of it, from [start] *)
  let add_part sec start size (i, o) =
    let align = if sec = text then max o.align.(sec) mach.insn_align else o.align.(sec) in
    let size' = round_up size align in
    let pad = size' - size in
    if sec <> bss then begin
      (* .text is padded with no-ops *)
      if sec = text then Buffer.add_string out.(sec) (mach.fill pad)
      else Elfbuf.zeros out.(sec) pad;
      Buffer.add_bytes out.(sec) o.sections.(sec)
    end;
    part.(i).(sec) <- start + size';
    size' + Assembler.size o sec
  in
  let step (cur, addr, size) = function
    | New_page -> (round_up cur mach.page + (cur mod mach.page), addr, size)
    | Place s ->
        let start, sz =
          match List.assoc_opt s synth with
          | Some (sz, al) -> (round_up cur al, sz)
          | None ->
              let sec = Option.get (Section.obj_index s) in
              let least = if sec <> text then 8 else mach.code_align in
              let al = Array.fold_left (fun m o -> max m o.align.(sec)) least objs in
              let start = round_up cur al in
              (start, Seq.fold_left (add_part sec start) 0 (Array.to_seqi objs))
        in
        (start + sz, Smap.add s start addr, Smap.add s sz size)
  in
  let _, addr, size = List.fold_left step (start, Smap.empty, Smap.empty) order in
  { addr; size; out = Array.map Buffer.to_bytes out; part }

module Ordered = struct
  type 'a t = { values : (string, 'a) Hashtbl.t; mutable keys : string list (* newest first *) }

  let create () = { values = Hashtbl.create 64; keys = [] }
  let mem t k = Hashtbl.mem t.values k
  let find t k = Hashtbl.find t.values k
  let length t = Hashtbl.length t.values

  let replace t k v =
    if not (mem t k) then t.keys <- k :: t.keys;
    Hashtbl.replace t.values k v

  let keys t = List.rev t.keys
  let to_list t = List.rev_map (fun k -> (k, find t k)) t.keys
end

let is_local_label name = String.length name >= 2 && String.sub name 0 2 = ".L"

let symbols (objs : obj array) (part : int array array) =
  let exported = Hashtbl.create 64 in
  let table = Ordered.create () in
  Array.iteri (fun i o ->
      Array.iter (fun s ->
          let a = part.(i).(s.sec) + s.off in
          if is_global o s.name then begin
            if Hashtbl.mem exported s.name then fail "symbol %s is defined in two objects" s.name;
            Hashtbl.replace exported s.name a;
            Ordered.replace table s.name a
          end else if not (is_local_label s.name) then
            let name =
              if Ordered.mem table s.name then Printf.sprintf "%s.%d" s.name i else s.name
            in
            Ordered.replace table name a)
        o.symbols;
      List.iter
        (fun g -> if find_symbol o g = None then fail ".globl %s is not defined" g)
        (List.sort compare o.globals))
    objs;
  (exported, Ordered.to_list table)

let lookup (objs : obj array) part exported i name =
  match find_symbol objs.(i) name with
  | Some s -> Some (part.(i).(s.sec) + s.off)
  | None -> Hashtbl.find_opt exported name

let patch buf ~at kind ~place ~target sym =
  let off = target - place in
  try
    match kind with
    | Branch ->
        let w = Elfbuf.get_u32 buf at in
        Elfbuf.put_u32 buf at ((w land 0x01FFF07F) lor Isa.b_type ~op:0 ~f3:0 ~rs1:0 ~rs2:0 off)
    | Jal ->
        let w = Elfbuf.get_u32 buf at in
        Elfbuf.put_u32 buf at ((w land 0xFFF) lor Isa.j_type ~op:0 ~rd:0 off)
    | Call | Pcrel ->
        let hi, lo = Isa.hi_lo off in
        let w1 = Elfbuf.get_u32 buf at and w2 = Elfbuf.get_u32 buf (at + 4) in
        Elfbuf.put_u32 buf at ((w1 land 0xFFF) lor (hi lsl 12));
        Elfbuf.put_u32 buf (at + 4) ((w2 land 0xFFFFF) lor ((lo land 0xFFF) lsl 20))
    | Abs64 -> Elfbuf.put_u64 buf at target
    | Pc8 | Pc32 -> X64.patch buf at kind off
    | Jump26 | Condbr19 | Adr_page | Add_lo12 | Ldst64_lo12 -> A64.patch buf at kind ~place ~target
  with Isa.Encode_error e | Insn.Bad e -> fail "%s is out of reach from 0x%x: %s" sym place e

(* the address of an object's reference, and where it is in [lay.out] *)
let place_of lay i (r : reloc) =
  let p = lay.part.(i).(r.sec) + r.off in
  (p, p - addr_of lay (Section.of_obj r.sec))

(* A linked program before it is written: made by [layout_and_relocate]. *)
type image = {
  entry : int;                       (* the address of the entry symbol *)
  lay : layout;
  table : (string * int) list;       (* every symbol for the symbol table *)
  mach : machine;
}

let layout_and_relocate ?(entry = "_start") objs =
  let objs = Array.of_list objs in
  let text_off = (64 + (2 * 56) + 15) land lnot 15 in
  let mach = machine_of objs in
  let lay =
    place objs ~start:(mach.base + text_off)
      [ Place Text; Place Rodata; New_page; Place Data; Place Bss ]
  in
  let exported, table = symbols objs lay.part in
  Array.iteri (fun i o ->
      Array.iter (fun (r : reloc) ->
          if r.sec = bss then fail "relocation in .bss";
          match lookup objs lay.part exported i r.sym with
          | None -> fail "undefined symbol %s" r.sym
          | Some target ->
              let place, at = place_of lay i r in
              patch lay.out.(r.sec) ~at r.kind ~place ~target:(target + r.addend) r.sym)
        o.relocs)
    objs;
  match Hashtbl.find_opt exported entry with
  | None -> fail "no entry point: %s is not exported" entry
  | Some e -> { entry = e; lay; table; mach }

(* Writing the ELF executable: headers, sections and the symbol table. *)

let sht_progbits = 1 and sht_symtab = 2 and sht_strtab = 3 and sht_nobits = 8
let shf_write = 1 and shf_alloc = 2 and shf_execinstr = 4

let by_address table = List.stable_sort (fun (_, a) (_, b) -> compare a b) table

(* The section headers' order: 0 is the null header. *)
let static_sections = Section.[ Text; Rodata; Data; Bss; Symtab; Strtab; Shstrtab ]

let section_index s =
  let rec go k = function x :: r -> if x = s then k else go (k + 1) r | [] -> raise Not_found in
  go 1 static_sections

(* The loaded file image: text and rodata, then data on its own page. *)
let file_body lay (off : Section.t -> int) =
  let ro = lay.out.(rodata) and dat = lay.out.(data) in
  let length = max (off Data + Bytes.length dat) (off Rodata + Bytes.length ro) in
  let body = Bytes.make length '\000' in
  List.iter (fun (s, b) -> Bytes.blit b 0 body (off s) (Bytes.length b))
    [ Text, lay.out.(text); Rodata, ro; Data, dat ];
  body

(* Every symbol as a global entry in the section holding its address. *)
let static_symtab im =
  let ad = addr_of im.lay in
  let section_of a =
    section_index
      Section.(if a >= ad Bss then Bss else if a >= ad Data then Data
               else if a >= ad Rodata then Rodata else Text)
  in
  let strtab = Elfbuf.strtab () in
  let symtab = Elfbuf.create () in
  Elfbuf.zeros symtab 24;
  List.iter (fun (name, a) ->
      let n = Elfbuf.add_str strtab name in
      Elfbuf.sym symtab ~name:n ~info:(1 lsl 4) ~other:0 ~shndx:(section_of a) ~value:a ~size:0)
    (by_address im.table);
  (symtab, strtab)

(* Where the non-loaded tables landed in the file. *)
type table_offsets = { symtab_off : int; strtab_off : int; shstr_off : int }

(* One header per section, in [static_sections] order after the null header. *)
let static_section_headers blob im ~(names : (Section.t * int) list) ~symtab ~strtab ~shstr
    offsets =
  let lay = im.lay in
  let ad = addr_of lay in
  let off s = ad s - im.mach.base in
  let size_out sec = Bytes.length lay.out.(sec) in
  let shdr s = Elfbuf.shdr blob ~name:(List.assoc s names) in
  let a_ = shf_alloc and w_ = shf_write and x_ = shf_execinstr in
  shdr Text ~typ:sht_progbits ~flags:(a_ lor x_) ~addr:(ad Text) ~offset:(off Text)
    ~size:(size_out text) ~align:im.mach.code_align ();
  shdr Rodata ~typ:sht_progbits ~flags:a_ ~addr:(ad Rodata) ~offset:(off Rodata)
    ~size:(size_out rodata) ~align:8 ();
  shdr Data ~typ:sht_progbits ~flags:(a_ lor w_) ~addr:(ad Data) ~offset:(off Data)
    ~size:(size_out data) ~align:8 ();
  shdr Bss ~typ:sht_nobits ~flags:(a_ lor w_) ~addr:(ad Bss) ~offset:(off Data + size_out data)
    ~size:(size_of lay Bss) ~align:8 ();
  shdr Symtab ~typ:sht_symtab ~flags:0 ~addr:0 ~offset:offsets.symtab_off
    ~size:(Elfbuf.length symtab) ~link:(section_index Strtab) ~info:1 ~align:8 ~entsize:24 ();
  shdr Strtab ~typ:sht_strtab ~flags:0 ~addr:0 ~offset:offsets.strtab_off
    ~size:(String.length (Elfbuf.contents strtab)) ();
  shdr Shstrtab ~typ:sht_strtab ~flags:0 ~addr:0 ~offset:offsets.shstr_off
    ~size:(String.length (Elfbuf.contents shstr)) ()

(* The ELF header and two PT_LOAD segments: r-x for text+rodata, rw- for data+bss. *)
let static_headers im ~shoff =
  let lay = im.lay and mach = im.mach in
  let ad = addr_of lay in
  let off s = ad s - mach.base in
  let ro_size = Bytes.length lay.out.(rodata) and data_size = Bytes.length lay.out.(data) in
  let hdr = Elfbuf.create () in
  Elfbuf.ehdr ~em:mach.elf_machine hdr ~typ:2 ~entry:im.entry ~phoff:64 ~shoff ~phnum:2
    ~shnum:(List.length static_sections + 1) ~shstrndx:(section_index Shstrtab);
  let rx_size = off Rodata + ro_size in
  let rw_mem = ad Bss + size_of lay Bss - ad Data in
  Elfbuf.phdr hdr ~typ:1 ~flags:5 ~offset:0 ~vaddr:mach.base ~filesz:rx_size ~memsz:rx_size
    ~align:mach.page;
  Elfbuf.phdr hdr ~typ:1 ~flags:6 ~offset:(off Data) ~vaddr:(ad Data) ~filesz:data_size
    ~memsz:rw_mem ~align:mach.page;
  hdr

(* File layout: body, symtab, strtab, shstrtab, section headers; ELF headers go over the start. *)
let write_elf im =
  let off s = addr_of im.lay s - im.mach.base in
  let body = file_body im.lay off in
  let symtab, strtab = static_symtab im in
  let blob = Elfbuf.create () in
  Buffer.add_bytes blob body;
  Elfbuf.align blob 8;
  let symtab_off = Elfbuf.length blob in
  Buffer.add_buffer blob symtab;
  let strtab_off = Elfbuf.length blob in
  Elfbuf.bytes blob (Elfbuf.contents strtab);
  let shstr = Elfbuf.strtab () in
  let names = List.map (fun s -> (s, Elfbuf.add_str shstr (Section.name s))) static_sections in
  let shstr_off = Elfbuf.length blob in
  Elfbuf.bytes blob (Elfbuf.contents shstr);
  Elfbuf.align blob 8;
  let shoff = Elfbuf.length blob in
  Elfbuf.zeros blob 64;
  static_section_headers blob im ~names ~symtab ~strtab ~shstr
    { symtab_off; strtab_off; shstr_off };
  let hdr = static_headers im ~shoff in
  let res = Buffer.to_bytes blob in
  Elfbuf.blit_string res 0 (Buffer.contents hdr);
  Bytes.to_string res

let link_static ?entry objs = write_elf (layout_and_relocate ?entry objs)
