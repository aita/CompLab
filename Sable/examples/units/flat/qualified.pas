{ qualified.pas with Alpha and Beta written into the program: every
  qualified name becomes a name of its own. }
program Qualified;

const
  AlphaName = 'alpha';
  AlphaSize = 3;
  BetaName = 'beta';
  BetaSize = 5;
type
  Level = (Lo, Mid, Hi);
var
  AlphaCount, BetaCount, betaHidden: Integer;

function AlphaValue: Integer;
begin
  AlphaValue := 100 + AlphaCount
end;

procedure AlphaBump;
begin
  AlphaCount := AlphaCount + 1
end;

function BetaValue: Integer;
begin
  BetaValue := 200 + BetaCount
end;

procedure BetaBump;
begin
  betaHidden := betaHidden + 1;
  BetaCount := BetaCount + 10 * betaHidden
end;

var
  Count: Integer;
  sizes: array[1..BetaSize] of Integer;
  lv: Level;

procedure Show;
begin
  WriteLn('unqualified: ', BetaName, ' ', BetaSize, ' ', BetaValue);
  WriteLn('Alpha: ', AlphaName, ' ', AlphaSize, ' ', AlphaValue, ' ', AlphaCount);
  WriteLn('Beta:  ', BetaName, ' ', BetaSize, ' ', BetaValue, ' ', BetaCount);
  WriteLn('program Count: ', Count)
end;

procedure Shadowed;
type Pair = record Count, Size: Integer end;
var Alpha: Pair;
begin
  Alpha.Count := 42;
  Alpha.Size := BetaSize;
  WriteLn('record Alpha: ', Alpha.Count, ' ', Alpha.Size)
end;

begin
  AlphaCount := 1;
  BetaCount := 2;
  Count := 7;
  Show;
  BetaBump;
  AlphaBump;
  AlphaBump;
  BetaBump;
  AlphaCount := AlphaCount * 100;
  Show;
  Shadowed;
  WriteLn('sizes has ', High(sizes), ' elements');
  lv := Hi;
  WriteLn('Ord(Hi) = ', Ord(lv), ', Ord(Alpha.Mid) = ', Ord(Mid))
end.
