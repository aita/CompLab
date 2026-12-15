{ fuzz: records of records, 8 fields wide and 8 deep (8^8 Char fields, 16 MiB): the
  alignment was computed from all the fields at each use, in time 8^8 (all three hung) }
program WideRec;
type W0 = Char;
  W1 = record f0: W0; f1: W0; f2: W0; f3: W0; f4: W0; f5: W0; f6: W0; f7: W0 end;
  W2 = record f0: W1; f1: W1; f2: W1; f3: W1; f4: W1; f5: W1; f6: W1; f7: W1 end;
  W3 = record f0: W2; f1: W2; f2: W2; f3: W2; f4: W2; f5: W2; f6: W2; f7: W2 end;
  W4 = record f0: W3; f1: W3; f2: W3; f3: W3; f4: W3; f5: W3; f6: W3; f7: W3 end;
  W5 = record f0: W4; f1: W4; f2: W4; f3: W4; f4: W4; f5: W4; f6: W4; f7: W4 end;
  W6 = record f0: W5; f1: W5; f2: W5; f3: W5; f4: W5; f5: W5; f6: W5; f7: W5 end;
  W7 = record f0: W6; f1: W6; f2: W6; f3: W6; f4: W6; f5: W6; f6: W6; f7: W6 end;
  W8 = record f0: W7; f1: W7; f2: W7; f3: W7; f4: W7; f5: W7; f6: W7; f7: W7 end;
var w: W8;
begin
  w.f7.f7.f7.f7.f7.f7.f7.f7 := 'z';
  WriteLn(SizeOf(W8), ' ', w.f7.f7.f7.f7.f7.f7.f7.f7)
end.
