{ diamond.pas with Base, Left, Right and Top written into the program:
  their initialisations become the first statements, in the order the
  units' U$init calls would run them. }
program Diamond;

var
  Inits: Integer;
  Trace: string;
  leftSeen, rightSeen: Integer;

procedure Note(const who: string);
begin
  if Trace <> '' then Trace := Trace + ' ';
  Trace := Trace + who;
  WriteLn('init ', who)
end;

function LeftValue: Integer;
begin
  LeftValue := 10 * leftSeen + Inits
end;

function RightValue: Integer;
begin
  RightValue := 10 * rightSeen + Inits
end;

function Sum: Integer;
begin
  Sum := LeftValue + RightValue
end;

begin
  Inits := Inits + 1;
  Note('Base');
  leftSeen := Inits;
  Note('Left');
  rightSeen := Inits;
  Note('Right');
  Note('Top');
  WriteLn('main: ', Trace);
  WriteLn('Base initialised ', Inits, ' time(s)');
  WriteLn(LeftValue, ' ', RightValue, ' ', Sum)
end.
