# Sable run-time library, RV64IM, Linux system calls only (read, write, exit, brk).
# The entry point _start is in crt0.s; this file is libsablert.so when linking dynamically.
# Same calling convention as compiled code: arguments in a0.., result in a0;
# t0..t6 and a0..a7 may be clobbered, s0..s11 are preserved.
# sable/runtime.py is the same library in Python, for the interpreters.

    .text
    # the routines compiled code and crt0.s call (the rest are private to this file)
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
# ------------------------------------------------------------------- start-up

__rt_init:                      # called once by _start (crt0.s), before sable_main
    li a0, 0
    li a7, 214                  # brk(0): where the heap starts
    ecall
    la t0, __rt_heap_ptr
    sd a0, 0(t0)
    la t0, __rt_heap_end
    sd a0, 0(t0)
    ret

# ---------------------------------------------------------------- termination

__rt_halt:
__rt_exit:                      # a0 = exit code
    mv s1, a0
    call __rt_flush
    mv a0, s1
    li a7, 93
    ecall

__rt_error106:
    li a0, 106
    j __rt_fail
__rt_error200:
    li a0, 200
    j __rt_fail
__rt_error201:
    li a0, 201
    j __rt_fail
__rt_error203:
    li a0, 203
    j __rt_fail
__rt_error204:
    li a0, 204
    j __rt_fail
__rt_error207:
    li a0, 207
    j __rt_fail
__rt_fail:                      # print "Runtime error N" and exit with N
    mv s1, a0
    la a0, __rt_msg_error
    li a1, 0
    call __rt_write_str
    mv a0, s1
    li a1, 0
    call __rt_write_int
    call __rt_writeln
    mv a0, s1
    j __rt_exit

# --------------------------------------------------------------------- output

__rt_flush:
    la t0, __rt_outpos
    ld a2, 0(t0)
    beqz a2, 1f
    sd zero, 0(t0)
    li a0, 1
    la a1, __rt_outbuf
    li a7, 64
    ecall
1:  ret

__rt_putc:                      # a0 = byte
    la t0, __rt_outpos
    ld t1, 0(t0)
    li t2, 4096
    blt t1, t2, 1f
    addi sp, sp, -16
    sd ra, 8(sp)
    sd a0, 0(sp)
    call __rt_flush
    ld a0, 0(sp)
    ld ra, 8(sp)
    addi sp, sp, 16
    la t0, __rt_outpos
    ld t1, 0(t0)
1:  la t2, __rt_outbuf
    add t2, t2, t1
    sb a0, 0(t2)
    addi t1, t1, 1
    sd t1, 0(t0)
    ret

__rt_pad:                       # a0 = length of the text, a1 = field width
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s1, 0(sp)
    sub s1, a1, a0
    bge a0, a1, 2f              # no room: compare, as width - length may overflow
1:  li a0, 32
    call __rt_putc
    addi s1, s1, -1
    bgtz s1, 1b
2:  ld s1, 0(sp)
    ld ra, 8(sp)
    addi sp, sp, 16
    ret

__rt_write_char:                # a0 = char, a1 = width
    addi sp, sp, -16
    sd ra, 8(sp)
    sd a0, 0(sp)
    li a0, 1
    call __rt_pad
    ld a0, 0(sp)
    call __rt_putc
    ld ra, 8(sp)
    addi sp, sp, 16
    ret

__rt_write_str:                 # a0 = string, a1 = width
    addi sp, sp, -32
    sd ra, 24(sp)
    sd s1, 16(sp)
    sd s2, 8(sp)
    mv s1, a0
    lbu s2, 0(a0)
    mv a0, s2
    call __rt_pad
1:  beqz s2, 2f
    addi s1, s1, 1
    lbu a0, 0(s1)
    call __rt_putc
    addi s2, s2, -1
    j 1b
2:  ld s2, 8(sp)
    ld s1, 16(sp)
    ld ra, 24(sp)
    addi sp, sp, 32
    ret

__rt_write_bool:                # a0 = boolean, a1 = width
    andi a0, a0, 255
    la t0, __rt_msg_false
    beqz a0, 1f
    la t0, __rt_msg_true
1:  mv a0, t0
    j __rt_write_str

__rt_digits:                    # a0 = value, a1 = 24-byte buffer; returns a0 = first digit, a1 = count
    addi a2, a1, 24             # write backwards from the end
    mv t3, a0
    bgez a0, 1f
    neg a0, a0                  # INT_MIN stays INT_MIN, treated as unsigned below
1:  li t1, 10
2:  remu t2, a0, t1
    divu a0, a0, t1
    addi t2, t2, 48
    addi a2, a2, -1
    sb t2, 0(a2)
    bnez a0, 2b
    bgez t3, 3f
    li t2, 45
    addi a2, a2, -1
    sb t2, 0(a2)
