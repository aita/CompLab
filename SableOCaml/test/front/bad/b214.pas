program b; {$R-} var x: Byte; i: Integer;
    begin x := 250; for i := 1 to 10 do x := x + 1; writeln(x); inc(x, 300); writeln(x) end.
