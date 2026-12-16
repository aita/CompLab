(** Which temps hold reals (Sable/sable/fclass.py). *)

(** The temps of the function that go in floating-point registers. *)
val real_temps : Quad.function_ -> (string * Quad.fsig) list -> (Quad.temp, unit) Hashtbl.t

(** [Quad.show_function] with the module's fsig (Python's [show_function(f, fsig)]). *)
val show_function : ?fsig:(string * Quad.fsig) list -> Quad.function_ -> string
