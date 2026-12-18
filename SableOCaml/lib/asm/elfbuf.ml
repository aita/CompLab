(* Little-endian byte buffers for writing ELF files.

   Python counterpart: (the struct.pack calls of sable/asm/linker.py).
   Book: Sable/doc/13-asm.md. *)

type t = Buffer.t

let create () = Buffer.create 4096
let u8 b v = Buffer.add_uint8 b (v land 0xFF)
let u16 b v = Buffer.add_uint16_le b (v land 0xFFFF)
let u32 b v = Buffer.add_int32_le b (Int32.of_int (v land 0xFFFF_FFFF))
(* the 63 bits of an OCaml int, zero-extended (a negative int's top bit is 0) *)
let u64 b v = u32 b v; u32 b ((v lsr 32) land 0xFFFF_FFFF)
let bytes = Buffer.add_string
let zeros b n = if n > 0 then Buffer.add_string b (String.make n '\000')
let align b a = zeros b ((Buffer.length b + a - 1) / a * a - Buffer.length b)
let length = Buffer.length

let put_u32 by off v = Bytes.set_int32_le by off (Int32.of_int (v land 0xFFFF_FFFF))
let get_u32 by off = Int32.to_int (Bytes.get_int32_le by off) land 0xFFFF_FFFF
let put_u64 by off v = Bytes.set_int64_le by off (Int64.of_int v)
let blit_string by off s = Bytes.blit_string s 0 by off (String.length s)

let em_riscv = 243

let sym b ~name ~info ~other ~shndx ~value ~size =
  u32 b name; u8 b info; u8 b other; u16 b shndx; u64 b value; u64 b size

let shdr b ~name ~typ ~flags ~addr ~offset ~size ?(link = 0) ?(info = 0) ?(align = 1)
    ?(entsize = 0) () =
  u32 b name; u32 b typ; u64 b flags; u64 b addr; u64 b offset; u64 b size;
  u32 b link; u32 b info; u64 b align; u64 b entsize

(* p_paddr is p_vaddr *)
let phdr b ~typ ~flags ~offset ~vaddr ~filesz ~memsz ~align =
  u32 b typ; u32 b flags; u64 b offset; u64 b vaddr; u64 b vaddr; u64 b filesz; u64 b memsz;
  u64 b align

let ehdr ?(em = em_riscv) b ~typ ~entry ~phoff ~shoff ~phnum ~shnum ~shstrndx =
  bytes b "\x7fELF\x02\x01\x01\x00"; zeros b 8;
  u16 b typ; u16 b em; u32 b 1; u64 b entry; u64 b phoff; u64 b shoff; u32 b 0;
  u16 b 64; u16 b 56; u16 b phnum; u16 b 64; u16 b shnum; u16 b shstrndx

(* A string table being built: made empty (just the leading NUL) by [strtab], appended to by
   [add_str] and [intern]. *)
type strtab = {
  bytes : Buffer.t;                  (* the table's bytes: each string NUL-terminated *)
  seen : (string, int) Hashtbl.t;    (* string -> its offset, for [intern] *)
}

let strtab () =
  let bytes = Buffer.create 256 in
  Buffer.add_char bytes '\000';
  { bytes; seen = Hashtbl.create 64 }

let add_str t s =
  let n = Buffer.length t.bytes in
  Buffer.add_string t.bytes s;
  Buffer.add_char t.bytes '\000';
  n

let intern t s =
  match Hashtbl.find_opt t.seen s with
  | Some n -> n
  | None ->
      let n = add_str t s in
      Hashtbl.replace t.seen s n;
      n

let contents t = Buffer.contents t.bytes
