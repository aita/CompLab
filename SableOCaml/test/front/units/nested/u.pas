unit U;
interface
var x: Integer;
const ic: Integer = 9;
function F(n: Integer): Integer;
implementation
const j: Integer = 3;
var y: Integer;
function F(n: Integer): Integer;
  const k: Integer = 4;
  function G: Integer; begin G := n * k end;
begin F := G + j end;
begin x := 1; y := 2 end.
