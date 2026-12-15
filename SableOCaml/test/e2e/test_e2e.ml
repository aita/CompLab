(* End-to-end tests: every example, through the sablec command line, in every
   configuration, run under qemu-riscv64, against its expected output (.out)
   and exit code (.code, 0 if absent).

     test_e2e SABLEC EXAMPLES_DIR

   Configurations: -O (K=25), -O0, --k 9, naive (-O0 --regalloc naive), the
   Quad interpreter, and dynamic linking (-O and --k 9 --dynamic). The
   programs in examples/units/ the same way, and their flattened versions in
   examples/units/flat/ when there are any. Then the properties of appendix B
   §2.6: a rebuilt shared library changes what an executable does without
   relinking it; readelf reads every file without a warning.

   For AArch64 and x86-64 (--target), every example and unit example at -O
   (K max), -O0, --k 9, naive at -O0 and at -O, linked by GNU as and ld and
   run under qemu-aarch64, or directly on an x86-64 host (each target is
   skipped when its tools are not installed). *)

let sablec = ref ""
let examples = ref ""

(* [Sys.mkdir] fails if the name exists, so picking a fresh name and making
   the directory is one atomic step; parallel jobs just try another name. *)
let rec temp_dir () =
  let d = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "sable_e2e%06x%06x" (Unix.getpid () land 0xffffff) (Random.bits () land 0xffffff)) in
  match Sys.mkdir d 0o755 with
  | () -> d
  | exception Sys_error _ when Sys.file_exists d -> temp_dir ()

let read_file f = In_channel.with_open_bin f In_channel.input_all
let write_file f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)
let sh cmd = Sys.command cmd
let q = Filename.quote
let have cmd = sh (Printf.sprintf "command -v %s >/dev/null 2>&1" cmd) = 0

let qemu = Option.value (Sys.getenv_opt "SABLE_QEMU") ~default:"qemu-riscv64"

(* run a command with [stdin]; its stdout, stderr and exit code *)
let run ?(stdin = "") cmd =
  let i = Filename.temp_file "e2e" ".in" and o = Filename.temp_file "e2e" ".out" and e = Filename.temp_file "e2e" ".err" in
  write_file i stdin;
  let code = sh (Printf.sprintf "%s < %s > %s 2> %s" cmd (q i) (q o) (q e)) in
  let out = read_file o and err = read_file e in
  List.iter Sys.remove [ i; o; e ];
  (out, err, code)

(* ------------------------------------------------------- a pool of jobs *)

type job = { name : string; work : unit -> (unit, string) result }

(* Each job runs in a child process; at most [n] at once. *)
let run_jobs n (jobs : job list) =
  let pending = Queue.of_seq (List.to_seq jobs) in
  let running = Hashtbl.create 16 in
  let failures = ref [] and passed = ref 0 in
  let start j =
    let msg = Filename.temp_file "e2e" ".msg" in
    match Unix.fork () with
    | 0 ->
        let code =
          match j.work () with
          | Ok () -> 0
          | Error m -> write_file msg m; 1
          | exception e -> write_file msg (Printexc.to_string e); 1
        in
        Unix._exit code
    | pid -> Hashtbl.replace running pid (j, msg)
  in
  let reap () =
    let pid, st = Unix.wait () in
    match Hashtbl.find_opt running pid with
    | None -> ()
    | Some (j, msg) ->
        Hashtbl.remove running pid;
        (match st with
         | Unix.WEXITED 0 -> incr passed
         | _ -> failures := (j.name, (try read_file msg with _ -> "crashed")) :: !failures);
        (try Sys.remove msg with _ -> ())
  in
  while not (Queue.is_empty pending) || Hashtbl.length running > 0 do
    while not (Queue.is_empty pending) && Hashtbl.length running < n do start (Queue.pop pending) done;
    if Hashtbl.length running > 0 then reap ()
  done;
  (!passed, List.rev !failures)

(* ------------------------------------------------------------ examples *)

let expected dir name =
  let f ext = Filename.concat dir (name ^ ext) in
  let stdin = if Sys.file_exists (f ".in") then read_file (f ".in") else "" in
  let code = if Sys.file_exists (f ".code") then int_of_string (String.trim (read_file (f ".code"))) else 0 in
  (stdin, read_file (f ".out"), code)

let configs = [
  "O", "-O", false;
  "O0", "-O0", false;
  "K9", "--k 9", false;
  "naive", "-O0 --regalloc naive", false;
  "interp", "--interp", false;
  "dyn-O", "-O --dynamic", true;
  "dyn-K9", "--k 9 --dynamic", true;
]

