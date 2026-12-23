/* tayra.h -- the Tayra subset of C23, as plain C.

   A C compiler (clang 18 with -std=c23) sees ordinary typedefs and macros.
   Tayra reads the same names as built-ins.  Streams are FIFOs in software. */
#ifndef TAYRA_H
#define TAYRA_H

#include <stdbool.h>
#include <stdint.h>

/* Bit-precise integers: uN is unsigned _BitInt(N), iN is _BitInt(N). */
typedef unsigned _BitInt(1) u1;
typedef unsigned _BitInt(2) u2;
typedef unsigned _BitInt(3) u3;
typedef unsigned _BitInt(4) u4;
typedef unsigned _BitInt(5) u5;
typedef unsigned _BitInt(6) u6;
typedef unsigned _BitInt(7) u7;
typedef unsigned _BitInt(8) u8;
typedef unsigned _BitInt(9) u9;
typedef unsigned _BitInt(10) u10;
typedef unsigned _BitInt(11) u11;
typedef unsigned _BitInt(12) u12;
typedef unsigned _BitInt(13) u13;
typedef unsigned _BitInt(14) u14;
typedef unsigned _BitInt(15) u15;
typedef unsigned _BitInt(16) u16;
typedef unsigned _BitInt(17) u17;
typedef unsigned _BitInt(18) u18;
typedef unsigned _BitInt(19) u19;
typedef unsigned _BitInt(20) u20;
typedef unsigned _BitInt(21) u21;
typedef unsigned _BitInt(22) u22;
typedef unsigned _BitInt(23) u23;
typedef unsigned _BitInt(24) u24;
typedef unsigned _BitInt(25) u25;
typedef unsigned _BitInt(26) u26;
typedef unsigned _BitInt(27) u27;
typedef unsigned _BitInt(28) u28;
typedef unsigned _BitInt(29) u29;
typedef unsigned _BitInt(30) u30;
typedef unsigned _BitInt(31) u31;
typedef unsigned _BitInt(32) u32;
typedef unsigned _BitInt(33) u33;
typedef unsigned _BitInt(34) u34;
typedef unsigned _BitInt(35) u35;
typedef unsigned _BitInt(36) u36;
typedef unsigned _BitInt(37) u37;
typedef unsigned _BitInt(38) u38;
typedef unsigned _BitInt(39) u39;
typedef unsigned _BitInt(40) u40;
typedef unsigned _BitInt(41) u41;
typedef unsigned _BitInt(42) u42;
typedef unsigned _BitInt(43) u43;
typedef unsigned _BitInt(44) u44;
typedef unsigned _BitInt(45) u45;
typedef unsigned _BitInt(46) u46;
typedef unsigned _BitInt(47) u47;
typedef unsigned _BitInt(48) u48;
typedef unsigned _BitInt(49) u49;
typedef unsigned _BitInt(50) u50;
typedef unsigned _BitInt(51) u51;
typedef unsigned _BitInt(52) u52;
typedef unsigned _BitInt(53) u53;
typedef unsigned _BitInt(54) u54;
typedef unsigned _BitInt(55) u55;
typedef unsigned _BitInt(56) u56;
typedef unsigned _BitInt(57) u57;
typedef unsigned _BitInt(58) u58;
typedef unsigned _BitInt(59) u59;
typedef unsigned _BitInt(60) u60;
typedef unsigned _BitInt(61) u61;
typedef unsigned _BitInt(62) u62;
typedef _BitInt(2) i2;
typedef _BitInt(3) i3;
typedef _BitInt(4) i4;
typedef _BitInt(5) i5;
typedef _BitInt(6) i6;
typedef _BitInt(7) i7;
typedef _BitInt(8) i8;
typedef _BitInt(9) i9;
typedef _BitInt(10) i10;
typedef _BitInt(11) i11;
typedef _BitInt(12) i12;
typedef _BitInt(13) i13;
typedef _BitInt(14) i14;
typedef _BitInt(15) i15;
typedef _BitInt(16) i16;
typedef _BitInt(17) i17;
typedef _BitInt(18) i18;
typedef _BitInt(19) i19;
typedef _BitInt(20) i20;
typedef _BitInt(21) i21;
typedef _BitInt(22) i22;
typedef _BitInt(23) i23;
typedef _BitInt(24) i24;
typedef _BitInt(25) i25;
typedef _BitInt(26) i26;
typedef _BitInt(27) i27;
typedef _BitInt(28) i28;
typedef _BitInt(29) i29;
typedef _BitInt(30) i30;
typedef _BitInt(31) i31;
typedef _BitInt(32) i32;
typedef _BitInt(33) i33;
typedef _BitInt(34) i34;
typedef _BitInt(35) i35;
typedef _BitInt(36) i36;
typedef _BitInt(37) i37;
typedef _BitInt(38) i38;
typedef _BitInt(39) i39;
typedef _BitInt(40) i40;
typedef _BitInt(41) i41;
typedef _BitInt(42) i42;
typedef _BitInt(43) i43;
typedef _BitInt(44) i44;
typedef _BitInt(45) i45;
typedef _BitInt(46) i46;
typedef _BitInt(47) i47;
typedef _BitInt(48) i48;
typedef _BitInt(49) i49;
typedef _BitInt(50) i50;
typedef _BitInt(51) i51;
typedef _BitInt(52) i52;
typedef _BitInt(53) i53;
typedef _BitInt(54) i54;
typedef _BitInt(55) i55;
typedef _BitInt(56) i56;
typedef _BitInt(57) i57;
typedef _BitInt(58) i58;
typedef _BitInt(59) i59;
typedef _BitInt(60) i60;
typedef _BitInt(61) i61;
typedef _BitInt(62) i62;

