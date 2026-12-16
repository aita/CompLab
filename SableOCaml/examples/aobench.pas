program AOBench;
{ aobench (Syoyo Fujita) の実数版：平面の上の 3 つの球を環境遮蔽で照らす。入力は 幅、高さ、
  1 画素の 1 辺あたりの副標本の数、遮蔽の光線の 1 辺あたりの数。出力は P2 の PGM。乱数は
  線形合同法なので、C 版 bench/programs/c/aobench.c と同じ画像になる }
type
  Vec = record x, y, z: Real end;
  Hit = record
    t: Real;
    p, n: Vec;
    hit: Boolean
  end;
  Sphere = record c: Vec; r: Real end;
var
  spheres: array[0..2] of Sphere;
  planeP, planeN: Vec;
  seed: Integer;
  w, h, nsub, nao: Integer;

function Rand: Real;
begin
  seed := (seed * 1103515245 + 12345) mod 2147483648;
  Rand := seed / 2147483648.0
end;

procedure SetV(var v: Vec; x, y, z: Real);
begin
  v.x := x; v.y := y; v.z := z
end;

function Dot(var a, b: Vec): Real;
begin
  Dot := a.x * b.x + a.y * b.y + a.z * b.z
end;

procedure Cross(var c: Vec; var a, b: Vec);
var r: Vec;
begin
  r.x := a.y * b.z - a.z * b.y;
  r.y := a.z * b.x - a.x * b.z;
  r.z := a.x * b.y - a.y * b.x;
  c := r
end;

procedure Normalize(var c: Vec);
var len: Real;
begin
  len := Sqrt(Dot(c, c));
  if Abs(len) > 1.0e-17 then begin
    c.x := c.x / len; c.y := c.y / len; c.z := c.z / len
  end
end;

procedure RaySphere(var isect: Hit; var org, dir: Vec; var s: Sphere);
var rs: Vec; b, c, d, t: Real;
begin
  rs.x := org.x - s.c.x; rs.y := org.y - s.c.y; rs.z := org.z - s.c.z;
  b := Dot(rs, dir);
  c := Dot(rs, rs) - s.r * s.r;
  d := b * b - c;
  if d > 0.0 then begin
    t := -b - Sqrt(d);
    if (t > 0.0) and (t < isect.t) then begin
      isect.t := t;
      isect.hit := True;
      isect.p.x := org.x + dir.x * t;
      isect.p.y := org.y + dir.y * t;
      isect.p.z := org.z + dir.z * t;
      isect.n.x := isect.p.x - s.c.x;
      isect.n.y := isect.p.y - s.c.y;
      isect.n.z := isect.p.z - s.c.z;
      Normalize(isect.n)
    end
  end
end;

procedure RayPlane(var isect: Hit; var org, dir: Vec);
var d, v, t: Real;
begin
  d := -Dot(planeP, planeN);
  v := Dot(dir, planeN);
  if Abs(v) >= 1.0e-17 then begin
    t := -(Dot(org, planeN) + d) / v;
    if (t > 0.0) and (t < isect.t) then begin
      isect.t := t;
      isect.hit := True;
      isect.p.x := org.x + dir.x * t;
      isect.p.y := org.y + dir.y * t;
      isect.p.z := org.z + dir.z * t;
      isect.n := planeN
    end
  end
end;

procedure Trace(var isect: Hit; var org, dir: Vec);
var i: Integer;
begin
  isect.t := 1.0e17;
  isect.hit := False;
  for i := 0 to 2 do RaySphere(isect, org, dir, spheres[i]);
  RayPlane(isect, org, dir)
end;

procedure OrthoBasis(var b0, b1, b2: Vec; var n: Vec);
begin
  b2 := n;
  SetV(b1, 0, 0, 0);
  if (n.x < 0.6) and (n.x > -0.6) then b1.x := 1.0
  else if (n.y < 0.6) and (n.y > -0.6) then b1.y := 1.0
  else if (n.z < 0.6) and (n.z > -0.6) then b1.z := 1.0
  else b1.x := 1.0;
  Cross(b0, b1, b2);
  Normalize(b0);
  Cross(b1, b2, b0);
  Normalize(b1)
end;

function AmbientOcclusion(var isect: Hit): Real;
var
  b0, b1, b2, p, dir: Vec;
  occ: Hit;
  i, j, occlusion: Integer;
  theta, phi, x, y, z: Real;
begin
  OrthoBasis(b0, b1, b2, isect.n);
  p.x := isect.p.x + 0.0001 * isect.n.x;
  p.y := isect.p.y + 0.0001 * isect.n.y;
  p.z := isect.p.z + 0.0001 * isect.n.z;
  occlusion := 0;
  for j := 1 to nao do
    for i := 1 to nao do begin
      theta := Sqrt(Rand);
      phi := 2.0 * Pi * Rand;
      x := Cos(phi) * theta;
      y := Sin(phi) * theta;
      z := Sqrt(1.0 - theta * theta);
      dir.x := x * b0.x + y * b1.x + z * b2.x;
      dir.y := x * b0.y + y * b1.y + z * b2.y;
      dir.z := x * b0.z + y * b1.z + z * b2.z;
      Trace(occ, p, dir);
      if occ.hit then occlusion := occlusion + 1
    end;
  AmbientOcclusion := (nao * nao - occlusion) / (nao * nao)
end;

function Clamp(f: Real): Integer;
var i: Integer;
begin
  i := Trunc(f * 255.5);
  if i < 0 then i := 0;
  if i > 255 then i := 255;
  Clamp := i
end;

procedure Render;
var
  x, y, u, v: Integer;
  px, py, col: Real;
  org, dir: Vec;
  isect: Hit;
begin
  WriteLn('P2');
  WriteLn(w, ' ', h);
  WriteLn(255);
  for y := 0 to h - 1 do begin
    for x := 0 to w - 1 do begin
      col := 0.0;
      for v := 0 to nsub - 1 do
        for u := 0 to nsub - 1 do begin
          px := (x + u / nsub - w / 2.0) / (w / 2.0);
          py := -(y + v / nsub - h / 2.0) / (h / 2.0);
          SetV(dir, px, py, -1.0);
          Normalize(dir);
          SetV(org, 0, 0, 0);
          Trace(isect, org, dir);
          if isect.hit then col := col + AmbientOcclusion(isect)
        end;
      if x > 0 then Write(' ');
      Write(Clamp(col / (nsub * nsub)))
    end;
    WriteLn
  end
end;

begin
  Read(w, h, nsub, nao);
  SetV(spheres[0].c, -2.0, 0.0, -3.5); spheres[0].r := 0.5;
  SetV(spheres[1].c, -0.5, 0.0, -3.0); spheres[1].r := 0.5;
  SetV(spheres[2].c, 1.0, 0.0, -2.2); spheres[2].r := 0.5;
  SetV(planeP, 0.0, -0.5, 0.0);
  SetV(planeN, 0.0, 1.0, 0.0);
  seed := 1;
  Render
end.
