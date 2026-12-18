{ Bug 20, continued (doc/16-props.md): a const string parameter could
  still see Length(s) > High(s). An actual whose maximum length is the
  formal's was passed by address, but a var string parameter may hold more
  than its type says: 'procedure V(var v: S3)' accepts a String[10] (the
  callee may write 3 characters, and there are 10). So Show(v) with
  'procedure Show(const s: S3)' printed [abcdefgh] 8 3. Now a var string
  parameter is always passed as a cut, zeroed copy; a string variable of
  the formal's maximum length (or a field of a var record parameter:
  records have fixed types) is still passed by address. }
program ConstVarStr;
{$R+}
type
  S3 = string[3];
  S10 = string[10];
  R = record name: S3; n: Integer end;
var
  g: S10;
  h: S3;
  rec: R;

procedure Show(const s: S3);
begin
  WriteLn('[', s, '] ', Length(s), ' ', High(s))
end;

procedure V(var v: S3);
  procedure Inner;
  begin
    Show(v)                       { an outer var parameter, through the static link }
  end;
begin
  Show(v); Inner;
  v := 'xy';                      { writes at most 3 characters }
  Show(v)
end;

procedure F(var r: R);
begin
  Show(r.name)                    { a record field has its declared type }
end;

begin
  g := 'abcdefgh';
  V(g); WriteLn(g);
  h := 'pqr'; V(h); WriteLn(h);
  rec.name := 'uvw'; F(rec)
end.
