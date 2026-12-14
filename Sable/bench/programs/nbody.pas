program NBody;
{ 整数（固定小数点）の多体シミュレーション。レコードの配列、2 重ループ、div。入力は 物体の数 と ステップ数 }
const MaxB = 200;
      Box = 1048576;
type Body = record
       x, y, vx, vy, m: Integer
     end;
var bodies: array[1..MaxB] of Body;
    ax, ay: array[1..MaxB] of Integer;

procedure Init(n: Integer);
var i, s: Integer;
begin
  s := 42;
  for i := 1 to n do
  begin
    s := (s * 1103515245 + 12345) mod 2147483648;
    bodies[i].x := s mod Box;
    s := (s * 1103515245 + 12345) mod 2147483648;
    bodies[i].y := s mod Box;
    bodies[i].vx := 0;
    bodies[i].vy := 0;
    s := (s * 1103515245 + 12345) mod 2147483648;
    bodies[i].m := s mod 1000 + 1
  end
end;

procedure Step(n: Integer);
var i, j, dx, dy, d2: Integer;
begin
  for i := 1 to n do
  begin
    ax[i] := 0;
    ay[i] := 0
  end;
  for i := 1 to n do
    for j := 1 to n do
      if i <> j then
      begin
        dx := bodies[j].x - bodies[i].x;
        dy := bodies[j].y - bodies[i].y;
        d2 := (dx * dx + dy * dy) div 4096 + 64;
        ax[i] := ax[i] + bodies[j].m * dx div d2;
        ay[i] := ay[i] + bodies[j].m * dy div d2
      end;
  for i := 1 to n do
    with bodies[i] do
    begin
      vx := vx + ax[i] div 16;
      vy := vy + ay[i] div 16;
      x := (x + vx) mod Box;
      if x < 0 then x := x + Box;
      y := (y + vy) mod Box;
      if y < 0 then y := y + Box
    end
end;

function Energy(n: Integer): Integer;
var i, e: Integer;
begin
  e := 0;
  for i := 1 to n do
    with bodies[i] do
      e := (e + m * (Abs(vx) + Abs(vy)) + x + 3 * y) mod 1000000007;
  Energy := e
end;

var n, steps, t: Integer;
begin
  Read(n, steps);
  Init(n);
  for t := 1 to steps do Step(n);
  WriteLn(Energy(n))
end.
