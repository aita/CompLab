open Fsmd
module C = Cdfg

let keywords =
  [ "always"; "and"; "assign"; "begin"; "buf"; "case"; "casex"; "casez"; "default"; "defparam";
    "else"; "end"; "endcase"; "endfunction"; "endmodule"; "endtask"; "for"; "forever"; "function";
    "if"; "initial"; "inout"; "input"; "integer"; "localparam"; "module"; "nand"; "negedge"; "nor";
    "not"; "or"; "output"; "parameter"; "posedge"; "real"; "reg"; "repeat"; "signed"; "task";
    "time"; "tri"; "wait"; "while"; "wire"; "xor"; "xnor"; "generate"; "endgenerate"; "genvar";
    "clk"; "rst"; "start"; "done"; "idle"; "result"; "event"; "specify"; "table"; "supply0";
    "supply1"; "wand"; "wor"; "unsigned"; "automatic"; "cell"; "config"; "design"; "library" ]

let ident s =
  if List.mem s keywords || (String.length s >= 2 && String.sub s 0 2 = "t_") then s ^ "_u" else s

let addr_width (m : C.mem) =
  let rec lg n = if 1 lsl n >= m.depth then n else lg (n + 1) in
  max 1 (lg 0)

let port_names (m : C.mem) p =
  let n = ident m.mname in
  let f s = Printf.sprintf "%s_%s%d" n s p in
  (f "addr", f "ce", f "we", f "d", f "q")

let range w = if w = 1 then "" else Printf.sprintf "[%d:0] " (w - 1)

let reads (m : Fsmd.t) (mem : C.mem) =
  mem.kind <> C.Mem_arg
  || Array.exists (fun st -> List.exists (fun (r : Fsmd.mem_req) -> r.mem = mem.mid && r.write =
      None)
                     st.Fsmd.mem_reqs) m.states
let lit w v = Printf.sprintf "%d'd%d" w (Hwops.norm w false v)

(* ---------- names of leaves ---------- *)

let mem_of m k = List.find (fun (x : C.mem) -> x.mid = k) m.func.mems
let stream_of m s = List.find (fun (x : C.stream) -> x.sid = s) m.func.streams
let reg_name r = Printf.sprintf "t_r%d" r
let fu_out u o = Printf.sprintf "t_fu%d_o%d" u o
(* The signals of a memory port: the module's ports for an external memory,
   internal registers ([t_...]) for a local one. *)
let port_sigs (mem : C.mem) p =
  let a, ce, we, d, q = port_names mem p in
  match mem.kind with
  | C.Mem_arg -> (a, ce, we, d, q)
  | _ -> ("t_" ^ a, "t_" ^ ce, "t_" ^ we, "t_" ^ d, "t_" ^ q)

let mem_q m k p = let _, _, _, _, q = port_sigs (mem_of m k) p in q

(* ---------- wires for nodes ---------- *)

type wires = { tbl : (node, string) Hashtbl.t; buf : Buffer.t; m : Fsmd.t }

let rec name w n =
  match n with
  | N_reg r -> reg_name r
  | N_fu (u, o) -> fu_out u o
  | N_mem (k, p) -> mem_q w.m k p
  | N_stream s -> ident (stream_of w.m s).sname ^ "_data"
  | N_param p -> ident (List.nth w.m.func.params p).pname
  | _ -> (
      match Hashtbl.find_opt w.tbl n with
      | Some s -> s
      | None ->
          let e = expr w n in
          let s = Printf.sprintf "t_n%d" (Hashtbl.length w.tbl) in
          Hashtbl.replace w.tbl n s;
          Printf.bprintf w.buf "  wire %s%s = %s;\n" (range (Fsmd.width w.m n)) s e;
          s)

