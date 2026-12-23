let cdfg prog =
  let g = Lower.program (Unroll.program prog) in
  Opt.run g;
  g
