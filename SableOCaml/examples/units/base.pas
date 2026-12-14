{ The bottom of a diamond: Left and Right both use Base, the program uses
  Left and Right. Base's initialisation must run once, and first. }
unit Base;

interface

var
  Inits: Integer;          { how many times this initialisation ran }
  Trace: string;           { every initialisation appends its name }

procedure Note(const who: string);

implementation

procedure Note(const who: string);
begin
  if Trace <> '' then Trace := Trace + ' ';
  Trace := Trace + who;
  WriteLn('init ', who)
end;

begin
  Inits := Inits + 1;
  Note('Base')
end.
