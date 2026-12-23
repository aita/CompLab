let cdfg prog =
  let g = Lower.program (Unroll.program prog) in
  Opt.run g;
  g

type hw = { g : Cdfg.func; sched : Sched.t; bind : Bind.t; fsmd : Fsmd.t }

let hardware ?config prog =
  let g = cdfg prog in
  let config = match config with Some c -> c | None -> Sched.default_config g in
  let sched = Sched.schedule config g in
  let bind = Bind.trivial g sched in
  { g; sched; bind; fsmd = Fsmd.build g sched bind }
