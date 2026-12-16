unit SysReal;

{ Sable's real-number library (doc/23-real.md).

  Every module that uses Real uses this unit without saying so: the compiler
  calls its routines by their labels (SysReal$Sin, ...), and compiles it, like
  any unit, with the program. It is written in Sable's own Pascal so that the
  interpreter of Quad IR, the three back ends and the two other
  implementations (OCaml, Lean) all compute exactly the same bits: what it
  needs from the machine is only what IEEE 754 rounds exactly (+ - * / and
  the conversions, the comparisons), never a libm.

  Sin, Cos, ArcTan, Exp and Ln are fdlibm's algorithms (Sun, 1993) and its
  constants, written out in Pascal. A real's bits are reached through two
  built-ins that only this unit sees, RealBits and BitsReal; RunError(207)
  stops the program with run-time error 207.

  WriteReal and StrReal format a real exactly: the binary value is turned
  into all of its decimal digits with integer arithmetic, then rounded to
  nearest, ties to even, as C's printf and Python's format do. }

interface

function Sin(x: Real): Real;
function Cos(x: Real): Real;
function SinCos(x: Real; var c: Real): Real;
function ArcTan(x: Real): Real;
function Exp(x: Real): Real;
function Ln(x: Real): Real;
function Round(x: Real): Integer;
function Int(x: Real): Real;
function Frac(x: Real): Real;
procedure WriteReal(x: Real; w, d: Integer);
procedure StrReal(x: Real; w, d: Integer; var s: String; maxlen: Integer);

implementation

const
  Two52 = 4503599627370496.0;            { 2^52: a real at least this large has no fraction }
  SignBit = $7FFFFFFFFFFFFFFF;           { and-ing with it clears the sign }
  ExpInf = $7FF0000000000000;            { the bits of +Inf; above them, NaNs }

{ ------------------------------------------------------------ Int, Frac, Round }

function Int(x: Real): Real;
var r: Real;
begin
  if not (Abs(x) < Two52) then
    Int := x                             { NaN, an infinity, or no fraction }
  else begin
    r := Trunc(x);
    if (r = 0) and (RealBits(x) < 0) then
      r := -r;                           { Int(-0.5) is -0.0 }
    Int := r
  end
end;

function Frac(x: Real): Real;
begin
  Frac := x - Int(x)
end;

function Round(x: Real): Integer;
var t: Real;
begin
  { x - Int(x) is exact; Trunc gives run-time error 207 outside the Integer range }
  t := Int(x);
  if x - t >= 0.5 then
    t := t + 1.0
  else if x - t <= -0.5 then
    t := t - 1.0;
  Round := Trunc(t)
end;

{ ------------------------------------------------------------------ Exp }

function Exp(x: Real): Real;
const
  OThreshold = 7.09782712893383973096e+02;
  UThreshold = -7.45133219101941108420e+02;
  Ln2Hi = 6.93147180369123816490e-01;
  Ln2Lo = 1.90821492927058770002e-10;
  InvLn2 = 1.44269504088896338700e+00;
  P1 = 1.66666666666666019037e-01;
  P2 = -2.77777777770155933842e-03;
  P3 = 6.61375632143793436117e-05;
  P4 = -1.65339022054652515390e-06;
  P5 = 4.13813679705723846039e-08;
  TwoM1000 = 9.33263618503218878990e-302;
