(* The static linker: relocatable objects to a static ELF64 RISC-V executable.

   1. Layout. The sections of the same name from every object are laid end to
      end, each object's part aligned as that object asked. .text and .rodata
      go in one read-and-execute segment, .data and .bss in one read-write
      segment that starts on a new page (at the same offset within it).
   2. Symbols. A label is local to its object unless .globl exports it. A
      reference is looked up in its own object first, then among the exported
      symbols of all objects.
   3. Relocation. Each reference is filled in with the distance from the
      instruction to the symbol, and its range is checked.

   [place], [symbols], [lookup] and [patch] are shared with the dynamic
   linker (dynamic.ml). *)

open Assembler

exception Link_error of string

let base = 0x10000
let page = 0x1000

let fail fmt = Printf.ksprintf (fun s -> raise (Link_error s)) fmt

let round_up v a = (v + a - 1) / a * a

(* in a section order: the writable segment starts here, on the next page *)
let new_page = "|"

type layout = {
  addr : (string, int) Hashtbl.t;         (* every section -> start address *)
  size : (string, int) Hashtbl.t;         (* every section -> size *)
  out : Bytes.t array;                    (* the objects' sections, concatenated (no .bss) *)
  part : int array array;                 (* object i's part of section s starts at part.(i).(s) *)
}

let addr_of lay s = Hashtbl.find lay.addr s
let size_of lay s = Hashtbl.find lay.size s

(* Lay the sections out from [start] in [order]. A section in [synth] is one
   the linker makes itself (size, alignment); the others are the objects'
   parts, end to end. *)
let place (objs : obj array) start (order : string list) (synth : (string * (int * int)) list) : layout =
  let part = Array.map (fun _ -> Array.make 4 0) objs in
  let out = Array.init 4 (fun _ -> Buffer.create 1024) in
  let addr = Hashtbl.create 16 and sizes = Hashtbl.create 16 in
  let cur = ref start in
  List.iter (fun name ->
      if name = new_page then cur := round_up !cur page + (!cur mod page)
      else begin
        match List.assoc_opt name synth with
        | Some (sz, al) ->
            cur := round_up !cur al;
            Hashtbl.replace addr name !cur;
            Hashtbl.replace sizes name sz;
            cur := !cur + sz
        | None ->
            let sec = Option.get (section_index name) in
            let al = Array.fold_left (fun m o -> max m o.align.(sec)) (if sec <> text then 8 else 4) objs in
            cur := round_up !cur al;
            Hashtbl.replace addr name !cur;
            let size = ref 0 in
            Array.iteri (fun i o ->
                let a = o.align.(sec) in
                let pad = ((- !size) mod a + a) mod a in
                size := !size + pad;
                if sec <> bss then begin
                  if sec <> text then Elfbuf.zeros out.(sec) pad
                  else for _ = 1 to pad / 4 do Buffer.add_string out.(sec) "\x13\x00\x00\x00" done;
                  Buffer.add_bytes out.(sec) o.sections.(sec)
                end;
                part.(i).(sec) <- !cur + !size;
                size := !size + Assembler.size o sec) objs;
            Hashtbl.replace sizes name !size;
            cur := !cur + !size
      end) order;
  { addr; size = sizes; out = Array.map Buffer.to_bytes out; part }

(* An insertion-ordered table: a name keeps its first position. *)
module Otable = struct
  type t = { pos : (string, int) Hashtbl.t; mutable items : (string * int) array; mutable n : int }
  let create () = { pos = Hashtbl.create 64; items = Array.make 64 ("", 0); n = 0 }
  let mem t k = Hashtbl.mem t.pos k
  let set t k v =
    match Hashtbl.find_opt t.pos k with
    | Some i -> t.items.(i) <- (k, v)
    | None ->
        if t.n = Array.length t.items then begin
          let a = Array.make (2 * t.n) ("", 0) in
          Array.blit t.items 0 a 0 t.n; t.items <- a
        end;
        t.items.(t.n) <- (k, v); Hashtbl.replace t.pos k t.n; t.n <- t.n + 1
  let to_list t = Array.to_list (Array.sub t.items 0 t.n)
end

let is_local_label name = String.length name >= 2 && String.sub name 0 2 = ".L"

(* The exported symbols, and every symbol for the symbol table (locals made
   unique), in the order the Python linker's dict has them. *)
let symbols (objs : obj array) (part : int array array) =
  let exported = Hashtbl.create 64 in
  let table = Otable.create () in
  Array.iteri (fun i o ->
      Array.iter (fun s ->
          let a = part.(i).(s.ssec) + s.soff in
          if is_global o s.sname then begin
            if Hashtbl.mem exported s.sname then fail "symbol %s is defined in two objects" s.sname;
            Hashtbl.replace exported s.sname a;
            Otable.set table s.sname a
          end else if not (is_local_label s.sname) then
            Otable.set table (if Otable.mem table s.sname then Printf.sprintf "%s.%d" s.sname i else s.sname) a)
        o.symbols;
      List.iter (fun g -> if find_symbol o g = None then fail ".globl %s is not defined" g) o.globals)
    objs;
  (exported, Otable.to_list table)

(* Where [name], referred to from object i, is: its own label, or another object's export. *)
let lookup (objs : obj array) part exported i name =
  match find_symbol objs.(i) name with
  | Some s -> Some (part.(i).(s.ssec) + s.soff)
  | None -> Hashtbl.find_opt exported name

(* Fill in one reference at buf[at] (address [place]) to the address [target]. *)
let patch (buf : Bytes.t) at kind place target sym =
  let off = target - place in
  try
    match kind with
    | BRANCH ->
        let w = Elfbuf.get_u32 buf at in
        Elfbuf.put_u32 buf at ((w land 0x01FFF07F) lor Isa.b_type 0 0 0 0 off)
    | JAL ->
        let w = Elfbuf.get_u32 buf at in
        Elfbuf.put_u32 buf at ((w land 0xFFF) lor Isa.j_type 0 0 off)
    | CALL | PCREL ->
        let hi, lo = Isa.hi_lo off in
        let w1 = Elfbuf.get_u32 buf at and w2 = Elfbuf.get_u32 buf (at + 4) in
        Elfbuf.put_u32 buf at ((w1 land 0xFFF) lor (hi lsl 12));
        Elfbuf.put_u32 buf (at + 4) ((w2 land 0xFFFFF) lor ((lo land 0xFFF) lsl 20))
    | ABS64 -> Elfbuf.put_u64 buf at target
  with Isa.Encode_error e -> fail "%s is out of reach from 0x%x: %s" sym place e

type image = {
  entry : int;
  lay : layout;
  table : (string * int) list;       (* every symbol for the symbol table *)
}

let layout_and_relocate ?(entry = "_start") (objs : obj list) : image =
  let objs = Array.of_list objs in
  let text_off = (64 + 2 * 56 + 15) land (lnot 15) in
  let lay = place objs (base + text_off) [ ".text"; ".rodata"; new_page; ".data"; ".bss" ] [] in
  let exported, table = symbols objs lay.part in
  Array.iteri (fun i o ->
      Array.iter (fun r ->
          if r.rsec = bss then fail "relocation in .bss";
          match lookup objs lay.part exported i r.sym with
          | None -> fail "undefined symbol %s" r.sym
          | Some target ->
              let p = lay.part.(i).(r.rsec) + r.roff in
              patch lay.out.(r.rsec) (p - addr_of lay section_names.(r.rsec)) r.kind p (target + r.addend) r.sym)
        o.relocs) objs;
  match Hashtbl.find_opt exported entry with
  | None -> fail "no entry point: %s is not exported" entry
  | Some e -> { entry = e; lay; table }

(* ---------------------------------------------------------------- ELF *)

let write_elf (im : image) : string =
  let lay = im.lay in
  let ad s = addr_of lay s in
  let text_b = lay.out.(text) and ro = lay.out.(rodata) and dat = lay.out.(data) in
  let bss_total = size_of lay ".bss" in
  let off s = ad s - base in
  let end_data = off ".data" + Bytes.length dat in
  let body = Bytes.make (max end_data (off ".rodata" + Bytes.length ro)) '\000' in
  Bytes.blit text_b 0 body (off ".text") (Bytes.length text_b);
  Bytes.blit ro 0 body (off ".rodata") (Bytes.length ro);
  Bytes.blit dat 0 body (off ".data") (Bytes.length dat);
  let shstr = Elfbuf.strtab () in
  let strtab = Elfbuf.strtab () in
  let symtab = Elfbuf.create () in
  Elfbuf.zeros symtab 24;
  let section_of a =
    if a >= ad ".bss" then 4 else if a >= ad ".data" then 3
    else if a >= ad ".rodata" then 2 else 1 in
  let sorted = List.stable_sort (fun (_, a) (_, b) -> compare a b) im.table in
  List.iter (fun (name, a) ->
      let n = Elfbuf.add_str strtab name in
      Elfbuf.sym symtab ~name:n ~info:(1 lsl 4) ~other:0 ~shndx:(section_of a) ~value:a ~size:0)
    sorted;
  let blob = Elfbuf.create () in
  Buffer.add_bytes blob body;
  Elfbuf.align blob 8;
  let symtab_off = Elfbuf.length blob in
  Buffer.add_buffer blob symtab;
  let strtab_off = Elfbuf.length blob in
  Elfbuf.bytes blob (Elfbuf.contents strtab);
  let names = List.map (fun s -> (s, Elfbuf.add_str shstr s))
      [ ".text"; ".rodata"; ".data"; ".bss"; ".symtab"; ".strtab"; ".shstrtab" ] in
  let nm s = List.assoc s names in
  let shstr_off = Elfbuf.length blob in
  Elfbuf.bytes blob (Elfbuf.contents shstr);
  Elfbuf.align blob 8;
  let shoff = Elfbuf.length blob in
  let a_, w_, x_ = 2, 1, 4 in
  Elfbuf.zeros blob 64;
  Elfbuf.shdr blob ~name:(nm ".text") ~typ:1 ~flags:(a_ lor x_) ~addr:(ad ".text") ~offset:(off ".text")
    ~size:(Bytes.length text_b) ~align:4 ();
  Elfbuf.shdr blob ~name:(nm ".rodata") ~typ:1 ~flags:a_ ~addr:(ad ".rodata") ~offset:(off ".rodata")
    ~size:(Bytes.length ro) ~align:8 ();
  Elfbuf.shdr blob ~name:(nm ".data") ~typ:1 ~flags:(a_ lor w_) ~addr:(ad ".data") ~offset:(off ".data")
    ~size:(Bytes.length dat) ~align:8 ();
  Elfbuf.shdr blob ~name:(nm ".bss") ~typ:8 ~flags:(a_ lor w_) ~addr:(ad ".bss")
    ~offset:(off ".data" + Bytes.length dat) ~size:bss_total ~align:8 ();
  Elfbuf.shdr blob ~name:(nm ".symtab") ~typ:2 ~flags:0 ~addr:0 ~offset:symtab_off
    ~size:(Elfbuf.length symtab) ~link:6 ~info:1 ~align:8 ~entsize:24 ();
  Elfbuf.shdr blob ~name:(nm ".strtab") ~typ:3 ~flags:0 ~addr:0 ~offset:strtab_off
    ~size:(String.length (Elfbuf.contents strtab)) ();
  Elfbuf.shdr blob ~name:(nm ".shstrtab") ~typ:3 ~flags:0 ~addr:0 ~offset:shstr_off
    ~size:(String.length (Elfbuf.contents shstr)) ();
  let hdr = Elfbuf.create () in
  Elfbuf.ehdr hdr ~typ:2 ~entry:im.entry ~phoff:64 ~shoff ~phnum:2 ~shnum:8 ~shstrndx:7;
  let rx_size = off ".rodata" + Bytes.length ro in
  let rw_mem = ad ".bss" + bss_total - ad ".data" in
  Elfbuf.phdr hdr ~typ:1 ~flags:5 ~offset:0 ~vaddr:base ~filesz:rx_size ~memsz:rx_size ~align:page;
  Elfbuf.phdr hdr ~typ:1 ~flags:6 ~offset:(off ".data") ~vaddr:(ad ".data") ~filesz:(Bytes.length dat)
    ~memsz:rw_mem ~align:page;
  let res = Buffer.to_bytes blob in
  Bytes.blit_string (Buffer.contents hdr) 0 res 0 (Elfbuf.length hdr);
  Bytes.to_string res

let link_static ?entry objs = write_elf (layout_and_relocate ?entry objs)
