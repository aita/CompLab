open Tast

let cty (t : Ty.t) = Ty.show t
let lit (t : Ty.t) v = Printf.sprintf "(%s)(%dLL)" (cty t) v

let dims_decl dims = String.concat "" (List.map (Printf.sprintf "[%d]") dims)

(* Declarations of the arguments of one test; returns (decls, call args). *)
let arg_decls (f : func) inputs =
  List.split (List.map2 (fun p i ->
      match (p, i) with
      | P_scalar v, Interp.Scalar n -> ("", lit v.vty n)
      | P_array a, Interp.Array m ->
          let vals = String.concat ", " (Array.to_list (Array.map (lit a.elt) m)) in
          (Printf.sprintf "  static %s %s%s; { %s init[] = { %s }; memcpy(%s, init, sizeof init); \
            }\n"
             (cty a.elt) a.aname (dims_decl a.dims) (cty a.elt) vals a.aname, a.aname)
      | P_stream s, Interp.Stream l ->
          let pushes = String.concat "" (List.map (fun v ->
              Printf.sprintf "  %s.buf[%s.tail++] = %s;\n" s.sname s.sname (lit s.selt v)) l) in
          (Printf.sprintf "  static tayra_stream_%s %s; %s.head = %s.tail = 0;\n%s"
             (cty s.selt) s.sname s.sname s.sname pushes, "&" ^ s.sname)
      | _ -> invalid_arg "Cref.arg_decls") f.params inputs)

let prints (f : func) =
  let ret = match f.ret with
    | Some _ -> "  printf(\"return %lld\\n\", (long long)r);\n" | None -> "" in
  let arr = List.filter_map (function
      | P_array a when a.storage = Arg false ->
          Some (Printf.sprintf
                  "  printf(\"%s:\"); for (int i = 0; i < %d; i++) printf(\" %%lld\", \
                   (long long)((%s *)%s)[i]); printf(\"\\n\");\n"
                  a.aname (size a) (cty a.elt) a.aname)
      | _ -> None) f.params in
  let str = List.filter_map (function
      | P_stream s when s.dir = Out ->
          Some (Printf.sprintf
                  "  printf(\"%s:\"); for (int i = %s.head; i < %s.tail; i++) printf(\" %%lld\", \
                   (long long)%s.buf[i]); printf(\"\\n\");\n" s.sname s.sname s.sname s.sname)
      | _ -> None) f.params in
  ret ^ String.concat "" arr ^ String.concat "" str

let test_case f k inputs =
  let decls, args = arg_decls f inputs in
  let call = Printf.sprintf "%s(%s)" f.fname (String.concat ", " args) in
  let call = match f.ret with
    | Some t -> Printf.sprintf "  %s r = %s;\n" (cty t) call | None -> "  " ^ call ^ ";\n" in
  Printf.sprintf "static void test_%d(void) {\n  printf(\"== test %d\\n\");\n\
    %s%s%s  fflush(stdout);\n}\n"
    k k (String.concat "" decls) call (prints f)

let driver ~source f tests =
  let cases = List.mapi (test_case f) tests in
  let calls = List.mapi (fun k _ -> Printf.sprintf "  test_%d();\n" k) tests in
  Printf.sprintf "#include <stdio.h>\n#include <string.h>\n#include \"%s\"\n\n%s\n\
    int main(void) {\n%s  return 0;\n}\n"
    source (String.concat "\n" cases) (String.concat "" calls)

let read_file path = In_channel.with_open_bin path In_channel.input_all

let run ~include_dir ~workdir ~source f tests =
  let c = Filename.concat workdir (f.fname ^ "_driver.c") in
  let exe = Filename.concat workdir (f.fname ^ "_driver") in
  let out = Filename.concat workdir (f.fname ^ "_driver.out") in
  Out_channel.with_open_bin c (fun oc -> output_string oc (driver ~source f tests));
  let cc = Printf.sprintf
      "clang -std=c23 -fwrapv -fsanitize=undefined -fsanitize-trap=undefined -w -I%s -o %s %s \
       > %s.log 2>&1" (Filename.quote include_dir) (Filename.quote exe) (Filename.quote c)
      (Filename.quote out) in
  if Sys.command cc <> 0 then Error ("clang failed:\n" ^ read_file (out ^ ".log"))
  else
    let code = Sys.command (Printf.sprintf "%s < /dev/null > %s 2>&1" (Filename.quote exe)
                              (Filename.quote out)) in
    let text = read_file out in
    if code <> 0 then Error (Printf.sprintf "the C program failed (exit %d):\n%s" code text)
    else Ok text
