open Cdfg

type res = R_add | R_cmp | R_mul | R_div | R_port of int | R_stream of int

let resource = function
  | Bin ((Add | Sub), _, _) -> Some R_add
  | Bin ((Eq | Ne | Lt | Le), _, _) -> Some R_cmp
  | Bin (Mul, _, _) -> Some R_mul
  | Bin ((Div | Mod), _, _) -> Some R_div
  | Load (m, _) | Store (m, _, _, _) -> Some (R_port m)
  | Recv (s, _) | Send (s, _, _) -> Some (R_stream s)
  | _ -> None

let res_name = function
  | R_add -> "add" | R_cmp -> "cmp" | R_mul -> "mul" | R_div -> "div"
  | R_port m -> Printf.sprintf "port%d" m | R_stream s -> Printf.sprintf "stream%d" s

let width (i : instr) = match i.dst with Some d -> d.width | None -> 1

let latency (i : instr) =
  match i.op with
  | Bin (Mul, _, _) -> if width i <= 16 then 1 else 2
  | Bin ((Div | Mod), a, _) -> a.width + 1
  | Load _ -> 1
  | _ -> 0

let busy (i : instr) = match i.op with Bin ((Div | Mod), _, _) -> latency i | _ -> 1

let log2 w = log (float_of_int (max w 2)) /. log 2.

let delay ~is_const (i : instr) =
  match i.op with
  | Bin ((Add | Sub), _, _) -> 0.5 +. (0.05 *. float_of_int (width i))
  | Bin ((Eq | Ne | Lt | Le), a, _) -> 0.5 +. (0.05 *. float_of_int a.width)
  | Bin ((And | Or | Xor), _, _) | Not _ -> 0.1
  | Bin ((Shl | Shr), _, b) when is_const b -> 0.
  | Bin ((Shl | Shr), a, _) -> 0.3 *. log2 a.width
  | Mux _ -> 0.2
  | Store _ -> 0.5
  | Recv _ | Send _ -> 0.1
  | _ -> 0.

let default_clock = 10.
