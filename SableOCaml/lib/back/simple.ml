(* Copy propagation, dominator-based value numbering, dead-code elimination
   and address folding.

   Python counterpart: Sable/sable/opt/simple.py.
   Book: Sable/doc/05-scalar.md §2-§5.
   Algorithm: dominator-based value numbering (Briggs, Cooper and Simpson 1997). *)

open Sable_ir
open Quad

(* Copy propagation: a temp defined by a copy is replaced by its source. *)

(* The temps a quad uses as a base address (which must stay temps). *)
let bases_of_quad = function
  | Load { base; _ } | Store { base; _ } -> [ base ]
  | FrameAddr { base = Some b; _ } -> [ b ]
  | _ -> []

(* The aliases of one round: a copy x := y (unless x is [kept]), and a φ
   whose arguments are all y (or x itself), make x an alias of y. *)
let round_aliases (f : function_) kept : (temp, operand) Hashtbl.t =
  let alias = Hashtbl.create 64 in
  let of_phi phi =
    let others = List.filter (fun a -> a <> Temp phi.dst) (List.map snd phi.args) in
    match List.sort_uniq compare others with [ v ] -> Hashtbl.replace alias phi.dst v | _ -> ()
  in
  let of_quad = function
    | Copy { dst; src } when not (Hashtbl.mem kept dst) -> Hashtbl.replace alias dst src
    | _ -> ()
  in
  List.iter
    (fun b ->
      List.iter of_phi b.phis;
      List.iter of_quad b.body)
    (blocks f);
  alias

(* What an operand stands for, following the chain of aliases. *)
let resolve alias o =
  let n_alias = Hashtbl.length alias in
  let rec go o n =
    match o with
    | Temp t when Hashtbl.mem alias t ->
      if n + 1 > n_alias then failwith "cycle of copies";
      go (Hashtbl.find alias t) (n + 1)
    | _ -> o
  in
  go o 0