3:  addi a1, a1, 24
    sub a1, a1, a2
    mv a0, a2
    ret

__rt_write_int:                 # a0 = value, a1 = width
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s1, 48(sp)
    sd s2, 40(sp)
    sd s3, 32(sp)
    mv s3, a1
    addi a1, sp, 0
    call __rt_digits
    mv s1, a0
    mv s2, a1
    mv a0, s2
    mv a1, s3
    call __rt_pad
1:  beqz s2, 2f
    lbu a0, 0(s1)
    call __rt_putc
    addi s1, s1, 1
    addi s2, s2, -1
    j 1b
2:  ld s3, 32(sp)
    ld s2, 40(sp)
    ld s1, 48(sp)
    ld ra, 56(sp)
    addi sp, sp, 64
    ret

__rt_writeln:
    li a0, 10
    j __rt_putc

__rt_int_str:                   # a0 = value, a1 = destination string, a2 = its max length, a3 = field width
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s1, 48(sp)
    sd s2, 40(sp)
    sd s3, 32(sp)
    mv s1, a1
    mv s2, a2
    mv s3, a3
    mv a1, sp
    call __rt_digits            # a0 = digits, a1 = count
    li t1, 0                    # spaces: width - count, if positive
    bge a1, s3, 1f              # compare, as width - count may overflow
    sub t1, s3, a1
1:  ble t1, s2, 2f              # at most the max length
    mv t1, s2
2:  add t2, t1, a1              # the length: at most the max length
    ble t2, s2, 3f
    mv t2, s2
3:  sb t2, 0(s1)
    sub t2, t2, t1              # the digits that fit
    li t3, 32
4:  beqz t1, 5f
    sb t3, 1(s1)
    addi s1, s1, 1
    addi t1, t1, -1
    j 4b
5:  beqz t2, 6f
    lbu t0, 0(a0)
    sb t0, 1(s1)
    addi a0, a0, 1
    addi s1, s1, 1
    addi t2, t2, -1
    j 5b
6:  ld s3, 32(sp)
    ld s2, 40(sp)
    ld s1, 48(sp)
    ld ra, 56(sp)
    addi sp, sp, 64
    ret

# ---------------------------------------------------------------------- input

__rt_peekc:                     # returns the next byte, or -1 at end of input
    la t0, __rt_inpos
    ld t1, 0(t0)
    la t2, __rt_inlen
    ld t3, 0(t2)
    blt t1, t3, 2f
    addi sp, sp, -16
    sd ra, 8(sp)
    call __rt_flush             # a prompt must appear before we wait for input
    li a0, 0
    la a1, __rt_inbuf
    li a2, 4096
    li a7, 63
    ecall
    ld ra, 8(sp)
    addi sp, sp, 16
    la t0, __rt_inpos
    sd zero, 0(t0)
    la t2, __rt_inlen
    bgtz a0, 1f
    sd zero, 0(t2)
    li a0, -1
    ret
1:  sd a0, 0(t2)
    li t1, 0
2:  la t2, __rt_inbuf
    add t2, t2, t1
    lbu a0, 0(t2)
    ret

__rt_getc:
    addi sp, sp, -16
    sd ra, 8(sp)
    call __rt_peekc
    bltz a0, 1f
    la t0, __rt_inpos
    ld t1, 0(t0)
    addi t1, t1, 1
    sd t1, 0(t0)
1:  ld ra, 8(sp)
    addi sp, sp, 16
    ret

__rt_read_char:
    addi sp, sp, -16
    sd ra, 8(sp)
    call __rt_getc
    bgez a0, 1f
    li a0, 26                   # end of file reads as Ctrl-Z, as in Turbo Pascal
1:  ld ra, 8(sp)
    addi sp, sp, 16
    ret

__rt_read_int:
    addi sp, sp, -32
    sd ra, 24(sp)
    sd s1, 16(sp)
    sd s2, 8(sp)
1:  call __rt_peekc             # skip white space
    li t0, 32
    beq a0, t0, 2f
    li t0, 9
    beq a0, t0, 2f
    li t0, 10
    beq a0, t0, 2f
    li t0, 13
    beq a0, t0, 2f
    j 3f
2:  call __rt_getc
    j 1b
3:  li s2, 0                    # s2 = negative?
    li t0, 45
    bne a0, t0, 4f
    li s2, 1
    call __rt_getc
    j 5f
4:  li t0, 43
    bne a0, t0, 5f
    call __rt_getc
5:  call __rt_peekc
    addi t0, a0, -48
    li t1, 10
    bgeu t0, t1, 9f             # no digit at all
    li s1, 0
