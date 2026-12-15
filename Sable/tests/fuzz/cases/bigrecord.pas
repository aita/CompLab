{ fuzz: a record of records past 2^63 bytes: OCaml's int wrapped, Lean's li truncated, Python wrote
  .zero 2^68. Records are now limited to 64 MiB, as arrays are }
program BigRecord;
type A = array[1..8000000] of Integer;
  R1 = record f0: A; f1: A; f2: A; f3: A; f4: A; f5: A; f6: A; f7: A; f8: A; f9: A; f10: A; f11: A; f12: A; f13: A; f14: A; f15: A; f16: A; f17: A; f18: A; f19: A; f20: A; f21: A; f22: A; f23: A; f24: A; f25: A; f26: A; f27: A; f28: A; f29: A; f30: A; f31: A; f32: A; f33: A; f34: A; f35: A; f36: A; f37: A; f38: A; f39: A; f40: A; f41: A; f42: A; f43: A; f44: A; f45: A; f46: A; f47: A; f48: A; f49: A; f50: A; f51: A; f52: A; f53: A; f54: A; f55: A; f56: A; f57: A; f58: A; f59: A; f60: A; f61: A; f62: A; f63: A end;
  R2 = record a: array[1..60000000] of Byte; b: array[1..7108865] of Byte end;
  R3 = record a: array[1..60000000] of Byte; b: array[1..7108864] of Byte end;
var x: R1;
begin WriteLn(SizeOf(R3)) end.
