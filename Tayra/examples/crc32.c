// CRC-32 (the reflected polynomial 0xEDB88320) of 16 bytes, a bit at a time;
// the bit loop is unrolled into shifts and XORs.
#include "tayra.h"

//! test data=iota
//! test data=rand
//! test data=[49,50,51,52,53,54,55,56,57]

u32 crc32(const u8 data[16]) {
  u32 crc = 0xFFFFFFFF;
  for (int i = 0; i < 16; i++) {
    crc = crc ^ data[i];
    for (int b = 0; b < 8; b++) {
#pragma tayra unroll
      u32 mask = -(crc & 1);
      crc = (crc >> 1) ^ (0xEDB88320 & mask);
    }
  }
  return ~crc;
}
