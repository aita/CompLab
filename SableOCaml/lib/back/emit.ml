(* Assembly output: frames, prologues and epilogues, data (without the
   runtime: the runtime is linked as separate objects).

   Python counterpart: Sable/sable/emit.py.
   Book: Sable/doc/09-emit.md. *)

open Sable_ir
open Quad
open Assem

let fits12 v = -2048 <= v && v < 2048

(* ^(ld|lbu|sd|sb) `([sd])0, \{off\}\(`s(\d)\)$ *)
let match_mem text =
  match String.index_opt text ' ' with
  | None -> None
  | Some sp ->
    let ins = String.sub text 0 sp in
    let rest = String.sub text (sp + 1) (String.length text - sp - 1) in
    if List.mem ins [ "ld"; "lbu"; "sd"; "sb"; "fld"; "fsd" ]
       && String.length rest = String.length "`d0, {off}(`s0)"
       && rest.[0] = '`' && (rest.[1] = 's' || rest.[1] = 'd')
       && String.sub rest 2 11 = "0, {off}(`s" && rest.[13] >= '0' && rest.[13] <= '9'
       && rest.[14] = ')'
    then Some (ins, rest.[1], rest.[13])
    else None

(* A slot's offset in an instruction: past 12 bits, through t6. *)
let frame_offset asm off =
  if fits12 off then Target.replace_all asm "{off}" (string_of_int off)
  else if asm = "addi `d0, `s0, {off}" then Printf.sprintf "li t6, %d\n    add `d0, `s0, t6" off
  else
    match match_mem asm with
    | Some (ins, kind, base) ->
      Printf.sprintf "li t6, %d\n    add t6, `s%c, t6\n    %s `%c0, 0(t6)" off base ins kind
    | None -> failwith ("emit: " ^ asm)

let emit_function ?(globl = false) ?(light = false) (f : function_) (code : instr list)
    (colour : (int, int) Hashtbl.t) (offsets : (int, int) Hashtbl.t) =
  let _, size = Quadinterp.frame_layout f in
  (* -O: a frame under 2 KiB set up and taken down sp-relative; a shrink-wrapped
     routine sets it up at its frame label and returns without one before it *)
  let light = light && size < 2048 in
  let prologue size =
    if light then
      [ Printf.sprintf "    addi sp, sp, %d" (-size); Printf.sprintf "    sd ra, %d(sp)" (size - 8);
        Printf.sprintf "    sd s0, %d(sp)" (size - 16); Printf.sprintf "    addi s0, sp, %d" size ]
    else
      [ "    addi sp, sp, -16"; "    sd ra, 8(sp)"; "    sd s0, 0(sp)"; "    addi s0, sp, 16" ]
      @ if size <= 16 then []
        else if fits12 (16 - size) then [ Printf.sprintf "    addi sp, sp, %d" (16 - size) ]
        else [ Printf.sprintf "    li t6, %d" (size - 16); "    sub sp, sp, t6" ]
  in
  let epilogue size =
    if light then
      [ Printf.sprintf "    ld ra, %d(sp)" (size - 8);
        Printf.sprintf "    ld s0, %d(sp)" (size - 16);
        Printf.sprintf "    addi sp, sp, %d" size ]
    else [ "    ld ra, -8(s0)"; "    mv t6, s0"; "    ld s0, -16(s0)"; "    mv sp, t6" ]
  in
  let header =
    (if globl || f.name = "sable_main" then [ "    .globl " ^ f.name ] else [])
    @ [ "    .p2align 2" ]
  in
  Common.emit_code ~fp ~format:(fun phys colour i -> format_instr ~colour ~phys i) ~header
    ~calls:[ "call "; "jal " ]
    ~prologue ~epilogue ~frame_offset f code colour offsets

let bit_length n =
  let rec go n k = if n = 0 then k else go (n lsr 1) (k + 1) in
  go n 0

(* The data: .rodata, .data and .bss, each item aligned and labelled (emit.py data_lines). *)
let data_lines (m : module_) =
  let p2 d = Printf.sprintf "    .p2align %d" (bit_length (max d.dalign 1) - 1) in
  let label d =
    (if List.mem d.label m.exports then [ "    .globl " ^ d.label ] else []) @ [ d.label ^ ":" ]
  in
  let bytes init =
    List.init
      ((String.length init + 15) / 16)
      (fun row ->
        let k = 16 * row in
        let len = min 16 (String.length init - k) in
        "    .byte "
        ^ String.concat ", " (List.init len (fun j -> string_of_int (Char.code init.[k + j]))))
  in
  let initialised d =
    let init = Option.get d.init in
    let zeros = d.dsize - String.length init in
    (p2 d :: label d) @ bytes init
    @ if zeros > 0 then [ Printf.sprintf "    .zero %d" zeros ] else []
  in
  let section name items lines =
    if items = [] then [] else ("    " ^ name) :: List.concat_map lines items
  in
  List.concat
    [ section ".section .rodata" (List.filter (fun d -> d.readonly) m.data) initialised;
      section ".data"
        (List.filter (fun d -> (not d.readonly) && d.init <> None) m.data)
        initialised;
      section ".bss" (List.filter (fun d -> d.init = None) m.data)
        (fun d -> (p2 d :: label d) @ [ Printf.sprintf "    .zero %d" d.dsize ]) ]

(** The module's assembly, without the runtime: [target] emits the routines;
    the data is the same on every target. *)
let emit_module ?(light = false) ~(target : Target.t) (m : module_)
    (code : (string, instr list) Hashtbl.t)
    (colours : (string, (int, int) Hashtbl.t) Hashtbl.t) =
  let offsets = Hashtbl.create 64 in
  List.iter
    (fun f ->
      List.iter (fun (s, o) -> Hashtbl.replace offsets s o) (fst (Quadinterp.frame_layout f)))
    m.functions;
  let routine (f : function_) =
    let colour = Option.value ~default:(Hashtbl.create 1) (Hashtbl.find_opt colours f.name) in
    target.emit_function (List.mem f.name m.exports) light f (Hashtbl.find code f.name) colour
      offsets
  in
  let lines = ("# generated by Sable" :: target.prelude) @ List.concat_map routine m.functions in
  (* the real constants of AArch64 and x86-64 *)
  let lines = lines @ Common.pool lines in
  let lines = lines @ data_lines m in
  String.concat "\n" (List.filter (fun x -> x <> "") lines) ^ "\n"
