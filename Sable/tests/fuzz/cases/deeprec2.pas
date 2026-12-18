{ fuzz (cross, seed 4242): as deeprec.pas, but W1 is already too large (two
  64 MiB arrays). Its error type leaves W2 an empty record of 1 byte, and the
  levels double again up to W29: OCaml and Lean, whose has_real walked every
  path, took 11 s and 20-40 s (doc/22-fuzz.md 4.6) }
program DeepRec2;
type W0 = array[1..8000000] of Integer;
  W1 = record f0: W0; f1: W0 end;
  W2 = record f0: W1; f1: W1 end;
  W3 = record f0: W2; f1: W2 end;
  W4 = record f0: W3; f1: W3 end;
  W5 = record f0: W4; f1: W4 end;
  W6 = record f0: W5; f1: W5 end;
  W7 = record f0: W6; f1: W6 end;
  W8 = record f0: W7; f1: W7 end;
  W9 = record f0: W8; f1: W8 end;
  W10 = record f0: W9; f1: W9 end;
  W11 = record f0: W10; f1: W10 end;
  W12 = record f0: W11; f1: W11 end;
  W13 = record f0: W12; f1: W12 end;
  W14 = record f0: W13; f1: W13 end;
  W15 = record f0: W14; f1: W14 end;
  W16 = record f0: W15; f1: W15 end;
  W17 = record f0: W16; f1: W16 end;
  W18 = record f0: W17; f1: W17 end;
  W19 = record f0: W18; f1: W18 end;
  W20 = record f0: W19; f1: W19 end;
  W21 = record f0: W20; f1: W20 end;
  W22 = record f0: W21; f1: W21 end;
  W23 = record f0: W22; f1: W22 end;
  W24 = record f0: W23; f1: W23 end;
  W25 = record f0: W24; f1: W24 end;
  W26 = record f0: W25; f1: W25 end;
  W27 = record f0: W26; f1: W26 end;
  W28 = record f0: W27; f1: W27 end;
  W29 = record f0: W28; f1: W28 end;
  W30 = record f0: W29; f1: W29 end;
  W31 = record f0: W30; f1: W30 end;
  W32 = record f0: W31; f1: W31 end;
  W33 = record f0: W32; f1: W32 end;
  W34 = record f0: W33; f1: W33 end;
  W35 = record f0: W34; f1: W34 end;
  W36 = record f0: W35; f1: W35 end;
  W37 = record f0: W36; f1: W36 end;
  W38 = record f0: W37; f1: W37 end;
  W39 = record f0: W38; f1: W38 end;
  W40 = record f0: W39; f1: W39 end;
var wide: W40;
begin
end.
