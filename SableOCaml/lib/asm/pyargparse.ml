(* Python's argparse (3.13), as far as sablec and sableas use it: the same
   arguments are accepted with the same meaning, and the same ones refused
   with the same message — unambiguous prefixes of long options, values
   attached (-ofoo, -o=foo, --opt=value), single-dash flags run together
   (-cO), "--", negative numbers as values, int() for integer values.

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

(* argparse's _parse_known_args: calls [take i value] for each option in
   order ([value] for those with an argument; i indexes [options]),
   [positional values] for the positional argument, and returns the extras
   (parse_args's "unrecognized arguments"). Raises Arg_error. *)
let parse ~(options : option_spec array) ?(groups : int list list = []) ~(positional : positional * string)
    ~(take : int -> string option -> unit) ~(take_positional : string list -> unit) (argv : string list) =
  let option_strings = List.concat (Array.to_list (Array.mapi (fun i o -> List.map (fun n -> (n, i)) o.names) options)) in
  let action_name i = String.concat "/" options.(i).names in
  let takes_arg i = options.(i).takes_arg in
  let arg_error i msg = raise (Arg_error (Printf.sprintf "argument %s: %s" (action_name i) msg)) in
  let parse_optional = parse_optional option_strings in
  let nargs, pos_name = positional in
  let args = Array.of_list argv in
  let n = Array.length args in
  let pattern = Bytes.make n 'A' in
  let option_indices = Hashtbl.create 8 in
  (let dashdash = ref false in
   Array.iteri (fun i s ->
       if !dashdash then ()
       else if s = "--" then (Bytes.set pattern i '-'; dashdash := true)
       else match parse_optional s with
         | None -> ()
         | Some ts -> Hashtbl.replace option_indices i ts; Bytes.set pattern i 'O') args);
  let pattern = Bytes.to_string pattern in
  let seen = Hashtbl.create 8 in
  let take_action i v =
    List.iter (fun g ->
        if List.mem i g then
          List.iter (fun j -> if j <> i && Hashtbl.mem seen j then arg_error i ("not allowed with argument " ^ action_name j)) g)
      groups;
    Hashtbl.replace seen i ();
    take i v in
  let extras = ref [] in
  let positionals_left = ref true in
  let consume_positionals start =
    if not !positionals_left then start
    else begin
      (* the pattern: dashes, then at most one A (Optional) or an A and more
         As and dashes (One_or_more), then dashes *)
      let k = ref start in
      while !k < n && pattern.[!k] = '-' do incr k done;
      let had_a = !k < n && pattern.[!k] = 'A' in
      let matched = had_a || nargs = Optional in
      if had_a then incr k;
      (match nargs with
       | One_or_more -> while !k < n && (pattern.[!k] = 'A' || pattern.[!k] = '-') do incr k done
       | Optional -> while !k < n && pattern.[!k] = '-' do incr k done);
      let count = !k - start in
      if not matched || (count = 0 && !k < n && pattern.[!k] = 'O') then start
      else begin
        let got = Array.to_list (Array.sub args start count) in
        let got =
          if String.contains (String.sub pattern start count) '-' then
            (let rec rm = function "--" :: r -> r | x :: r -> x :: rm r | [] -> [] in rm got)
          else got in
        positionals_left := false;
        take_positional got;
        start + count
      end
    end in
  let consume_optional start =
    match Hashtbl.find option_indices start with
    | _ :: _ :: _ as ts ->
        raise (Arg_error (Printf.sprintf "ambiguous option: %s could match %s" args.(start)
                            (String.concat ", " (List.map (fun t -> t.ostr) ts))))
    | [] -> assert false
    | [ t ] ->
        let actions = ref [] in
        let rec loop act ostr sep explicit =
          match act with
          | None -> extras := !extras @ [ args.(start) ]; start + 1
          | Some i ->
              match explicit with
              | Some e ->
                  if (not (takes_arg i)) && ostr.[1] <> '-' && e <> "" then begin
                    if (match sep with Some s -> s <> "" | None -> false) || e.[0] = '-' then
                      arg_error i (Printf.sprintf "ignored explicit argument %s" (Toolchain.py_repr e));
                    actions := !actions @ [ (i, None) ];
                    let o = "-" ^ String.make 1 e.[0] in
                    match List.assoc_opt o option_strings with
                    | Some j ->
                        let e = String.sub e 1 (String.length e - 1) in
                        if e = "" then loop (Some j) o None None
                        else if e.[0] = '=' then loop (Some j) o (Some "=") (Some (String.sub e 1 (String.length e - 1)))
                        else loop (Some j) o (Some "") (Some e)
                    | None -> extras := !extras @ [ "-" ^ e ]; start + 1
                  end
                  else if takes_arg i then (actions := !actions @ [ (i, Some e) ]; start + 1)
                  else arg_error i (Printf.sprintf "ignored explicit argument %s" (Toolchain.py_repr e))
              | None ->
                  if takes_arg i then begin
                    if start + 1 < n && pattern.[start + 1] = 'A' then (actions := !actions @ [ (i, Some args.(start + 1)) ]; start + 2)
                    else arg_error i "expected one argument"
                  end
                  else (actions := !actions @ [ (i, None) ]; start + 1) in
        let stop = loop t.act t.ostr t.sep t.explicit in
        List.iter (fun (i, v) -> take_action i v) !actions;
        stop in
  let max_option = Hashtbl.fold (fun i _ m -> max i m) option_indices (-1) in
  let start = ref 0 in
  while !start <= max_option do
    let next = ref !start in
    while !next <= max_option && not (Hashtbl.mem option_indices !next) do incr next done;
    let continue_ = ref false in
    if !start <> !next then begin
      let e = consume_positionals !start in
      if e > !start then (start := e; continue_ := true) else start := e
    end;
    if not !continue_ then begin
      if not (Hashtbl.mem option_indices !start) then begin
        extras := !extras @ Array.to_list (Array.sub args !start (!next - !start));
        start := !next
      end;
      start := consume_optional !start
    end
  done;
  let stop = consume_positionals !start in
  if !positionals_left && nargs = One_or_more then
    raise (Arg_error ("the following arguments are required: " ^ pos_name));
  !extras @ Array.to_list (Array.sub args stop (n - stop))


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
