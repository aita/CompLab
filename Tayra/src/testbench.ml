module C = Cdfg

let range = function 1 -> "" | w -> Printf.sprintf "[%d:0] " (w - 1)
let lit w v = Printf.sprintf "%d'd%d" w (Hwops.norm w false v)
let vname = Verilog.ident
let ext_mems (f : C.func) = List.filter (fun (m : C.mem) -> m.kind = C.Mem_arg) f.mems
let tbmem (m : C.mem) = "tb_" ^ vname m.mname

let streams_in (f : C.func) inputs =
  List.filter_map (fun (p, i) -> match (p, i) with
      | Tast.P_stream s, Interp.Stream l -> Some (s.sname, l) | _ -> None)
    (List.combine f.source.params inputs)

let decls (m : Fsmd.t) tests =
  let f = m.func in
  let b = Buffer.create 2048 in
  let add fmt = Printf.bprintf b fmt in
  add "  reg clk = 1'b0;\n  reg rst = 1'b1;\n  reg start = 1'b0;\n  wire done;\n  wire idle;\n";
  add "  reg [15:0] tb_lfsr = 16'hACE1;\n  integer cycles;\n  integer k;\n";
  (match f.ret with Some (w, _) -> add "  wire %sresult;\n" (range w) | None -> ());
  List.iter (fun (p : C.param) -> add "  reg %s%s;\n" (range p.pwidth) (vname p.pname)) f.params;
  List.iter (fun (mem : C.mem) ->
      add "  reg %s%s [0:%d];\n" (range mem.mwidth) (tbmem mem) (mem.depth - 1);
      for p = 0 to mem.ports - 1 do
        let a, ce, we, d, q = Verilog.port_names mem p in
        add "  wire %s%s;\n  wire %s;\n  reg %s%s;\n" (range (Verilog.addr_width mem)) a ce
          (range mem.mwidth) q;
        ignore (Verilog.reads m mem);
        if mem.written then add "  wire %s;\n  wire %s%s;\n" we (range mem.mwidth) d;
        add "  always @(posedge clk) if (%s) begin\n" ce;
        if mem.written then add "    if (%s) %s[%s] <= %s;\n" we (tbmem mem) a d;
        add "    %s <= %s[%s];\n  end\n" q (tbmem mem) a
      done) (ext_mems f);
  let longest name = List.fold_left (fun acc ins ->
      max acc (List.length (Option.value (List.assoc_opt name (streams_in f ins)) ~default:[])))
      1 tests in
  List.iteri (fun k (s : C.stream) ->
      let n = vname s.sname and w = s.swidth in
      let bit = Printf.sprintf "(tb_lfsr[%d] | tb_lfsr[%d])" (k mod 16) ((k + 5) mod 16) in
      if s.dir = Tast.In then (
        add "  reg %stb_%s [0:%d];\n  integer tb_%s_n;\n  integer tb_%s_i;\n" (range w) n
          (longest s.sname - 1) n n;
        add "  wire %s%s_data = tb_%s[tb_%s_i];\n  wire %s_valid = tb_%s_i < tb_%s_n && %s;\n\
          \  wire %s_ready;\n"
          (range w) n n n n n n bit n;
        add "  always @(posedge clk) if (%s_valid && %s_ready) tb_%s_i <= tb_%s_i + 1;\n" n n n n)
      else (
        add "  reg %stb_%s [0:4095];\n  integer tb_%s_n;\n  wire %s%s_data;\n  wire %s_valid;\n"
          (range w) n n (range w) n n;
        add "  wire %s_ready = %s;\n" n bit;
        add "  always @(posedge clk) if (%s_valid && %s_ready) begin\n\
          \    tb_%s[tb_%s_n] <= %s_data;\n    tb_%s_n <= tb_%s_n + 1;\n  end\n"
          n n n n n n n)) f.streams;
  add "  always #5 clk = ~clk;\n";
  add "  always @(posedge clk) tb_lfsr <= {tb_lfsr[14:0], tb_lfsr[15] ^ tb_lfsr[13] ^ tb_lfsr[12] \
    ^ tb_lfsr[10]};\n";
  Buffer.contents b

