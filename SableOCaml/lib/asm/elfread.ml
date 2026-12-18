(* Reading ELF64 files: enough for the tests and for linking against a
   shared library (its dynamic symbols).

   Python counterpart: (the ELF reading of sable/asm/dynamic.py and the tests).
   Book: Sable/doc/13-asm.md, Sable/doc/15-dynlink.md. *)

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

let ( let* ) = Result.bind

(* [List.init n f] for an [f] that can fail: the first error *)
let init_result n f =
  let rec go i acc =
    if i < 0 then Ok acc
    else
      let* x = f i in
      go (i - 1) (x :: acc)
  in
  go (n - 1) []

(* [List.map f l] for an [f] that can fail: the first error *)
let map_result f l =
  let rec go acc = function
    | [] -> Ok (List.rev acc)
    | x :: rest ->
        let* y = f x in
        go (y :: acc) rest
  in
  go [] l

(* the [n] entries of [size] bytes of a table at [off]: each must be in the file *)
let table s ~off ~n ~size f =
  init_result n (fun i ->
      let o = off + size * i in
      if o >= 0 && o <= String.length s - size then Ok (f o)
      else Error "a table is outside the file")

let of_string s =
  let len = String.length s in
  let* () = if len < 64 || String.sub s 0 4 <> "\x7fELF" then Error "not an ELF file" else Ok () in
  let* () = if u8 s 4 <> 2 || u8 s 5 <> 1 then Error "not ELF64 little-endian" else Ok () in
  let e_phoff = u64 s 32 and e_shoff = u64 s 40 in
  let e_phnum = u16 s 56 and e_shnum = u16 s 60 and e_shstrndx = u16 s 62 in
  let* phdrs =
    table s ~off:e_phoff ~n:e_phnum ~size:56 (fun o ->
        { p_type = u32 s o; p_flags = u32 s (o + 4); p_offset = u64 s (o + 8);
          p_vaddr = u64 s (o + 16); p_filesz = u64 s (o + 32); p_memsz = u64 s (o + 40);
          p_align = u64 s (o + 48) })
  in
  let* raw =
    table s ~off:e_shoff ~n:e_shnum ~size:64 (fun o ->
        { sh_name = ""; sh_type = u32 s (o + 4); sh_flags = u64 s (o + 8); sh_addr = u64 s (o + 16);
          sh_offset = u64 s (o + 24); sh_size = u64 s (o + 32); sh_link = u32 s (o + 40);
          sh_info = u32 s (o + 44); sh_align = u64 s (o + 48); sh_entsize = u64 s (o + 56) },
        u32 s o)
  in
  let shstr_off = if e_shnum > e_shstrndx then (fst (List.nth raw e_shstrndx)).sh_offset else 0 in
  let* shdrs =
    map_result (fun (sh, name) ->
        let o = shstr_off + name in
        if o >= 0 && o <= len then Ok { sh with sh_name = cstring s o }
        else Error "a section name is outside the file") raw
  in
  Ok { file = s; e_type = u16 s 16; e_machine = u16 s 18; e_entry = u64 s 24; phdrs; shdrs }

let parse s = match of_string s with Ok t -> t | Error m -> raise (Bad_elf m)

let section t name = List.find_opt (fun sh -> sh.sh_name = name) t.shdrs

let section_data t sh = String.sub t.file sh.sh_offset (if sh.sh_type = 8 then 0 else sh.sh_size)

let symbols_of t sh =
  let strs = List.nth t.shdrs sh.sh_link in
  List.init (sh.sh_size / 24) (fun i ->
      let o = sh.sh_offset + 24 * i in
      { st_name = cstring t.file (strs.sh_offset + u32 t.file o); st_info = u8 t.file (o + 4);
        st_shndx = u16 t.file (o + 6); st_value = u64 t.file (o + 8);
        st_size = u64 t.file (o + 16) })

let symbols t name = Option.fold ~none:[] ~some:(symbols_of t) (section t name)
let symtab t = symbols t ".symtab"
let dynsym t = symbols t ".dynsym"

let relas_of t sh =
  List.init (sh.sh_size / 24) (fun i ->
      let o = sh.sh_offset + 24 * i in
      let info = u64 t.file (o + 8) in
      { r_offset = u64 t.file o; r_type = info land 0xFFFF_FFFF; r_sym = info lsr 32;
        r_addend = u64 t.file (o + 16) })

let relas t name = Option.fold ~none:[] ~some:(relas_of t) (section t name)

let offset_of_addr t a =
  List.find_map (fun p ->
      if p.p_type = 1 && a >= p.p_vaddr && a < p.p_vaddr + p.p_filesz then
        Some (a - p.p_vaddr + p.p_offset)
      else None) t.phdrs

let read_word t a =
  match offset_of_addr t a with
  | Some o -> u32 t.file o
  | None -> raise (Bad_elf "address not in the file")
