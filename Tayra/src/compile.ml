let narrowing = ref true

let cdfg prog =
  let g = Lower.program (Unroll.program prog) in
  Opt.run g;
  if Ifconv.run g then Opt.run g;
  Rotate.run g;
  if !narrowing && Bitwidth.run g then Opt.run g;
  g

type hw = { g : Cdfg.func; sched : Sched.t; bind : Bind.t; fsmd : Fsmd.t }

let hardware ?config prog =
  let g = cdfg prog in
  let config = match config with Some c -> c | None -> Sched.default_config g in
  let sched = Modulo.apply config g (Sched.schedule config g) in
  let bind = Bind.share config g sched in
  (match Schedcheck.check config g sched bind with
   | [] -> ()
   | errs -> failwith ("internal error: the schedule check failed:\n" ^ String.concat "\n" errs));
  { g; sched; bind; fsmd = Fsmd.build g sched bind }
