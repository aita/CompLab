program p; type A = array[1..8000000] of Integer;
  R1 = record a, b, c, d, e, f, g, h, i: A end;
  R2 = record a: array[1..60000000] of Byte; b: array[1..7108865] of Byte end;
  R3 = record a: array[1..60000000] of Byte; b: array[1..7108864] of Byte end;
  R4 = record r: R1; s: R3 end;
begin end.