var hi, lo, c, t, y: Real; k, hx, xsb: Integer;
begin
  hx := RealBits(x);
  xsb := hx shr 63;
  hx := (hx shr 32) and $7FFFFFFF;       { the high word of |x| }
  k := 0; hi := 0; lo := 0;
  if hx >= $40862E42 then begin          { |x| >= 709.78... }
    if hx >= $7FF00000 then begin
      if (RealBits(x) and SignBit) > ExpInf then Exp := x                  { NaN }
      else if xsb = 0 then Exp := x                                        { Exp(+Inf) }
      else Exp := 0.0;                                                     { Exp(-Inf) }
      Exit
    end;
    if x > OThreshold then begin Exp := BitsReal(ExpInf); Exit end;      { overflow }
    if x < UThreshold then begin Exp := 0.0; Exit end                    { underflow }
  end;
  if hx > $3FD62E42 then begin           { |x| > 0.5 ln2 }
    if hx < $3FF0A2B2 then begin         { and |x| < 1.5 ln2 }
      if xsb = 0 then begin hi := x - Ln2Hi; lo := Ln2Lo; k := 1 end
      else begin hi := x + Ln2Hi; lo := -Ln2Lo; k := -1 end
    end else begin
      if xsb = 0 then k := Trunc(InvLn2 * x + 0.5) else k := Trunc(InvLn2 * x - 0.5);
      t := k;
      hi := x - t * Ln2Hi;               { t * Ln2Hi is exact here }
      lo := t * Ln2Lo
    end;
    x := hi - lo
  end else if hx < $3E300000 then begin  { |x| < 2^-28 }
    Exp := 1.0 + x;
    Exit
  end;
  t := x * x;
  c := x - t * (P1 + t * (P2 + t * (P3 + t * (P4 + t * P5))));
  if k = 0 then begin
    Exp := 1.0 - ((x * c) / (c - 2.0) - x);
    Exit
  end;
  y := 1.0 - ((lo - (x * c) / (2.0 - c)) - hi);
  if k >= -1021 then
    Exp := BitsReal(RealBits(y) + (k shl 52))            { y * 2^k }
  else
    Exp := BitsReal(RealBits(y) + ((k + 1000) shl 52)) * TwoM1000
end;

{ ------------------------------------------------------------------- Ln }

function Ln(x: Real): Real;
const
  Ln2Hi = 6.93147180369123816490e-01;
  Ln2Lo = 1.90821492927058770002e-10;
  Two54 = 1.80143985094819840000e+16;
  Lg1 = 6.666666666666735130e-01;
  Lg2 = 3.999999999940941908e-01;
  Lg3 = 2.857142874366239149e-01;
  Lg4 = 2.222219843214978396e-01;
  Lg5 = 1.818357216161805012e-01;
  Lg6 = 1.531383769920937332e-01;
  Lg7 = 1.479819860511658591e-01;
var hfsq, f, s, z, r, w, t1, t2, dk: Real; k, hx, i, j, b: Integer;
begin
  if not (x > 0) then
    RunError(207);                       { Ln of zero, of a negative or of a NaN }
  b := RealBits(x);
  if b >= ExpInf then begin Ln := x; Exit end;           { Ln(+Inf) }
  k := 0;
  if b < $0010000000000000 then begin    { subnormal: scale it up }
    k := -54;
    x := x * Two54;
    b := RealBits(x)
  end;
  hx := b shr 32;
  k := k + (hx shr 20) - 1023;
  hx := hx and $000FFFFF;
  i := (hx + $95F64) and $100000;
  { x or x/2 into [sqrt(2)/2, sqrt(2)) }
  x := BitsReal(((hx or (i xor $3FF00000)) shl 32) or (b and $FFFFFFFF));
  k := k + (i shr 20);
  f := x - 1.0;
  if ($000FFFFF and (2 + hx)) < 3 then begin           { |f| < 2^-20 }
    if f = 0 then begin
      if k = 0 then Ln := 0.0
      else begin dk := k; Ln := dk * Ln2Hi + dk * Ln2Lo end;
      Exit
    end;
    r := f * f * (0.5 - 0.33333333333333333 * f);
    if k = 0 then Ln := f - r
    else begin dk := k; Ln := dk * Ln2Hi - ((r - dk * Ln2Lo) - f) end;
    Exit
  end;
  s := f / (2.0 + f);
  dk := k;
  z := s * s;
  i := hx - $6147A;
  w := z * z;
  j := $6B851 - hx;
  t1 := w * (Lg2 + w * (Lg4 + w * Lg6));
  t2 := z * (Lg1 + w * (Lg3 + w * (Lg5 + w * Lg7)));
  i := i or j;
  r := t2 + t1;
  if i > 0 then begin
    hfsq := 0.5 * f * f;
    if k = 0 then Ln := f - (hfsq - s * (hfsq + r))
    else Ln := dk * Ln2Hi - ((hfsq - (s * (hfsq + r) + dk * Ln2Lo)) - f)
  end else begin
    if k = 0 then Ln := f - s * (f - r)
    else Ln := dk * Ln2Hi - ((s * (f - r) - dk * Ln2Lo) - f)
  end
end;

{ --------------------------------------------------------------- Sin, Cos }

