(* Python's repr of a float: the shortest digits that read back as the same
   double, in fixed notation when the decimal exponent is from -4 to 15 and
   in scientific notation otherwise (1e-05, 1e+16).

   Python counterpart: (Python's float repr).
   Book: Sable/doc/23-real.md. *)

let shortest x =
  (* the digits (no trailing zeros) and the decimal point position: x = 0.d1d2... * 10^decpt.
     At each precision p, the correctly rounded p digits, or else the p digits one
     unit on the other side of x, which read back as x when the doubles around x are
     spaced unevenly (x a power of two): as Python's shortest repr *)
  let rec go p =
    let s = Printf.sprintf "%.*e" (p - 1) x in
    let e = String.index s 'e' in
    let mant = String.concat "" (String.split_on_char '.' (String.sub s 0 e)) in
    let ex = int_of_string (String.sub s (e + 1) (String.length s - e - 1)) - (p - 1) in
    let d = int_of_string mant in
    let back c = c > 0 && float_of_string (Printf.sprintf "%de%d" c ex) = x in
    match List.find_opt back [ d; d + 1; d - 1 ] with
    | Some c -> (string_of_int c, ex)
    | None when p >= 17 -> (mant, ex)
    | None -> go (p + 1)
  in
  let ds, ex = go 1 in
  let n = ref (String.length ds) in
  while !n > 1 && ds.[!n - 1] = '0' do decr n done;
  (String.sub ds 0 !n, String.length ds + ex)

let repr x =
  if Float.is_nan x then "nan"
  else if x = Float.infinity then "inf"
  else if x = Float.neg_infinity then "-inf"
  else begin
    let sign = if Float.sign_bit x then "-" else "" in
    let x = Float.abs x in
    if x = 0.0 then sign ^ "0.0"
    else begin
      let ds, decpt = shortest x in
      let nd = String.length ds in
      let body =
        if -4 < decpt && decpt <= 16 then
          if decpt <= 0 then "0." ^ String.make (-decpt) '0' ^ ds
          else if decpt >= nd then ds ^ String.make (decpt - nd) '0' ^ ".0"
          else String.sub ds 0 decpt ^ "." ^ String.sub ds decpt (nd - decpt)
        else begin
          let m = if nd = 1 then ds else String.sub ds 0 1 ^ "." ^ String.sub ds 1 (nd - 1) in
          let e = decpt - 1 in
          Printf.sprintf "%se%c%02d" m (if e < 0 then '-' else '+') (abs e)
        end
      in
      sign ^ body
    end
  end
