(* Small helpers on [Hashtbl]s used as multimaps and counters (see tbl.mli).

   Python counterpart: (dict helpers used throughout sable/). *)

let find_or tbl k ~default = Option.value (Hashtbl.find_opt tbl k) ~default
let list tbl k = find_or tbl k ~default:[]
let push tbl k v = Hashtbl.replace tbl k (v :: list tbl k)
let count tbl k = find_or tbl k ~default:0
let incr tbl k = Hashtbl.replace tbl k (count tbl k + 1)
