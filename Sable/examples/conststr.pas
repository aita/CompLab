{ Bug 20 (doc/16-props.md): a const string parameter was not cut to its
  type. In 'procedure P(const s: S5)' with a String[10] argument, s held
  all 10 characters: Length(s) = 10 while High(s) = 5, and under (*$R+*)
  s[7] was Runtime error 201 although Length said it was there. const
  means the same as a value parameter (A-language section 4), so now an
  argument whose maximum length is larger than the formal's is passed as a
  cut copy. Also, s[k] up to High(s) read past the actual's storage when it
  was shorter: P('ab') with 'procedure P(const s: S7)' and Ord(s[7]) read
  the neighbouring read-only data (0 in the interpreter, 110 or 116 in
  machine code). Now the callee always sees High(s) + 1 bytes of its own,
  zero past the length: a constant is put in the read-only data padded
  with zeros, a string of the formal's maximum length is passed by address,
  any other is copied into a zeroed slot. }
program ConstStr;
{$R+}
type
  S5 = string[5];
  S10 = string[10];
  S7 = string[7];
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

{ every byte up to High(s) is defined: zero past the length }
procedure Tail(const s: S7);
var i: Integer;
begin
  Write(Length(s), ':');
  for i := 1 to High(s) do Write(' ', Ord(s[i]));
  WriteLn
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
  Tail(''); Tail('ab'); Tail(t); Tail(t[2]); Tail(b); Tail('w'); Tail(c + '!');
  WriteLn(Shout(b), ' ', Shout('hi'));
  WriteLn(b)
end.
