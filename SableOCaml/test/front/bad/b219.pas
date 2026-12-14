program p; var s: set of 0..63; g: set of Byte; x: Integer;
begin s := [100]; s := [1, 64..70]; g := [300]; if x in s + [64] then; s := [x, 63] end.
