(* Reading ELF64 files: enough for the tests and for linking against a
   shared library (its dynamic symbols). *)

type phdr = { p_type : int; p_flags : int; p_offset : int; p_vaddr : int; p_filesz : int;
              p_memsz : int; p_align : int }

type shdr = { sh_name : string; sh_type : int; sh_flags : int; sh_addr : int; sh_offset : int;
              sh_size : int; sh_link : int; sh_info : int; sh_align : int; sh_entsize : int }

type sym = { st_name : string; st_info : int; st_shndx : int; st_value : int; st_size : int }

type rela = { r_offset : int; r_type : int; r_sym : int; r_addend : int }

type t = {
  file : string;
  e_type : int;
  e_machine : int;
  e_entry : int;
  phdrs : phdr list;
  shdrs : shdr list;
}

exception Bad_elf of string

let u8 s o = Char.code s.[o]
let u16 s o = String.get_uint16_le s o
let u32 s o = Int32.to_int (String.get_int32_le s o) land 0xFFFF_FFFF
let u64 s o = Int64.to_int (String.get_int64_le s o)

let cstring s o =
  match String.index_from_opt s o '\000' with
  | Some e -> String.sub s o (e - o)
  | None -> String.sub s o (String.length s - o)

let parse (s : string) : t =
  if String.length s < 64 || String.sub s 0 4 <> "\x7fELF" then raise (Bad_elf "not an ELF file");
  if u8 s 4 <> 2 || u8 s 5 <> 1 then raise (Bad_elf "not ELF64 little-endian");
  let e_phoff = u64 s 32 and e_shoff = u64 s 40 in
  let e_phnum = u16 s 56 and e_shnum = u16 s 60 and e_shstrndx = u16 s 62 in
  let phdrs = List.init e_phnum (fun i ->
      let o = e_phoff + 56 * i in
      { p_type = u32 s o; p_flags = u32 s (o + 4); p_offset = u64 s (o + 8); p_vaddr = u64 s (o + 16);
        p_filesz = u64 s (o + 32); p_memsz = u64 s (o + 40); p_align = u64 s (o + 48) }) in
  let raw = List.init e_shnum (fun i ->
      let o = e_shoff + 64 * i in
      (u32 s o, u32 s (o + 4), u64 s (o + 8), u64 s (o + 16), u64 s (o + 24), u64 s (o + 32),
       u32 s (o + 40), u32 s (o + 44), u64 s (o + 48), u64 s (o + 56))) in
  let shstr_off = if e_shnum > e_shstrndx then
      (let (_, _, _, _, off, _, _, _, _, _) = List.nth raw e_shstrndx in off) else 0 in
  let shdrs = List.map (fun (n, ty, fl, ad, off, sz, ln, inf, al, es) ->
      { sh_name = (if e_shnum > 0 then cstring s (shstr_off + n) else ""); sh_type = ty; sh_flags = fl;
        sh_addr = ad; sh_offset = off; sh_size = sz; sh_link = ln; sh_info = inf; sh_align = al;
        sh_entsize = es }) raw in
  { file = s; e_type = u16 s 16; e_machine = u16 s 18; e_entry = u64 s 24; phdrs; shdrs }

let section t name = List.find_opt (fun sh -> sh.sh_name = name) t.shdrs

let section_data t sh = String.sub t.file sh.sh_offset (if sh.sh_type = 8 then 0 else sh.sh_size)

let symbols_of t sh =
  let strs = List.nth t.shdrs sh.sh_link in
  List.init (sh.sh_size / 24) (fun i ->
      let o = sh.sh_offset + 24 * i in
      { st_name = cstring t.file (strs.sh_offset + u32 t.file o); st_info = u8 t.file (o + 4);
        st_shndx = u16 t.file (o + 6); st_value = u64 t.file (o + 8); st_size = u64 t.file (o + 16) })

let symtab t = match section t ".symtab" with Some sh -> symbols_of t sh | None -> []
let dynsym t = match section t ".dynsym" with Some sh -> symbols_of t sh | None -> []

let relas_of t sh =
  List.init (sh.sh_size / 24) (fun i ->
      let o = sh.sh_offset + 24 * i in
      let info = u64 t.file (o + 8) in
      { r_offset = u64 t.file o; r_type = info land 0xFFFF_FFFF; r_sym = info lsr 32;
        r_addend = u64 t.file (o + 16) })

let relas t name = match section t name with Some sh -> relas_of t sh | None -> []

(* the dynamic entries, read through PT_DYNAMIC *)
let dynamic t =
  match List.find_opt (fun p -> p.p_type = 2) t.phdrs with
  | None -> []
  | Some p ->
      let rec go o acc =
        if o + 16 > p.p_offset + p.p_filesz then List.rev acc
        else
          let tag = u64 t.file o and v = u64 t.file (o + 8) in
          if tag = 0 then List.rev acc else go (o + 16) ((tag, v) :: acc)
      in
      go p.p_offset []

(* the file offset of a virtual address, through the PT_LOAD segments *)
let offset_of_addr t a =
  List.find_map (fun p ->
      if p.p_type = 1 && a >= p.p_vaddr && a < p.p_vaddr + p.p_filesz then Some (a - p.p_vaddr + p.p_offset)
      else None) t.phdrs

let read_word t a =
  match offset_of_addr t a with Some o -> u32 t.file o | None -> raise (Bad_elf "address not in the file")
