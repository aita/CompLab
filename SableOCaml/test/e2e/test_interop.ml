(* Interoperability with the Python Sable (skipped when Python or the Sable
   checkout is not there; set SABLE_PY_DIR to point at it).

   - A Python-built libsablert.so and ld-sable.so load under an OCaml-built
     executable, and the other way round.
   - With units: the Python-built lib<unit>.so files under the OCaml-built
     executable, and the other way round.
   - The files themselves are byte-identical (the strongest form of the same).

     test_interop SABLEC EXAMPLES_DIR *)

let sablec = ref ""
let examples = ref ""

let read_file f = In_channel.with_open_bin f In_channel.input_all
let write_file f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)
let q = Filename.quote
let sh cmd = Sys.command cmd
let qemu = Option.value (Sys.getenv_opt "SABLE_QEMU") ~default:"qemu-riscv64"

let temp_dir () =
  let f = Filename.temp_file "sable_interop" "" in
  Sys.remove f; Sys.mkdir f 0o755; f

let run ?(stdin = "") cmd =
  let i = Filename.temp_file "io" ".in" and o = Filename.temp_file "io" ".out" in
  write_file i stdin;
  let code = sh (Printf.sprintf "%s < %s > %s 2>/dev/null" cmd (q i) (q o)) in
  let out = read_file o in
  Sys.remove i; Sys.remove o;
  (out, code)

let find_sable () =
  let cands = (match Sys.getenv_opt "SABLE_PY_DIR" with Some d -> [ d ] | None -> [])
              @ [ "../../../../Sable"; "../../../Sable"; "../../Sable"; "../Sable" ] in
  List.find_opt (fun d -> Sys.file_exists (Filename.concat d "sable/__main__.py")) cands
  |> Option.map (fun d -> if Filename.is_relative d then Filename.concat (Sys.getcwd ()) d else d)

let failures = ref 0 and passes = ref 0

let check name ok detail =
  if ok then incr passes
  else begin incr failures; Printf.printf "FAIL %s: %s\n%!" name detail end

let () =
  (match Array.to_list Sys.argv with
   | [ _; s; e ] -> sablec := s; examples := e
   | _ -> prerr_endline "usage: test_interop SABLEC EXAMPLES_DIR"; exit 2);
  let abs p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
  sablec := abs !sablec; examples := abs !examples;
  let sable = match find_sable () with
    | Some d when sh "command -v python3 >/dev/null 2>&1" = 0 && sh (Printf.sprintf "command -v %s >/dev/null 2>&1" qemu) = 0 -> d
    | _ -> print_endline "Python Sable or qemu not found: interop tests skipped"; exit 0 in
  let py args = sh (Printf.sprintf "cd %s && python3 -m sable %s >/dev/null 2>&1" (q sable) args) = 0 in
  let ml args = sh (Printf.sprintf "%s %s >/dev/null 2>&1" (q !sablec) args) = 0 in
  (* program, directory of its sources, the shared libraries it has *)
  let cases = [ ("gcd", !examples, []); ("words", !examples, []);
                ("diamond", Filename.concat !examples "units", [ "libbase.so"; "libleft.so"; "libright.so"; "libtop.so" ]);
                ("adt", Filename.concat !examples "units", [ "libintstack.so"; "libintqueue.so" ]) ] in
  List.iter (fun (name, dir, unit_libs) ->
      let expect_out = read_file (Filename.concat dir (name ^ ".out")) in
      let stdin = let f = Filename.concat dir (name ^ ".in") in if Sys.file_exists f then read_file f else "" in
      let expect_code = let f = Filename.concat dir (name ^ ".code") in
        if Sys.file_exists f then int_of_string (String.trim (read_file f)) else 0 in
      let dp = temp_dir () and dm = temp_dir () and xp = temp_dir () and xm = temp_dir () in
      let dirs = [ dp; dm; xp; xm ] in
      List.iter (fun d -> ignore (sh (Printf.sprintf "cp %s/*.pas %s/" (q dir) (q d)))) dirs;
      let src d = q (Filename.concat d (name ^ ".pas")) and exe d = Filename.concat d name in
      (* each build writes its libraries and ld-sable.so beside the executable,
         and PT_INTERP is that ld-sable.so: overwriting the .so files in the
         directory swaps the loader too *)
      let build_py d = py (Printf.sprintf "%s --exe %s --dynamic" (src d) (q (exe d))) in
      let build_ml d = ml (Printf.sprintf "%s --exe %s --dynamic" (src d) (q (exe d))) in
      let okm = build_ml dm && build_ml xm in
      let okp = build_py dp && build_py xp in
      let runs d = run ~stdin (Printf.sprintf "%s %s" qemu (q (exe d))) = (expect_out, expect_code) in
      let libs = ("libsablert.so" :: unit_libs) @ [ "ld-sable.so" ] in
      let copy_libs from into =
        List.iter (fun l -> ignore (sh (Printf.sprintf "cp %s %s" (q (Filename.concat from l)) (q (Filename.concat into l))))) libs in
      if not okm then check (name ^ ": sablec --dynamic") false "failed"
      else if not okp then Printf.printf "note: Python could not build %s --dynamic: skipped\n" name
      else begin
        check (name ^ ": OCaml build runs") (runs dm) "";
        check (name ^ ": Python build runs") (runs dp) "";
        List.iter (fun l ->
            let a = Filename.concat dp l and b = Filename.concat dm l in
            check (Printf.sprintf "%s: %s identical" name l)
              (Sys.file_exists a && Sys.file_exists b && read_file a = read_file b) "files differ") libs;
        copy_libs dp xm;     (* the OCaml executable with Python's libraries and loader *)
        copy_libs dm xp;     (* the Python executable with OCaml's *)
        check (name ^ ": OCaml executable, Python libraries and loader") (runs xm) "wrong output";
        check (name ^ ": Python executable, OCaml libraries and loader") (runs xp) "wrong output"
      end;
      List.iter (fun d -> ignore (sh ("rm -rf " ^ q d))) dirs) cases;
  Printf.printf "interop: %d passed, %d failed\n" !passes !failures;
  exit (if !failures = 0 then 0 else 1)
