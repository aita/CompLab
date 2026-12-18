(** The static linker, and what the dynamic linker (Dynamic) shares with it:
    the layout of sections, the symbols, the lookup of a reference and the
    patching of one. *)

(** Why the objects cannot be linked. *)
exception Link_error of string

(** The address of a static RISC-V executable (and of a dynamic one). *)
val base : int

(** The page size of a RISC-V executable. *)
val page : int

(** Raises [Link_error] with the formatted text. *)
val fail : ('a, unit, string, 'b) format4 -> 'a

(** The sections of the files the linkers write. *)
module Section : sig
  (** One section, in the order the linkers lay them out. *)
  type t =
    | Interp | Dynsym | Dynstr | Hash | Rela_dyn | Rela_plt | Plt | Text | Rodata
    | Dynamic | Got | Data | Bss | Symtab | Strtab | Shstrtab

  (** ".interp", ... *)
  val name : t -> string

  (** The output section of an object's section (Assembler.text, ...). *)
  val of_obj : int -> t
end

(** {1 Machines} *)

(** What the linker needs to know of a machine. *)
type machine = {
  arch : Sable_ir.Machine.t;
  elf_machine : int;                    (** e_machine *)
  base : int;                 (** the address of the image *)
  page : int;                 (** the page size *)
  code_align : int;            (** .text's least alignment *)
  fill : int -> string;       (** n bytes of padding in .text *)
  insn_align : int;
      (** each object's .text's least alignment: where an instruction can start *)
}

(** RISC-V, AArch64 and x86-64. *)
val machines : machine list

(** The objects' machine; [Link_error] if they differ. *)
val machine_of : Assembler.obj array -> machine

(** {1 Layout} *)

(** An entry of a layout's order: a section, or "the next page, at the same
    offset within it" (where the writable segment starts). *)
type slot = Place of Section.t | New_page

(** Where every section, and every object's part of it, goes. *)
type layout

(** An object section's bytes from every object, concatenated (none for .bss). *)
val out : layout -> int -> Bytes.t

(** Object i's part of section s starts at [(part lay).(i).(s)]. *)
val part : layout -> int array array

(** The address of a section. *)
val addr_of : layout -> Section.t -> int

(** The size of a section. *)
val size_of : layout -> Section.t -> int

(** Lays the sections out from [start] in [order]. A section in [synth] is one
    the linker makes itself (size, alignment); the others are the objects'
    parts, end to end, each aligned as its object asked. *)
val place :
  Assembler.obj array -> start:int -> ?synth:(Section.t * (int * int)) list -> slot list -> layout

(** {1 Symbols} *)

(** A table that keeps the order in which its keys first arrived (a Python dict). *)
module Ordered : sig
  (** A table from strings to ['a]. *)
  type 'a t

  (** An empty table. *)
  val create : unit -> 'a t

  (** Whether the key is there. *)
  val mem : 'a t -> string -> bool

  (** The key's value; [Not_found] without it. *)
  val find : 'a t -> string -> 'a

  (** The number of keys. *)
  val length : 'a t -> int

  (** A new key goes last; a key already there keeps its place. *)
  val replace : 'a t -> string -> 'a -> unit

  (** The keys, in the order they first arrived. *)
  val keys : 'a t -> string list
end

(** The exported symbols, and every symbol for the symbol table (locals made
    unique), in the order the Python linker's dict has them. *)
val symbols :
  Assembler.obj array -> int array array -> (string, int) Hashtbl.t * (string * int) list

(** Sorts a symbol table by address, stably. *)
val by_address : (string * int) list -> (string * int) list

(** Where a symbol, referred to from object i, is: its own label, or another
    object's export. *)
val lookup :
  Assembler.obj array -> int array array -> (string, int) Hashtbl.t -> int -> string -> int option

(** The address of object i's reference, and its offset in [out]. *)
val place_of : layout -> int -> Assembler.reloc -> int * int

(** Fills in one reference at [buf.[at]] (address [place]) to the address
    [target]; [Link_error] when it is out of reach. *)
val patch : Bytes.t -> at:int -> Assembler.kind -> place:int -> target:int -> string -> unit

(** {1 Static linking} *)

(** The objects linked into a static executable that starts at [entry]
    (default _start): the file's bytes. *)
val link_static : ?entry:string -> Assembler.obj list -> string
