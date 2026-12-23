let write path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read path = In_channel.with_open_bin path In_channel.input_all
let q = Filename.quote

let lint ~dir ~top design =
  let v = Filename.concat dir (top ^ ".v") and log = Filename.concat dir "lint.log" in
  write v design;
  let code = Sys.command
      (Printf.sprintf "verilator --lint-only -Wall --top-module %s %s < /dev/null > %s 2>&1"
                            (q top) (q v) (q log)) in
  let out = read log in
  if code = 0 && out = "" then Ok () else Error out

let cells ~dir ~top design =
  let v = Filename.concat dir (top ^ ".v") and log = Filename.concat dir "yosys.log" in
  write v design;
  let script = Printf.sprintf "read_verilog %s; synth -flatten -top %s; stat" v top in
  if Sys.command (Printf.sprintf "yosys -p %s < /dev/null > %s 2>&1" (q script)
      (q log)) <> 0 then None
  else
    let lines = String.split_on_char '\n' (read log) in
    List.fold_left (fun acc l ->
        match String.index_opt l ':' with
        | Some i when String.trim (String.sub l 0 i) = "Number of cells" ->
            int_of_string_opt (String.trim (String.sub l (i + 1) (String.length l - i - 1)))
        | _ -> acc) None lines
