let () =
  Test_front.run ();
  Test_mid.run ();
  Test_back.run ();
  let n = Harness.failures () in
  if n > 0 then (Printf.printf "%d check(s) failed\n" n; exit 1)
