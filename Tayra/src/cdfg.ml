type value = { id : int; width : int; signed : bool }
type binop = Add | Sub | Mul | Div | Mod | Shl | Shr | And | Or | Xor | Eq | Ne | Lt | Le

type op =
  | Const of int
  | Param of int
  | Bin of binop * value * value
  | Not of value
  | Ext of value
  | Mux of value * value * value
  | Load of int * value
  | Store of int * value * value * value option
  | Recv of int * value option
  | Send of int * value * value option
  | Phi of (int * value) list

type instr = { dst : value option; op : op }
type term = Jump of int | Branch of value * int * int | Return of value option
type loop_info = { pipeline : int option; trip : int option; max_trip : int option }

type block = {
  bid : int;
  mutable instrs : instr list;
  mutable term : term;
  mutable preds : int list;
  mutable loop : loop_info option;
}

type origin = { array : string; dims : int list; part : Tast.partition option; bank : int }
type mem_kind = Mem_arg | Mem_local | Mem_rom of int array

type mem = {
  mid : int;
  mname : string;
  mwidth : int;
  msigned : bool;
  depth : int;
  kind : mem_kind;
  ports : int;
  origin : origin;
  written : bool;
}

type stream = { sid : int; sname : string; swidth : int; ssigned : bool; dir : Tast.dir }
type param = { pname : string; pwidth : int; psigned : bool }

type func = {
  name : string;
  mutable blocks : block array;
  mutable entry : int;
  mutable mems : mem list;
  streams : stream list;
  params : param list;
  ret : (int * bool) option;
  pragma : Tast.func_pragma;
  source : Tast.func;
}

let opt = function Some v -> [ v ] | None -> []

let operands = function
  | Const _ | Param _ -> []
  | Bin (_, a, b) -> [ a; b ]
  | Not a | Ext a | Load (_, a) -> [ a ]
  | Mux (c, a, b) -> [ c; a; b ]
  | Store (_, a, d, p) -> a :: d :: opt p
  | Recv (_, p) -> opt p
  | Send (_, d, p) -> d :: opt p
  | Phi l -> List.map snd l

let map_operands f op =
  let o = Option.map f in
  match op with
  | Const _ | Param _ -> op
  | Bin (b, x, y) -> Bin (b, f x, f y)
  | Not x -> Not (f x)
  | Ext x -> Ext (f x)
  | Mux (c, a, b) -> Mux (f c, f a, f b)
  | Load (m, a) -> Load (m, f a)
  | Store (m, a, d, p) -> Store (m, f a, f d, o p)
  | Recv (s, p) -> Recv (s, o p)
  | Send (s, d, p) -> Send (s, f d, o p)
  | Phi l -> Phi (List.map (fun (b, v) -> (b, f v)) l)

let has_effect = function Store _ | Send _ | Recv _ -> true | _ -> false

let succs b =
  match b.term with Jump t -> [ t ] | Branch (_, t, e) -> [ t; e ] | Return _ -> []

let binop_name = function
  | Add -> "add" | Sub -> "sub" | Mul -> "mul" | Div -> "div" | Mod -> "mod" | Shl -> "shl"
  | Shr -> "shr" | And -> "and" | Or -> "or" | Xor -> "xor" | Eq -> "eq" | Ne -> "ne"
  | Lt -> "lt" | Le -> "le"

let v x = Printf.sprintf "%%%d" x.id
let ty x = Printf.sprintf "%c%d" (if x.signed then 'i' else 'u') x.width
let pred = function Some p -> " if " ^ v p | None -> ""

let op_string f op =
  let mem m = (List.find (fun x -> x.mid = m) f.mems).mname in
  let str s = (List.find (fun x -> x.sid = s) f.streams).sname in
  match op with
  | Const c -> Printf.sprintf "const %d" c
  | Param i -> Printf.sprintf "param %s" (List.nth f.params i).pname
  | Bin (b, x, y) -> Printf.sprintf "%s %s, %s" (binop_name b) (v x) (v y)
  | Not x -> "not " ^ v x
  | Ext x -> Printf.sprintf "ext %s %s" (ty x) (v x)
  | Mux (c, a, b) -> Printf.sprintf "mux %s, %s, %s" (v c) (v a) (v b)
  | Load (m, a) -> Printf.sprintf "load %s[%s]" (mem m) (v a)
  | Store (m, a, d, p) -> Printf.sprintf "store %s[%s] = %s%s" (mem m) (v a) (v d) (pred p)
  | Recv (s, p) -> Printf.sprintf "recv %s%s" (str s) (pred p)
  | Send (s, d, p) -> Printf.sprintf "send %s, %s%s" (str s) (v d) (pred p)
  | Phi l -> "phi " ^ String.concat ", " (List.map (fun (b, x) -> Printf.sprintf "[B%d: %s]" b
      (v x)) l)

let term_string = function
  | Jump t -> Printf.sprintf "jump B%d" t
  | Branch (c, t, e) -> Printf.sprintf "branch %s, B%d, B%d" (v c) t e
  | Return (Some x) -> "return " ^ v x
  | Return None -> "return"

let to_string f =
  let b = Buffer.create 1024 in
  Array.iter (fun blk ->
      let loop = match blk.loop with
        | Some { pipeline = Some ii; _ } -> Printf.sprintf "  ; loop header, pipeline II=%d" ii
        | Some _ -> "  ; loop header" | None -> "" in
      Printf.bprintf b "B%d:  ; preds %s%s\n" blk.bid
        (String.concat " " (List.map (Printf.sprintf "B%d") blk.preds)) loop;
      List.iter (fun i -> match i.dst with
          | Some d -> Printf.bprintf b "  %s:%s = %s\n" (v d) (ty d) (op_string f i.op)
          | None -> Printf.bprintf b "  %s\n" (op_string f i.op)) blk.instrs;
      Printf.bprintf b "  %s\n" (term_string blk.term)) f.blocks;
  Buffer.contents b