6:  call __rt_peekc
    addi t0, a0, -48
    li t1, 10
    bgeu t0, t1, 7f
    li t2, -1
    srli t2, t2, 1
    add t2, t2, s2              # the largest magnitude: 2^63 - 1, or 2^63 after a minus
    li t1, 10
    divu t3, t2, t1
    bltu t3, s1, 9f             # s1 * 10 would pass it: too big for 64 bits
    mul s1, s1, t1
    add s1, s1, t0
    bltu t2, s1, 9f
    call __rt_getc
    j 6b
7:  mv a0, s1
    beqz s2, 8f
    neg a0, a0
8:  ld s2, 8(sp)
    ld s1, 16(sp)
    ld ra, 24(sp)
    addi sp, sp, 32
    ret
9:  j __rt_error106

__rt_read_str:                  # a0 = destination, a1 = max length: up to the end of the line
    addi sp, sp, -48
    sd ra, 40(sp)
    sd s1, 32(sp)
    sd s2, 24(sp)
    sd s3, 16(sp)
    mv s1, a0
    mv s2, a1
    li s3, 0                    # length so far
1:  beq s3, s2, 2f
    call __rt_peekc
    bltz a0, 2f
    li t0, 10
    beq a0, t0, 2f
    call __rt_getc
    addi s3, s3, 1
    add t0, s1, s3
    sb a0, 0(t0)
    j 1b
2:  sb s3, 0(s1)
    ld s3, 16(sp)
    ld s2, 24(sp)
    ld s1, 32(sp)
    ld ra, 40(sp)
    addi sp, sp, 48
    ret

__rt_readln:
    addi sp, sp, -16
    sd ra, 8(sp)
1:  call __rt_getc
    bltz a0, 2f
    li t0, 10
    bne a0, t0, 1b
2:  ld ra, 8(sp)
    addi sp, sp, 16
    ret

# -------------------------------------------------------------------- strings

__rt_str_assign:                # a0 = dst, a1 = max length, a2 = src
    lbu t0, 0(a2)
    ble t0, a1, 1f
    mv t0, a1
1:  sb t0, 0(a0)
2:  beqz t0, 3f
    lbu t1, 1(a2)
    sb t1, 1(a0)
    addi a0, a0, 1
    addi a2, a2, 1
    addi t0, t0, -1
    j 2b
3:  ret

__rt_str_concat:                # a0 = dst (255), a1 = a, a2 = b
    mv t5, a0
    li t0, 0                    # length of the result
    lbu t1, 0(a1)
1:  beqz t1, 2f
    lbu t2, 1(a1)
    addi a1, a1, 1
    addi t0, t0, 1
    add t3, t5, t0
    sb t2, 0(t3)
    addi t1, t1, -1
    j 1b
2:  lbu t1, 0(a2)
    li t4, 255
3:  beqz t1, 4f
    beq t0, t4, 4f
    lbu t2, 1(a2)
    addi a2, a2, 1
    addi t0, t0, 1
    add t3, t5, t0
    sb t2, 0(t3)
    addi t1, t1, -1
    j 3b
4:  sb t0, 0(t5)
    ret

__rt_str_cmp:                   # a0 = a, a1 = b; returns -1, 0, 1
    lbu t0, 0(a0)
    lbu t1, 0(a1)
    mv t2, t0                   # t2 = min length
    ble t0, t1, 1f
    mv t2, t1
1:  beqz t2, 3f
    lbu t3, 1(a0)
    lbu t4, 1(a1)
    bltu t3, t4, 4f
    bgtu t3, t4, 5f
    addi a0, a0, 1
    addi a1, a1, 1
    addi t2, t2, -1
    j 1b
3:  bltu t0, t1, 4f
    bgtu t0, t1, 5f
    li a0, 0
    ret
4:  li a0, -1
    ret
5:  li a0, 1
    ret

__rt_str_copy:                  # a0 = dst, a1 = s, a2 = index (1-based), a3 = count
    lbu t0, 0(a1)               # t0 = length of s
    li t1, 1
    bge a2, t1, 1f
    mv a2, t1
1:  bgez a3, 2f
    li a3, 0
2:  bgt a2, t0, 5f              # starts past the end: empty
    sub t1, t0, a2
    addi t1, t1, 1              # characters available
    ble a3, t1, 3f
    mv a3, t1
3:  sb a3, 0(a0)
    add a1, a1, a2              # a1 points at s[index]
4:  beqz a3, 6f
    lbu t2, 0(a1)
    sb t2, 1(a0)
    addi a0, a0, 1
    addi a1, a1, 1
    addi a3, a3, -1
    j 4b
5:  sb zero, 0(a0)
6:  ret

__rt_str_pos:                   # a0 = sub, a1 = s; returns the 1-based index or 0
    lbu t0, 0(a0)               # m
    lbu t1, 0(a1)               # n
    beqz t0, 5f
    li t2, 1                    # candidate start
1:  add t3, t2, t0
    addi t3, t3, -1
    bgt t3, t1, 5f
    li t4, 0                    # k
