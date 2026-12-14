program Queens;
{ 8 クイーン：入れ子の手続きが外側の配列と数を静的リンク越しに使う }
procedure Solve(n: Integer);
var row: array[1..12] of Integer;
    solutions: Integer;

  function Safe(r, c: Integer): Boolean;
  var k: Integer;
  begin
    Safe := True;
    for k := 1 to r - 1 do
      if (row[k] = c) or (Abs(row[k] - c) = r - k) then
      begin
        Safe := False;
        Exit
      end
  end;

  procedure Place(r: Integer);
  var c: Integer;
  begin
    if r > n then
    begin
      Inc(solutions);
      if solutions = 1 then
      begin
        for c := 1 to n do Write(row[c]:2);
        WriteLn
      end
    end
    else
      for c := 1 to n do
        if Safe(r, c) then
        begin
          row[r] := c;
          Place(r + 1)
        end
  end;

begin
  solutions := 0;
  Place(1);
  WriteLn(n, ' queens: ', solutions, ' solutions')
end;

begin
  Solve(6);
  Solve(8)
end.
