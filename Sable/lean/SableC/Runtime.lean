/-
  ランタイム：`sable/runtime/crt0.s` と `rt.s` をつないでそのまま文字列にしたもの（Python の `emit.runtime_source()`）。出力のアセンブリの末尾に付ける。
  自動生成：`sh tests/gen-runtime.sh > SableC/Runtime.lean`（手で書き換えないこと）。
  同じであることは `tests/back.sh` が確かめる。
-/
namespace SableC

def runtimeSource : String := "\
# Sable start-up code: the entry point of every executable, static or dynamic.\n\
# The kernel (or ld-sable.so) jumps here with sp at argc; nothing else is set.\n\
# __rt_init and __rt_exit are in rt.s (libsablert.so), sable_main in the program.\n\
\n\
\x20   .text\n\
\x20   .globl _start\n\
_start:\n\
\x20   call __rt_init              # the heap starts at the break\n\
\x20   call sable_main\n\
\x20   li a0, 0\n\
\x20   j __rt_exit\n\
# Sable run-time library, RV64IM, Linux system calls only (read, write, exit, brk).\n\
# The entry point _start is in crt0.s; this file is libsablert.so when linking dynamically.\n\
# Same calling convention as compiled code: arguments in a0.., result in a0;\n\
# t0..t6 and a0..a7 may be clobbered, s0..s11 are preserved.\n\
# sable/runtime.py is the same library in Python, for the interpreters.\n\
\n\
\x20   .text\n\
\x20   # the routines compiled code and crt0.s call (the rest are private to this file)\n\
\x20   .globl __rt_init\n\
\x20   .globl __rt_halt\n\
\x20   .globl __rt_int_str\n\
\x20   .globl __rt_exit\n\
\x20   .globl __rt_error106\n\
\x20   .globl __rt_error200\n\
\x20   .globl __rt_error201\n\
\x20   .globl __rt_error203\n\
\x20   .globl __rt_error204\n\
\x20   .globl __rt_error207\n\
\x20   .globl __rt_flush\n\
\x20   .globl __rt_write_char\n\
\x20   .globl __rt_write_str\n\
\x20   .globl __rt_write_bool\n\
\x20   .globl __rt_write_int\n\
\x20   .globl __rt_writeln\n\
\x20   .globl __rt_read_char\n\
\x20   .globl __rt_read_int\n\
\x20   .globl __rt_read_str\n\
\x20   .globl __rt_readln\n\
\x20   .globl __rt_str_assign\n\
\x20   .globl __rt_str_concat\n\
\x20   .globl __rt_str_cmp\n\
\x20   .globl __rt_str_copy\n\
\x20   .globl __rt_str_pos\n\
\x20   .globl __rt_upcase\n\
\x20   .globl __rt_memcpy\n\
\x20   .globl __rt_memzero\n\
\x20   .globl __rt_new\n\
\x20   .globl __rt_set_in\n\
\x20   .globl __rt_set_range\n\
\x20   .globl __rt_set_union\n\
\x20   .globl __rt_set_inter\n\
\x20   .globl __rt_set_diff\n\
\x20   .globl __rt_set_eq\n\
\x20   .globl __rt_set_le\n\
# ------------------------------------------------------------------- start-up\n\
\n\
__rt_init:                      # called once by _start (crt0.s), before sable_main\n\
\x20   li a0, 0\n\
\x20   li a7, 214                  # brk(0): where the heap starts\n\
\x20   ecall\n\
\x20   la t0, __rt_heap_ptr\n\
\x20   sd a0, 0(t0)\n\
\x20   la t0, __rt_heap_end\n\
\x20   sd a0, 0(t0)\n\
\x20   ret\n\
\n\
# ---------------------------------------------------------------- termination\n\
\n\
__rt_halt:\n\
__rt_exit:                      # a0 = exit code\n\
\x20   mv s1, a0\n\
\x20   call __rt_flush\n\
\x20   mv a0, s1\n\
\x20   li a7, 93\n\
\x20   ecall\n\
\n\
__rt_error106:\n\
\x20   li a0, 106\n\
\x20   j __rt_fail\n\
__rt_error200:\n\
\x20   li a0, 200\n\
\x20   j __rt_fail\n\
__rt_error201:\n\
\x20   li a0, 201\n\
\x20   j __rt_fail\n\
__rt_error203:\n\
\x20   li a0, 203\n\
\x20   j __rt_fail\n\
__rt_error204:\n\
\x20   li a0, 204\n\
\x20   j __rt_fail\n\
__rt_error207:\n\
\x20   li a0, 207\n\
\x20   j __rt_fail\n\
__rt_fail:                      # print \"Runtime error N\" and exit with N\n\
\x20   mv s1, a0\n\
\x20   la a0, __rt_msg_error\n\
\x20   li a1, 0\n\
\x20   call __rt_write_str\n\
\x20   mv a0, s1\n\
\x20   li a1, 0\n\
\x20   call __rt_write_int\n\
\x20   call __rt_writeln\n\
\x20   mv a0, s1\n\
\x20   j __rt_exit\n\
\n\
# --------------------------------------------------------------------- output\n\
\n\
__rt_flush:\n\
\x20   la t0, __rt_outpos\n\
\x20   ld a2, 0(t0)\n\
\x20   beqz a2, 1f\n\
\x20   sd zero, 0(t0)\n\
\x20   li a0, 1\n\
\x20   la a1, __rt_outbuf\n\
\x20   li a7, 64\n\
\x20   ecall\n\
1:  ret\n\
\n\
__rt_putc:                      # a0 = byte\n\
\x20   la t0, __rt_outpos\n\
\x20   ld t1, 0(t0)\n\
\x20   li t2, 4096\n\
\x20   blt t1, t2, 1f\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   sd a0, 0(sp)\n\
\x20   call __rt_flush\n\
\x20   ld a0, 0(sp)\n\
\x20   ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   la t0, __rt_outpos\n\
\x20   ld t1, 0(t0)\n\
1:  la t2, __rt_outbuf\n\
\x20   add t2, t2, t1\n\
\x20   sb a0, 0(t2)\n\
\x20   addi t1, t1, 1\n\
\x20   sd t1, 0(t0)\n\
\x20   ret\n\
\n\
__rt_pad:                       # a0 = length of the text, a1 = field width\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   sd s1, 0(sp)\n\
\x20   sub s1, a1, a0\n\
\x20   bge a0, a1, 2f              # no room: compare, as width - length may overflow\n\
1:  li a0, 32\n\
\x20   call __rt_putc\n\
\x20   addi s1, s1, -1\n\
\x20   bgtz s1, 1b\n\
2:  ld s1, 0(sp)\n\
\x20   ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   ret\n\
\n\
__rt_write_char:                # a0 = char, a1 = width\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   sd a0, 0(sp)\n\
\x20   li a0, 1\n\
\x20   call __rt_pad\n\
\x20   ld a0, 0(sp)\n\
\x20   call __rt_putc\n\
\x20   ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   ret\n\
\n\
__rt_write_str:                 # a0 = string, a1 = width\n\
\x20   addi sp, sp, -32\n\
\x20   sd ra, 24(sp)\n\
\x20   sd s1, 16(sp)\n\
\x20   sd s2, 8(sp)\n\
\x20   mv s1, a0\n\
\x20   lbu s2, 0(a0)\n\
\x20   mv a0, s2\n\
\x20   call __rt_pad\n\
1:  beqz s2, 2f\n\
\x20   addi s1, s1, 1\n\
\x20   lbu a0, 0(s1)\n\
\x20   call __rt_putc\n\
\x20   addi s2, s2, -1\n\
\x20   j 1b\n\
2:  ld s2, 8(sp)\n\
\x20   ld s1, 16(sp)\n\
\x20   ld ra, 24(sp)\n\
\x20   addi sp, sp, 32\n\
\x20   ret\n\
\n\
__rt_write_bool:                # a0 = boolean, a1 = width\n\
\x20   andi a0, a0, 255\n\
\x20   la t0, __rt_msg_false\n\
\x20   beqz a0, 1f\n\
\x20   la t0, __rt_msg_true\n\
1:  mv a0, t0\n\
\x20   j __rt_write_str\n\
\n\
__rt_digits:                    # a0 = value, a1 = 24-byte buffer; returns a0 = first digit, a1 = count\n\
\x20   addi a2, a1, 24             # write backwards from the end\n\
\x20   mv t3, a0\n\
\x20   bgez a0, 1f\n\
\x20   neg a0, a0                  # INT_MIN stays INT_MIN, treated as unsigned below\n\
1:  li t1, 10\n\
2:  remu t2, a0, t1\n\
\x20   divu a0, a0, t1\n\
\x20   addi t2, t2, 48\n\
\x20   addi a2, a2, -1\n\
\x20   sb t2, 0(a2)\n\
\x20   bnez a0, 2b\n\
\x20   bgez t3, 3f\n\
\x20   li t2, 45\n\
\x20   addi a2, a2, -1\n\
\x20   sb t2, 0(a2)\n\
3:  addi a1, a1, 24\n\
\x20   sub a1, a1, a2\n\
\x20   mv a0, a2\n\
\x20   ret\n\
\n\
__rt_write_int:                 # a0 = value, a1 = width\n\
\x20   addi sp, sp, -64\n\
\x20   sd ra, 56(sp)\n\
\x20   sd s1, 48(sp)\n\
\x20   sd s2, 40(sp)\n\
\x20   sd s3, 32(sp)\n\
\x20   mv s3, a1\n\
\x20   addi a1, sp, 0\n\
\x20   call __rt_digits\n\
\x20   mv s1, a0\n\
\x20   mv s2, a1\n\
\x20   mv a0, s2\n\
\x20   mv a1, s3\n\
\x20   call __rt_pad\n\
1:  beqz s2, 2f\n\
\x20   lbu a0, 0(s1)\n\
\x20   call __rt_putc\n\
\x20   addi s1, s1, 1\n\
\x20   addi s2, s2, -1\n\
\x20   j 1b\n\
2:  ld s3, 32(sp)\n\
\x20   ld s2, 40(sp)\n\
\x20   ld s1, 48(sp)\n\
\x20   ld ra, 56(sp)\n\
\x20   addi sp, sp, 64\n\
\x20   ret\n\
\n\
__rt_writeln:\n\
\x20   li a0, 10\n\
\x20   j __rt_putc\n\
\n\
__rt_int_str:                   # a0 = value, a1 = destination string, a2 = its max length, a3 = field width\n\
\x20   addi sp, sp, -64\n\
\x20   sd ra, 56(sp)\n\
\x20   sd s1, 48(sp)\n\
\x20   sd s2, 40(sp)\n\
\x20   sd s3, 32(sp)\n\
\x20   mv s1, a1\n\
\x20   mv s2, a2\n\
\x20   mv s3, a3\n\
\x20   mv a1, sp\n\
\x20   call __rt_digits            # a0 = digits, a1 = count\n\
\x20   li t1, 0                    # spaces: width - count, if positive\n\
\x20   bge a1, s3, 1f              # compare, as width - count may overflow\n\
\x20   sub t1, s3, a1\n\
1:  ble t1, s2, 2f              # at most the max length\n\
\x20   mv t1, s2\n\
2:  add t2, t1, a1              # the length: at most the max length\n\
\x20   ble t2, s2, 3f\n\
\x20   mv t2, s2\n\
3:  sb t2, 0(s1)\n\
\x20   sub t2, t2, t1              # the digits that fit\n\
\x20   li t3, 32\n\
4:  beqz t1, 5f\n\
\x20   sb t3, 1(s1)\n\
\x20   addi s1, s1, 1\n\
\x20   addi t1, t1, -1\n\
\x20   j 4b\n\
5:  beqz t2, 6f\n\
\x20   lbu t0, 0(a0)\n\
\x20   sb t0, 1(s1)\n\
\x20   addi a0, a0, 1\n\
\x20   addi s1, s1, 1\n\
\x20   addi t2, t2, -1\n\
\x20   j 5b\n\
6:  ld s3, 32(sp)\n\
\x20   ld s2, 40(sp)\n\
\x20   ld s1, 48(sp)\n\
\x20   ld ra, 56(sp)\n\
\x20   addi sp, sp, 64\n\
\x20   ret\n\
\n\
# ---------------------------------------------------------------------- input\n\
\n\
__rt_peekc:                     # returns the next byte, or -1 at end of input\n\
\x20   la t0, __rt_inpos\n\
\x20   ld t1, 0(t0)\n\
\x20   la t2, __rt_inlen\n\
\x20   ld t3, 0(t2)\n\
\x20   blt t1, t3, 2f\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   call __rt_flush             # a prompt must appear before we wait for input\n\
\x20   li a0, 0\n\
\x20   la a1, __rt_inbuf\n\
\x20   li a2, 4096\n\
\x20   li a7, 63\n\
\x20   ecall\n\
\x20   ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   la t0, __rt_inpos\n\
\x20   sd zero, 0(t0)\n\
\x20   la t2, __rt_inlen\n\
\x20   bgtz a0, 1f\n\
\x20   sd zero, 0(t2)\n\
\x20   li a0, -1\n\
\x20   ret\n\
1:  sd a0, 0(t2)\n\
\x20   li t1, 0\n\
2:  la t2, __rt_inbuf\n\
\x20   add t2, t2, t1\n\
\x20   lbu a0, 0(t2)\n\
\x20   ret\n\
\n\
__rt_getc:\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   call __rt_peekc\n\
\x20   bltz a0, 1f\n\
\x20   la t0, __rt_inpos\n\
\x20   ld t1, 0(t0)\n\
\x20   addi t1, t1, 1\n\
\x20   sd t1, 0(t0)\n\
1:  ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   ret\n\
\n\
__rt_read_char:\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
\x20   call __rt_getc\n\
\x20   bgez a0, 1f\n\
\x20   li a0, 26                   # end of file reads as Ctrl-Z, as in Turbo Pascal\n\
1:  ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   ret\n\
\n\
__rt_read_int:\n\
\x20   addi sp, sp, -32\n\
\x20   sd ra, 24(sp)\n\
\x20   sd s1, 16(sp)\n\
\x20   sd s2, 8(sp)\n\
1:  call __rt_peekc             # skip white space\n\
\x20   li t0, 32\n\
\x20   beq a0, t0, 2f\n\
\x20   li t0, 9\n\
\x20   beq a0, t0, 2f\n\
\x20   li t0, 10\n\
\x20   beq a0, t0, 2f\n\
\x20   li t0, 13\n\
\x20   beq a0, t0, 2f\n\
\x20   j 3f\n\
2:  call __rt_getc\n\
\x20   j 1b\n\
3:  li s2, 0                    # s2 = negative?\n\
\x20   li t0, 45\n\
\x20   bne a0, t0, 4f\n\
\x20   li s2, 1\n\
\x20   call __rt_getc\n\
\x20   j 5f\n\
4:  li t0, 43\n\
\x20   bne a0, t0, 5f\n\
\x20   call __rt_getc\n\
5:  call __rt_peekc\n\
\x20   addi t0, a0, -48\n\
\x20   li t1, 10\n\
\x20   bgeu t0, t1, 9f             # no digit at all\n\
\x20   li s1, 0\n\
6:  call __rt_peekc\n\
\x20   addi t0, a0, -48\n\
\x20   li t1, 10\n\
\x20   bgeu t0, t1, 7f\n\
\x20   li t2, -1\n\
\x20   srli t2, t2, 1\n\
\x20   add t2, t2, s2              # the largest magnitude: 2^63 - 1, or 2^63 after a minus\n\
\x20   li t1, 10\n\
\x20   divu t3, t2, t1\n\
\x20   bltu t3, s1, 9f             # s1 * 10 would pass it: too big for 64 bits\n\
\x20   mul s1, s1, t1\n\
\x20   add s1, s1, t0\n\
\x20   bltu t2, s1, 9f\n\
\x20   call __rt_getc\n\
\x20   j 6b\n\
7:  mv a0, s1\n\
\x20   beqz s2, 8f\n\
\x20   neg a0, a0\n\
8:  ld s2, 8(sp)\n\
\x20   ld s1, 16(sp)\n\
\x20   ld ra, 24(sp)\n\
\x20   addi sp, sp, 32\n\
\x20   ret\n\
9:  j __rt_error106\n\
\n\
__rt_read_str:                  # a0 = destination, a1 = max length: up to the end of the line\n\
\x20   addi sp, sp, -48\n\
\x20   sd ra, 40(sp)\n\
\x20   sd s1, 32(sp)\n\
\x20   sd s2, 24(sp)\n\
\x20   sd s3, 16(sp)\n\
\x20   mv s1, a0\n\
\x20   mv s2, a1\n\
\x20   li s3, 0                    # length so far\n\
1:  beq s3, s2, 2f\n\
\x20   call __rt_peekc\n\
\x20   bltz a0, 2f\n\
\x20   li t0, 10\n\
\x20   beq a0, t0, 2f\n\
\x20   call __rt_getc\n\
\x20   addi s3, s3, 1\n\
\x20   add t0, s1, s3\n\
\x20   sb a0, 0(t0)\n\
\x20   j 1b\n\
2:  sb s3, 0(s1)\n\
\x20   ld s3, 16(sp)\n\
\x20   ld s2, 24(sp)\n\
\x20   ld s1, 32(sp)\n\
\x20   ld ra, 40(sp)\n\
\x20   addi sp, sp, 48\n\
\x20   ret\n\
\n\
__rt_readln:\n\
\x20   addi sp, sp, -16\n\
\x20   sd ra, 8(sp)\n\
1:  call __rt_getc\n\
\x20   bltz a0, 2f\n\
\x20   li t0, 10\n\
\x20   bne a0, t0, 1b\n\
2:  ld ra, 8(sp)\n\
\x20   addi sp, sp, 16\n\
\x20   ret\n\
\n\
# -------------------------------------------------------------------- strings\n\
\n\
__rt_str_assign:                # a0 = dst, a1 = max length, a2 = src\n\
\x20   lbu t0, 0(a2)\n\
\x20   ble t0, a1, 1f\n\
\x20   mv t0, a1\n\
1:  sb t0, 0(a0)\n\
2:  beqz t0, 3f\n\
\x20   lbu t1, 1(a2)\n\
\x20   sb t1, 1(a0)\n\
\x20   addi a0, a0, 1\n\
\x20   addi a2, a2, 1\n\
\x20   addi t0, t0, -1\n\
\x20   j 2b\n\
3:  ret\n\
\n\
__rt_str_concat:                # a0 = dst (255), a1 = a, a2 = b\n\
\x20   mv t5, a0\n\
\x20   li t0, 0                    # length of the result\n\
\x20   lbu t1, 0(a1)\n\
1:  beqz t1, 2f\n\
\x20   lbu t2, 1(a1)\n\
\x20   addi a1, a1, 1\n\
\x20   addi t0, t0, 1\n\
\x20   add t3, t5, t0\n\
\x20   sb t2, 0(t3)\n\
\x20   addi t1, t1, -1\n\
\x20   j 1b\n\
2:  lbu t1, 0(a2)\n\
\x20   li t4, 255\n\
3:  beqz t1, 4f\n\
\x20   beq t0, t4, 4f\n\
\x20   lbu t2, 1(a2)\n\
\x20   addi a2, a2, 1\n\
\x20   addi t0, t0, 1\n\
\x20   add t3, t5, t0\n\
\x20   sb t2, 0(t3)\n\
\x20   addi t1, t1, -1\n\
\x20   j 3b\n\
4:  sb t0, 0(t5)\n\
\x20   ret\n\
\n\
__rt_str_cmp:                   # a0 = a, a1 = b; returns -1, 0, 1\n\
\x20   lbu t0, 0(a0)\n\
\x20   lbu t1, 0(a1)\n\
\x20   mv t2, t0                   # t2 = min length\n\
\x20   ble t0, t1, 1f\n\
\x20   mv t2, t1\n\
1:  beqz t2, 3f\n\
\x20   lbu t3, 1(a0)\n\
\x20   lbu t4, 1(a1)\n\
\x20   bltu t3, t4, 4f\n\
\x20   bgtu t3, t4, 5f\n\
\x20   addi a0, a0, 1\n\
\x20   addi a1, a1, 1\n\
\x20   addi t2, t2, -1\n\
\x20   j 1b\n\
3:  bltu t0, t1, 4f\n\
\x20   bgtu t0, t1, 5f\n\
\x20   li a0, 0\n\
\x20   ret\n\
4:  li a0, -1\n\
\x20   ret\n\
5:  li a0, 1\n\
\x20   ret\n\
\n\
__rt_str_copy:                  # a0 = dst, a1 = s, a2 = index (1-based), a3 = count\n\
\x20   lbu t0, 0(a1)               # t0 = length of s\n\
\x20   li t1, 1\n\
\x20   bge a2, t1, 1f\n\
\x20   mv a2, t1\n\
1:  bgez a3, 2f\n\
\x20   li a3, 0\n\
2:  bgt a2, t0, 5f              # starts past the end: empty\n\
\x20   sub t1, t0, a2\n\
\x20   addi t1, t1, 1              # characters available\n\
\x20   ble a3, t1, 3f\n\
\x20   mv a3, t1\n\
3:  sb a3, 0(a0)\n\
\x20   add a1, a1, a2              # a1 points at s[index]\n\
4:  beqz a3, 6f\n\
\x20   lbu t2, 0(a1)\n\
\x20   sb t2, 1(a0)\n\
\x20   addi a0, a0, 1\n\
\x20   addi a1, a1, 1\n\
\x20   addi a3, a3, -1\n\
\x20   j 4b\n\
5:  sb zero, 0(a0)\n\
6:  ret\n\
\n\
__rt_str_pos:                   # a0 = sub, a1 = s; returns the 1-based index or 0\n\
\x20   lbu t0, 0(a0)               # m\n\
\x20   lbu t1, 0(a1)               # n\n\
\x20   beqz t0, 5f\n\
\x20   li t2, 1                    # candidate start\n\
1:  add t3, t2, t0\n\
\x20   addi t3, t3, -1\n\
\x20   bgt t3, t1, 5f\n\
\x20   li t4, 0                    # k\n\
2:  beq t4, t0, 4f\n\
\x20   add t5, a0, t4\n\
\x20   lbu t5, 1(t5)\n\
\x20   add t6, a1, t2\n\
\x20   add t6, t6, t4\n\
\x20   lbu t6, 0(t6)\n\
\x20   bne t5, t6, 3f\n\
\x20   addi t4, t4, 1\n\
\x20   j 2b\n\
3:  addi t2, t2, 1\n\
\x20   j 1b\n\
4:  mv a0, t2\n\
\x20   ret\n\
5:  li a0, 0\n\
\x20   ret\n\
\n\
__rt_upcase:\n\
\x20   addi t0, a0, -97\n\
\x20   li t1, 26\n\
\x20   bgeu t0, t1, 1f\n\
\x20   addi a0, a0, -32\n\
1:  ret\n\
\n\
# --------------------------------------------------------------------- memory\n\
\n\
__rt_memcpy:                    # a0 = dst, a1 = src, a2 = n\n\
1:  beqz a2, 2f\n\
\x20   lbu t0, 0(a1)\n\
\x20   sb t0, 0(a0)\n\
\x20   addi a0, a0, 1\n\
\x20   addi a1, a1, 1\n\
\x20   addi a2, a2, -1\n\
\x20   j 1b\n\
2:  ret\n\
\n\
__rt_memzero:                   # a0 = dst, a1 = n\n\
1:  beqz a1, 2f\n\
\x20   sb zero, 0(a0)\n\
\x20   addi a0, a0, 1\n\
\x20   addi a1, a1, -1\n\
\x20   j 1b\n\
2:  ret\n\
\n\
__rt_new:                       # a0 = size; returns fresh zeroed memory (brk memory is zero)\n\
\x20   addi a0, a0, 7\n\
\x20   andi a0, a0, -8\n\
\x20   bnez a0, 1f\n\
\x20   li a0, 8\n\
1:  la t0, __rt_heap_ptr\n\
\x20   ld t1, 0(t0)                # the block\n\
\x20   add t2, t1, a0              # its end\n\
\x20   la t3, __rt_heap_end\n\
\x20   ld t4, 0(t3)\n\
\x20   bleu t2, t4, 3f\n\
\x20   li t5, 65536                # grow the break past the end, by 64 KiB more\n\
\x20   add a0, t2, t5\n\
\x20   mv t6, a0\n\
\x20   li a7, 214\n\
\x20   ecall                       # the kernel keeps every register but a0\n\
\x20   bltu a0, t6, 2f\n\
\x20   sd a0, 0(t3)\n\
\x20   j 3f\n\
2:  j __rt_error203\n\
3:  sd t2, 0(t0)\n\
\x20   mv a0, t1\n\
\x20   ret\n\
\n\
# ----------------------------------------------------------------------- sets\n\
\n\
__rt_set_in:                    # a0 = element, a1 = 32-byte set\n\
\x20   li t0, 256\n\
\x20   bgeu a0, t0, 1f\n\
\x20   srli t1, a0, 3\n\
\x20   add t1, a1, t1\n\
\x20   lbu t1, 0(t1)\n\
\x20   andi t2, a0, 7\n\
\x20   srl t1, t1, t2\n\
\x20   andi a0, t1, 1\n\
\x20   ret\n\
1:  li a0, 0\n\
\x20   ret\n\
\n\
__rt_set_range:                 # a0 = set, a1 = lo, a2 = hi: add lo..hi\n\
\x20   bgez a1, 1f\n\
\x20   li a1, 0\n\
1:  li t0, 255\n\
\x20   ble a2, t0, 2f\n\
\x20   mv a2, t0\n\
2:  bgt a1, a2, 3f\n\
\x20   srli t1, a1, 3\n\
\x20   add t1, a0, t1\n\
\x20   lbu t2, 0(t1)\n\
\x20   andi t3, a1, 7\n\
\x20   li t4, 1\n\
\x20   sll t4, t4, t3\n\
\x20   or t2, t2, t4\n\
\x20   sb t2, 0(t1)\n\
\x20   addi a1, a1, 1\n\
\x20   j 2b\n\
3:  ret\n\
\n\
__rt_set_union:                 # a0 = dst, a1 = a, a2 = b\n\
\x20   li t0, 4\n\
1:  ld t1, 0(a1)\n\
\x20   ld t2, 0(a2)\n\
\x20   or t1, t1, t2\n\
\x20   sd t1, 0(a0)\n\
\x20   addi a0, a0, 8\n\
\x20   addi a1, a1, 8\n\
\x20   addi a2, a2, 8\n\
\x20   addi t0, t0, -1\n\
\x20   bnez t0, 1b\n\
\x20   ret\n\
\n\
__rt_set_inter:\n\
\x20   li t0, 4\n\
1:  ld t1, 0(a1)\n\
\x20   ld t2, 0(a2)\n\
\x20   and t1, t1, t2\n\
\x20   sd t1, 0(a0)\n\
\x20   addi a0, a0, 8\n\
\x20   addi a1, a1, 8\n\
\x20   addi a2, a2, 8\n\
\x20   addi t0, t0, -1\n\
\x20   bnez t0, 1b\n\
\x20   ret\n\
\n\
__rt_set_diff:\n\
\x20   li t0, 4\n\
1:  ld t1, 0(a1)\n\
\x20   ld t2, 0(a2)\n\
\x20   not t2, t2\n\
\x20   and t1, t1, t2\n\
\x20   sd t1, 0(a0)\n\
\x20   addi a0, a0, 8\n\
\x20   addi a1, a1, 8\n\
\x20   addi a2, a2, 8\n\
\x20   addi t0, t0, -1\n\
\x20   bnez t0, 1b\n\
\x20   ret\n\
\n\
__rt_set_eq:                    # a0 = a, a1 = b; returns 1 if equal\n\
\x20   li t0, 4\n\
1:  ld t1, 0(a0)\n\
\x20   ld t2, 0(a1)\n\
\x20   bne t1, t2, 2f\n\
\x20   addi a0, a0, 8\n\
\x20   addi a1, a1, 8\n\
\x20   addi t0, t0, -1\n\
\x20   bnez t0, 1b\n\
\x20   li a0, 1\n\
\x20   ret\n\
2:  li a0, 0\n\
\x20   ret\n\
\n\
__rt_set_le:                    # a0 = a, a1 = b; returns 1 if a is a subset of b\n\
\x20   li t0, 4\n\
1:  ld t1, 0(a0)\n\
\x20   ld t2, 0(a1)\n\
\x20   not t2, t2\n\
\x20   and t1, t1, t2\n\
\x20   bnez t1, 2f\n\
\x20   addi a0, a0, 8\n\
\x20   addi a1, a1, 8\n\
\x20   addi t0, t0, -1\n\
\x20   bnez t0, 1b\n\
\x20   li a0, 1\n\
\x20   ret\n\
2:  li a0, 0\n\
\x20   ret\n\
\n\
# ----------------------------------------------------------------------- data\n\
\n\
\x20   .section .rodata\n\
__rt_msg_error:\n\
\x20   .byte 14\n\
\x20   .ascii \"Runtime error \"\n\
__rt_msg_true:\n\
\x20   .byte 4\n\
\x20   .ascii \"TRUE\"\n\
__rt_msg_false:\n\
\x20   .byte 5\n\
\x20   .ascii \"FALSE\"\n\
\n\
\x20   .bss\n\
\x20   .p2align 3\n\
__rt_heap_ptr:  .zero 8\n\
__rt_heap_end:  .zero 8\n\
__rt_outpos:    .zero 8\n\
__rt_inpos:     .zero 8\n\
__rt_inlen:     .zero 8\n\
__rt_outbuf:    .zero 4096\n\
__rt_inbuf:     .zero 4096\n\
"

end SableC