2:  beq t4, t0, 4f
    add t5, a0, t4
    lbu t5, 1(t5)
    add t6, a1, t2
    add t6, t6, t4
    lbu t6, 0(t6)
    bne t5, t6, 3f
    addi t4, t4, 1
    j 2b
3:  addi t2, t2, 1
    j 1b
4:  mv a0, t2
    ret
5:  li a0, 0
    ret

__rt_upcase:
    addi t0, a0, -97
    li t1, 26
    bgeu t0, t1, 1f
    addi a0, a0, -32
1:  ret

# --------------------------------------------------------------------- memory

__rt_memcpy:                    # a0 = dst, a1 = src, a2 = n
1:  beqz a2, 2f
    lbu t0, 0(a1)
    sb t0, 0(a0)
    addi a0, a0, 1
    addi a1, a1, 1
    addi a2, a2, -1
    j 1b
2:  ret

__rt_memzero:                   # a0 = dst, a1 = n
1:  beqz a1, 2f
    sb zero, 0(a0)
    addi a0, a0, 1
    addi a1, a1, -1
    j 1b
2:  ret

__rt_new:                       # a0 = size; returns fresh zeroed memory (brk memory is zero)
    addi a0, a0, 7
    andi a0, a0, -8
    bnez a0, 1f
    li a0, 8
1:  la t0, __rt_heap_ptr
    ld t1, 0(t0)                # the block
    add t2, t1, a0              # its end
    la t3, __rt_heap_end
    ld t4, 0(t3)
    bleu t2, t4, 3f
    li t5, 65536                # grow the break past the end, by 64 KiB more
    add a0, t2, t5
    mv t6, a0
    li a7, 214
    ecall                       # the kernel keeps every register but a0
    bltu a0, t6, 2f
    sd a0, 0(t3)
    j 3f
2:  j __rt_error203
3:  sd t2, 0(t0)
    mv a0, t1
    ret

# ----------------------------------------------------------------------- sets

__rt_set_in:                    # a0 = element, a1 = 32-byte set
    li t0, 256
    bgeu a0, t0, 1f
    srli t1, a0, 3
    add t1, a1, t1
    lbu t1, 0(t1)
    andi t2, a0, 7
    srl t1, t1, t2
    andi a0, t1, 1
    ret
1:  li a0, 0
    ret

__rt_set_range:                 # a0 = set, a1 = lo, a2 = hi: add lo..hi
    bgez a1, 1f
    li a1, 0
1:  li t0, 255
    ble a2, t0, 2f
    mv a2, t0
2:  bgt a1, a2, 3f
    srli t1, a1, 3
    add t1, a0, t1
    lbu t2, 0(t1)
    andi t3, a1, 7
    li t4, 1
    sll t4, t4, t3
    or t2, t2, t4
    sb t2, 0(t1)
    addi a1, a1, 1
    j 2b
3:  ret

__rt_set_union:                 # a0 = dst, a1 = a, a2 = b
    li t0, 4
1:  ld t1, 0(a1)
    ld t2, 0(a2)
    or t1, t1, t2
    sd t1, 0(a0)
    addi a0, a0, 8
    addi a1, a1, 8
    addi a2, a2, 8
    addi t0, t0, -1
    bnez t0, 1b
    ret

__rt_set_inter:
    li t0, 4
1:  ld t1, 0(a1)
    ld t2, 0(a2)
    and t1, t1, t2
    sd t1, 0(a0)
    addi a0, a0, 8
    addi a1, a1, 8
    addi a2, a2, 8
    addi t0, t0, -1
    bnez t0, 1b
    ret

__rt_set_diff:
    li t0, 4
1:  ld t1, 0(a1)
    ld t2, 0(a2)
    not t2, t2
    and t1, t1, t2
    sd t1, 0(a0)
    addi a0, a0, 8
    addi a1, a1, 8
    addi a2, a2, 8
    addi t0, t0, -1
    bnez t0, 1b
    ret

__rt_set_eq:                    # a0 = a, a1 = b; returns 1 if equal
    li t0, 4
1:  ld t1, 0(a0)
    ld t2, 0(a1)
    bne t1, t2, 2f
    addi a0, a0, 8
    addi a1, a1, 8
    addi t0, t0, -1
    bnez t0, 1b
    li a0, 1
    ret
2:  li a0, 0
    ret

__rt_set_le:                    # a0 = a, a1 = b; returns 1 if a is a subset of b
    li t0, 4
1:  ld t1, 0(a0)
    ld t2, 0(a1)
    not t2, t2
    and t1, t1, t2
    bnez t1, 2f
    addi a0, a0, 8
    addi a1, a1, 8
    addi t0, t0, -1
    bnez t0, 1b
    li a0, 1
    ret
2:  li a0, 0
    ret

# ----------------------------------------------------------------------- data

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
