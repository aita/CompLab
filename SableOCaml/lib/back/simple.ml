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

(* Repeated until no copy is left: a copy x := y, and a φ whose arguments
   are all y (or x itself), make x an alias of y. A copy whose destination is
   used as a base address is kept ([kept]), since the base cannot become an
   immediate. True if anything changed. *)
let copyprop (f : function_) : bool =
  let changed = ref false in
  let kept = Hashtbl.create 16 in
  let rec loop () =
    (* the aliases this round *)
    let alias : (temp, operand) Hashtbl.t = Hashtbl.create 64 in
    List.iter
      (fun b ->
        List.iter
          (fun p ->
            let vals = List.sort_uniq compare (List.filter (fun a -> a <> Temp p.pdst) (List.map snd p.pargs)) in
            match vals with [ v ] -> Hashtbl.replace alias p.pdst v | _ -> ())
          b.phis;
        List.iter
          (function
            | Copy { dst; src } when not (Hashtbl.mem kept dst) -> Hashtbl.replace alias dst src
            | _ -> ())
          b.body)
      (blocks f);
    if Hashtbl.length alias = 0 then !changed
    else begin
      changed := true;
      let n_alias = Hashtbl.length alias in

      (* what an operand stands for, following the chain of aliases *)
      let find o =
        let rec go o n =
          match o with
          | Temp t when Hashtbl.mem alias t ->
            if n + 1 > n_alias then failwith "cycle of copies";
            go (Hashtbl.find alias t) (n + 1)
          | _ -> o
        in
        go o 0
      in
      let rec find_base t =
        match Hashtbl.find_opt alias t with
        | Some (Temp n) -> find_base n
        | _ -> t
      in

      (* base addresses first: they follow temps only, and pin their copies *)
      List.iter
        (fun b ->
          List.iter
            (fun q ->
              (match q with
               | Load r -> r.base <- find_base r.base
               | Store r -> r.base <- find_base r.base
               | FrameAddr ({ base = Some x; _ } as r) -> r.base <- Some (find_base x)
               | _ -> ());
              List.iter (fun base -> if Hashtbl.mem alias base then Hashtbl.replace kept base ()) (bases_of_quad q))
            b.body)
        (blocks f);

      (* then drop the aliased φs and copies (a pinned φ becomes a copy) and
         rewrite every operand *)
      List.iter
        (fun b ->
          let pinned =
            List.filter_map
              (fun p -> if Hashtbl.mem kept p.pdst then Some (Copy { dst = p.pdst; src = find (Temp p.pdst) }) else None)
              b.phis
          in
          b.phis <- List.filter (fun p -> not (Hashtbl.mem alias p.pdst)) b.phis;
          b.body <- pinned @ b.body;
          b.body <-
            List.filter
              (function
                | Copy { dst; _ } -> not (Hashtbl.mem alias dst && not (Hashtbl.mem kept dst))
                | _ -> true)
              b.body;
          List.iter (fun p -> map_operands find (Phi p)) b.phis;
          List.iter (map_operands find) b.body;
          map_term_operands find b.term)
        (blocks f);
      loop ()
    end
  in
  loop ()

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

(* Dominator-based value numbering: walking the dominator tree, a pure quad
   whose key (op and operands) was computed in a dominating block becomes a
   copy of that result, and a check made before is dropped. The tables hold
   what the blocks on the path from the entry added. *)