and expr w n =
  let nm = name w in
  match n with
  | N_const (wd, v) -> lit wd v
  | N_bin (op, signed, _, a, b) -> (
      let a = nm a and b = nm b in
      let sg x = if signed then Printf.sprintf "$signed(%s)" x else x in
      match op with
      | C.Add -> a ^ " + " ^ b | C.Sub -> a ^ " - " ^ b | C.Mul -> a ^ " * " ^ b
      | C.And -> a ^ " & " ^ b | C.Or -> a ^ " | " ^ b | C.Xor -> a ^ " ^ " ^ b
      | C.Shl -> a ^ " << " ^ b
      | C.Shr -> if signed then Printf.sprintf "$signed(%s) >>> %s" a b else a ^ " >> " ^ b
      | C.Eq -> a ^ " == " ^ b | C.Ne -> a ^ " != " ^ b
      | C.Lt -> sg a ^ " < " ^ sg b | C.Le -> sg a ^ " <= " ^ sg b
      | C.Div | C.Mod -> failwith "Verilog: inline division")
  | N_not (_, a) -> "~" ^ nm a
  | N_ext (signed, from, to_, a) ->
      let a = nm a in
      if to_ < from then if to_ = 1 then Printf.sprintf "%s[0]" a else Printf.sprintf "%s[%d:0]" a
          (to_ - 1)
      else if signed then Printf.sprintf "{{%d{%s[%d]}}, %s}" (to_ - from) a (from - 1) a
      else Printf.sprintf "{%d'd0, %s}" (to_ - from) a
  | N_mux (_, c, a, b) -> Printf.sprintf "%s ? %s : %s" (nm c) (nm a) (nm b)
  | _ -> nm n

(* ---------- pieces of the module ---------- *)

let state_name m sid = Printf.sprintf "S_%s" (String.map (function '.' -> '_' | c ->
    c) m.states.(sid).label)

let ports m =
  let f = m.func in
  let b = Buffer.create 512 in
  let add fmt = Printf.bprintf b fmt in
  add "  input wire clk,\n  input wire rst,\n  input wire start,\n  output wire done,\n\
    \  output wire idle";
  (match f.ret with Some (w, _) -> add ",\n  output reg %sresult" (range w) | None -> ());
  List.iter (fun (p : C.param) -> add ",\n  input wire %s%s" (range p.pwidth)
      (ident p.pname)) f.params;
  List.iter (fun (mem : C.mem) -> if mem.kind = C.Mem_arg then
      for p = 0 to mem.ports - 1 do
        let a, ce, we, d, q = port_names mem p in
        add ",\n  output reg %s%s,\n  output reg %s" (range (addr_width mem)) a ce;
        if reads m mem then add ",\n  input wire %s%s" (range mem.mwidth) q;
        if mem.written then add ",\n  output reg %s,\n  output reg %s%s" we (range mem.mwidth) d
      done) f.mems;
  List.iter (fun (s : C.stream) ->
      let n = ident s.sname in
      if s.dir = Tast.In then
        add ",\n  input wire %s%s_data,\n  input wire %s_valid,\n  output reg %s_ready"
            (range s.swidth) n n n
      else add ",\n  output reg %s%s_data,\n  output reg %s_valid,\n  input wire %s_ready"
          (range s.swidth) n n n)
    f.streams;
  Buffer.contents b

let local_mems m =
  let b = Buffer.create 256 in
  List.iter (fun (mem : C.mem) -> match mem.kind with
      | C.Mem_arg -> ()
      | k ->
          let n = Printf.sprintf "t_%s" (ident mem.mname) in
          Printf.bprintf b "  reg %s%s [0:%d];\n" (range mem.mwidth) n (mem.depth - 1);
          for p = 0 to mem.ports - 1 do
            let a, ce, we, d, q = port_sigs mem p in
            Printf.bprintf b "  reg %s%s;\n  reg %s;\n  reg %s%s;\n" (range mem.mwidth) q ce
              (range (addr_width mem)) a;
            if mem.written then Printf.bprintf b "  reg %s;\n  reg %s%s;\n" we (range mem.mwidth) d
          done;
          match k with
          | C.Mem_rom data ->
              Printf.bprintf b "  initial begin\n";
              Array.iteri (fun i v -> Printf.bprintf b "    %s[%d] = %s;\n" n i
                  (lit mem.mwidth v)) data;
              Printf.bprintf b "  end\n"
          | _ -> ()) m.func.mems;
  Buffer.contents b

(* ---------- units ---------- *)

let has_sel (fu : Bind.fu) = fu.kind = Cost.R_add || fu.kind = Cost.R_cmp

