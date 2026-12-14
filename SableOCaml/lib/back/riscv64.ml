(* RISC-V RV64IM, the first target (port of Sable/sable/target/riscv64.py):
   the registers are Assem's, the selector Select's, the emitter Emit's. *)

open Sable_ir
open Assem

(** At most how many instructions [Emit.emit_function] writes for [code]
    (4 bytes each: RV64IM, no compressed instructions). *)
let max_size (f : Quad.function_) (code : instr list) (colour : Target.colour) =
  let offsets = Hashtbl.create 16 in
  List.iter (fun (s, o) -> Hashtbl.replace offsets s o) (fst (Quadinterp.frame_layout f));
  let col t = Option.value ~default:t (Hashtbl.find_opt colour t) in
  let n = ref 7 in  (* the longest prologue *)
  List.iter
    (function
      | Move { dst; src; _ } -> if col dst <> col src then incr n
      | Oper { asm = "ret"; _ } -> n := !n + 5
      | Oper { asm; slot; _ } ->
        List.iter
          (fun line ->
            let w = List.filter (fun x -> x <> "") (String.split_on_char ' ' (String.map (fun c -> if c = '\t' then ' ' else c) line)) in
            match w with
            | [] -> ()
            | w0 :: _ when w0.[String.length w0 - 1] = ':' -> ()
            | "li" :: _ ->
              let v = Int64.of_string (List.nth w (List.length w - 1)) in
              n := !n + if Select.fits12 v then 1 else if Int64.compare v (-2147483648L) >= 0 && Int64.compare v 2147483648L < 0 then 2 else 8
            | ("call" | "la") :: _ -> n := !n + 2  (* auipc and jalr, auipc and addi *)
            | _ -> incr n)
          (String.split_on_char '\n' asm);
        (match slot with
         | Some s when not (Emit.fits12 (Option.value ~default:(-(1 lsl 20)) (Hashtbl.find_opt offsets s))) ->
           n := !n + 3  (* li t6 (2) and add *)
         | _ -> ())
      | Label _ -> ())
    code;
  !n

(** A conditional branch reaches ±4 KiB, 1024 instructions: a function that
    may emit more, and still has a short branch, is out of reach. *)
let out_of_reach f code colour =
  let short =
    List.exists
      (function
        | Oper { jumps = Some (_ :: _); asm; _ } -> String.length asm > 0 && asm.[0] = 'b' && not (String.contains asm '\n')
        | _ -> false)
      code
  in
  short && max_size f code colour > 1024

let target : Target.t =
  { name = "riscv64";
    regs = names;
    wide = [];
    zero = Some zero;
    fp;
    args;
    ret = List.hd args;
    link = t2;
    temps;
    callee;
    kmin = 9;
    k_reason = "a0..a7 are needed for every call";
    naive_scratch = [ num "t0"; num "t1"; num "t2" ];
    move_asm = "mv `d0, `s0";
    prelude = [ "    .text" ];
    format = (fun colour i -> format_instr ?colour i);
    select = (fun f callee_saved long tune -> if long then Select.select_long f callee_saved tune else Select.select f callee_saved tune);
    out_of_reach;
    spill_load = (fun r slot -> oper ~slot "ld `d0, {off}(`s0)" [ r ] [ fp ]);
    spill_store = (fun r slot -> oper ~slot "sd `s0, {off}(`s1)" [] [ r; fp ]);
    emit_function = (fun globl light f code colour offsets -> Emit.emit_function ~globl ~light f code colour offsets) }
