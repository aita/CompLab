{ Bug 25 (doc/16-props.md): SizeOf(String) and SizeOf(string[5]) did not
  parse ("expression expected but 'string' found"), though SizeOf takes a
  type (appendix A section 7) and String is one. Now 'string' and
  'string[n]' name their types in SizeOf, Low and High. }
program SizeOfStr;
type S5 = string[5];
var s: string; t: S5;
begin
  WriteLn(SizeOf(String), ' ', SizeOf(string[5]), ' ', SizeOf(S5), ' ', SizeOf(string[2 + 3]));
  WriteLn(SizeOf(s), ' ', SizeOf(t), ' ', SizeOf(string[255]) = SizeOf(s));
  WriteLn(Low(String), ' ', High(String), ' ', High(string[7]), ' ', High(t))
end.
