(* -O: the block order with loops rotated (port of Sable/sable/cfg.py's
   natural_loops and rotated_layout, doc/21-backopt.md §1).  A module of its
   own because it needs Dom, which needs Cfg. *)

open Sable_ir
open Quad

(** Every natural loop as (header, blocks), innermost (smallest) first,
    without touching [f]. *)
let natural_loops (f : function_) : (block_id * (block_id, unit) Hashtbl.t) list =
  let d = Dom.dominators f in
  let body = Hashtbl.create 8 in
  let headers = ref [] in
  List.iter
    (fun b ->
      List.iter
        (fun s ->
          if Dom.dominates d s b then begin
            let set =
              match Hashtbl.find_opt body s with
              | Some set -> set
              | None ->
                let set = Hashtbl.create 16 in
                Hashtbl.replace set s ();
                Hashtbl.replace body s set;
                headers := s :: !headers;
                set
            in
            let work = ref [ b ] in
            while !work <> [] do
              let x = List.hd !work in
              work := List.tl !work;
              if not (Hashtbl.mem set x) then begin
                Hashtbl.replace set x ();
                (* Python pops from the end of the list it extends: the same set either way *)
                work := Dom.preds d x @ !work
              end
            done
          end)
        (successors (block f b).term))
    d.rpo;
  let loops = List.rev_map (fun h -> (h, Hashtbl.find body h)) !headers in
  List.stable_sort (fun (_, a) (_, b) -> compare (Hashtbl.length a) (Hashtbl.length b)) loops

(** The order of the blocks, and the branches that should branch to their else
    and jump to their then. *)
let rotated_layout (f : function_) : block_id list * (block_id, unit) Hashtbl.t =
  let loops = natural_loops f in
  let inner = Hashtbl.create 16 in
  List.iter (fun (h, body) -> Hashtbl.iter (fun b () -> if not (Hashtbl.mem inner b) then Hashtbl.replace inner b h) body) loops;
  let weight a b =
    let n = List.length (List.filter (fun (_, body) -> Hashtbl.mem body a && Hashtbl.mem body b) loops) in
    let rec pow k = if k = 0 then 1 else 10 * pow (k - 1) in
    pow (min 9 n)
  in
  let order = ref [] in
  let placed = Hashtbl.create 16 in
  List.iter
    (fun start ->
      let rec go b =
        if not (Hashtbl.mem placed b) then begin
          order := b :: !order;
          Hashtbl.replace placed b ();
          match (block f b).term with
          | Branch { then_; else_; _ } ->
            let first, second = if weight b else_ >= weight b then_ then (else_, then_) else (then_, else_) in
            go (if not (Hashtbl.mem placed first) then first else second)
          | Jump { target } -> go target
          | Ret _ -> ()
        end
      in
      go start)
    (Cfg.reachable f);
  let order = List.rev !order in
  let flip = Hashtbl.create 8 in
  if loops = [] then (order, flip)
  else begin
    let term b = (block f b).term in
    let cost order =
      let rec go total = function
        | [] -> total
        | b :: rest ->
          let nxt = match rest with n :: _ -> Some n | [] -> None in
          let total =
            match term b with
            | Jump { target } when Some target <> nxt -> total + weight b target
            | Branch { then_; else_; _ } when nxt <> Some then_ && nxt <> Some else_ ->
              total + min (weight b then_) (weight b else_)
            | _ -> total
          in
          go total rest
      in
      go 0 order
    in
    let order = ref (Array.of_list order) in
    let sub a i j = Array.to_list (Array.sub a i (j - i)) in
    List.iter
      (fun (h, body) ->
        let a = !order in
        let n = Array.length a in
        let pos = ref 0 in
        while a.(!pos) <> h do incr pos done;
        let pos = !pos in
        if pos > 0 && not (Hashtbl.mem body a.(pos - 1)) then begin
          let end_ = ref pos in
          while !end_ < n && Hashtbl.mem body a.(!end_) do incr end_ done;
          let end_ = !end_ in
          let run = Array.sub a pos (end_ - pos) in
          let latch = ref None in
          Array.iteri
            (fun k b ->
              if !latch = None then match term b with Jump { target } when target = h -> latch := Some k | _ -> ())
            run;
          match !latch with
          | None -> ()
          | Some latch ->
            let top = Array.sub run 0 (latch + 1) and rest = sub run (latch + 1) (Array.length run) in
            let rec scan e =
              if e >= 0 then
                match term top.(e) with
                | Branch { then_; else_; _ } when Hashtbl.find inner top.(e) = h ->
                  let nxt = top.(e + 1) in
                  let other = if else_ = nxt then Some then_ else if then_ = nxt then Some else_ else None in
                  (match other with
                   | Some o when not (Hashtbl.mem body o) ->
                     let cand =
                       sub a 0 pos @ rest @ sub top (e + 1) (Array.length top) @ sub top 0 (e + 1) @ sub a end_ n
                     in
                     if cost cand < cost (Array.to_list a) then order := Array.of_list cand
                   | _ -> scan (e - 1))
                | _ -> scan (e - 1)
            in
            scan (Array.length top - 2)
        end)
      loops;
    let order = Array.to_list !order in
    let rec go = function
      | [] -> ()
      | b :: rest ->
        let nxt = match rest with n :: _ -> Some n | [] -> None in
        (match term b with
         | Branch { then_; else_; _ } when nxt <> Some then_ && nxt <> Some else_ && weight b else_ > weight b then_ ->
           Hashtbl.replace flip b ()
         | _ -> ());
        go rest
    in
    go order;
    (order, flip)
  end
