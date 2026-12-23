type result = { text : string; cycles : int list }

let write path s = Out_channel.with_open_bin path (fun oc -> output_string oc s)
let read path = In_channel.with_open_bin path In_channel.input_all
let q = Filename.quote

let parse out =
  let lines = String.split_on_char '\n' out in
  let cycles = List.filter_map (fun l ->
      if String.length l > 8 && String.sub l 0 8 = "#cycles " then
        int_of_string_opt (String.sub l 8 (String.length l - 8)) else None) lines in
  let keep l = l <> "" && not (String.length l > 0 && l.[0] = '#')
               && not (String.length l > 6 && String.sub l 0 6 = "VCD in")
               && not (String.ends_with ~suffix:"(1ps)" l) in
  let text = String.concat "" (List.map (fun l -> l ^ "\n") (List.filter keep lines)) in
  (* Interp prints an empty array or stream as "name:" which the filter keeps. *)
  { text; cycles }

let run ~dir ~design ~tb =
  let dv = Filename.concat dir "design.v" and tv = Filename.concat dir "tb.v" in
  let exe = Filename.concat dir "sim.vvp" and log = Filename.concat dir "sim.log" in
  write dv design;
  write tv tb;
  let cmd = Printf.sprintf "iverilog -g2001 -o %s %s %s > %s 2>&1" (q exe) (q tv) (q dv) (q log) in
  if Sys.command cmd <> 0 then Error ("iverilog failed:\n" ^ read log)
  else if Sys.command (Printf.sprintf "vvp -n %s < /dev/null > %s 2>&1" (q exe) (q log)) <> 0 then
    Error ("vvp failed:\n" ^ read log)
  else
    let out = read log in
    if String.length out >= 7 && (try ignore (Str.search_forward
        (Str.regexp_string "timeout") out 0); true
                                  with Not_found -> false)
    then Error ("simulation timed out:\n" ^ out)
    else Ok (parse out)
