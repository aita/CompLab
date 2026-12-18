// Sable run-time library, AArch64 (ARMv8-A), Linux system calls only (read, write, exit, brk).
// A routine-for-routine port of ../rt.s (RISC-V): the same routines, the same messages,
// the same exit codes. The system call numbers are the generic ones RISC-V uses too
// (read 63, write 64, exit 93, brk 214): number in x8, arguments in x0.., svc #0.
// Same calling convention as compiled code: arguments in x0..x7, result in x0;
// x0..x18 may be clobbered, x19..x29 and sp are preserved, x30 is the return address.
// Registers, as in rt.s: a0.. -> x0.., t0..t6 -> x9..x15, s1..s3 -> x19..x21.

    .macro la reg, sym          // RISC-V's la: the address of a symbol
    adrp \reg, \sym
    add \reg, \reg, :lo12:\sym
    .endm

    .text
    // the routines compiled code and crt0.s call (the rest are private to this file)
    .globl __rt_init
    .globl __rt_halt
    .globl __rt_int_str
    .globl __rt_exit
    .globl __rt_error106
    .globl __rt_error200
    .globl __rt_error201
    .globl __rt_error203
    .globl __rt_error204
    .globl __rt_error207
    .globl __rt_flush
    .globl __rt_write_char
    .globl __rt_write_str
    .globl __rt_write_bool
    .globl __rt_write_int
    .globl __rt_writeln
    .globl __rt_read_char
    .globl __rt_read_int
    .globl __rt_read_str
    .globl __rt_readln
    .globl __rt_str_assign
    .globl __rt_str_concat
    .globl __rt_str_cmp
    .globl __rt_str_copy
    .globl __rt_str_pos
    .globl __rt_upcase
    .globl __rt_memcpy
    .globl __rt_memzero
    .globl __rt_new
    .globl __rt_set_in
    .globl __rt_set_range
    .globl __rt_set_union
    .globl __rt_set_inter
    .globl __rt_set_diff
    .globl __rt_set_eq
    .globl __rt_set_le
    .p2align 2
// ------------------------------------------------------------------- start-up

__rt_init:                      // called once by _start (crt0.s), before sable_main
    mov x0, #0
    mov x8, #214                // brk(0): where the heap starts
    svc #0
    la x9, __rt_heap_ptr
    str x0, [x9]
    la x9, __rt_heap_end
    str x0, [x9]
    ret

// ---------------------------------------------------------------- termination

__rt_halt:
__rt_exit:                      // x0 = exit code
    mov x19, x0
    bl __rt_flush
    mov x0, x19
    mov x8, #93
    svc #0

__rt_error106:
    mov x0, #106
    b __rt_fail
__rt_error200:
    mov x0, #200
    b __rt_fail
__rt_error201:
    mov x0, #201
    b __rt_fail
__rt_error203:
    mov x0, #203
    b __rt_fail
__rt_error204:
    mov x0, #204
    b __rt_fail
__rt_error207:
    mov x0, #207
    b __rt_fail
__rt_fail:                      // print "Runtime error N" and exit with N
    mov x19, x0
    la x0, __rt_msg_error
    mov x1, #0
    bl __rt_write_str
    mov x0, x19
    mov x1, #0
    bl __rt_write_int
    bl __rt_writeln
    mov x0, x19
    b __rt_exit

// --------------------------------------------------------------------- output

__rt_flush:
    la x9, __rt_outpos
    ldr x2, [x9]
    cbz x2, 1f
    str xzr, [x9]
    mov x0, #1
    la x1, __rt_outbuf
    mov x8, #64
    svc #0
1:  ret

