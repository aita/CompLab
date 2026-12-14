{ Regression: copy propagation must keep a φ of one constant that is still a load base. }
program PhiBase;
type PNode = ^Node;
     Node = record v, w: Integer end;

procedure Show(k: Integer);
var p: PNode;
begin
  if k = 0 then p := nil else p := nil;
  if k = 5 then WriteLn(p^.w) else WriteLn(k)
end;

begin
  Show(3)
end.
