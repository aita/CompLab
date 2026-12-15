(* Assembly output: frames, prologues and epilogues, data (port of
   Sable/sable/emit.py, without the runtime: the runtime is linked as
   separate objects). *)

open Sable_ir
open Quad
open Assem

let fits12 v = -2048 <= v && v < 2048

let needs_frame (f : function_) (code : instr list) =
  Ordered_table.length f.slots > 0
  || List.exists
       (function
         | Oper { asm; dst; src; _ } ->
           (String.length asm >= 5 && String.sub asm 0 5 = "call ")
           || (String.length asm >= 4 && String.sub asm 0 4 = "jal ")
           || List.mem fp src || List.mem fp dst
         | Move { dst; src; _ } -> dst = fp || src = fp
         | Label _ -> false)
       code

let replace_all s sub by =
  let b = Buffer.create (String.length s) in
  let n = String.length s and m = String.length sub in
  let i = ref 0 in
  while !i < n do
    if !i + m <= n && String.sub s !i m = sub then (Buffer.add_string b by; i := !i + m)
    else (Buffer.add_char b s.[!i]; incr i)
  done;
  Buffer.contents b

(* ^(ld|lbu|sd|sb) `([sd])0, \{off\}\(`s(\d)\)$ *)
let match_mem text =
  match String.index_opt text ' ' with
  | None -> None
  | Some sp ->
    let ins = String.sub text 0 sp in
    let rest = String.sub text (sp + 1) (String.length text - sp - 1) in
    if List.mem ins [ "ld"; "lbu"; "sd"; "sb" ] && String.length rest = String.length "`d0, {off}(`s0)"
       && rest.[0] = '`' && (rest.[1] = 's' || rest.[1] = 'd')
       && String.sub rest 2 11 = "0, {off}(`s" && rest.[13] >= '0' && rest.[13] <= '9' && rest.[14] = ')'
    then Some (ins, rest.[1], rest.[13])
    else None

let emit_function ?(globl = false) ?(light = false) (f : function_) (code : instr list) (colour : (int, int) Hashtbl.t) (offsets : (int, int) Hashtbl.t) =
  let _, size = Quadinterp.frame_layout f in
  let framed = needs_frame f code in
  (* -O: a frame under 2 KiB set up and taken down sp-relative; a shrink-wrapped
     routine sets it up at its frame label and returns without one before it *)
  let wrap = Layout.frame_label f in
  let start = if List.exists (function Label { label; _ } -> label = wrap | _ -> false) code then wrap else f.name in
  let light = light && size < 2048 in
  let inside = ref false in
  let out = ref [] in
  let add l = out := l :: !out in
  if globl || f.name = "sable_main" then add ("    .globl " ^ f.name);
  add "    .p2align 2";
  let name t = reg_name ~colour t in
  let col t = Option.value ~default:t (Hashtbl.find_opt colour t) in
  List.iter
    (fun i ->
      match i with
      | Label { label; _ } ->
        add (label ^ ":");
        if label = start then inside := true;
        if label = start && framed && light then
          List.iter add
            [ Printf.sprintf "    addi sp, sp, %d" (-size); Printf.sprintf "    sd ra, %d(sp)" (size - 8);
              Printf.sprintf "    sd s0, %d(sp)" (size - 16); Printf.sprintf "    addi s0, sp, %d" size ]
        else if label = start && framed then begin
          List.iter add [ "    addi sp, sp, -16"; "    sd ra, 8(sp)"; "    sd s0, 0(sp)"; "    addi s0, sp, 16" ];
          if size > 16 then
            if fits12 (16 - size) then add (Printf.sprintf "    addi sp, sp, %d" (16 - size))
            else (add (Printf.sprintf "    li t6, %d" (size - 16)); add "    sub sp, sp, t6")
        end
      | Move { dst; src; _ } -> if col dst <> col src then add (Printf.sprintf "    mv %s, %s" (name dst) (name src))
      | Oper { asm = "ret"; _ } ->
        if framed && !inside && light then
          List.iter add
            [ Printf.sprintf "    ld ra, %d(sp)" (size - 8); Printf.sprintf "    ld s0, %d(sp)" (size - 16);
              Printf.sprintf "    addi sp, sp, %d" size ]
        else if framed && !inside then
          List.iter add [ "    ld ra, -8(s0)"; "    mv t6, s0"; "    ld s0, -16(s0)"; "    mv sp, t6" ];
        add "    ret"
      | Oper { asm; dst; src; slot; _ } ->
        let text =
          match slot with
          | None -> asm
          | Some s ->
            let off = Hashtbl.find offsets s in
            if fits12 off then replace_all asm "{off}" (string_of_int off)
            else if asm = "addi `d0, `s0, {off}" then Printf.sprintf "li t6, %d\n    add `d0, `s0, t6" off
            else (
              match match_mem asm with
              | Some (ins, kind, base) ->
                Printf.sprintf "li t6, %d\n    add t6, `s%c, t6\n    %s `%c0, 0(t6)" off base ins kind
              | None -> failwith ("emit: " ^ asm))
        in
        add (format_instr ~colour (oper text dst src)))
    code;
  List.rev !out

let bit_length n =
  let rec go n k = if n = 0 then k else go (n lsr 1) (k + 1) in
  go n 0

(** The module's assembly, without the runtime: [target] emits the routines;
    the data is the same on every target. *)
let emit_module ?(light = false) ~(target : Target.t) (m : module_) (code : (string, instr list) Hashtbl.t)
    (colours : (string, (int, int) Hashtbl.t) Hashtbl.t) =
  let offsets = Hashtbl.create 64 in
  List.iter (fun f -> List.iter (fun (s, o) -> Hashtbl.replace offsets s o) (fst (Quadinterp.frame_layout f))) m.functions;
  let lines = ref (List.rev ("# generated by Sable" :: target.prelude)) in
  let add l = lines := l :: !lines in
  List.iter
    (fun (f : function_) ->
      let colour = Option.value ~default:(Hashtbl.create 1) (Hashtbl.find_opt colours f.name) in
      List.iter add (target.emit_function (List.mem f.name m.exports) light f (Hashtbl.find code f.name) colour offsets))
    m.functions;
  let ro = List.filter (fun d -> d.readonly) m.data in
  let data = List.filter (fun d -> (not d.readonly) && d.init <> None) m.data in
  let bss = List.filter (fun d -> d.init = None) m.data in
  let p2 d = Printf.sprintf "    .p2align %d" (bit_length (max d.dalign 1) - 1) in
  List.iter
    (fun (section, items) ->
      if items <> [] then begin
        add ("    " ^ section);
        List.iter
          (fun d ->
            let init = Option.get d.init in
            add (p2 d);
            if List.mem d.label m.exports then add ("    .globl " ^ d.label);
            add (d.label ^ ":");
            let n = String.length init in
            let k = ref 0 in
            while !k < n do
              let len = min 16 (n - !k) in
              add ("    .byte " ^ String.concat ", " (List.init len (fun j -> string_of_int (Char.code init.[!k + j]))));
              k := !k + 16
            done;
            if d.dsize > n then add (Printf.sprintf "    .zero %d" (d.dsize - n)))
          items
      end)
    [ (".section .rodata", ro); (".data", data) ];
  if bss <> [] then begin
    add "    .bss";
    List.iter (fun d ->
        add (p2 d);
        if List.mem d.label m.exports then add ("    .globl " ^ d.label);
        add (d.label ^ ":"); add (Printf.sprintf "    .zero %d" d.dsize)) bss
  end;
  String.concat "\n" (List.filter (fun x -> x <> "") (List.rev !lines)) ^ "\n"
