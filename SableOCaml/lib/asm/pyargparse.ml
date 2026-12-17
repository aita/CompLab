(* Python's argparse (3.13), as far as sablec and sableas use it: the same
   arguments are accepted with the same meaning, and the same ones refused
   with the same message — unambiguous prefixes of long options, values
   attached (-ofoo, -o=foo, --opt=value), single-dash flags run together
   (-cO), "--", negative numbers as values, int() for integer values.

   Python counterpart: (Python's argparse, as sable/__main__.py and sable/asm/__main__.py use it).
   Book: Sable/doc/17-sablec.md.

   The parser is described by its options, in the order argparse knows them
   (prefix matching and "ambiguous option" depend on every one of them), its
   mutually exclusive groups and one positional argument. *)

type option_spec = { names : string list; takes_arg : bool }

(* nargs of the one positional argument: '?' or '+' *)
type positional = Optional | One_or_more

let starts_with s p = String.length s >= String.length p && String.sub s 0 (String.length p) = p

(* UTF-8 to code points (None: not UTF-8) *)
let code_points s =
  let n = String.length s in
  let rec go i acc =
    if i >= n then Some (List.rev acc)
    else
      let d = String.get_utf_8_uchar s i in
      if Uchar.utf_decode_is_valid d then go (i + Uchar.utf_decode_length d) (Uchar.to_int (Uchar.utf_decode_uchar d) :: acc)
      else None in
  go 0 []

(* the zeros of Unicode's decimal digits (Nd), as Python 3.13 knows them: each is followed by 1..9 *)
let digit_zeros =
  [ 0x30; 0x660; 0x6F0; 0x7C0; 0x966; 0x9E6; 0xA66; 0xAE6; 0xB66; 0xBE6; 0xC66; 0xCE6; 0xD66; 0xDE6; 0xE50; 0xED0;
    0xF20; 0x1040; 0x1090; 0x17E0; 0x1810; 0x1946; 0x19D0; 0x1A80; 0x1A90; 0x1B50; 0x1BB0; 0x1C40; 0x1C50; 0xA620;
    0xA8D0; 0xA900; 0xA9D0; 0xA9F0; 0xAA50; 0xABF0; 0xFF10; 0x104A0; 0x10D30; 0x11066; 0x110F0; 0x11136; 0x111D0;
    0x112F0; 0x11450; 0x114D0; 0x11650; 0x116C0; 0x11730; 0x118E0; 0x11950; 0x11C50; 0x11D50; 0x11DA0; 0x11F50;
    0x16A60; 0x16AC0; 0x16B50; 0x1D7CE; 0x1D7D8; 0x1D7E2; 0x1D7EC; 0x1D7F6; 0x1E140; 0x1E2F0; 0x1E4F0; 0x1E950;
    0x1FBF0 ]

let digit_value c = List.find_map (fun z -> if c >= z && c <= z + 9 then Some (c - z) else None) digit_zeros

(* str.strip()'s white space *)
let is_space c =
  (c >= 9 && c <= 13) || (c >= 0x1c && c <= 0x20) || c = 0x85 || c = 0xa0 || c = 0x1680 || (c >= 0x2000 && c <= 0x200a)
  || c = 0x2028 || c = 0x2029 || c = 0x202f || c = 0x205f || c = 0x3000

(* Python's int(s): white space around, a sign, Unicode digits with single
   underscores between them. A value past OCaml's int is clamped (it is out
   of every range sablec checks). *)
let python_int s =
  match code_points s with
  | None -> None
  | Some cs ->
      let rec strip = function c :: r when is_space c -> strip r | l -> l in
      let cs = List.rev (strip (List.rev (strip cs))) in
      let neg, cs = match cs with 0x2d :: r -> (true, r) | 0x2b :: r -> (false, r) | l -> (false, l) in
      let rec go acc prev_digit = function
        | [] -> if prev_digit then Some acc else None
        | 0x5f :: r -> if prev_digit then go acc false r else None
        | c :: r -> (match digit_value c with
            | Some d -> go (if acc > (max_int - d) / 10 then max_int else acc * 10 + d) true r
            | None -> None) in
      (match cs with
       | [] | 0x5f :: _ -> None
       | _ -> Option.map (fun v -> if neg then - v else v) (go 0 false cs))

(* argparse's _negative_number_matcher: ^-\d+$|^-\d*\.\d+$ *)
let negative_number s =
  match code_points s with
  | Some (0x2d :: r) ->
      let digit c = digit_value c <> None in
      (r <> [] && List.for_all digit r)
      || (let rec before = function c :: t when digit c -> before t | l -> l in
          match before r with 0x2e :: t -> t <> [] && List.for_all digit t | _ -> false)
  | _ -> false

(* argparse's ArgumentError, as parser.error prints it *)
exception Arg_error of string

(* (action, option string, sep, explicit argument): _parse_optional's tuples *)
type tuple = { act : int option; ostr : string; sep : string option; explicit : string option }

let partition s =
  match String.index_opt s '=' with
  | Some i -> (String.sub s 0 i, Some "=", Some (String.sub s (i + 1) (String.length s - i - 1)))
  | None -> (s, None, None)

let get_option_tuples option_strings s =
  if String.length s >= 2 && s.[1] = '-' then
    let prefix, sep, explicit = partition s in
    List.filter_map (fun (o, i) -> if starts_with o prefix then Some { act = Some i; ostr = o; sep; explicit } else None)
      option_strings
  else
    let prefix, sep, explicit = partition s in
    let short = String.sub s 0 2 and short_arg = String.sub s 2 (String.length s - 2) in
    List.filter_map (fun (o, i) ->
        if o = short then Some { act = Some i; ostr = o; sep = Some ""; explicit = Some short_arg }
        else if starts_with o prefix then Some { act = Some i; ostr = o; sep; explicit }
        else None) option_strings

(* None: a positional argument *)
let parse_optional option_strings s : tuple list option =
  if s = "" || s.[0] <> '-' then None
  else match List.assoc_opt s option_strings with
    | Some i -> Some [ { act = Some i; ostr = s; sep = None; explicit = None } ]
    | None when String.length s = 1 -> None
    | None ->
        let o, sep, explicit = partition s in
        match sep, List.assoc_opt o option_strings with
        | Some _, Some i -> Some [ { act = Some i; ostr = o; sep; explicit } ]
        | _ ->
            match get_option_tuples option_strings s with
            | _ :: _ as ts -> Some ts
            | [] ->
                if negative_number s then None
                else if String.contains s ' ' then None
                else Some [ { act = None; ostr = s; sep = None; explicit = None } ]

module Iset = Set.Make (Int)

(* argparse's _parse_known_args: calls [take i value] for each option in
   order ([value] for those with an argument; i indexes [options]),
   [take_positional values] for the positional argument, and returns the
   extras (parse_args's "unrecognized arguments"). Raises Arg_error. *)
let parse ~(options : option_spec array) ?(groups : int list list = []) ~(positional : positional * string)
    ~(take : int -> string option -> unit) ~(take_positional : string list -> unit) (argv : string list) =
  let option_strings =
    List.concat (List.mapi (fun i o -> List.map (fun n -> (n, i)) o.names) (Array.to_list options)) in
  let action_name i = String.concat "/" options.(i).names in
  let takes_arg i = options.(i).takes_arg in
  let arg_error i msg = raise (Arg_error (Printf.sprintf "argument %s: %s" (action_name i) msg)) in
  let ignored i e = arg_error i (Printf.sprintf "ignored explicit argument %s" (Toolchain.py_repr e)) in
  let nargs, pos_name = positional in
  let args = Array.of_list argv in
  let n = Array.length args in
  let slice a b = Array.to_list (Array.sub args a (b - a)) in
  (* argparse's pattern: O an option (its tuples in [optionals]), - the
     first "--", A anything else (everything after the "--") *)
  let optionals = Array.make n None and pattern = Bytes.make n 'A' in
  let rec classify i =
    if i < n then
      if args.(i) = "--" then Bytes.set pattern i '-'
      else begin
        Option.iter (fun ts -> optionals.(i) <- Some ts; Bytes.set pattern i 'O')
          (parse_optional option_strings args.(i));
        classify (i + 1)
      end in
  classify 0;
  let pattern = Bytes.to_string pattern in
  let is_option i = Option.is_some optionals.(i) in
  let seen = ref Iset.empty in
  let take_action i v =
    List.iter (fun g ->
        if List.mem i g then
          List.iter (fun j ->
              if j <> i && Iset.mem j !seen then arg_error i ("not allowed with argument " ^ action_name j)) g)
      groups;
    seen := Iset.add i !seen;
    take i v in
  let rec skip p k = if k < n && p pattern.[k] then skip p (k + 1) else k in
  (* the positional argument from [start], if the pattern there matches it:
     dashes, then at most one A (Optional) or an A and more As and dashes
     (One_or_more), then dashes. Some stop: consumed. *)
  let consume_positionals start =
    let k = skip (( = ) '-') start in
    let had_a = k < n && pattern.[k] = 'A' in
    let k = if had_a then k + 1 else k in
    let k = match nargs with
      | One_or_more -> skip (fun c -> c = 'A' || c = '-') k
      | Optional -> skip (( = ) '-') k in
    let count = k - start in
    if not (had_a || nargs = Optional) || (count = 0 && k < n && pattern.[k] = 'O') then None
    else begin
      let rec drop_dashdash = function "--" :: r -> r | x :: r -> x :: drop_dashdash r | [] -> [] in
      let got = slice start k in
      take_positional (if String.contains (String.sub pattern start count) '-' then drop_dashdash got else got);
      Some k
    end in
  (* the option at [start] (and those run together with it): where the
     arguments go on, and an argument that is an extra *)
  let consume_optional start =
    match Option.get optionals.(start) with
    | _ :: _ :: _ as ts ->
        raise (Arg_error (Printf.sprintf "ambiguous option: %s could match %s" args.(start)
                            (String.concat ", " (List.map (fun t -> t.ostr) ts))))
    | [] -> assert false
    | [ t ] ->
        (* the actions, newest first *)
        let rec loop actions act ostr sep explicit =
          match act, explicit with
          | None, _ -> (actions, start + 1, Some args.(start))
          | Some i, Some e when (not (takes_arg i)) && ostr.[1] <> '-' && e <> "" ->
              (* single-dash flags run together: -cO *)
              if (match sep with Some s -> s <> "" | None -> false) || e.[0] = '-' then ignored i e;
              let actions = (i, None) :: actions in
              let o = "-" ^ String.make 1 e.[0] in
              (match List.assoc_opt o option_strings with
               | Some j ->
                   let e = String.sub e 1 (String.length e - 1) in
                   if e = "" then loop actions (Some j) o None None
                   else if e.[0] = '=' then loop actions (Some j) o (Some "=") (Some (String.sub e 1 (String.length e - 1)))
                   else loop actions (Some j) o (Some "") (Some e)
               | None -> (actions, start + 1, Some ("-" ^ e)))
          | Some i, Some e -> if takes_arg i then ((i, Some e) :: actions, start + 1, None) else ignored i e
          | Some i, None ->
              if not (takes_arg i) then ((i, None) :: actions, start + 1, None)
              else if start + 1 < n && pattern.[start + 1] = 'A' then ((i, Some args.(start + 1)) :: actions, start + 2, None)
              else arg_error i "expected one argument" in
        let actions, stop, extra = loop [] t.act t.ostr t.sep t.explicit in
        List.iter (fun (i, v) -> take_action i v) (List.rev actions);
        (stop, extra) in
  let max_option = let rec last i = if i < 0 || is_option i then i else last (i - 1) in last (n - 1) in
  let rec next_option i = if is_option i then i else next_option (i + 1) in
  (* extras: newest first; positionals_left: the positional argument is still to come *)
  let rec go start positionals_left extras =
    if start > max_option then (start, positionals_left, extras)
    else
      let next = next_option start in
      let consumed = if positionals_left && start <> next then consume_positionals start else None in
      match consumed with
      | Some stop when stop > start -> go stop false extras
      | _ ->
          let positionals_left = positionals_left && consumed = None in
          let extras = List.rev_append (slice start next) extras in
          let stop, extra = consume_optional next in
          go stop positionals_left (match extra with Some x -> x :: extras | None -> extras) in
  let start, positionals_left, extras = go 0 true [] in
  let stop, positionals_left =
    if not positionals_left then (start, false)
    else match consume_positionals start with Some stop -> (stop, false) | None -> (start, true) in
  if positionals_left && nargs = One_or_more then
    raise (Arg_error ("the following arguments are required: " ^ pos_name));
  List.rev_append extras (slice stop n)


(* Python's int() as an argparse type: Arg_error "invalid int value" *)
let int_value ~(options : option_spec array) i v =
  match python_int v with
  | Some k -> k
  | None ->
      raise (Arg_error (Printf.sprintf "argument %s: invalid int value: %s"
                          (String.concat "/" options.(i).names) (Toolchain.py_repr v)))

(* choices=[...] *)
let choice ~(options : option_spec array) i v choices =
  if not (List.mem v choices) then
    raise (Arg_error (Printf.sprintf "argument %s: invalid choice: %s (choose from %s)"
                        (String.concat "/" options.(i).names) (Toolchain.py_repr v)
                        (String.concat ", " (List.map Toolchain.py_repr choices))))
