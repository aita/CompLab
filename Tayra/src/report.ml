open Fsmd

type row = {
  example : string; directives : string; states : int; cycles : int list; ii : string;
  adders : int; muls : int; divs : int; cmps : int; regs : int; reg_bits : int;
  muxes : int; mux_inputs : int; rams : int; ram_bits : int; cells : int option; ok : bool;
}

(* Every node the machine uses, each once. *)
let all_nodes (m : Fsmd.t) =
  let seen = Hashtbl.create 256 in
  let rec visit n =
    if not (Hashtbl.mem seen n) then (
      Hashtbl.replace seen n ();
      match n with
      | N_bin (_, _, _, a, b) -> visit a; visit b
      | N_not (_, a) | N_ext (_, _, _, a) -> visit a
      | N_mux (_, c, a, b) -> visit c; visit a; visit b
      | _ -> ()) in
  let opt = Option.iter visit in
  Array.iter (fun st ->
      List.iter (fun (_, n, g) -> visit n; opt g) st.sets;
      List.iter (fun i -> visit i.a; visit i.b) st.fu_in;
      List.iter (fun (r : mem_req) -> visit r.addr;
                  Option.iter (fun (d, p) -> visit d; opt p) r.write) st.mem_reqs;
      List.iter (fun (_, p) -> opt p) st.recvs;
      List.iter (fun (_, d, p) -> visit d; opt p) st.sends;
      match st.next with If (c, _, _) -> visit c | Finish r -> opt r | Goto _ -> ()) m.states;
  List.iter (fun (_, n) -> visit n) m.params;
  Hashtbl.fold (fun n () acc -> n :: acc) seen []

let inline_ops m =
  List.fold_left (fun (add, cmp) n -> match n with
      | N_bin ((Cdfg.Add | Cdfg.Sub), _, w, _, _) when w > 1 -> (add + 1, cmp)
      | N_bin ((Cdfg.Eq | Cdfg.Ne | Cdfg.Lt | Cdfg.Le), _, _, a, _) when Fsmd.width m a > 1 ->
          (add, cmp + 1)
      | _ -> (add, cmp)) (0, 0) (all_nodes m)

(* Multiplexers: every input that gets two or more distinct sources. *)
let muxes (m : Fsmd.t) =
  let srcs = Hashtbl.create 64 in
  let add key n =
    let l = Option.value (Hashtbl.find_opt srcs key) ~default:[] in
    if not (List.mem n l) then Hashtbl.replace srcs key (n :: l) in
  Array.iter (fun st ->
      List.iter (fun (r, n, _) -> add (`Reg r) n) st.sets;
      List.iter (fun i -> add (`Fu (i.fu, 0)) i.a; add (`Fu (i.fu, 1)) i.b) st.fu_in;
      List.iter (fun (r : mem_req) -> add (`Addr (r.mem, r.port)) r.addr;
                  Option.iter (fun (d, _) -> add (`Data (r.mem, r.port)) d) r.write) st.mem_reqs;
      List.iter (fun (s, d, _) -> add (`Send s) d) st.sends;
      match st.next with Finish (Some n) -> add `Result n | _ -> ()) m.states;
  List.iter (fun (r, n) -> add (`Reg r) n) m.params;
  Hashtbl.fold (fun _ l (k, total) ->
      let n = List.length l in if n >= 2 then (k + 1, total + n) else (k, total)) srcs (0, 0)

let count kind (m : Fsmd.t) =
  Array.fold_left (fun acc (u : Bind.fu) -> if u.kind = kind then acc + 1 else acc) 0 m.fus

