program FwdHead;
{ a body after 'forward' may leave out the parameter list, or repeat it exactly }
procedure P(x: Integer; var y: Integer); forward;
function F(n: Integer): Integer; forward;
function G(n: Integer): Integer; forward;
procedure P;
begin
  y := F(x) + G(x)
end;
function F: Integer;
begin
  if n <= 1 then F := 1 else F := n * F(n - 1)
end;
function G(n: Integer): Integer;
begin
  case n of
    1: G := 10;
    2..5: G := 20;
  else
    G := 30
  end
end;
var r: Integer;
begin
  P(5, r); WriteLn(r);
  P(1, r); WriteLn(r)
end.