function KernelSin(x, y: Real; iy: Integer): Real;
const
  S1 = -1.66666666666666324348e-01;
  S2 = 8.33333333332248946124e-03;
  S3 = -1.98412698298579493134e-04;
  S4 = 2.75573137070700676789e-06;
  S5 = -2.50507602534068634195e-08;
  S6 = 1.58969099521155010221e-10;
var z, r, v: Real;
begin
  if ((RealBits(x) shr 32) and $7FFFFFFF) < $3E400000 then begin     { |x| < 2^-27 }
    KernelSin := x;
    Exit
  end;
  z := x * x;
  v := z * x;
  r := S2 + z * (S3 + z * (S4 + z * (S5 + z * S6)));
  if iy = 0 then KernelSin := x + v * (S1 + z * r)
  else KernelSin := x - ((z * (0.5 * y - v * r) - y) - v * S1)
end;

function KernelCos(x, y: Real): Real;
const
  C1 = 4.16666666666666019037e-02;
  C2 = -1.38888888888741095749e-03;
  C3 = 2.48015872894767294178e-05;
  C4 = -2.75573143513906633035e-07;
  C5 = 2.08757232129817482790e-09;
  C6 = -1.13596475577881948265e-11;
var a, hz, z, r, qx: Real; ix: Integer;
begin
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix < $3E400000 then begin           { |x| < 2^-27 }
    KernelCos := 1.0;
    Exit
  end;
  z := x * x;
  r := z * (C1 + z * (C2 + z * (C3 + z * (C4 + z * (C5 + z * C6)))));
  if ix < $3FD33333 then                 { |x| < 0.3 }
    KernelCos := 1.0 - (0.5 * z - (z * r - x * y))
  else begin
    if ix > $3FE90000 then qx := 0.28125 { |x| > 0.78125 }
    else qx := BitsReal((ix - $00200000) shl 32);         { |x| / 4 }
    hz := 0.5 * z - qx;
    a := 1.0 - qx;
    KernelCos := a - (hz - (z * r - x * y))
  end
end;

{ x - n * pi/2 for x of 2^19 * pi/2 or more (Payne and Hanek): the product of x's
  53 bits and a window of the bits of 2/pi, in limbs of 24 bits, gives n mod 8
  and the fraction to some 200 bits; the fraction times pi/2 as fdlibm's
  __kernel_rem_pio2 forms it, in pieces of 24 bits. }
function RemPio2Large(x: Real; var y0, y1: Real): Integer;
const
  TwoOverPi: array[0..65] of Integer = (
    $A2F983, $6E4E44, $1529FC, $2757D1, $F534DD, $C0DB62, $95993C, $439041, $FE5163, $ABDEBB,
    $C561B7, $246E3A, $424DD2, $E00649, $2EEA09, $D1921C, $FE1DEB, $1CB129, $A73EE8, $8235F5,
    $2EBB44, $84E99C, $7026B4, $5F7E41, $3991D6, $398353, $39F49C, $845F8B, $BDF928, $3B1FF8,
    $97FFDE, $05980F, $EF2F11, $8B5A0A, $6D1F6D, $367ECF, $27CB09, $B74F46, $3F669E, $5FEA2D,
    $7527BA, $C7EBE5, $F17B3D, $0739F7, $8A5292, $EA6BFB, $5FB11F, $8D5D08, $560330, $46FC7B,
    $6BABF0, $CFBC20, $9AF436, $1DA9E3, $91615E, $E61B08, $659985, $5F14A0, $68408D, $FFD880,
    $4D7327, $310606, $1556CA, $73A8C9, $60E27B, $C08C6B);
  PIo2: array[0..7] of Real = (
    1.57079625129699707031e+00, 7.54978941586159635335e-08, 5.39030252995776476554e-15,
    3.28200341580791294123e-22, 1.27065575308067607349e-29, 1.22933308981111328932e-36,
    2.73370053816464559624e-44, 2.16741683877804819444e-51);
  J = 12;                                { the limbs of 2/pi used }
var
  c: array[0..11] of Integer;            { the window of 2/pi }
  p: array[0..17] of Integer;            { the product, little-endian limbs of 24 bits }
  q: array[0..4] of Real;
  fq: array[0..4] of Real;
  b, e, m, j0, t, i, k, n, top, carry: Integer;
  neg: Boolean;
  scale, fw: Real;
