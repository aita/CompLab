program p; type E = (ea, eb, ec); TS = eb..ec; var b: Byte; s: 1..10; c: Char; x: TS;
begin case b of 1: ; 300: ; 255: end; case s of 0..5: ; 11: ; 7..12: end;
case c of #0..#255: end; case x of ea: ; ec: end; case b of -1: end end.