let dvnt (f : function_) : bool =
  let d = Dom.dominators f in
  let changed = ref false in
  let table : (key, temp) Hashtbl.t = Hashtbl.create 64 in
  let checks : (key, unit) Hashtbl.t = Hashtbl.create 16 in
  let key = function
    | Bin { op; a; b; _ } ->
      let x = kv a and y = kv b in
      let x, y = if List.mem op commutative && repr x > repr y then (y, x) else (x, y) in
      Some (KBin (op, x, y))
    | Addr { sym; _ } -> Some (KAddr sym)
    | FrameAddr { slot; base; _ } -> Some (KFrame (slot, base))
    | _ -> None
  in
  let rec walk = function
    | [] -> ()
    | `Leave (added, added_checks) :: rest ->
      List.iter (Hashtbl.remove table) added;
      List.iter (Hashtbl.remove checks) added_checks;
      walk rest
    | `Enter b :: rest ->
      let blk = block f b in
      (* what the block adds to the tables, to be taken out when leaving its subtree *)
      let (added, added_checks), body =
        List.fold_left_map
          (fun (added, added_checks) q ->
            match key q with
            | Some k -> (
              let dst = List.hd (defs q) in
              match Hashtbl.find_opt table k with
              | Some t ->
                changed := true;
                ((added, added_checks), Some (Copy { dst; src = Temp t }))
              | None ->
                Hashtbl.replace table k dst;
                ((k :: added, added_checks), Some q))
            | None -> (
              match q with
              | Check { code; rel; a; b } ->
                let ck = KCheck (code, rel, kv a, kv b) in
                if Hashtbl.mem checks ck then begin
                  changed := true;
                  ((added, added_checks), None)
                end
                else begin
                  Hashtbl.replace checks ck ();
                  ((added, ck :: added_checks), Some q)
                end
              | _ -> ((added, added_checks), Some q)))
          ([], []) blk.body
      in
      blk.body <- List.filter_map Fun.id body;
      walk (List.map (fun c -> `Enter c) (Dom.children d b) @ (`Leave (added, added_checks) :: rest))
  in
  walk [ `Enter f.entry ];
  !changed

(* Dead-code elimination: quads without effect whose result is never used. *)

(** Pure, or a load: neither has an effect if its result is unused. *)
let removable q = is_pure q || (match q with Load _ -> true | _ -> false)

(* Mark the temps that quads with an effect and terminators use, then
   those their definitions use; remove the removable quads and φs that
   define nothing live. *)
let dce (f : function_) : bool =
  let defq : (temp, quad) Hashtbl.t = Hashtbl.create 64 in
  List.iter
    (fun b ->
      List.iter (fun p -> Hashtbl.replace defq p.pdst (Phi p)) b.phis;
      List.iter (fun q -> List.iter (fun t -> Hashtbl.replace defq t q) (defs q)) b.body)
    (blocks f);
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
        let work = List.fold_left (fun work q -> if removable q then work else mark work (uses q)) work b.body in
        mark work (term_uses b.term))
      [] (blocks f)
  in
  let rec propagate = function
    | [] -> ()
    | t :: rest ->
      propagate (match Hashtbl.find_opt defq t with Some q -> mark rest (uses q) | None -> rest)
  in
  propagate roots;
  let changed = ref false in
  List.iter
    (fun b ->
      let n = List.length b.phis + List.length b.body in
      b.phis <- List.filter (fun p -> Hashtbl.mem live p.pdst) b.phis;
      b.body <- List.filter (fun q -> (not (removable q)) || List.exists (Hashtbl.mem live) (defs q)) b.body;
      (match b.term with
       | Branch { then_; else_; _ } when then_ = else_ -> b.term <- Jump { target = then_ }
       | _ -> ());
      if n <> List.length b.phis + List.length b.body then changed := true)
    (blocks f);
  List.iter
    (fun b ->
      List.iter
        (function Call ({ dst = Some d; _ } as r) when not (Hashtbl.mem live d) -> r.dst <- None | _ -> ())
        b.body)
    (blocks f);
  !changed

(* Address folding: base + constant folded into the offset of a load or store. *)

let addrfold (f : function_) : bool =
  (* the temps defined as another temp plus or minus a constant *)
  let sums = Hashtbl.create 16 in
  List.iter
    (fun b ->
      List.iter
        (function
          | Bin { dst; op = ADD; a = Temp a; b = Imm v } -> Hashtbl.replace sums dst (a, v, false)
          | Bin { dst; op = SUB; a = Temp a; b = Imm v } ->
            (* - min_int is 2^63 in Python, min_int again in Int64: [big] says which *)
            Hashtbl.replace sums dst (a, Int64.neg v, v = Int64.min_int)
          | _ -> ())
        b.body)
    (blocks f);
  let changed = ref false in
  let fold base off set =
    match Hashtbl.find_opt sums base with
    | Some (nb, c, big) ->
      (* Python's sum is unbounded: one that overflows 64 bits is far out of range.
         off + 2^63 is an int64 only for a negative off, and then o is that sum. *)
      let o = Int64.add off c in
      let exact =
        if big then Int64.compare off 0L < 0
        else not (Int64.compare off 0L >= 0 = (Int64.compare c 0L >= 0)
                  && Int64.compare o 0L >= 0 <> (Int64.compare off 0L >= 0))
      in
      (* the offset must fit a 12-bit immediate *)
      if exact && Int64.compare (-2048L) o <= 0 && Int64.compare o 2048L < 0 then begin
        set nb o;
        changed := true
      end
    | _ -> ()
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