(* The temp at the end of [t]'s chain of aliases to temps. *)
let rec resolve_base alias t =
  match Hashtbl.find_opt alias t with Some (Temp n) -> resolve_base alias n | _ -> t

(* Base addresses first: they follow temps only, and pin their copies. *)
let rebase_and_pin (f : function_) alias kept =
  let rebase = function
    | Load r -> r.base <- resolve_base alias r.base
    | Store r -> r.base <- resolve_base alias r.base
    | FrameAddr ({ base = Some x; _ } as r) -> r.base <- Some (resolve_base alias x)
    | _ -> ()
  in
  let pin base = if Hashtbl.mem alias base then Hashtbl.replace kept base () in
  List.iter
    (fun b ->
      List.iter
        (fun q ->
          rebase q;
          List.iter pin (bases_of_quad q))
        b.body)
    (blocks f)

(* Drop the aliased φs and copies (a pinned φ becomes a copy) and rewrite
   every operand. *)
let drop_aliases (f : function_) alias kept =
  let find = resolve alias in
  let pinned_copy phi =
    if Hashtbl.mem kept phi.dst then Some (Copy { dst = phi.dst; src = find (Temp phi.dst) })
    else None
  in
  let kept_quad = function
    | Copy { dst; _ } -> not (Hashtbl.mem alias dst && not (Hashtbl.mem kept dst))
    | _ -> true
  in
  List.iter
    (fun b ->
      let pinned = List.filter_map pinned_copy b.phis in
      b.phis <- List.filter (fun phi -> not (Hashtbl.mem alias phi.dst)) b.phis;
      b.body <- List.filter kept_quad (pinned @ b.body);
      List.iter (fun phi -> map_operands find (Phi phi)) b.phis;
      List.iter (map_operands find) b.body;
      map_term_operands find b.term)
    (blocks f)

(* Repeated until no copy is left: a copy x := y, and a φ whose arguments
   are all y (or x itself), make x an alias of y. A copy whose destination is
   used as a base address is kept ([kept]), since the base cannot become an
   immediate. True if anything changed. *)
let copyprop (f : function_) : bool =
  let kept = Hashtbl.create 16 in
  let rec loop changed =
    let alias = round_aliases f kept in
    if Hashtbl.length alias = 0 then changed
    else begin
      rebase_and_pin f alias kept;
      drop_aliases f alias kept;
      loop true
    end
  in
  loop false

(* Value numbering over the dominator tree: a pure quad computed before is replaced by a copy. *)

let commutative = [ ADD; MUL; AND; OR; XOR; EQ; NE ]

type kv = KT of temp | KI of int64

type key =
  | KBin of op * kv * kv
  | KAddr of string
  | KFrame of slot_id option * temp option
  | KCheck of int * op * kv * kv

let kv = function Imm v -> KI v | Temp t -> KT t

(* Python compares repr(x) > repr(y): an int prints as digits, an immediate as ('imm', v). *)
let repr = function KT t -> string_of_int t | KI v -> "('imm', " ^ Int64.to_string v ^ ")"

(* The key of a pure quad: its op and operands (in a fixed order when it
   commutes), or None. *)
let vn_key = function
  | Bin { op; a; b; _ } ->
    let x = kv a and y = kv b in
    let x, y = if List.mem op commutative && repr x > repr y then (y, x) else (x, y) in
    Some (KBin (op, x, y))
  | Addr { sym; _ } -> Some (KAddr sym)
  | FrameAddr { slot; base; _ } -> Some (KFrame (slot, base))
  | _ -> None

(* The tables of value numbering, with what the current block added; made once per routine,
   mutated while its blocks are numbered. *)
type tables = {
  table : (key, temp) Hashtbl.t;  (** the temp that holds each key's value *)
  checks : (key, unit) Hashtbl.t;  (** the checks made *)
  mutable added : key list;  (** the keys the current block put in [table] (removed at its end) *)
  mutable added_checks : key list;  (** the same for [checks] *)
  mutable changed : bool;  (** some quad was replaced *)
}

(* A quad of the block being numbered: a copy of the earlier result, nothing
   for a check made before, or itself (its key added). *)
let number_quad tb q =
  match vn_key q with
  | Some k -> (
    let dst = List.hd (defs q) in
    match Hashtbl.find_opt tb.table k with
    | Some t ->
      tb.changed <- true;
      Some (Copy { dst; src = Temp t })
    | None ->
      Hashtbl.replace tb.table k dst;
      tb.added <- k :: tb.added;
      Some q)
  | None -> (
    match q with
    | Check { code; rel; a; b } ->
      let ck = KCheck (code, rel, kv a, kv b) in
      if Hashtbl.mem tb.checks ck then begin
        tb.changed <- true;
        None
      end
      else begin
        Hashtbl.replace tb.checks ck ();
        tb.added_checks <- ck :: tb.added_checks;
        Some q
      end
    | _ -> Some q)

(* Dominator-based value numbering: walking the dominator tree, a pure quad
   whose key (op and operands) was computed in a dominating block becomes a
   copy of that result, and a check made before is dropped. The tables hold
   what the blocks on the path from the entry added. *)
let dvnt (f : function_) : bool =
  let d = Dom.dominators f in
  let tb =
    { table = Hashtbl.create 64; checks = Hashtbl.create 16; added = []; added_checks = [];
      changed = false }
  in
  let rec walk = function
    | [] -> ()
    | `Leave (added, added_checks) :: rest ->
      List.iter (Hashtbl.remove tb.table) added;
      List.iter (Hashtbl.remove tb.checks) added_checks;
      walk rest
    | `Enter b :: rest ->
      let blk = block f b in
      (* what the block adds to the tables, to be taken out when leaving its subtree *)
      tb.added <- [];
      tb.added_checks <- [];
      blk.body <- List.filter_map (number_quad tb) blk.body;
      let leave = `Leave (tb.added, tb.added_checks) in
      walk (List.map (fun c -> `Enter c) (Dom.children d b) @ (leave :: rest))
  in
  walk [ `Enter f.entry ];
  tb.changed

(* Dead-code elimination: quads without effect whose result is never used. *)

(** Pure, or a load: neither has an effect if its result is unused. *)
let removable q = is_pure q || (match q with Load _ -> true | _ -> false)

(* The quad or φ that defines each temp. *)
let definitions (f : function_) =
  let defq : (temp, quad) Hashtbl.t = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iter (fun p -> Hashtbl.replace defq p.dst (Phi p)) b.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace defq t q) (defs q)) b.body)
    (blocks f);
  defq

(* The temps that quads with an effect and terminators use, then those their definitions use. *)
let live_temps (f : function_) defq =
  let live = Hashtbl.create 64 in
  (* mark the temps not yet live; the new ones, to propagate from *)
  let mark work us =
    List.fold_left
      (fun work t ->
        if Hashtbl.mem live t then work
        else begin
          Hashtbl.replace live t ();
          t :: work
        end)
      work us
  in
  let roots =
    List.fold_left
      (fun work b ->
        let work =
          List.fold_left (fun work q -> if removable q then work else mark work (uses q)) work
            b.body
        in
        mark work (term_uses b.term))
      [] (blocks f)
  in
  let rec propagate = function
    | [] -> ()
    | t :: rest ->
      propagate (match Hashtbl.find_opt defq t with Some q -> mark rest (uses q) | None -> rest)
  in
  propagate roots;
  live

(* Remove the removable quads and φs that define nothing live; a branch with both targets
   the same becomes a jump.  Whether anything was removed. *)
let remove_dead (f : function_) live =
  let changed = ref false in
  List.iter
    (fun b ->
      let n = List.length b.phis + List.length b.body in
      b.phis <- List.filter (fun p -> Hashtbl.mem live p.dst) b.phis;
      b.body <-
        List.filter (fun q -> (not (removable q)) || List.exists (Hashtbl.mem live) (defs q))
          b.body;
      (match b.term with
       | Branch { then_; else_; _ } when then_ = else_ -> b.term <- Jump { target = then_ }
       | _ -> ());
      if n <> List.length b.phis + List.length b.body then changed := true)
    (blocks f);
  !changed

(* Mark the temps that quads with an effect and terminators use, then
   those their definitions use; remove the removable quads and φs that
   define nothing live, and the results of calls no one reads. *)
let dce (f : function_) : bool =
  let live = live_temps f (definitions f) in
  let changed = remove_dead f live in
  List.iter
    (fun b ->
      List.iter
        (function
          | Call ({ dst = Some d; _ } as r) when not (Hashtbl.mem live d) -> r.dst <- None
          | _ -> ())
        b.body)
    (blocks f);
  changed

(* Address folding: base + constant folded into the offset of a load or store. *)

(* A temp defined as another temp plus a constant.  [huge]: the constant is
   - min_int, 2^63 in Python and min_int again in Int64. *)
type sum = { addend : temp; constant : int64; huge : bool }

(* The temps defined as another temp plus or minus a constant. *)
let sums_of (f : function_) =
  let sums = Hashtbl.create 16 in
  List.iter
    (fun b ->
      List.iter
        (function
          | Bin { dst; op = ADD; a = Temp a; b = Imm v } ->
            Hashtbl.replace sums dst { addend = a; constant = v; huge = false }
          | Bin { dst; op = SUB; a = Temp a; b = Imm v } ->
            Hashtbl.replace sums dst
              { addend = a; constant = Int64.neg v; huge = v = Int64.min_int }
          | _ -> ())
        b.body)
    (blocks f);
  sums

(* [off + c] as Python computes it, if it is the int64 sum: Python's sum is
   unbounded, and one that overflows 64 bits is far out of range.
   off + 2^63 is an int64 only for a negative off, and then o is that sum. *)
let exact_offset off { constant = c; huge; _ } =
  let o = Int64.add off c in
  let exact =
    if huge then Int64.compare off 0L < 0
    else
      not
        (Int64.compare off 0L >= 0 = (Int64.compare c 0L >= 0)
        && Int64.compare o 0L >= 0 <> (Int64.compare off 0L >= 0))
  in
  if exact then Some o else None

let addrfold (f : function_) : bool =
  let sums = sums_of f in
  let changed = ref false in
  let fold base off set =
    match Hashtbl.find_opt sums base with
    | Some sum -> (
      match exact_offset off sum with
      (* the offset must fit a 12-bit immediate *)
      | Some o when Int64.compare (-2048L) o <= 0 && Int64.compare o 2048L < 0 ->
        set sum.addend o;
        changed := true
      | _ -> ())
    | None -> ()
  in
  List.iter
    (fun b ->
      List.iter
        (function
          | Load r ->
            fold r.base r.off (fun nb o ->
                r.base <- nb;
                r.off <- o)
          | Store r ->
            fold r.base r.off (fun nb o ->
                r.base <- nb;
                r.off <- o)
          | _ -> ())
        b.body)
    (blocks f);
  !changed