begin
  b := RealBits(x) and SignBit;
  e := (b shr 52) - 1075;
  m := (b and $FFFFFFFFFFFFF) or $10000000000000;
  { x = m * 2^e; the limbs before j0 add multiples of 8 to x * 2/pi }
  if e - 3 >= 0 then j0 := (e - 3) div 24 else j0 := -((26 - e) div 24);
  t := e - 24 * j0;                      { 3..26 }
  for i := 0 to J - 1 do
    if (j0 + i >= 0) and (j0 + i <= 65) then c[J - 1 - i] := TwoOverPi[j0 + i] else c[J - 1 - i] := 0;
  for i := 0 to 17 do p[i] := 0;
  for i := 0 to J - 1 do begin
    p[i] := p[i] + c[i] * (m and $FFFFFF);
    p[i + 1] := p[i + 1] + c[i] * ((m shr 24) and $FFFFFF);
    p[i + 2] := p[i + 2] + c[i] * (m shr 48)
  end;
  carry := 0;
  for i := 0 to 17 do begin              { normalise the limbs to 24 bits first }
    k := p[i] + carry;
    p[i] := k and $FFFFFF;
    carry := k shr 24
  end;
  carry := 0;
  for i := 0 to 17 do begin
    k := p[i] * (1 shl t) + carry;       { times 2^t: x * 2/pi = p * 2^(-24 J) }
    p[i] := k and $FFFFFF;
    carry := k shr 24
  end;
  n := p[J] and 7;
  neg := p[J - 1] >= $800000;            { the fraction is 1/2 or more: round n up }
  if neg then begin
    n := n + 1;
    carry := 1;                          { the fraction := 1 - fraction }
    for i := 0 to J - 1 do begin
      k := ($FFFFFF - p[i]) + carry;
      p[i] := k and $FFFFFF;
      carry := k shr 24
    end
  end;
  top := J - 1;
  while (top > 4) and (p[top] = 0) do top := top - 1;
  scale := 1.0;
  for i := top to J - 1 do scale := scale * 5.9604644775390625e-08;        { 2^-24 }
  for i := 0 to 4 do begin
    q[i] := p[top - i] * scale;
    scale := scale * 5.9604644775390625e-08
  end;
  { fq[s] = sum of PIo2[k] * q[s - k] }
  for i := 0 to 4 do begin
    fw := 0.0;
    for k := 0 to i do fw := fw + PIo2[k] * q[i - k];
    fq[i] := fw
  end;
  fw := 0.0;
  for i := 4 downto 0 do fw := fw + fq[i];
  y0 := fw;
  fw := fq[0] - fw;
  for i := 1 to 4 do fw := fw + fq[i];
  y1 := fw;
  if neg then begin y0 := -y0; y1 := -y1 end;
  if RealBits(x) < 0 then begin
    y0 := -y0; y1 := -y1;
    n := -n
  end;
  RemPio2Large := n
end;