let instance (m : Fsmd.t) =
  let f = m.func in
  let conns = ref [ "clk"; "rst"; "start"; "done"; "idle" ] in
  if f.ret <> None then conns := !conns @ [ "result" ];
  List.iter (fun (p : C.param) -> conns := !conns @ [ vname p.pname ]) f.params;
  List.iter (fun (mem : C.mem) ->
      for p = 0 to mem.ports - 1 do
        let a, ce, we, d, q = Verilog.port_names mem p in
        conns := !conns @ [ a; ce ] @ (if Verilog.reads m mem then [ q ] else [])
                 @ (if mem.written then [ we; d ] else [])
      done) (ext_mems f);
  List.iter (fun (s : C.stream) -> let n = vname s.sname in
              conns := !conns @ [ n ^ "_data"; n ^ "_valid"; n ^ "_ready" ]) f.streams;
  Printf.sprintf "  %s dut (%s);\n" (vname m.name)
    (String.concat ", " (List.map (fun c -> Printf.sprintf ".%s(%s)" c c) !conns))

let setup (m : Fsmd.t) inputs =
  let f = m.func in
  let b = Buffer.create 1024 in
  let mems = Cdfg_interp.initial_mems f inputs in
  List.iter (fun (mem : C.mem) ->
      Array.iteri (fun i v -> Printf.bprintf b "    %s[%d] = %s;\n" (tbmem mem) i
          (lit mem.mwidth v))
        mems.(mem.mid)) (ext_mems f);
  List.iter2 (fun p i -> match (p, i) with
      | Tast.P_scalar v, Interp.Scalar n ->
          Printf.bprintf b "    %s = %s;\n" (vname v.name) (lit v.vty.width n)
      | Tast.P_stream s, Interp.Stream l ->
          let n = vname s.sname in
          if s.dir = Tast.In then (
            List.iteri (fun k v -> Printf.bprintf b "    tb_%s[%d] = %s;\n" n k
                (lit s.selt.width v)) l;
            Printf.bprintf b "    tb_%s_n = %d;\n    tb_%s_i = 0;\n" n (List.length l) n)
          else Printf.bprintf b "    tb_%s_n = 0;\n" n
      | _ -> ()) f.source.params inputs;
  Buffer.contents b

let show signed x = if signed then Printf.sprintf "$signed(%s)" x else x

let report (m : Fsmd.t) =
  let f = m.func in
  let b = Buffer.create 1024 in
  (match f.ret with
   | Some (_, s) -> Printf.bprintf b "    $display(\"return %%0d\", %s);\n" (show s "result")
   | None -> ());
  List.iter (function
      | Tast.P_array a when a.storage = Tast.Arg false ->
          Printf.bprintf b "    $write(\"%s:\");\n" a.aname;
          let part = List.assoc_opt a.aname f.pragma.partitions in
          for flat = 0 to Tast.size a - 1 do
            let bank, addr = Lower.locate a.dims part flat in
            let mem = List.find (fun (x : C.mem) -> x.kind = C.Mem_arg && x.origin.array = a.aname
                                                    && x.origin.bank = bank) f.mems in
            Printf.bprintf b "    $write(\" %%0d\", %s);\n"
              (show a.elt.signed (Printf.sprintf "%s[%d]" (tbmem mem) addr))
          done;
          Printf.bprintf b "    $display(\"\");\n"
      | _ -> ()) f.source.params;
  List.iter (fun (s : C.stream) -> if s.dir = Tast.Out then (
      let n = vname s.sname in
      Printf.bprintf b "    $write(\"%s:\");\n\
        \    for (k = 0; k < tb_%s_n; k = k + 1) $write(\" %%0d\", %s);\n    $display(\"\");\n"
        s.sname n (show s.ssigned (Printf.sprintf "tb_%s[k]" n)))) f.streams;
  Buffer.contents b

let run_test m k inputs =
  Printf.sprintf "    // test %d\n%s    @(negedge clk);\n    start = 1'b1;\n    @(negedge clk);\n\
    \    start = 1'b0;\n    cycles = 1;\n    while (!done) begin\n      @(negedge clk);\n\
      \      cycles = cycles + 1;\n    end\n    $display(\"== test %d\");\n\
        %s    $display(\"#cycles %%0d\", cycles);\n    @(negedge clk);\n"
    k (setup m inputs) k (report m)

let text (m : Fsmd.t) tests =
  String.concat "" [
    "`timescale 1ns/1ps\nmodule tb;\n"; decls m tests; instance m;
    "  initial begin\n    repeat (2) @(negedge clk);\n    rst = 1'b0;\n";
    String.concat "" (List.mapi (run_test m) tests);
    "    $finish;\n  end\n";
    "  initial begin\n    #200000000;\n    $display(\"timeout\");\n    $finish;\n  end\n\
      endmodule\n" ]
