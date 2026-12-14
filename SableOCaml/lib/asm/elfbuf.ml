(* Little-endian byte buffers for writing ELF files. *)

type t = Buffer.t

let create () = Buffer.create 4096
let u8 b v = Buffer.add_char b (Char.chr (v land 0xFF))
let u16 b v = u8 b v; u8 b (v lsr 8)
let u32 b v = u16 b (v land 0xFFFF); u16 b ((v lsr 16) land 0xFFFF)
let u64 b v = u32 b (v land 0xFFFF_FFFF); u32 b ((v lsr 32) land 0xFFFF_FFFF)
let i64 b (v : int64) = Buffer.add_int64_le b v
let bytes b s = Buffer.add_string b s
let zeros b n = if n > 0 then Buffer.add_string b (String.make n '\000')
let pad_to b n = zeros b (n - Buffer.length b)
let align b a = pad_to b ((Buffer.length b + a - 1) / a * a)
let length = Buffer.length

let put_u32 (by : Bytes.t) off v = Bytes.set_int32_le by off (Int32.of_int (v land 0xFFFF_FFFF))
let get_u32 (by : Bytes.t) off = Int32.to_int (Bytes.get_int32_le by off) land 0xFFFF_FFFF
let put_u64 (by : Bytes.t) off v = Bytes.set_int64_le by off (Int64.of_int v)
let blit_string (by : Bytes.t) off s = Bytes.blit_string s 0 by off (String.length s)

(* symbol: name, info, other, shndx, value, size *)
let sym b ~name ~info ~other ~shndx ~value ~size =
  u32 b name; u8 b info; u8 b other; u16 b shndx; u64 b value; u64 b size

(* section header *)
let shdr b ~name ~typ ~flags ~addr ~offset ~size ?(link = 0) ?(info = 0) ?(align = 1) ?(entsize = 0) () =
  u32 b name; u32 b typ; u64 b flags; u64 b addr; u64 b offset; u64 b size;
  u32 b link; u32 b info; u64 b align; u64 b entsize

(* program header *)
let phdr b ~typ ~flags ~offset ~vaddr ~filesz ~memsz ~align =
  u32 b typ; u32 b flags; u64 b offset; u64 b vaddr; u64 b vaddr; u64 b filesz; u64 b memsz; u64 b align

(* ELF header (64 bytes) *)
let ehdr b ~typ ~entry ~phoff ~shoff ~phnum ~shnum ~shstrndx =
  bytes b "\x7fELF\x02\x01\x01\x00"; zeros b 8;
  u16 b typ; u16 b 243; u32 b 1; u64 b entry; u64 b phoff; u64 b shoff; u32 b 0;
  u16 b 64; u16 b 56; u16 b phnum; u16 b 64; u16 b shnum; u16 b shstrndx

(* a string table that hands out offsets *)
type strtab = { sb : Buffer.t; seen : (string, int) Hashtbl.t }

let strtab () = let sb = Buffer.create 256 in Buffer.add_char sb '\000'; { sb; seen = Hashtbl.create 64 }

(* always appends, as the Python writer does *)
let add_str t s =
  let n = Buffer.length t.sb in
  Buffer.add_string t.sb s; Buffer.add_char t.sb '\000'; n

(* appends once per distinct string *)
let intern t s =
  match Hashtbl.find_opt t.seen s with
  | Some n -> n
  | None -> let n = add_str t s in Hashtbl.replace t.seen s n; n

let contents t = Buffer.contents t.sb
