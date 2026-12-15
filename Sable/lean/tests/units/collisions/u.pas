unit U;
interface
var init, inited: Integer;
procedure Setup;
procedure C;
procedure D;
implementation
const k: Integer = 1;
procedure Setup; begin init := 5; inited := 6 end;
procedure C;
  procedure Q;
    const k: Integer = 3;
  begin WriteLn(k) end;
  procedure k;
  begin WriteLn('k') end;
begin Q; k end;
procedure D;
  const k: Integer = 2;
begin WriteLn(k) end;
begin WriteLn(k) end.
