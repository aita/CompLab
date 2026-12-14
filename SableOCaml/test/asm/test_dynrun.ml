(* Running dynamically linked programs under qemu (skipped without qemu).

   Property: for random sets of shared libraries that call each other
   (through the PLT), read each other's variables (through the GOT), and
   hold each other's addresses in .data (R_RISCV_64; their own:
   R_RISCV_RELATIVE), ld-sable.so resolves every JUMP_SLOT and every GOT
   slot: the executable computes, through all of them, the value an OCaml
   model of the same program computes, and exits 0 only if they agree.

   Plus the loader's errors: a missing library and a missing symbol give one
   line on stderr and exit code 127. *)

open Sable_asm

let count n = match Sys.getenv_opt "QCHECK_COUNT" with Some c -> max 1 (int_of_string c / 10) | None -> n

let have_qemu () = Sys.command (Printf.sprintf "command -v %s >/dev/null 2>&1" (Toolchain.qemu ())) = 0

let temp_dir () =
  let f = Filename.temp_file "sable_dyn" "" in
  Sys.remove f; Sys.mkdir f 0o755; f

let rm_rf d = ignore (Sys.command ("rm -rf " ^ Filename.quote d))

(* lib k, function j: x := x*3 + c; then calls; then adds variables *)
type fn = { c : int; calls : (int * int) list; vars : int list; indirect : int option }

type prog = {
  nlib : int;
  fns : fn array array;            (* fns.(k).(j) *)
  vals : int64 array;              (* the variable of each library *)
  entry_calls : (int * int) list;  (* what _start calls, in order *)
  start : int;
  exe_needs : int list;            (* DT_NEEDED of the executable *)
}

