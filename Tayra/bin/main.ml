let () =
  match Array.to_list Sys.argv with
  | [ _; "--version" ] -> print_endline ("tayra " ^ Tayra.Version.string)
  | _ ->
      prerr_endline "usage: tayra (build|run|sim|report) FILE.c [options]";
      exit 2
