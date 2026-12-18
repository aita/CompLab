{ Bug 20 (doc/16-props.md): a const string parameter was not cut to its
  type. In 'procedure P(const s: S5)' with a String[10] argument, s held
  all 10 characters: Length(s) = 10 while High(s) = 5, and under (*$R+*)
  s[7] was Runtime error 201 although Length said it was there. const
  means the same as a value parameter (A-language section 4), so now an
  argument whose maximum length is larger than the formal's is passed as a
  cut copy; a shorter one is still passed by address, not copied. }
program ConstStr;
{$R+}
type
  S5 = string[5];
  S10 = string[10];
var
  b: S10;
  c: S5;
  t: string[3];

procedure ByConst(const s: S5);
var i: Integer;
begin
  Write('[', s, '] ', Length(s), ' ', High(s));
  for i := 1 to Length(s) do Write(' ', s[i]);
  WriteLn
end;

procedure ByVal(s: S5);
begin
  WriteLn('[', s, '] ', Length(s), ' ', High(s))
end;

procedure Any(const s: string);
begin
  WriteLn('[', s, '] ', Length(s))
end;

function Shout(const s: S5): S10;
begin
  Shout := s + '!'
end;

begin
  b := '0123456789';
  ByConst(b); ByVal(b);
  ByConst('long string here'); ByVal('long string here');
  ByConst(b + b); ByConst(Copy(b, 3, 8));
  c := 'abc'; ByConst(c);
  t := 'xyz'; ByConst(t); ByConst('q'); ByConst('w');
  Any(b);
  WriteLn(Shout(b), ' ', Shout('hi'));
  WriteLn(b)
end.
