(** The resource and performance report of design §8, one Markdown row per
    design: states, cycles, II, units (adders, multipliers, dividers,
    comparators: shared units plus inline operators wider than one bit),
    registers (count and bits), multiplexers (inputs that see two or more
    different sources over the states, and their total number of sources),
    local memories, yosys cells (when measured) and whether the simulation
    agreed with the reference interpreter. *)

(** One row. *)
type row = {
  example : string;
  directives : string;
  states : int;
  cycles : int list;
  ii : string;
  adders : int;
  muls : int;
  divs : int;
  cmps : int;
  regs : int;
  reg_bits : int;
  muxes : int;
  mux_inputs : int;
  rams : int;
  ram_bits : int;
  cells : int option;
  ok : bool;
}

(** The static part of a row (no cycles, no agreement, no cells). *)
val measure : example:string -> directives:string -> Compile.hw -> row

(** The table header, in Japanese as in the book. *)
val header : string

(** A row as a Markdown table line. *)
val line : row -> string
