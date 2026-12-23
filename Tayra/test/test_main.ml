let () =
  let ok = Sys.command "iverilog -V > /dev/null 2>&1 < /dev/null" = 0 in
  if not ok then (prerr_endline "iverilog is not installed"; exit 1);
  print_endline "m0: ok"