(* AArch64 and x86-64: the configurations, and (target, assembler, runner) *)
let target_configs = [
  "O", "-O";
  "O0", "-O0";
  "K9", "--k 9";
  "naive", "-O0 --regalloc naive";
  "O-naive", "-O --regalloc naive";
]

let host_machine () = let o, _, _ = run "uname -m" in String.trim o

let targets () =
  let host = host_machine () in
  [ ("aarch64", "aarch64-linux-gnu-as", if host = "aarch64" then "" else "qemu-aarch64");
    (if host = "x86_64" then ("x86_64", "as", "") else ("x86_64", "x86_64-linux-gnu-as", "qemu-x86_64")) ]

let rm_rf d = ignore (sh ("rm -rf " ^ q d))

(* compile [name].pas from [dir] (copied, with everything beside it) in a
   fresh directory with [opts], run it, compare *)
let example_job ?(runner = qemu) ?(target = "") ~dir ~name ~expect (cname, opts, dynamic) =
  let work () =
    let stdin, out, code = expect in
    let d = temp_dir () in
    ignore (sh (Printf.sprintf "cp %s/*.pas %s/" (q dir) (q d)));
    let src = Filename.concat d (name ^ ".pas") in
    let result =
      if cname = "interp" then begin
        let o, err, c = run ~stdin (Printf.sprintf "%s %s %s" (q !sablec) opts (q src)) in
        if (o, c) = (out, code) then Ok ()
        else Error (Printf.sprintf "interp: exit %d (want %d)\n%s\n--- stdout\n%s--- want\n%s" c code err o out)
      end else begin
        let exe = Filename.concat d name in
        let _, err, c = run (Printf.sprintf "%s %s %s -o %s --exe %s" (q !sablec) opts (q src)
                               (q (Filename.concat d (name ^ ".s"))) (q exe)) in
        if c <> 0 then Error (Printf.sprintf "sablec exited %d:\n%s" c err)
        else if dynamic && not (Sys.file_exists (Filename.concat d "libsablert.so")) then
          Error "--dynamic wrote no libsablert.so"
        else begin
          let o, err, c = run ~stdin (if runner = "" then q exe else Printf.sprintf "%s %s" runner (q exe)) in
          if (o, c) = (out, code) then Ok ()
          else Error (Printf.sprintf "exit %d (want %d)\n%s\n--- stdout\n%s--- want\n%s" c code err o out)
        end
      end
    in
    rm_rf d;
    result
  in
  { name = Printf.sprintf "%s/%s [%s%s]" (Filename.basename dir) name (if target = "" then "" else target ^ " ") cname; work }

(* the programs of [dir]: those with an expected output in [outs] *)
let programs_in ?outs dir =
  let outs = Option.value outs ~default:dir in
  if not (Sys.file_exists dir) then []
  else
    Sys.readdir outs |> Array.to_list |> List.sort compare
    |> List.filter_map (fun f ->
        if Filename.check_suffix f ".out" then Some (Filename.chop_suffix f ".out") else None)
    |> List.filter (fun n -> Sys.file_exists (Filename.concat dir (n ^ ".pas")))

(* ---------------------------------------------- appendix B §2.6 checks *)

let unit_src msg =
  Printf.sprintf "unit Greet;\ninterface\nprocedure Hello;\nfunction Twice(x: Integer): Integer;\n\
                  implementation\nprocedure Hello;\nbegin\n  WriteLn('%s')\nend;\n\
                  function Twice(x: Integer): Integer;\nbegin\n  Twice := 2 * x\nend;\nend.\n" msg

let main_src = "program Main;\nuses Greet;\nbegin\n  Hello;\n  WriteLn(Twice(21))\nend.\n"

let rebuild_job =
  { name = "dynamic: a rebuilt library changes the program without relinking it";
    work = (fun () ->
        let d1 = temp_dir () and d2 = temp_dir () in
        let build d msg =
          write_file (Filename.concat d "greet.pas") (unit_src msg);
          write_file (Filename.concat d "main.pas") main_src;
          let _, err, c = run (Printf.sprintf "%s %s --exe %s --dynamic" (q !sablec) (q (Filename.concat d "main.pas"))
                                 (q (Filename.concat d "main"))) in
          if c <> 0 then failwith ("sablec: " ^ err) in
        build d1 "one";
        build d2 "two";
        let exe = Filename.concat d1 "main" in
        let o1, _, c1 = run (Printf.sprintf "%s %s" qemu (q exe)) in
        (* the new library, the old executable *)
        ignore (sh (Printf.sprintf "cp %s %s" (q (Filename.concat d2 "libgreet.so")) (q (Filename.concat d1 "libgreet.so"))));
        let o2, _, c2 = run (Printf.sprintf "%s %s" qemu (q exe)) in
        rm_rf d1; rm_rf d2;
        if (o1, c1, o2, c2) = ("one\n42\n", 0, "two\n42\n", 0) then Ok ()
        else Error (Printf.sprintf "before: %S %d, after: %S %d" o1 c1 o2 c2)) }

