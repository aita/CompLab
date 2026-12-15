(** The front end as a whole: source text to Quad IR (Sable/sable/driver.py),
    for one program in a string or for a source file and every unit it uses. *)

(** The Quad module of a program, or its diagnostics as Python prints them
    ("line:col: message", one per line, sorted). *)
val compile_string : string -> (Sable_ir.Quad.module_, string) result

(** Python's pathlib spelling of a path: no "." components, no doubled or
    trailing "/". *)
val norm_path : string -> string

val read_file : string -> string

(** One module of a compilation: the program, or one unit. *)
type part = {
  name : string;          (** as declared in its 'program' or 'unit' heading *)
  path : string;
  is_unit : bool;
  uses : string list;     (** the units it uses (a unit: its interface's), in order *)
  info : Semant.info;
  lowered : Lower.lowered;
}

(** Every module of a source file: its own first, then each unit after the
    units it uses (Python's order); or the diagnostics as Python prints them,
    "path:line:col: message". With [full] false (sablec -c) the units used are
    read up to "implementation" only and the file's own part alone is returned. *)
val compile_program_ex : ?full:bool -> search:string list -> string -> (part list, string) result

val lowered : part -> Lower.lowered

(** Each module's name and Quad IR, in [compile_program_ex]'s order. *)
val compile_program : search:string list -> string -> ((string * Sable_ir.Quad.module_) list, string) result

(** The labels a module makes .globl (a unit's interface and U$.init), in
    Python's order; empty for the program. *)
val exports : part -> string list

(** One module from several, for the interpreter (Python's driver.merge):
    frame slots are renumbered past the previous modules'. The input modules
    are changed. *)
val merge : ?main:string -> Sable_ir.Quad.module_ list -> Sable_ir.Quad.module_
