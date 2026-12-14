program More;
{$R+}
type
  Day = (Mon, Tue, Wed, Thu, Fri, Sat, Sun);
  Days = set of Day;
  Chars = set of Char;
  Buf = array[0..9] of Char;
var
  w, we: Days; cs, ds: Chars; d: Day; line, word: string; n, m, k: Integer;
  bf: Buf; p: ^Integer; x: Integer; short: string[3];

function Rev(s: string): string;
var i: Integer; r: string;
begin r := ''; for i := Length(s) downto 1 do r := r + s[i]; Rev := r end;

function Fib(n: Integer): Integer;
begin if n < 2 then Fib := n else Fib := Fib(n - 1) + Fib(n - 2) end;

procedure Level1(var total: Integer);
var a: Integer;
  procedure Level2(b: Integer);
  var c: Integer;
    procedure Level3;
    begin total := total + a + b + c; a := a + 1 end;
  begin c := b * 10; Level3; Level3 end;
begin a := 1; Level2(2); Level2(3) end;

procedure Fill(var b: Buf; ch: Char);
var i: Integer;
begin for i := Low(b) to High(b) do b[i] := ch end;

function IsWeekend(d: Day): Boolean; begin IsWeekend := d in [Sat, Sun] end;

begin
  w := [Mon..Fri]; we := [Sat, Sun];
  for d := Mon to Sun do if d in w then Write('W') else Write('-');
  WriteLn;
  if (w * we) = [] then WriteLn('disjoint');
  if w + we = [Mon..Sun] then WriteLn('all');
  cs := ['a'..'z']; ds := cs - ['m'..'z'] + ['0'];
  n := 0; for k := 0 to 255 do if Chr(k) in ds then n := n + 1;
  WriteLn('ds has ', n);
  if ds <= cs then WriteLn('no') else WriteLn('ds not subset');
  if ['a', 'b'] <= cs then WriteLn('ab subset');
  if cs = ['a'..'z'] then WriteLn('eq');
  ReadLn(line); Read(n, m); ReadLn; ReadLn(word);
  WriteLn(Rev(line), '|', n + m, '|', word, '|', Length(word));
  WriteLn(Fib(15));
  n := 0; Level1(n); WriteLn('levels ', n);
  Fill(bf, '*'); bf[3] := '#'; for k := 0 to 9 do Write(bf[k]); WriteLn;
  New(p); p^ := 42; x := p^ * 2; WriteLn(x);
  short := 'abcdef'; WriteLn(short, Length(short));
  WriteLn('tab'#9'end', #65#66, 'it''s');
  for d := Sun downto Fri do Write(Ord(d)); WriteLn;
  WriteLn(IsWeekend(Sat), IsWeekend(Tue));
  if not (n > 0) or (m = 3) then WriteLn('logic');
  x := $FF; WriteLn(x, ' ', x xor $0F, ' ', -x, ' ', not x, ' ', MaxInt);
  WriteLn(UpCase('q'), Pred('b'), Succ('y'));
  k := 0;
  while True do begin k := k + 1; if k > 5 then Break end;
  WriteLn(k);
  m := 0;
  k := 10;
  x := k div m
end.