let readelf = Option.value (Sys.getenv_opt "SABLE_CROSS") ~default:"riscv64-linux-gnu-" ^ "readelf"

let readelf_job =
  { name = "readelf -h -l -d -r --dyn-syms reads every file without a warning";
    work = (fun () ->
        let d = temp_dir () in
        let units = Filename.concat !examples "units" in
        ignore (sh (Printf.sprintf "cp %s/*.pas %s/" (q units) (q d)));
        let _, err, c = run (Printf.sprintf "%s %s --exe %s --dynamic" (q !sablec) (q (Filename.concat d "diamond.pas"))
                               (q (Filename.concat d "diamond"))) in
        let ignore_static = run (Printf.sprintf "%s %s --exe %s" (q !sablec) (q (Filename.concat d "diamond.pas"))
                                   (q (Filename.concat d "diamond-static"))) in
        ignore ignore_static;
        let files = [ "diamond"; "diamond-static"; "libsablert.so"; "ld-sable.so"; "libbase.so"; "libleft.so";
                      "libright.so"; "libtop.so" ] in
        let res =
          if c <> 0 then Error ("sablec: " ^ err)
          else
            List.fold_left (fun acc f ->
                match acc with
                | Error _ -> acc
                | Ok () ->
                    let _, err, c = run (Printf.sprintf "%s -W -h -l -S -d -r --dyn-syms -s %s" readelf (q (Filename.concat d f))) in
                    if c <> 0 || err <> "" then Error (Printf.sprintf "%s: exit %d: %s" f c err) else Ok ()) (Ok ()) files in
        rm_rf d;
        res) }

let () =
  (match Array.to_list Sys.argv with
   | [ _; s; e ] -> sablec := s; examples := e
   | _ -> prerr_endline "usage: test_e2e SABLEC EXAMPLES_DIR"; exit 2);
  let cwd = Sys.getcwd () in
  let abs p = if Filename.is_relative p then Filename.concat cwd p else p in
  sablec := abs !sablec; examples := abs !examples;
  let only = Sys.getenv_opt "E2E_ONLY" in
  let wanted name = match only with None -> true | Some o ->
      let n = String.length o in
      let rec go i = i + n <= String.length name && (String.sub name i n = o || go (i + 1)) in go 0 in
  let set ?outs ?runner ?target dir cfgs =
    let outs = Option.value outs ~default:dir in
    List.concat_map (fun name ->
        let expect = expected outs name in
        List.map (example_job ?runner ?target ~dir ~name ~expect) cfgs) (programs_in ~outs dir) in
  let units = Filename.concat !examples "units" in
  let target_jobs =
    List.concat_map (fun (target, as_, runner) ->
        if not (have as_ && (runner = "" || have runner)) then begin
          Printf.printf "%s or %s not found: %s end-to-end tests skipped\n" as_ (if runner = "" then as_ else runner) target;
          []
        end else
          let cfgs = List.map (fun (n, o) -> (n, "--target " ^ target ^ " " ^ o, false)) target_configs in
          set ~runner ~target !examples cfgs @ set ~runner ~target units cfgs) (targets ()) in
  let riscv_jobs =
    if not (have qemu) then (print_endline "qemu-riscv64 not found: RISC-V end-to-end tests skipped"; []) else
    set !examples configs
    @ set units configs
    (* the same programs written into one file each print the same *)
    @ set ~outs:units (Filename.concat units "flat") (List.filter (fun (n, _, _) -> n = "O" || n = "interp" || n = "dyn-O") configs)
    @ [ rebuild_job ] @ (if have readelf then [ readelf_job ] else []) in
  let jobs = riscv_jobs @ target_jobs in
  let jobs = List.filter (fun j -> wanted j.name) jobs in
  let ncpu = try int_of_string (String.trim (let o, _, _ = run "nproc" in o)) with _ -> 2 in
  let t0 = Unix.gettimeofday () in
  let passed, failures = run_jobs (max 1 ncpu) jobs in
  List.iter (fun (n, m) -> Printf.printf "FAIL %s\n%s\n\n" n m) failures;
  Printf.printf "e2e: %d passed, %d failed (%d jobs, %.1fs)\n" passed (List.length failures) (List.length jobs)
    (Unix.gettimeofday () -. t0);
  exit (if failures = [] then 0 else 1)