let fu_decls m =
  let b = Buffer.create 256 in
  Array.iteri (fun u (fu : Bind.fu) ->
      let w = fu.width in
      Printf.bprintf b "  reg %st_fu%d_a;\n  reg %st_fu%d_b;\n" (range w) u (range w) u;
      if has_sel fu then Printf.bprintf b "  reg [1:0] t_fu%d_sel;\n" u;
      match fu.kind with
      | Cost.R_mul ->
          Printf.bprintf b "  wire %s%s;\n\
            \  tayra_mul #(.W(%d), .L(%d)) t_fu%d (.clk(clk), .en(t_en), \
                            .a(t_fu%d_a), .b(t_fu%d_b), .p(%s));\n" (range w) (fu_out u 0) w
            fu.latency u u u (fu_out u 0)
      | Cost.R_div ->
          Printf.bprintf b "  reg t_fu%d_go;\n  wire %s%s;\n  wire %s%s;\n\
            \  tayra_div #(.W(%d)) t_fu%d \
                            (.clk(clk), .en(t_en), .go(t_fu%d_go), .a(t_fu%d_a), .b(t_fu%d_b),
                                .q(%s), \
                            .r(%s));\n" u (range w) (fu_out u 0) (range w) (fu_out u 1) w u u u u
            (fu_out u 0) (fu_out u 1)
      | Cost.R_add ->
          Printf.bprintf b "  wire %s%s = t_fu%d_sel[0] ? t_fu%d_a - t_fu%d_b : t_fu%d_a + \
            t_fu%d_b;\n"
            (range w) (fu_out u 0) u u u u u
      | Cost.R_cmp ->
          Printf.bprintf b "  wire %s = t_fu%d_sel == 2'd0 ? t_fu%d_a == t_fu%d_b : t_fu%d_sel == \
            2'd1 ? \
                            t_fu%d_a != t_fu%d_b : t_fu%d_sel == 2'd2 ? $signed(t_fu%d_a) < \
                            $signed(t_fu%d_b) : $signed(t_fu%d_a) <= $signed(t_fu%d_b);\n"
            (fu_out u 0) u u u u u u u u u u u
      | _ -> ()) m.fus;
  Buffer.contents b

(* ---------- combinational control ---------- *)

let case_block w ~defaults ~per_state =
  let b = Buffer.create 512 in
  Printf.bprintf b "  always @* begin\n%s    case (t_state)\n" defaults;
  Array.iter (fun st -> match per_state st with
      | "" -> ()
      | body -> Printf.bprintf b "      %s: begin\n%s      end\n" (state_name w.m st.sid) body)
    w.m.states;
  Printf.bprintf b "      default: ;\n    endcase\n  end\n";
  Buffer.contents b

let fu_control w =
  let defaults = String.concat "" (Array.to_list (Array.mapi (fun u (fu : Bind.fu) ->
      Printf.sprintf "    t_fu%d_a = %s;\n    t_fu%d_b = %s;\n%s%s" u (lit fu.width 0) u
          (lit fu.width 0)
        (if has_sel fu then Printf.sprintf "    t_fu%d_sel = 2'd0;\n" u else "")
        (if fu.kind =
            Cost.R_div then Printf.sprintf "    t_fu%d_go = 1'b0;\n" u else "")) w.m.fus)) in
  case_block w ~defaults ~per_state:(fun st ->
      String.concat "" (List.map (fun (i : fu_input) ->
          Printf.sprintf "        t_fu%d_a = %s;\n        t_fu%d_b = %s;\n%s%s"
            i.fu (name w i.a) i.fu (name w i.b)
            (if has_sel w.m.fus.(i.fu) then Printf.sprintf "        t_fu%d_sel = 2'd%d;\n\
              " i.fu i.sel else "")
            (if w.m.fus.(i.fu).kind =
                Cost.R_div then Printf.sprintf "        t_fu%d_go = 1'b1;\n" i.fu
             else "")) st.fu_in))

let guard w = function Some g -> name w g | None -> "1'b1"

let mem_control w =
  let defaults = String.concat "" (List.map (fun (k, p) ->
      let mem = mem_of w.m k in
      let a, ce, we, d, _ = port_sigs mem p in
      Printf.sprintf "    %s = %s;\n    %s = 1'b0;\n%s" a (lit (addr_width mem) 0) ce
        (if mem.written then Printf.sprintf "    %s = 1'b0;\n    %s = %s;\n" we d
            (lit mem.mwidth 0) else ""))
      (Fsmd.ports w.m)) in
  case_block w ~defaults ~per_state:(fun st ->
      String.concat "" (List.map (fun (r : mem_req) ->
          let mem = mem_of w.m r.mem in
          let a, ce, we, d, _ = port_sigs mem r.port in
          Printf.sprintf "        %s = %s;\n        %s = t_en;\n%s" a (name w r.addr) ce
            (match r.write with
             | Some (data, p) -> Printf.sprintf "        %s = %s;\n        %s = %s;\n" we
                 (guard w p) d
                                   (name w data)
             | None -> "")) st.mem_reqs))

(* A state's handshakes: each is "ok" when it can complete (or is not
   requested); a handshake fires only when all the others of its state are
   ok, so a stalled state transfers nothing. *)