/* Bit x[i], as u1, and bits x[hi..lo], as unsigned _BitInt(hi-lo+1).
   hi and lo must be constant expressions. */
#define TAYRA_BIT(x, i) ((u1)((x) >> (i)))
#define TAYRA_SLICE(x, hi, lo) ((unsigned _BitInt((hi) - (lo) + 1))((x) >> (lo)))

/* Streams.  In hardware a stream is a valid/ready port; in software it is a
   bounded FIFO that the test driver fills and drains. */
#ifndef TAYRA_STREAM_CAPACITY
#define TAYRA_STREAM_CAPACITY 4096
#endif
#define TAYRA_STREAM(T) \
  typedef struct { T buf[TAYRA_STREAM_CAPACITY]; int head, tail; } tayra_stream_##T;
TAYRA_STREAM(u1)
TAYRA_STREAM(u2)
TAYRA_STREAM(u3)
TAYRA_STREAM(u4)
TAYRA_STREAM(u5)
TAYRA_STREAM(u6)
TAYRA_STREAM(u7)
TAYRA_STREAM(u8)
TAYRA_STREAM(u9)
TAYRA_STREAM(u10)
TAYRA_STREAM(u11)
TAYRA_STREAM(u12)
TAYRA_STREAM(u13)
TAYRA_STREAM(u14)
TAYRA_STREAM(u15)
TAYRA_STREAM(u16)
TAYRA_STREAM(u17)
TAYRA_STREAM(u18)
TAYRA_STREAM(u19)
TAYRA_STREAM(u20)
TAYRA_STREAM(u21)
TAYRA_STREAM(u22)
TAYRA_STREAM(u23)
TAYRA_STREAM(u24)
TAYRA_STREAM(u25)
TAYRA_STREAM(u26)
TAYRA_STREAM(u27)
TAYRA_STREAM(u28)
TAYRA_STREAM(u29)
TAYRA_STREAM(u30)
TAYRA_STREAM(u31)
TAYRA_STREAM(u32)
TAYRA_STREAM(u33)
TAYRA_STREAM(u34)
TAYRA_STREAM(u35)
TAYRA_STREAM(u36)
TAYRA_STREAM(u37)
TAYRA_STREAM(u38)
TAYRA_STREAM(u39)
TAYRA_STREAM(u40)
TAYRA_STREAM(u41)
TAYRA_STREAM(u42)
TAYRA_STREAM(u43)
TAYRA_STREAM(u44)
TAYRA_STREAM(u45)
TAYRA_STREAM(u46)
TAYRA_STREAM(u47)
TAYRA_STREAM(u48)
TAYRA_STREAM(u49)
TAYRA_STREAM(u50)
TAYRA_STREAM(u51)
TAYRA_STREAM(u52)
TAYRA_STREAM(u53)
TAYRA_STREAM(u54)
TAYRA_STREAM(u55)
TAYRA_STREAM(u56)
TAYRA_STREAM(u57)
TAYRA_STREAM(u58)
TAYRA_STREAM(u59)
TAYRA_STREAM(u60)
TAYRA_STREAM(u61)
TAYRA_STREAM(u62)
TAYRA_STREAM(i2)
TAYRA_STREAM(i3)
TAYRA_STREAM(i4)
TAYRA_STREAM(i5)
TAYRA_STREAM(i6)
TAYRA_STREAM(i7)
TAYRA_STREAM(i8)
TAYRA_STREAM(i9)
TAYRA_STREAM(i10)
TAYRA_STREAM(i11)
TAYRA_STREAM(i12)
TAYRA_STREAM(i13)
TAYRA_STREAM(i14)
TAYRA_STREAM(i15)
TAYRA_STREAM(i16)
TAYRA_STREAM(i17)
TAYRA_STREAM(i18)
TAYRA_STREAM(i19)
TAYRA_STREAM(i20)
TAYRA_STREAM(i21)
TAYRA_STREAM(i22)
TAYRA_STREAM(i23)
TAYRA_STREAM(i24)
TAYRA_STREAM(i25)
TAYRA_STREAM(i26)
TAYRA_STREAM(i27)
TAYRA_STREAM(i28)
TAYRA_STREAM(i29)
TAYRA_STREAM(i30)
TAYRA_STREAM(i31)
TAYRA_STREAM(i32)
TAYRA_STREAM(i33)
TAYRA_STREAM(i34)
TAYRA_STREAM(i35)
TAYRA_STREAM(i36)
TAYRA_STREAM(i37)
TAYRA_STREAM(i38)
TAYRA_STREAM(i39)
TAYRA_STREAM(i40)
TAYRA_STREAM(i41)
TAYRA_STREAM(i42)
TAYRA_STREAM(i43)
TAYRA_STREAM(i44)
TAYRA_STREAM(i45)
TAYRA_STREAM(i46)
TAYRA_STREAM(i47)
TAYRA_STREAM(i48)
TAYRA_STREAM(i49)
TAYRA_STREAM(i50)
TAYRA_STREAM(i51)
TAYRA_STREAM(i52)
TAYRA_STREAM(i53)
TAYRA_STREAM(i54)
TAYRA_STREAM(i55)
TAYRA_STREAM(i56)
TAYRA_STREAM(i57)
TAYRA_STREAM(i58)
TAYRA_STREAM(i59)
TAYRA_STREAM(i60)
TAYRA_STREAM(i61)
TAYRA_STREAM(i62)
TAYRA_STREAM(bool)

#define tayra_read(s) ((s)->buf[(s)->head++])
#define tayra_write(s, v) ((void)((s)->buf[(s)->tail++] = (v)))

#endif
