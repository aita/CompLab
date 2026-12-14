{ Initialisation order with a diamond of units: depth first, each unit
  after the units it uses, and each exactly once. }
program Diamond;
uses Left, Right, Top, Base;
begin
  WriteLn('main: ', Trace);
  WriteLn('Base initialised ', Inits, ' time(s)');
  WriteLn(LeftValue, ' ', RightValue, ' ', Sum)
end.