let handshakes w st =
  List.map (fun (s, p) -> (s, `Recv, p)) st.recvs @ List.map (fun (s, _, p) -> (s, `Send,
      p)) st.sends
  |> List.map (fun (s, k, p) ->
         let n = ident (stream_of w.m s).sname in
         let other = match k with `Recv -> n ^ "_valid" | `Send -> n ^ "_ready" in
         (s, k, guard w p, Printf.sprintf "(!%s || %s)" (guard w p) other))

let all_ok = function [] -> "1'b1" | l -> String.concat " && " l

let stream_control w =
  let defaults = String.concat "" (List.map (fun (s : C.stream) ->
      let n = ident s.sname in
      if s.dir = Tast.In then Printf.sprintf "    %s_ready = 1'b0;\n" n
      else Printf.sprintf "    %s_valid = 1'b0;\n    %s_data = %s;\n" n n (lit s.swidth 0))
      w.m.func.streams) in
  case_block w ~defaults ~per_state:(fun st ->
      let hs = handshakes w st in
      String.concat "" (List.map (fun (s, k, g, _) ->
          let others = List.filter_map (fun (s', _, _, ok) -> if s' =
              s then None else Some ok) hs in
          let n = ident (stream_of w.m s).sname in
          let fire = all_ok (g :: others) in
          match k with
          | `Recv -> Printf.sprintf "        %s_ready = %s;\n" n fire
          | `Send ->
              let d = List.find_map (fun (s', d, _) -> if s' = s then Some d else None) st.sends in
              Printf.sprintf "        %s_valid = %s;\n        %s_data = %s;\n" n fire n
                (name w (Option.get d))) hs))

let stall w =
  let terms = List.filter_map (fun st ->
      match handshakes w st with
      | [] -> None
      | hs -> Some (Printf.sprintf "(t_state == %s && !(%s))" (state_name w.m st.sid)
                      (all_ok (List.map (fun (_, _, _, ok) -> ok) hs))))
                          (Array.to_list w.m.states) in
  Printf.sprintf "  assign t_stall = %s;\n  assign t_en = !t_stall;\n"
    (if terms = [] then "1'b0" else String.concat "\n    || " terms)

(* ---------- the sequential process ---------- *)

let next_text w st =
  match st.next with
  | Goto s -> Printf.sprintf "          t_state <= %s;\n" (state_name w.m s)
  | If (c, a, b) ->
      Printf.sprintf "          t_state <= %s ? %s : %s;\n" (name w c) (state_name w.m a)
          (state_name w.m b)
  | Finish r ->
      (match r with Some n -> Printf.sprintf "          result <= %s;\n" (name w n) | None -> "")
      ^ "          t_state <= S_DONE;\n"

let state_body w st =
  String.concat "" (List.map (fun (r, n, g) ->
      let lhs = Printf.sprintf "%s <= %s;" (reg_name r) (name w n) in
      match g with
      | Some g -> Printf.sprintf "          if (%s) %s\n" (name w g) lhs
      | None -> Printf.sprintf "          %s\n" lhs) st.sets)
  ^ next_text w st

let sequential w =
  let b = Buffer.create 1024 in
  let params = String.concat "" (List.map (fun (r, n) ->
      Printf.sprintf "            %s <= %s;\n" (reg_name r) (name w n)) w.m.params) in
  Printf.bprintf b "  always @(posedge clk) begin\n    if (rst) begin\n      t_state <= S_IDLE;\n\
    \    end else if (t_en) begin\n      case (t_state)\n";
  Printf.bprintf b "        S_IDLE: if (start) begin\n%s            t_state <= %s;\n          end\n"
    params (state_name w.m w.m.entry);
  Printf.bprintf b "        S_DONE: t_state <= S_IDLE;\n";
  Array.iter (fun st -> Printf.bprintf b "        %s: begin\n%s        end\n"
      (state_name w.m st.sid)
                 (state_body w st)) w.m.states;
  Printf.bprintf b "        default: t_state <= S_IDLE;\n      endcase\n    end\n  end\n";
  Buffer.contents b

let mem_processes m =
  let b = Buffer.create 256 in
  List.iter (fun (mem : C.mem) -> if mem.kind <> C.Mem_arg then
      for p = 0 to mem.ports - 1 do
        let a, ce, we, d, q = port_sigs mem p in
        let arr = Printf.sprintf "t_%s" (ident mem.mname) in
        Printf.bprintf b "  always @(posedge clk) begin\n    if (%s) begin\n" ce;
        if mem.written then Printf.bprintf b "      if (%s) %s[%s] <= %s;\n" we arr a d;
        Printf.bprintf b "      %s <= %s[%s];\n    end\n  end\n" q arr a
      done) m.func.mems;
  Buffer.contents b

let library = {|
// verilator lint_off UNUSEDSIGNAL
// A pipelined multiplier: the product of the inputs of a cycle appears L
// cycles later. Only the low W bits are kept.
module tayra_mul #(parameter W = 8, parameter L = 1) (
  input wire clk, input wire en,
  input wire [W-1:0] a, input wire [W-1:0] b, output wire [W-1:0] p);
  reg [W-1:0] s [0:L-1];
  integer i;
  always @(posedge clk) if (en) begin
    s[0] <= a * b;
    for (i = 1; i < L; i = i + 1) s[i] <= s[i-1];
  end
  assign p = s[L-1];
endmodule

// A restoring divider of W-bit signed values: go starts it, and quotient and
// remainder (truncated towards zero, as in C) are valid W cycles later.
module tayra_div #(parameter W = 8) (
  input wire clk, input wire en, input wire go,
  input wire [W-1:0] a, input wire [W-1:0] b,
  output wire [W-1:0] q, output wire [W-1:0] r);
  reg [W-1:0] n, d, quo;
  reg [W:0] rem;
  reg sa, sb;
  wire [W-1:0] na = a[W-1] ? -a : a;
  wire [W-1:0] nb = b[W-1] ? -b : b;
  wire [W-1:0] n_in = go ? na : n;
  wire [W-1:0] d_in = go ? nb : d;
  wire [W:0] rem_in = go ? {(W+1){1'b0}} : rem;
  wire [W-1:0] q_in = go ? {W{1'b0}} : quo;
  wire [W:0] shifted = {rem_in[W-1:0], n_in[W-1]};
  wire ge = shifted >= {1'b0, d_in};
  wire [W:0] rem_next = ge ? shifted - {1'b0, d_in} : shifted;
  always @(posedge clk) if (en) begin
    if (go) begin sa <= a[W-1]; sb <= b[W-1]; d <= nb; end
    n <= {n_in[W-2:0], 1'b0};
    quo <= {q_in[W-2:0], ge};
    rem <= rem_next;
  end
  assign q = (sa ^ sb) ? -quo : quo;
  assign r = sa ? -rem[W-1:0] : rem[W-1:0];
endmodule
// verilator lint_on UNUSEDSIGNAL
|}

let design m =
  let w = { tbl = Hashtbl.create 64; buf = Buffer.create 4096; m } in
  let n = Array.length m.states + 2 in
  let sw = max 1 (let rec lg k = if 1 lsl k >= n then k else lg (k + 1) in lg 0) in
  let consts = Buffer.create 512 in
  Printf.bprintf consts "  localparam S_IDLE = %s;\n  localparam S_DONE = %s;\n" (lit sw 0)
      (lit sw 1);
  Array.iter (fun st -> Printf.bprintf consts "  localparam %s = %s;\n" (state_name m st.sid)
                 (lit sw (st.sid + 2))) m.states;
  let regs = String.concat "" (Array.to_list (Array.mapi (fun r (x : Bind.reg) ->
      Printf.sprintf "  reg %s%s;  // %s\n" (range x.rwidth) (reg_name r) x.name) m.regs)) in
  (* Everything that names nodes runs before the wires are printed. *)
  let fu_c = fu_control w and mem_c = mem_control w and str_c = stream_control w in
  let seq = sequential w and st = stall w in
  String.concat "" [
    Printf.sprintf "// Generated by Tayra from %s.\n// verilator lint_off DECLFILENAME\n\n\
      module %s (\n%s\n);\n" m.name (ident m.name) (ports m);
    Buffer.contents consts;
    Printf.sprintf "  reg [%d:0] t_state;\n  wire t_stall;\n  wire t_en;\n" (sw - 1);
    regs; local_mems m;
    "  // Units: a narrower operation may use only the low bits of an output.\n";
    "  // verilator lint_off UNUSEDSIGNAL\n"; fu_decls m; "  // verilator lint_on UNUSEDSIGNAL\n";
    "  // Nodes: a cut or a bit test uses only some bits of its operand.\n";
    "  // verilator lint_off UNUSEDSIGNAL\n"; Buffer.contents w.buf;
        "  // verilator lint_on UNUSEDSIGNAL\n";
    fu_c; mem_c; str_c; st; seq; mem_processes m;
    "  assign done = t_state == S_DONE;\n  assign idle = t_state == S_IDLE;\nendmodule\n";
    library ]
