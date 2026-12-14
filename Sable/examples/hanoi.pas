program Hanoi;
var moves: Integer;

procedure Move(n: Integer; from, to_, via: Char);
begin
  if n = 0 then Exit;
  Move(n - 1, from, via, to_);
  Inc(moves);
  if n >= 4 then WriteLn('disk ', n, ': ', from, ' -> ', to_);
  Move(n - 1, via, to_, from)
end;

begin
  moves := 0;
  Move(5, 'A', 'C', 'B');
  WriteLn(moves, ' moves')
end.