let measure ~example ~directives (hw : Compile.hw) =
  let m = hw.fsmd in
  let add, cmp = inline_ops m in
  let nmux, inputs = muxes m in
  let locals = List.filter (fun (x : Cdfg.mem) -> x.kind <> Cdfg.Mem_arg) m.func.mems in
  let iis = Array.to_list hw.sched.blocks |> List.filter_map (fun (b : Sched.block) ->
      Option.map (fun (p : Sched.pipe) -> string_of_int p.ii) b.pipe) in
  { example; directives; states = Array.length m.states + 2; cycles = [];
    ii = (if iis = [] then "-" else String.concat "," iis);
    adders = add + count Cost.R_add m; muls = count Cost.R_mul m; divs = count Cost.R_div m;
    cmps = cmp + count Cost.R_cmp m; regs = Array.length m.regs;
    reg_bits = Array.fold_left (fun a (r : Bind.reg) -> a + r.rwidth) 0 m.regs;
    muxes = nmux; mux_inputs = inputs; rams = List.length locals;
    ram_bits = List.fold_left (fun a (x : Cdfg.mem) -> a + (x.depth * x.mwidth)) 0 locals;
    cells = None; ok = false }

let header =
  "| 例 | 指示子 | 状態 | サイクル | II | 加算器 | 乗算器 | 除算器 | 比較器 | レジスタ（本/ビット） \
   | mux（個/入力） | RAM（個/ビット） | セル | 一致 |\n\
   |---|---|---|---|---|---|---|---|---|---|---|---|---|---|"

let cycles_text = function
  | [] -> "-"
  | l ->
      let lo = List.fold_left min max_int l and hi = List.fold_left max 0 l in
      if lo = hi then string_of_int lo else Printf.sprintf "%d〜%d" lo hi

let line r =
  Printf.sprintf "| %s | %s | %d | %s | %s | %d | %d | %d | %d | %d / %d | %d / %d | %d / %d | %s \
    | %s |"
    r.example (if r.directives = "" then "—" else r.directives) r.states (cycles_text r.cycles) r.ii
    r.adders r.muls r.divs r.cmps r.regs r.reg_bits r.muxes r.mux_inputs r.rams r.ram_bits
    (match r.cells with Some c -> string_of_int c | None -> "-") (if r.ok then "○" else "×")

let op_bits (hw : Compile.hw) =
  let m = hw.fsmd in
  let units = Array.fold_left (fun a (u : Bind.fu) -> match u.kind with
      | Cost.R_add | Cost.R_cmp | Cost.R_mul -> a + u.width | _ -> a) 0 m.fus in
  List.fold_left (fun acc n -> match n with
      | N_bin ((Cdfg.Add | Cdfg.Sub | Cdfg.Mul), _, w, _, _) when w > 1 -> acc + w
      | N_bin ((Cdfg.Eq | Cdfg.Ne | Cdfg.Lt | Cdfg.Le), _, _, a, _) when Fsmd.width m a > 1 ->
          acc + Fsmd.width m a
      | _ -> acc) units (all_nodes m)

let row ~dir ~cells ~example ~label ~sets path =
  let d = List.fold_left Directives.add Directives.none sets in
  let prog = Directives.apply d (Frontend.load path) in
  let hw = Compile.hardware prog in
  let f = Tast.find_func prog prog.top in
  let tests = List.mapi (fun k s -> Vectors.inputs f ~seed:k s) (Vectors.parse
      (Frontend.read_file path)) in
  let r = measure ~example ~directives:label hw in
  let want = String.concat "" (List.mapi (fun k inputs ->
      Printf.sprintf "== test %d\n%s" k (Interp.show_output (Interp.run prog inputs))) tests) in
  let design = Verilog.design hw.fsmd and tb = Testbench.text hw.fsmd tests in
  let r = match Sim.run ~dir ~design ~tb with
    | Ok s -> { r with cycles = s.cycles; ok = s.text = want }
    | Error _ -> r in
  if cells then { r with cells = Tools.cells ~dir ~top:(Verilog.ident hw.fsmd.name)
      (Verilog.design hw.fsmd) }
  else r

let variants path =
  In_channel.with_open_bin path In_channel.input_all
  |> String.split_on_char '\n'
  |> List.filter_map (fun l ->
         let l = String.trim l in
         if l = "" || l.[0] = '#' then None
         else match List.map String.trim (String.split_on_char '|' l) with
           | [ e; sets; label ] ->
               let sets = List.filter (( <> ) "") (List.map String.trim
                   (String.split_on_char ';' sets)) in
               Some (e, sets, label)
           | _ -> None)
