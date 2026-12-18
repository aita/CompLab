(* RISC-V RV64IM, the first target:
   the registers are Assem's, the selector Select's, the emitter Emit's.

   Python counterpart: Sable/sable/target/riscv64.py.
   Book: Sable/doc/18-targets.md. *)

open Sable_ir
open Assem

(* How many instructions li takes for [v]: one addi, lui and addi, or at most eight. *)
let li_size v =
  if Select.fits12 v then 1
  else if Int64.compare v (-2147483648L) >= 0 && Int64.compare v 2147483648L < 0 then 2
  else 8

(** At most how many instructions [Emit.emit_function] writes for [code]
    (4 bytes each: RV64IM, no compressed instructions). *)
let max_size (f : Quad.function_) (code : instr list) (colour : Target.colour) =
  let offsets = Hashtbl.create 16 in
  List.iter (fun (s, o) -> Hashtbl.replace offsets s o) (fst (Quadinterp.frame_layout f));
  let col t = Option.value ~default:t (Hashtbl.find_opt colour t) in
  let line_size line =
    let spaced = String.map (fun c -> if c = '\t' then ' ' else c) line in
    let words = List.filter (( <> ) "") (String.split_on_char ' ' spaced) in
    match words with
    | [] -> 0
    | w0 :: _ when w0.[String.length w0 - 1] = ':' -> 0
    | "li" :: _ ->
      li_size (Int64.of_string (List.nth words (List.length words - 1)))
    | ("call" | "la") :: _ -> 2  (* auipc and jalr, auipc and addi *)
    | _ -> 1
  in
  let size = function
    | Move { dst; src; _ } -> if col dst <> col src then 1 else 0
    | Oper { asm = "ret"; _ } -> 5
    | Oper { asm; slot; _ } ->
      let far =
        match slot with
        | Some s
          when not (Emit.fits12 (Option.value ~default:(-(1 lsl 20)) (Hashtbl.find_opt offsets s)))
          ->
          3  (* li t6 (2) and add *)
        | _ -> 0
      in
      List.fold_left (fun n line -> n + line_size line) far (String.split_on_char '\n' asm)
    | Label _ -> 0
  in
  List.fold_left (fun n i -> n + size i) 7 (* the longest prologue *) code

(** A conditional branch reaches ±4 KiB, 1024 instructions: a function that
    may emit more, and still has a short branch, is out of reach. *)
let out_of_reach f code colour =
  let short =
    List.exists
      (function
        | Oper { jumps = Some (_ :: _); asm; _ } ->
          String.length asm > 0 && asm.[0] = 'b' && not (String.contains asm '\n')
        | _ -> false)
      code
  in
  short && max_size f code colour > 1024

(** la is auipc and addi; li one instruction to 8, as max_size counts them
    (target/riscv64.py RiscV64.remat_size). *)
let remat_size i =
  let lines = String.split_on_char '\n' (asm_text i) in
  match Target.words (List.hd lines) with
  | "la" :: _ -> 2 + List.length lines - 1  (* a real constant from the pool: la t6 and fld *)
  | "li" :: rest ->
    (* a real constant is li t6 and fmv.d.x *)
    let v = Int64.of_string (List.nth rest (List.length rest - 1)) in
    li_size v + List.length lines - 1
  | _ -> 1

let rec target : Target.t =
  { machine = Riscv64;
    int =
      { names; args; ret = List.hd args; temps; callee; move_asm = "mv `d0, `s0";
        naive_scratch = [ num "t0"; num "t1"; num "t2" ] };
    float =
      { names = fnames; args = fargs; ret = List.hd fargs; temps = ftemps; callee = fcallee;
        move_asm = "fmv.d `d0, `s0"; naive_scratch = [ fnum "ft0"; fnum "ft1"; fnum "ft2" ] };
    wide = [];
    zero = Some zero;
    fp;
    link = t2;
    kmin = 9;
    k_reason = "a0..a7 are needed for every call";
    prelude = [ "    .text" ];
    format = (fun phys colour i -> format_instr ?colour ~phys i);
    select =
      (fun fsig f callee_saved long tune ->
        if long then Select.select_long ~fsig target f callee_saved tune
        else Select.select ~fsig target f callee_saved tune);
    out_of_reach;
    remat = Target.remat_with ~fp ~remat_ops:[ "li"; "la" ] ~frame_ops:[ "addi" ];
    remat_size;
    spill_load =
      (fun r slot real ->
        oper ~slot ((if real then "fld" else "ld") ^ " `d0, {off}(`s0)") [ r ] [ fp ]);
    spill_store =
      (fun r slot real ->
        oper ~slot ((if real then "fsd" else "sd") ^ " `s0, {off}(`s1)") [] [ r; fp ]);
    emit_function =
      (fun globl light f code colour offsets ->
        Emit.emit_function ~globl ~light f code colour offsets) }
