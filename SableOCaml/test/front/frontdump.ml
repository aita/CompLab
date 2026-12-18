(* frontdump [-I DIR]... [--string] FILE.pas [OUT.json]
   Compiles FILE.pas with its units (or, with --string, alone as a string)
   and writes the Quad JSON (QUAD.md), the modules merged as Python's
   --emit-quad does (a unit: its own module alone); on an error prints the diagnostics to stderr, exit 1. *)
let () =
  let search = ref [] and as_string = ref false and files = ref [] in
  let rec args = function
    | "-I" :: d :: r -> search := !search @ [ d ]; args r
    | "--string" :: r -> as_string := true; args r
    | f :: r -> files := !files @ [ f ]; args r
    | [] -> ()
  in
  args (List.tl (Array.to_list Sys.argv));
  let src, out = match !files with [ s ] -> (s, None) | [ s; o ] -> (s, Some o) | _ -> prerr_endline "usage"; exit 2 in
  let result =
    if !as_string then
      match Sable_front.Front.compile_string (Sable_front.Front.read_file src) with
      | Ok m -> Ok m
      | Error e -> Error (String.concat "\n" (List.map (fun l -> Sable_front.Front.norm_path src ^ ":" ^ l) (String.split_on_char '\n' e)))
    else
      let module F = Sable_front.Front in
      match F.compile_program_ex ~search:!search src with
      | Ok [ p ] -> Ok (F.lowered p).quad
      | Ok (p :: _) when p.is_unit -> Ok (F.lowered p).quad   (* a unit alone, as Python *)
      | Ok ps -> Ok (F.merge (List.map (fun p -> (F.lowered p).quad) ps))
      | Error e -> Error e
  in
  match result with
  | Ok m -> (
      let j = Sable_ir.Quadjson.to_string m in
      match out with
      | Some o -> let oc = open_out_bin o in output_string oc j; close_out oc
      | None -> print_string j)
  | Error e -> prerr_endline e; exit 1
