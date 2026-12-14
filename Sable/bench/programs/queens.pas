program Queens;
{ n クイーンの解を全て数える。列と 2 本の斜めを Boolean の配列で持つ。入力は n }
const MaxN = 16;
var col: array[1..MaxN] of Boolean;
    up: array[2..2 * MaxN] of Boolean;
    down: array[-MaxN..MaxN] of Boolean;
    n, solutions: Integer;

procedure Place(r: Integer);
var c: Integer;
begin
  for c := 1 to n do
    if not col[c] and not up[r + c] and not down[r - c] then
    begin
      if r = n then
        solutions := solutions + 1
      else
      begin
        col[c] := True; up[r + c] := True; down[r - c] := True;
        Place(r + 1);
        col[c] := False; up[r + c] := False; down[r - c] := False
      end
    end
end;

begin
  Read(n);
  solutions := 0;
  Place(1);
  WriteLn(n, ' queens: ', solutions, ' solutions')
end.
