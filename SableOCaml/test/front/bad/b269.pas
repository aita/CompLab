program p; const A = '$(printf 'a%.0s' $(seq 200))'; B = A + A; begin WriteLn(B) end.