{ x - n * pi/2 in y0 + y1, and n (fdlibm's __ieee754_rem_pio2) }
function RemPio2(x: Real; var y0, y1: Real): Integer;
const
  InvPio2 = 6.36619772367581382433e-01;
  Pio2_1 = 1.57079632673412561417e+00;
  Pio2_1t = 6.07710050650619224932e-11;
  Pio2_2 = 6.07710050630396597660e-11;
  Pio2_2t = 2.02226624879595063154e-21;
  Pio2_3 = 2.02226624871116645580e-21;
  Pio2_3t = 8.47842766036889956997e-32;
var z, w, t, r, fn: Real; i, j, n, ix: Integer;
begin
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix < $4002D97C then begin           { |x| < 3pi/4: n is 1 or -1 }
    if x > 0 then begin
      z := x - Pio2_1;
      if ix <> $3FF921FB then begin
        y0 := z - Pio2_1t;
        y1 := (z - y0) - Pio2_1t
      end else begin                     { near pi/2: 33 + 33 + 53 bits of pi }
        z := z - Pio2_2;
        y0 := z - Pio2_2t;
        y1 := (z - y0) - Pio2_2t
      end;
      RemPio2 := 1
    end else begin
      z := x + Pio2_1;
      if ix <> $3FF921FB then begin
        y0 := z + Pio2_1t;
        y1 := (z - y0) + Pio2_1t
      end else begin
        z := z + Pio2_2;
        y0 := z + Pio2_2t;
        y1 := (z - y0) + Pio2_2t
      end;
      RemPio2 := -1
    end;
    Exit
  end;
  if ix > $413921FB then begin           { |x| > 2^19 * pi/2 }
    RemPio2 := RemPio2Large(x, y0, y1);
    Exit
  end;
  t := Abs(x);
  n := Trunc(t * InvPio2 + 0.5);
  fn := n;
  r := t - fn * Pio2_1;
  w := fn * Pio2_1t;                     { the first round is good to 85 bits }
  j := ix shr 20;
  y0 := r - w;
  i := j - ((RealBits(y0) shr 52) and $7FF);
  if i > 16 then begin                   { a second round, good to 118 bits }
    t := r;
    w := fn * Pio2_2;
    r := t - w;
    w := fn * Pio2_2t - ((t - r) - w);
    y0 := r - w;
    i := j - ((RealBits(y0) shr 52) and $7FF);
    if i > 49 then begin                 { a third, 151 bits }
      t := r;
      w := fn * Pio2_3;
      r := t - w;
      w := fn * Pio2_3t - ((t - r) - w);
      y0 := r - w
    end
  end;
  y1 := (r - y0) - w;
  if x < 0 then begin
    y0 := -y0; y1 := -y1;
    RemPio2 := -n
  end else
    RemPio2 := n
end;

function Sin(x: Real): Real;
var y0, y1: Real; ix: Integer;
begin
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix <= $3FE921FB then begin Sin := KernelSin(x, 0.0, 0); Exit end;   { |x| <= pi/4 }
  if ix >= $7FF00000 then begin Sin := x - x; Exit end;                  { NaN }
  case RemPio2(x, y0, y1) and 3 of
    0: Sin := KernelSin(y0, y1, 1);
    1: Sin := KernelCos(y0, y1);
    2: Sin := -KernelSin(y0, y1, 1);
    3: Sin := -KernelCos(y0, y1)
  end
end;

function Cos(x: Real): Real;
var y0, y1: Real; ix: Integer;
begin
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix <= $3FE921FB then begin Cos := KernelCos(x, 0.0); Exit end;
  if ix >= $7FF00000 then begin Cos := x - x; Exit end;
  case RemPio2(x, y0, y1) and 3 of
    0: Cos := KernelCos(y0, y1);
    1: Cos := -KernelSin(y0, y1, 1);
    2: Cos := -KernelCos(y0, y1);
    3: Cos := KernelSin(y0, y1, 1)
  end
end;

{ Sin(x), and Cos(x) in c, with one reduction: each is what Sin and Cos above
  compute, case by case. -O calls this for a Sin and a Cos of the same value
  (opt/sincos.py, doc/23-real.md §6). }
function SinCos(x: Real; var c: Real): Real;
var y0, y1: Real; ix: Integer;
begin
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix <= $3FE921FB then begin
    c := KernelCos(x, 0.0);
    SinCos := KernelSin(x, 0.0, 0);
    Exit
  end;
  if ix >= $7FF00000 then begin c := x - x; SinCos := x - x; Exit end;
  case RemPio2(x, y0, y1) and 3 of
    0: begin SinCos := KernelSin(y0, y1, 1); c := KernelCos(y0, y1) end;
    1: begin SinCos := KernelCos(y0, y1); c := -KernelSin(y0, y1, 1) end;
    2: begin SinCos := -KernelSin(y0, y1, 1); c := -KernelCos(y0, y1) end;
    3: begin SinCos := -KernelCos(y0, y1); c := KernelSin(y0, y1, 1) end
  end
end;

{ ---------------------------------------------------------------- ArcTan }

function ArcTan(x: Real): Real;
const
  AtanHi: array[0..3] of Real = (4.63647609000806093515e-01, 7.85398163397448278999e-01,
                                 9.82793723247329054082e-01, 1.57079632679489655800e+00);
  AtanLo: array[0..3] of Real = (2.26987774529616870924e-17, 3.06161699786838301793e-17,
                                 1.39033110312309984516e-17, 6.12323399573676603587e-17);
  AT: array[0..10] of Real = (3.33333333333329318027e-01, -1.99999999998764832476e-01,
    1.42857142725034663711e-01, -1.11111104054623557880e-01, 9.09088713343650656196e-02,
    -7.69187620504482999495e-02, 6.66107313738753120669e-02, -5.83357013379057348645e-02,
    4.97687799461593236017e-02, -3.65315727442169155270e-02, 1.62858201153657823623e-02);
var w, s1, s2, z: Real; ix, id: Integer; neg: Boolean;
begin
  neg := RealBits(x) < 0;
  ix := (RealBits(x) shr 32) and $7FFFFFFF;
  if ix >= $44100000 then begin          { |x| >= 2^66 }
    if (RealBits(x) and SignBit) > ExpInf then ArcTan := x + x           { NaN }
    else if neg then ArcTan := -AtanHi[3] - AtanLo[3]
    else ArcTan := AtanHi[3] + AtanLo[3];
    Exit
  end;
  if ix < $3FDC0000 then begin           { |x| < 0.4375 }
    if ix < $3E200000 then begin ArcTan := x; Exit end;                 { |x| < 2^-29 }
    id := -1
  end else begin
    x := Abs(x);
    if ix < $3FF30000 then begin         { |x| < 1.1875 }
      if ix < $3FE60000 then begin id := 0; x := (2.0 * x - 1.0) / (2.0 + x) end
      else begin id := 1; x := (x - 1.0) / (x + 1.0) end
    end else begin
      if ix < $40038000 then begin id := 2; x := (x - 1.5) / (1.0 + 1.5 * x) end
      else begin id := 3; x := -1.0 / x end
    end
  end;
  z := x * x;
  w := z * z;
  s1 := z * (AT[0] + w * (AT[2] + w * (AT[4] + w * (AT[6] + w * (AT[8] + w * AT[10])))));
  s2 := w * (AT[1] + w * (AT[3] + w * (AT[5] + w * (AT[7] + w * AT[9]))));
  if id < 0 then
    ArcTan := x - x * (s1 + s2)
  else begin
    z := AtanHi[id] - ((x * (s1 + s2) - AtanLo[id]) - x);
    if neg then ArcTan := -z else ArcTan := z
  end
end;

{ ------------------------------------------------------------- formatting }

const
  Base = 1000000000;                     { the limbs of big: 9 decimal digits }
  MaxDecimals = 1000;                    { x:w:d writes at most this many decimals }

var
  big: array[0..89] of Integer;          { a big integer, little-endian limbs }
  nl: Integer;                           { how many limbs it has }
  dig: array[0..2199] of Integer;        { decimal digits, the most significant first }
  nd: Integer;
  buf: array[0..2299] of Char;           { the text, before it is padded }
  blen: Integer;

procedure BigMul(k: Integer);            { big := big * k, for 0 < k < 2^31 }
var i, c, t: Integer;
begin
  c := 0;
  for i := 0 to nl - 1 do begin
    t := big[i] * k + c;
    big[i] := t mod Base;
    c := t div Base
  end;
  while c > 0 do begin
    big[nl] := c mod Base;
    c := c div Base;
    nl := nl + 1
  end
end;

{ The digits of a finite, positive (or zero) real given by its bits: dig[0..nd-1],
  whose value times 10^-scale is the real's, exactly. }
procedure Decimal(bits: Integer; var scale: Integer);
var e, m, k, v, i, j: Integer;
begin
  e := bits shr 52;
  m := bits and $FFFFFFFFFFFFF;
  if e = 0 then e := -1074
  else begin m := m or $10000000000000; e := e - 1075 end;
  scale := 0;
  if m = 0 then begin nd := 1; dig[0] := 0; Exit end;
  big[0] := m mod Base;
  big[1] := m div Base;
  if big[1] = 0 then nl := 1 else nl := 2;
  if e > 0 then
    while e > 0 do begin                 { m * 2^e }
      k := e;
      if k > 29 then k := 29;
      BigMul(1 shl k);
      e := e - k
    end
  else if e < 0 then begin               { m * 2^e = m * 5^-e / 10^-e }
    scale := -e;
    k := -e;
    while k >= 13 do begin BigMul(1220703125); k := k - 13 end;     { 5^13 }
    v := 1;
    while k > 0 do begin v := v * 5; k := k - 1 end;
    if v > 1 then BigMul(v)
  end;
  { the top limb without its leading zeros, then nine digits for each of the others }
  nd := 0;
  v := big[nl - 1];
  k := 1;
  while k * 10 <= v do k := k * 10;
  while k > 0 do begin
    dig[nd] := v div k mod 10;
    nd := nd + 1;
    k := k div 10
  end;
  for i := nl - 2 downto 0 do begin
    v := big[i];
    for j := 8 downto 0 do begin
      dig[nd + j] := v mod 10;
      v := v div 10
    end;
    nd := nd + 9
  end
end;

{ Keep the first keep (>= 1) digits, rounded to nearest, ties to even: zeros are
  added when there are fewer. True when the rounding carried into a new first
  digit (99.96 to 100.0): then there is one more. }
function RoundAt(keep: Integer): Boolean;
var up: Boolean; i: Integer;
begin
  RoundAt := False;
  if keep >= nd then begin
    for i := nd to keep - 1 do dig[i] := 0;
    nd := keep;
    Exit
  end;
  up := dig[keep] > 5;
  if dig[keep] = 5 then begin
    up := Odd(dig[keep - 1]);
    for i := keep + 1 to nd - 1 do
      if dig[i] <> 0 then up := True
  end;
  nd := keep;
  if up then begin
    i := keep - 1;
    while (i >= 0) and (dig[i] = 9) do begin dig[i] := 0; i := i - 1 end;
    if i >= 0 then
      dig[i] := dig[i] + 1
    else begin
      for i := nd downto 1 do dig[i] := dig[i - 1];
      dig[0] := 1;
      nd := nd + 1;
      RoundAt := True
    end
  end
end;

procedure Put(c: Char);
begin
  buf[blen] := c;
  blen := blen + 1
end;

{ x as Write writes it, without the padding, into buf[0..blen-1]: with d < 0 in
  scientific notation, d1.dddE+xx, with w - 7 decimals (1..16); otherwise with d
  decimals (at most MaxDecimals). }
procedure Format(x: Real; w, d: Integer);
var bits, scale, xe, p, i, ip, z: Integer; neg: Boolean;
begin
  blen := 0;
  bits := RealBits(x);
  neg := bits < 0;
  bits := bits and SignBit;
  if bits >= ExpInf then begin
    if bits > ExpInf then begin Put('N'); Put('a'); Put('N') end
    else begin
      if neg then Put('-') else Put('+');
      Put('I'); Put('n'); Put('f')
    end;
    Exit
  end;
  Decimal(bits, scale);
  if d < 0 then begin
    p := w - 6;                          { significant digits }
    if p < 2 then p := 2;
    if p > 17 then p := 17;
    xe := nd - 1 - scale;
    if bits = 0 then xe := 0;
    if RoundAt(p) then begin xe := xe + 1; nd := p end;
    if neg then Put('-') else Put(' ');
    Put(Chr(48 + dig[0]));
    Put('.');
    for i := 1 to p - 1 do Put(Chr(48 + dig[i]));
    Put('E');
    if xe < 0 then begin Put('-'); xe := -xe end else Put('+');
    if xe >= 100 then begin Put(Chr(48 + xe div 100)); xe := xe mod 100 end;
    Put(Chr(48 + xe div 10));
    Put(Chr(48 + xe mod 10))
  end else begin
    if d > MaxDecimals then d := MaxDecimals;
    ip := nd - scale;                    { digits before the point }
    if ip < 1 then begin                 { 0.000ddd: the zeros, and one before the point }
      z := 1 - ip;
      for i := nd - 1 downto 0 do dig[i + z] := dig[i];
      for i := 0 to z - 1 do dig[i] := 0;
      nd := nd + z;
      ip := 1
    end;
    if RoundAt(ip + d) then ip := ip + 1;
    if neg then Put('-');
    for i := 0 to ip - 1 do Put(Chr(48 + dig[i]));
    if d > 0 then begin
      Put('.');
      for i := ip to ip + d - 1 do Put(Chr(48 + dig[i]))
    end
  end
end;

procedure WriteReal(x: Real; w, d: Integer);
var i: Integer;
begin
  Format(x, w, d);
  for i := blen + 1 to w do Write(' ');
  for i := 0 to blen - 1 do Write(buf[i])
end;

procedure StrReal(x: Real; w, d: Integer; var s: String; maxlen: Integer);
var i, n: Integer;
begin
  Format(x, w, d);
  n := 0;
  for i := blen + 1 to w do
    if n < maxlen then begin n := n + 1; s[n] := ' ' end;
  for i := 0 to blen - 1 do
    if n < maxlen then begin n := n + 1; s[n] := buf[i] end;
  s[0] := Chr(n)
end;

end.