let gen_prog : prog QCheck.Gen.t =
  let open QCheck.Gen in
  int_range 1 6 >>= fun nlib ->
  (* calls, variables and addresses only go to libraries before k: no recursion *)
  let fn_gen k =
    int_range (-1000) 1000 >>= fun c ->
    (if k = 0 then return [] else list_size (int_range 0 3) (pair (int_range 0 (k - 1)) (int_range 0 2))) >>= fun calls ->
    (if k = 0 then return [] else list_size (int_range 0 2) (int_range 0 (k - 1))) >>= fun vars ->
    (if k = 0 then return None else opt (int_range 0 (k - 1))) >|= fun indirect ->
    { c; calls; vars; indirect } in
  let rec libs k = if k = nlib then return [] else
      map2 List.cons (list_repeat 3 (fn_gen k) >|= Array.of_list) (libs (k + 1)) in
  libs 0 >>= fun fns ->
  list_repeat nlib (map Int64.of_int (int_range (-100000) 100000)) >>= fun vals ->
  list_size (int_range 1 5) (pair (int_range 0 (nlib - 1)) (int_range 0 2)) >>= fun entry_calls ->
  int_range 0 1000 >>= fun start ->
  (* the executable names the libraries it calls; the others come in through
     the libraries' own DT_NEEDED (breadth first) *)
  let direct = List.sort_uniq compare (List.map fst entry_calls) in
  shuffle_l direct >|= fun exe_needs ->
  { nlib; fns = Array.of_list fns; vals = Array.of_list vals; entry_calls; start; exe_needs }

let fname k j = Printf.sprintf "L%d$f%d" k j
let vname k = Printf.sprintf "L%d$v" k

(* the libraries library k refers to *)
let deps p k =
  let d = ref [] in
  Array.iter (fun f ->
      List.iter (fun (k', _) -> d := k' :: !d) f.calls;
      List.iter (fun k' -> d := k' :: !d) f.vars;
      Option.iter (fun k' -> d := k' :: !d) f.indirect) p.fns.(k);
  List.sort_uniq compare !d

let rec model p k j (x : int64) =
  let f = p.fns.(k).(j) in
  let x = Int64.add (Int64.mul x 3L) (Int64.of_int f.c) in
  let x = List.fold_left (fun x (k', j') -> model p k' j' x) x f.calls in
  let x = List.fold_left (fun x k' -> Int64.add x p.vals.(k')) x f.vars in
  match f.indirect with Some k' -> model p k' 0 x | None -> x

let lib_source p k =
  let b = Buffer.create 1024 in
  let pr fmt = Printf.bprintf b fmt in
  pr "    .text\n";
  Array.iteri (fun j f ->
      pr "    .globl %s\n%s:\n" (fname k j) (fname k j);
      pr "    addi sp, sp, -16\n    sd ra, 8(sp)\n";
      pr "    li t0, 3\n    mul a0, a0, t0\n    addi a0, a0, %d\n" f.c;
      List.iter (fun (k', j') -> pr "    call %s\n" (fname k' j')) f.calls;
      List.iter (fun k' -> pr "    la t0, %s\n    ld t1, 0(t0)\n    add a0, a0, t1\n" (vname k')) f.vars;
      (match f.indirect with
       | Some k' -> pr "    la t0, L%d$p%d\n    ld t0, 0(t0)\n    jalr ra, 0(t0)\n" k k'
       | None -> ());
      pr "    ld ra, 8(sp)\n    addi sp, sp, 16\n    ret\n") p.fns.(k);
  pr "    .data\n    .p2align 3\n    .globl %s\n%s:\n    .dword %Ld\n" (vname k) (vname k) p.vals.(k);
  (* addresses: another library's function (R_RISCV_64), our own (R_RISCV_RELATIVE) *)
  List.iter (fun k' -> pr "L%d$p%d:\n    .dword %s\n" k k' (fname k' 0)) (deps p k);
  pr "L%d$self:\n    .dword %s\n" k (fname k 0);
  Buffer.contents b

let exe_source p =
  let b = Buffer.create 512 in
  let pr fmt = Printf.bprintf b fmt in
  pr "    .text\n    .globl _start\n_start:\n    li a0, %d\n" p.start;
  List.iter (fun (k, j) -> pr "    call %s\n" (fname k j)) p.entry_calls;
  let expected = List.fold_left (fun x (k, j) -> model p k j x) (Int64.of_int p.start) p.entry_calls in
  pr "    li t0, %Ld\n    sub a0, a0, t0\n    snez a0, a0\n    li a7, 93\n    ecall\n" expected;
  Buffer.contents b

let build_and_run p =
  let d = temp_dir () in
  let path n = Filename.concat d n in
  Toolchain.write_file ~exec:true (path "ld-sable.so") (Toolchain.shared_runtime "ld-sable.so");
  let libs = Array.make p.nlib None in
  for k = 0 to p.nlib - 1 do
    let soname = Printf.sprintf "libl%d.so" k in
    let needed = List.map (fun k' -> Option.get libs.(k')) (deps p k) in
    let so = Dynamic.link ~dyn:(Dynamic.shared_library ~needed soname) [ Assembler.assemble (lib_source p k) ] in
    Toolchain.write_file ~exec:true (path soname) so;
    libs.(k) <- Some (Dynamic.read_shared so soname)
  done;
  let needed = List.map (fun k -> Option.get libs.(k)) p.exe_needs in
  let exe = Dynamic.link ~dyn:(Dynamic.executable ~interp:(path "ld-sable.so") needed)
      [ Assembler.assemble (exe_source p) ] in
  Toolchain.write_file ~exec:true (path "prog") exe;
  let _, code = Toolchain.run_exe (path "prog") in
  rm_rf d;
  code

let print p =
  String.concat "\n#----\n" (List.init p.nlib (lib_source p) @ [ exe_source p ])
  ^ Printf.sprintf "\n# exe needs %s" (String.concat "," (List.map string_of_int p.exe_needs))

let resolves =
  QCheck.Test.make ~name:"ld-sable.so resolves every JUMP_SLOT and GOT slot" ~count:(count 40)
    (QCheck.make ~print gen_prog)
    (fun p -> if not (have_qemu ()) then QCheck.assume_fail () else build_and_run p = 0)

(* ------------------------------------------------------------ loader errors *)

let run_capture exe =
  let err = Filename.temp_file "sable_err" "" in
  let code = Sys.command (Printf.sprintf "%s %s </dev/null >/dev/null 2>%s" (Toolchain.qemu ()) (Filename.quote exe)
                            (Filename.quote err)) in
  let e = Toolchain.read_file err in
  Sys.remove err;
  (code, e)

let loader_errors () =
  let d = temp_dir () in
  let path n = Filename.concat d n in
  Toolchain.write_file ~exec:true (path "ld-sable.so") (Toolchain.shared_runtime "ld-sable.so");
  let lib = "    .text\n    .globl G\nG:\n    ret\n" in
  let so = Dynamic.link ~dyn:(Dynamic.shared_library "libgone.so") [ Assembler.assemble lib ] in
  let exe = Dynamic.link ~dyn:(Dynamic.executable ~interp:(path "ld-sable.so") [ Dynamic.read_shared so "libgone.so" ])
      [ Assembler.assemble "    .text\n    .globl _start\n_start:\n    call G\n    li a0, 0\n    li a7, 93\n    ecall\n" ] in
  Toolchain.write_file ~exec:true (path "prog") exe;
  (* no libgone.so beside it *)
  let c1, e1 = run_capture (path "prog") in
  let ok1 = c1 = 127 && e1 = "ld-sable: cannot open libgone.so\n" in
  if not ok1 then Printf.printf "missing library: code %d, stderr %S\n" c1 e1;
  (* a libgone.so that does not define G *)
  let so2 = Dynamic.link ~dyn:(Dynamic.shared_library "libgone.so")
      [ Assembler.assemble "    .text\n    .globl H\nH:\n    ret\n" ] in
  Toolchain.write_file ~exec:true (path "libgone.so") so2;
  let c2, e2 = run_capture (path "prog") in
  let ok2 = c2 = 127 && e2 = "ld-sable: undefined symbol: G\n" in
  if not ok2 then Printf.printf "missing symbol: code %d, stderr %S\n" c2 e2;
  (* and with the right library, it runs *)
  Toolchain.write_file ~exec:true (path "libgone.so") so;
  let c3, e3 = run_capture (path "prog") in
  let ok3 = c3 = 0 && e3 = "" in
  if not ok3 then Printf.printf "good library: code %d, stderr %S\n" c3 e3;
  rm_rf d;
  ok1 && ok2 && ok3

let () =
  if not (have_qemu ()) then (print_endline "qemu-riscv64 not found: skipped"; exit 0);
  let ok = loader_errors () in
  Printf.printf "loader errors: %s\n%!" (if ok then "ok" else "FAILED");
  let r = QCheck_base_runner.run_tests ~verbose:true [ resolves ] in
  exit (if ok then r else 1)