__rt_putc:                      // x0 = byte
    la x9, __rt_outpos
    ldr x10, [x9]
    cmp x10, #4096
    b.lt 1f
    stp x30, x0, [sp, #-16]!
    bl __rt_flush
    ldp x30, x0, [sp], #16
    la x9, __rt_outpos
    ldr x10, [x9]
1:  la x11, __rt_outbuf
    strb w0, [x11, x10]
    add x10, x10, #1
    str x10, [x9]
    ret

__rt_pad:                       // x0 = length of the text, x1 = field width
    stp x30, x19, [sp, #-16]!
    sub x19, x1, x0
    cmp x0, x1                  // no room: compare, as width - length may overflow
    b.ge 2f
1:  mov x0, #32
    bl __rt_putc
    subs x19, x19, #1
    b.gt 1b
2:  ldp x30, x19, [sp], #16
    ret

__rt_write_char:                // x0 = char, x1 = width
    stp x30, x0, [sp, #-16]!
    mov x0, #1
    bl __rt_pad
    ldr x0, [sp, #8]
    bl __rt_putc
    ldp x30, x0, [sp], #16
    ret

__rt_write_str:                 // x0 = string, x1 = width
    stp x30, x19, [sp, #-32]!
    str x20, [sp, #16]
    mov x19, x0
    ldrb w20, [x0]
    mov x0, x20
    bl __rt_pad
1:  cbz x20, 2f
    add x19, x19, #1
    ldrb w0, [x19]
    bl __rt_putc
    sub x20, x20, #1
    b 1b
2:  ldr x20, [sp, #16]
    ldp x30, x19, [sp], #32
    ret

__rt_write_bool:                // x0 = boolean, x1 = width
    and x0, x0, #255
    la x9, __rt_msg_false
    cbz x0, 1f
    la x9, __rt_msg_true
1:  mov x0, x9
    b __rt_write_str

__rt_digits:                    // x0 = value, x1 = 24-byte buffer; returns x0 = first digit, x1 = count
    add x2, x1, #24             // write backwards from the end
    mov x12, x0
    cmp x0, #0
    b.ge 1f
    neg x0, x0                  // INT_MIN stays INT_MIN, treated as unsigned below
1:  mov x10, #10
2:  udiv x13, x0, x10
    msub x11, x13, x10, x0      // x0 remu 10
    mov x0, x13
    add x11, x11, #48
    sub x2, x2, #1
    strb w11, [x2]
    cbnz x0, 2b
    cmp x12, #0
    b.ge 3f
    mov x11, #45
    sub x2, x2, #1
    strb w11, [x2]
3:  add x1, x1, #24
    sub x1, x1, x2
    mov x0, x2
    ret

__rt_write_int:                 // x0 = value, x1 = width
    stp x30, x19, [sp, #-64]!
    stp x20, x21, [sp, #16]
    mov x21, x1
    add x1, sp, #32
    bl __rt_digits
    mov x19, x0
    mov x20, x1
    mov x0, x20
    mov x1, x21
    bl __rt_pad
1:  cbz x20, 2f
    ldrb w0, [x19]
    bl __rt_putc
    add x19, x19, #1
    sub x20, x20, #1
    b 1b
2:  ldp x20, x21, [sp, #16]
    ldp x30, x19, [sp], #64
    ret

__rt_writeln:
    mov x0, #10
    b __rt_putc

__rt_int_str:                   // x0 = value, x1 = destination string, x2 = its max length, x3 = field width
    stp x30, x19, [sp, #-64]!
    stp x20, x21, [sp, #16]
    mov x19, x1
    mov x20, x2
    mov x21, x3
    add x1, sp, #32
    bl __rt_digits              // x0 = digits, x1 = count
    mov x9, #0                  // spaces: width - count, if positive
    cmp x1, x21                 // compare, as width - count may overflow
    b.ge 1f
    sub x9, x21, x1
1:  cmp x9, x20                 // at most the max length
    b.le 2f
    mov x9, x20
2:  add x10, x9, x1             // the length: at most the max length
    cmp x10, x20
    b.le 3f
    mov x10, x20
3:  strb w10, [x19]
    sub x10, x10, x9            // the digits that fit
    mov x11, #32
4:  cbz x9, 5f
    strb w11, [x19, #1]
    add x19, x19, #1
    sub x9, x9, #1
    b 4b
5:  cbz x10, 6f
    ldrb w11, [x0]
    strb w11, [x19, #1]
    add x0, x0, #1
    add x19, x19, #1
    sub x10, x10, #1
    b 5b
6:  ldp x20, x21, [sp, #16]
    ldp x30, x19, [sp], #64
    ret

// ---------------------------------------------------------------------- input

__rt_peekc:                     // returns the next byte, or -1 at end of input
    la x9, __rt_inpos
    ldr x10, [x9]
    la x11, __rt_inlen
    ldr x12, [x11]
    cmp x10, x12
    b.lt 2f
    str x30, [sp, #-16]!
    bl __rt_flush               // a prompt must appear before we wait for input
    mov x0, #0
    la x1, __rt_inbuf
    mov x2, #4096
    mov x8, #63
    svc #0
    ldr x30, [sp], #16
    la x9, __rt_inpos
    str xzr, [x9]
    la x11, __rt_inlen
    cmp x0, #0
    b.gt 1f
    str xzr, [x11]
    mov x0, #-1
    ret
1:  str x0, [x11]
    mov x10, #0
2:  la x11, __rt_inbuf
    ldrb w0, [x11, x10]
    ret

__rt_getc:
    str x30, [sp, #-16]!
    bl __rt_peekc
    cmp x0, #0
    b.lt 1f
    la x9, __rt_inpos
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
1:  ldr x30, [sp], #16
    ret

__rt_read_char:
    str x30, [sp, #-16]!
    bl __rt_getc
    cmp x0, #0
    b.ge 1f
    mov x0, #26                 // end of file reads as Ctrl-Z, as in Turbo Pascal
1:  ldr x30, [sp], #16
    ret

__rt_read_int:
    stp x30, x19, [sp, #-32]!
    str x20, [sp, #16]
1:  bl __rt_peekc               // skip white space
    cmp x0, #32
    b.eq 2f
    cmp x0, #9
    b.eq 2f
    cmp x0, #10
    b.eq 2f
    cmp x0, #13
    b.eq 2f
    b 3f
2:  bl __rt_getc
    b 1b
3:  mov x20, #0                 // x20 = negative?
    cmp x0, #45
    b.ne 4f
    mov x20, #1
    bl __rt_getc
    b 5f
4:  cmp x0, #43
    b.ne 5f
    bl __rt_getc
5:  bl __rt_peekc
    sub x9, x0, #48
    cmp x9, #10
    b.hs 9f                     // no digit at all
    mov x19, #0
6:  bl __rt_peekc
    sub x9, x0, #48
    cmp x9, #10
    b.hs 7f
    mov x11, #-1
    lsr x11, x11, #1
    add x11, x11, x20           // the largest magnitude: 2^63 - 1, or 2^63 after a minus
    mov x10, #10
    udiv x12, x11, x10
    cmp x19, x12
    b.hi 9f                     // x19 * 10 would pass it: too big for 64 bits
    mul x19, x19, x10
    add x19, x19, x9
    cmp x19, x11
    b.hi 9f
    bl __rt_getc
    b 6b
7:  mov x0, x19
    cbz x20, 8f
    neg x0, x0
8:  ldr x20, [sp, #16]
    ldp x30, x19, [sp], #32
    ret
9:  b __rt_error106

__rt_read_str:                  // x0 = destination, x1 = max length: up to the end of the line
    stp x30, x19, [sp, #-48]!
    stp x20, x21, [sp, #16]
    mov x19, x0
    mov x20, x1
    mov x21, #0                 // length so far
1:  cmp x21, x20
    b.eq 2f
    bl __rt_peekc
    cmp x0, #0
    b.lt 2f
    cmp x0, #10
    b.eq 2f
    bl __rt_getc
    add x21, x21, #1
    strb w0, [x19, x21]
    b 1b
2:  strb w21, [x19]
    ldp x20, x21, [sp, #16]
    ldp x30, x19, [sp], #48
    ret

__rt_readln:
    str x30, [sp, #-16]!
1:  bl __rt_getc
    cmp x0, #0
    b.lt 2f
    cmp x0, #10
    b.ne 1b
2:  ldr x30, [sp], #16
    ret

// -------------------------------------------------------------------- strings

__rt_str_assign:                // x0 = dst, x1 = max length, x2 = src
    ldrb w9, [x2]
    cmp x9, x1
    b.le 1f
    mov x9, x1
1:  strb w9, [x0]
2:  cbz x9, 3f
    ldrb w10, [x2, #1]
    strb w10, [x0, #1]
    add x0, x0, #1
    add x2, x2, #1
    sub x9, x9, #1
    b 2b
3:  ret

__rt_str_concat:                // x0 = dst (255), x1 = a, x2 = b
    mov x14, x0
    mov x9, #0                  // length of the result
    ldrb w10, [x1]
1:  cbz x10, 2f
    ldrb w11, [x1, #1]
    add x1, x1, #1
    add x9, x9, #1
    strb w11, [x14, x9]
    sub x10, x10, #1
    b 1b
2:  ldrb w10, [x2]
    mov x13, #255
3:  cbz x10, 4f
    cmp x9, x13
    b.eq 4f
    ldrb w11, [x2, #1]
    add x2, x2, #1
    add x9, x9, #1
    strb w11, [x14, x9]
    sub x10, x10, #1
    b 3b
4:  strb w9, [x14]
    ret

__rt_str_cmp:                   // x0 = a, x1 = b; returns -1, 0, 1
    ldrb w9, [x0]
    ldrb w10, [x1]
    mov x11, x9                 // x11 = min length
    cmp x9, x10
    b.le 1f
    mov x11, x10
1:  cbz x11, 3f
    ldrb w12, [x0, #1]
    ldrb w13, [x1, #1]
    cmp x12, x13
    b.lo 4f
    b.hi 5f
    add x0, x0, #1
    add x1, x1, #1
    sub x11, x11, #1
    b 1b
3:  cmp x9, x10
    b.lo 4f
    b.hi 5f
    mov x0, #0
    ret
4:  mov x0, #-1
    ret
5:  mov x0, #1
    ret

__rt_str_copy:                  // x0 = dst, x1 = s, x2 = index (1-based), x3 = count
    ldrb w9, [x1]               // x9 = length of s
    cmp x2, #1
    b.ge 1f
    mov x2, #1
1:  cmp x3, #0
    b.ge 2f
    mov x3, #0
2:  cmp x2, x9
    b.gt 5f                     // starts past the end: empty
    sub x10, x9, x2
    add x10, x10, #1            // characters available
    cmp x3, x10
    b.le 3f
    mov x3, x10
3:  strb w3, [x0]
    add x1, x1, x2              // x1 points at s[index]
4:  cbz x3, 6f
    ldrb w11, [x1]
    strb w11, [x0, #1]
    add x0, x0, #1
    add x1, x1, #1
    sub x3, x3, #1
    b 4b
5:  strb wzr, [x0]
6:  ret

__rt_str_pos:                   // x0 = sub, x1 = s; returns the 1-based index or 0
    ldrb w9, [x0]               // m
    ldrb w10, [x1]              // n
    cbz x9, 5f
    mov x11, #1                 // candidate start
1:  add x12, x11, x9
    sub x12, x12, #1
    cmp x12, x10
    b.gt 5f
    mov x13, #0                 // k
2:  cmp x13, x9
    b.eq 4f
    add x14, x0, x13
    ldrb w14, [x14, #1]
    add x15, x1, x11
    ldrb w15, [x15, x13]
    cmp x14, x15
    b.ne 3f
    add x13, x13, #1
    b 2b
3:  add x11, x11, #1
    b 1b
4:  mov x0, x11
    ret
5:  mov x0, #0
    ret

__rt_upcase:
    sub x9, x0, #97
    cmp x9, #26
    b.hs 1f
    sub x0, x0, #32
1:  ret

// --------------------------------------------------------------------- memory

__rt_memcpy:                    // x0 = dst, x1 = src, x2 = n
1:  cbz x2, 2f
    ldrb w9, [x1], #1
    strb w9, [x0], #1
    sub x2, x2, #1
    b 1b
2:  ret

__rt_memzero:                   // x0 = dst, x1 = n
1:  cbz x1, 2f
    strb wzr, [x0], #1
    sub x1, x1, #1
    b 1b
2:  ret

__rt_new:                       // x0 = size; returns fresh zeroed memory (brk memory is zero)
    add x0, x0, #7
    and x0, x0, #-8
    cbnz x0, 1f
    mov x0, #8
1:  la x9, __rt_heap_ptr
    ldr x10, [x9]               // the block
    add x11, x10, x0            // its end
    la x12, __rt_heap_end
    ldr x13, [x12]
    cmp x11, x13
    b.ls 3f
    mov x14, #65536             // grow the break past the end, by 64 KiB more
    add x0, x11, x14
    mov x15, x0
    mov x8, #214
    svc #0                      // the kernel keeps every register but x0
    cmp x0, x15
    b.lo 2f
    str x0, [x12]
    b 3f
2:  b __rt_error203
3:  str x11, [x9]
    mov x0, x10
    ret

// ----------------------------------------------------------------------- sets

__rt_set_in:                    // x0 = element, x1 = 32-byte set
    cmp x0, #256
    b.hs 1f
    lsr x9, x0, #3
    ldrb w9, [x1, x9]
    and x10, x0, #7
    lsr x9, x9, x10
    and x0, x9, #1
    ret
1:  mov x0, #0
    ret

__rt_set_range:                 // x0 = set, x1 = lo, x2 = hi: add lo..hi
    cmp x1, #0
    b.ge 1f
    mov x1, #0
1:  mov x9, #255
    cmp x2, x9
    b.le 2f
    mov x2, x9
2:  cmp x1, x2
    b.gt 3f
    lsr x10, x1, #3
    ldrb w11, [x0, x10]
    and x12, x1, #7
    mov x13, #1
    lsl x13, x13, x12
    orr x11, x11, x13
    strb w11, [x0, x10]
    add x1, x1, #1
    b 2b
3:  ret

__rt_set_union:                 // x0 = dst, x1 = a, x2 = b
    mov x9, #4
1:  ldr x10, [x1], #8
    ldr x11, [x2], #8
    orr x10, x10, x11
    str x10, [x0], #8
    subs x9, x9, #1
    b.ne 1b
    ret

__rt_set_inter:
    mov x9, #4
1:  ldr x10, [x1], #8
    ldr x11, [x2], #8
    and x10, x10, x11
    str x10, [x0], #8
    subs x9, x9, #1
    b.ne 1b
    ret

__rt_set_diff:
    mov x9, #4
1:  ldr x10, [x1], #8
    ldr x11, [x2], #8
    bic x10, x10, x11           // a and not b
    str x10, [x0], #8
    subs x9, x9, #1
    b.ne 1b
    ret

__rt_set_eq:                    // x0 = a, x1 = b; returns 1 if equal
    mov x9, #4
1:  ldr x10, [x0], #8
    ldr x11, [x1], #8
    cmp x10, x11
    b.ne 2f
    subs x9, x9, #1
    b.ne 1b
    mov x0, #1
    ret
2:  mov x0, #0
    ret

__rt_set_le:                    // x0 = a, x1 = b; returns 1 if a is a subset of b
    mov x9, #4
1:  ldr x10, [x0], #8
    ldr x11, [x1], #8
    bics x10, x10, x11
    b.ne 2f
    subs x9, x9, #1
    b.ne 1b
    mov x0, #1
    ret
2:  mov x0, #0
    ret

// ----------------------------------------------------------------------- data

    .section .rodata
__rt_msg_error:
    .byte 14
    .ascii "Runtime error "
__rt_msg_true:
    .byte 4
    .ascii "TRUE"
__rt_msg_false:
    .byte 5
    .ascii "FALSE"

    .bss
    .p2align 3
__rt_heap_ptr:  .zero 8
__rt_heap_end:  .zero 8
__rt_outpos:    .zero 8
__rt_inpos:     .zero 8
__rt_inlen:     .zero 8
__rt_outbuf:    .zero 4096
__rt_inbuf:     .zero 4096
