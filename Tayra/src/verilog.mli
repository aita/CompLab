(** The Verilog-2001 writer: one module for the top-level function, plus the
    library modules it instantiates ([tayra_mul], a pipelined multiplier,
    and [tayra_div], a restoring divider with a fixed latency).

    The module has the interface of design §6: [clk], [rst] (synchronous,
    active high), [start], [done], [idle], [result], one input per scalar
    argument (read when [start] is high), an [addr]/[ce]/[we]/[d]/[q] port
    per external memory port, and [data]/[valid]/[ready] per stream.

    The style is two processes: [always @(posedge clk)] updates the state
    and the registers; [always @*] selects the inputs of units and the
    memory and stream signals for the current state. Every combinational
    node of the FSMD is one named wire of explicit width. When a stream
    handshake is pending, [en] is low and nothing changes. *)

(** The text of the design (the module and the library). *)
val design : Fsmd.t -> string

(** The Verilog name of a source name: itself, unless it is a Verilog
    keyword or could clash with a generated name ([t_...]). *)
val ident : string -> string

(** The names of a memory port's signals: (addr, ce, we, d, q). *)
val port_names : Cdfg.mem -> int -> string * string * string * string * string

(** Whether some state reads the memory (a write-only external memory has
    no read-data port). *)
val reads : Fsmd.t -> Cdfg.mem -> bool

(** The address width of a memory. *)
val addr_width : Cdfg.mem -> int
