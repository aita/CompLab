# Sable run-time library, x86-64, Linux system calls only (read, write, exit, brk).
# A routine-for-routine port of ../rt.s (RISC-V): the same routines, the same messages,
# the same exit codes. System calls: number in rax (read 0, write 1, brk 12, exit 60),
# arguments in rdi, rsi, rdx, then syscall, which clobbers rcx and r11.
# Same calling convention as compiled code: arguments in rdi, rsi, rdx, rcx, r8, r9, r10, r11,
# result in rax; rax, rcx, rdx, rsi, rdi, r8..r11 may be clobbered; rbx, rbp, r12..r15 are
# preserved. Intel syntax, as the compiler writes it.

    .intel_syntax noprefix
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
    xor edi, edi
    mov eax, 12                 # brk(0): where the heap starts
    syscall
    mov qword ptr [rip + __rt_heap_ptr], rax
    mov qword ptr [rip + __rt_heap_end], rax
    ret

# ---------------------------------------------------------------- termination

__rt_halt:
__rt_exit:                      # rdi = exit code
    mov rbx, rdi
    call __rt_flush
    mov rdi, rbx
    mov eax, 60
    syscall

__rt_error106:
    mov edi, 106
    jmp __rt_fail
__rt_error200:
    mov edi, 200
    jmp __rt_fail
__rt_error201:
    mov edi, 201
    jmp __rt_fail
__rt_error203:
    mov edi, 203
    jmp __rt_fail
__rt_error204:
    mov edi, 204
    jmp __rt_fail
__rt_error207:
    mov edi, 207
    jmp __rt_fail
__rt_fail:                      # print "Runtime error N" and exit with N
    mov rbx, rdi
    lea rdi, [rip + __rt_msg_error]
    xor esi, esi
    call __rt_write_str
    mov rdi, rbx
    xor esi, esi
    call __rt_write_int
    call __rt_writeln
    mov rdi, rbx
    jmp __rt_exit

# --------------------------------------------------------------------- output

__rt_flush:
    mov rdx, qword ptr [rip + __rt_outpos]
    test rdx, rdx
    jz 1f
    mov qword ptr [rip + __rt_outpos], 0
    mov edi, 1
    lea rsi, [rip + __rt_outbuf]
    mov eax, 1
    syscall
1:  ret

__rt_putc:                      # rdi = byte
    mov rax, qword ptr [rip + __rt_outpos]
    cmp rax, 4096
    jl 1f
    push rdi
    call __rt_flush
    pop rdi
    mov rax, qword ptr [rip + __rt_outpos]
1:  lea rcx, [rip + __rt_outbuf]
    mov byte ptr [rcx + rax], dil
    inc rax
    mov qword ptr [rip + __rt_outpos], rax
    ret

__rt_pad:                       # rdi = length of the text, rsi = field width
    push rbx
    mov rbx, rsi
    sub rbx, rdi
    cmp rdi, rsi                # no room: compare, as width - length may overflow
    jge 2f
1:  mov edi, 32
    call __rt_putc
    dec rbx
    jg 1b
2:  pop rbx
    ret

__rt_write_char:                # rdi = char, rsi = width
    push rdi
    mov edi, 1
    call __rt_pad
    pop rdi
    jmp __rt_putc

__rt_write_str:                 # rdi = string, rsi = width
    push rbx
    push r12
    mov rbx, rdi
    movzx r12d, byte ptr [rdi]
    mov rdi, r12
    call __rt_pad
1:  test r12, r12
    jz 2f
    inc rbx
    movzx edi, byte ptr [rbx]
    call __rt_putc
    dec r12
    jmp 1b
2:  pop r12
    pop rbx
    ret

__rt_write_bool:                # rdi = boolean, rsi = width
    and edi, 255
    lea rax, [rip + __rt_msg_false]
    test rdi, rdi
    jz 1f
    lea rax, [rip + __rt_msg_true]
1:  mov rdi, rax
    jmp __rt_write_str

__rt_digits:                    # rdi = value, rsi = 24-byte buffer; returns rdi = first digit, rsi = count
    lea r8, [rsi + 24]          # write backwards from the end
    mov r9, rdi
    mov rax, rdi
    test rax, rax
    jns 1f
    neg rax                     # INT_MIN stays INT_MIN, treated as unsigned below
1:  mov ecx, 10
2:  xor edx, edx
    div rcx                     # unsigned: rax = quotient, rdx = remainder
    add edx, 48
    dec r8
    mov byte ptr [r8], dl
    test rax, rax
    jnz 2b
    test r9, r9
    jns 3f
    dec r8
    mov byte ptr [r8], 45
3:  add rsi, 24
    sub rsi, r8
    mov rdi, r8
    ret

__rt_write_int:                 # rdi = value, rsi = width
    push rbx
    push r12
    push r13
    sub rsp, 32
    mov r13, rsi
    mov rsi, rsp
    call __rt_digits
    mov rbx, rdi
    mov r12, rsi
    mov rdi, r12
    mov rsi, r13
    call __rt_pad
1:  test r12, r12
    jz 2f
    movzx edi, byte ptr [rbx]
    call __rt_putc
    inc rbx
    dec r12
    jmp 1b
2:  add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

__rt_writeln:
    mov edi, 10
    jmp __rt_putc

__rt_int_str:                   # rdi = value, rsi = destination string, rdx = its max length, rcx = field width
    push rbx
    push r12
    push r13
    sub rsp, 32
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov rsi, rsp
    call __rt_digits            # rdi = digits, rsi = count
    xor ecx, ecx                # spaces: width - count, if positive
    cmp rsi, r13                # compare, as width - count may overflow
    jge 1f
    mov rcx, r13
    sub rcx, rsi
1:  cmp rcx, r12                # at most the max length
    jle 2f
    mov rcx, r12
2:  mov rdx, rcx                # the length: at most the max length
    add rdx, rsi
    cmp rdx, r12
    jle 3f
    mov rdx, r12
3:  mov byte ptr [rbx], dl
    sub rdx, rcx                # the digits that fit
4:  test rcx, rcx
    jz 5f
    mov byte ptr [rbx + 1], 32
    inc rbx
    dec rcx
    jmp 4b
5:  test rdx, rdx
    jz 6f
    movzx eax, byte ptr [rdi]
    mov byte ptr [rbx + 1], al
    inc rdi
    inc rbx
    dec rdx
    jmp 5b
6:  add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

# ---------------------------------------------------------------------- input

__rt_peekc:                     # returns the next byte, or -1 at end of input
    mov rcx, qword ptr [rip + __rt_inpos]
    cmp rcx, qword ptr [rip + __rt_inlen]
    jl 2f
    call __rt_flush             # a prompt must appear before we wait for input
    xor edi, edi
    lea rsi, [rip + __rt_inbuf]
    mov edx, 4096
    xor eax, eax
    syscall
    mov qword ptr [rip + __rt_inpos], 0
    test rax, rax
    jg 1f
    mov qword ptr [rip + __rt_inlen], 0
    mov rax, -1
    ret
1:  mov qword ptr [rip + __rt_inlen], rax
    xor ecx, ecx
2:  lea rdx, [rip + __rt_inbuf]
    movzx eax, byte ptr [rdx + rcx]
    ret

__rt_getc:
    call __rt_peekc
    test rax, rax
    js 1f
    inc qword ptr [rip + __rt_inpos]
1:  ret

__rt_read_char:
    call __rt_getc
    test rax, rax
    jns 1f
    mov eax, 26                 # end of file reads as Ctrl-Z, as in Turbo Pascal
1:  ret

__rt_read_int:
    push rbx
    push r12
1:  call __rt_peekc             # skip white space
    cmp rax, 32
    je 2f
    cmp rax, 9
    je 2f
    cmp rax, 10
    je 2f
    cmp rax, 13
    je 2f
    jmp 3f
2:  call __rt_getc
    jmp 1b
3:  xor r12d, r12d              # r12 = negative?
    cmp rax, 45
    jne 4f
    mov r12d, 1
    call __rt_getc
    jmp 5f
4:  cmp rax, 43
    jne 5f
    call __rt_getc
5:  call __rt_peekc
    lea rcx, [rax - 48]
    cmp rcx, 10
    jae 9f                      # no digit at all
    xor ebx, ebx
6:  call __rt_peekc
    lea rcx, [rax - 48]
    cmp rcx, 10
    jae 7f
    movabs rax, 922337203685477580
    cmp rbx, rax
    ja 9f                       # rbx * 10 would pass 2^63: too big for 64 bits
    imul rbx, rbx, 10
    add rbx, rcx
    mov rax, -1
    shr rax, 1
    add rax, r12                # the largest magnitude: 2^63 - 1, or 2^63 after a minus
    cmp rbx, rax
    ja 9f
    call __rt_getc
    jmp 6b
7:  mov rax, rbx
    test r12, r12
    jz 8f
    neg rax
8:  pop r12
    pop rbx
    ret
9:  jmp __rt_error106

__rt_read_str:                  # rdi = destination, rsi = max length: up to the end of the line
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d              # length so far
1:  cmp r13, r12
    je 2f
    call __rt_peekc
    test rax, rax
    js 2f
    cmp rax, 10
    je 2f
    call __rt_getc
    inc r13
    mov byte ptr [rbx + r13], al
    jmp 1b
2:  mov byte ptr [rbx], r13b
    pop r13
    pop r12
    pop rbx
    ret

__rt_readln:
1:  call __rt_getc
    test rax, rax
    js 2f
    cmp rax, 10
    jne 1b
2:  ret

# -------------------------------------------------------------------- strings

__rt_str_assign:                # rdi = dst, rsi = max length, rdx = src
    movzx eax, byte ptr [rdx]
    cmp rax, rsi
    jle 1f
    mov rax, rsi
1:  mov byte ptr [rdi], al
2:  test rax, rax
    jz 3f
    movzx ecx, byte ptr [rdx + 1]
    mov byte ptr [rdi + 1], cl
    inc rdi
    inc rdx
    dec rax
    jmp 2b
3:  ret

__rt_str_concat:                # rdi = dst (255), rsi = a, rdx = b
    xor eax, eax                # length of the result
    movzx ecx, byte ptr [rsi]
1:  test rcx, rcx
    jz 2f
    movzx r8d, byte ptr [rsi + 1]
    inc rsi
    inc rax
    mov byte ptr [rdi + rax], r8b
    dec rcx
    jmp 1b
2:  movzx ecx, byte ptr [rdx]
3:  test rcx, rcx
    jz 4f
    cmp rax, 255
    je 4f
    movzx r8d, byte ptr [rdx + 1]
    inc rdx
    inc rax
    mov byte ptr [rdi + rax], r8b
    dec rcx
    jmp 3b
4:  mov byte ptr [rdi], al
    ret

__rt_str_cmp:                   # rdi = a, rsi = b; returns -1, 0, 1
    movzx r8d, byte ptr [rdi]
    movzx r9d, byte ptr [rsi]
    mov rcx, r8                 # rcx = min length
    cmp r8, r9
    jle 1f
    mov rcx, r9
1:  test rcx, rcx
    jz 3f
    movzx eax, byte ptr [rdi + 1]
    movzx edx, byte ptr [rsi + 1]
    cmp rax, rdx
    jb 4f
    ja 5f
    inc rdi
    inc rsi
    dec rcx
    jmp 1b
3:  cmp r8, r9
    jb 4f
    ja 5f
    xor eax, eax
    ret
4:  mov rax, -1
    ret
5:  mov eax, 1
    ret

__rt_str_copy:                  # rdi = dst, rsi = s, rdx = index (1-based), rcx = count
    movzx r8d, byte ptr [rsi]   # r8 = length of s
    cmp rdx, 1
    jge 1f
    mov edx, 1
1:  test rcx, rcx
    jns 2f
    xor ecx, ecx
2:  cmp rdx, r8
    jg 5f                       # starts past the end: empty
    mov r9, r8
    sub r9, rdx
    inc r9                      # characters available
    cmp rcx, r9
    jle 3f
    mov rcx, r9
3:  mov byte ptr [rdi], cl
    add rsi, rdx                # rsi points at s[index]
4:  test rcx, rcx
    jz 6f
    movzx eax, byte ptr [rsi]
    mov byte ptr [rdi + 1], al
    inc rdi
    inc rsi
    dec rcx
    jmp 4b
5:  mov byte ptr [rdi], 0
6:  ret

__rt_str_pos:                   # rdi = sub, rsi = s; returns the 1-based index or 0
    movzx r8d, byte ptr [rdi]   # m
    movzx r9d, byte ptr [rsi]   # n
    test r8, r8
    jz 5f
    mov r10d, 1                 # candidate start
1:  lea r11, [r10 + r8 - 1]
    cmp r11, r9
    jg 5f
    xor ecx, ecx                # k
2:  cmp rcx, r8
    je 4f
    movzx eax, byte ptr [rdi + rcx + 1]
    lea rdx, [rsi + r10]
    movzx edx, byte ptr [rdx + rcx]
    cmp eax, edx
    jne 3f
    inc rcx
    jmp 2b
3:  inc r10
    jmp 1b
4:  mov rax, r10
    ret
5:  xor eax, eax
    ret

__rt_upcase:
    mov rax, rdi
    lea rcx, [rdi - 97]
    cmp rcx, 26
    jae 1f
    sub rax, 32
1:  ret

# --------------------------------------------------------------------- memory

__rt_memcpy:                    # rdi = dst, rsi = src, rdx = n
1:  test rdx, rdx
    jz 2f
    movzx eax, byte ptr [rsi]
    mov byte ptr [rdi], al
    inc rdi
    inc rsi
    dec rdx
    jmp 1b
2:  ret

__rt_memzero:                   # rdi = dst, rsi = n
1:  test rsi, rsi
    jz 2f
    mov byte ptr [rdi], 0
    inc rdi
    dec rsi
    jmp 1b
2:  ret

__rt_new:                       # rdi = size; returns fresh zeroed memory (brk memory is zero)
    lea rax, [rdi + 7]
    and rax, -8
    jnz 1f
    mov eax, 8
1:  mov r8, qword ptr [rip + __rt_heap_ptr]     # the block
    lea r9, [r8 + rax]                          # its end
    cmp r9, qword ptr [rip + __rt_heap_end]
    jbe 3f
    lea rdi, [r9 + 65536]       # grow the break past the end, by 64 KiB more
    mov r10, rdi
    mov eax, 12
    syscall                     # the kernel keeps every register but rax, rcx, r11
    cmp rax, r10
    jb 2f
    mov qword ptr [rip + __rt_heap_end], rax
    jmp 3f
2:  jmp __rt_error203
3:  mov qword ptr [rip + __rt_heap_ptr], r9
    mov rax, r8
    ret

# ----------------------------------------------------------------------- sets

__rt_set_in:                    # rdi = element, rsi = 32-byte set
    cmp rdi, 256
    jae 1f
    mov rax, rdi
    shr rax, 3
    movzx eax, byte ptr [rsi + rax]
    mov ecx, edi
    and ecx, 7
    shr eax, cl
    and eax, 1
    ret
1:  xor eax, eax
    ret

__rt_set_range:                 # rdi = set, rsi = lo, rdx = hi: add lo..hi
    test rsi, rsi
    jns 1f
    xor esi, esi
1:  cmp rdx, 255
    jle 2f
    mov edx, 255
2:  cmp rsi, rdx
    jg 3f
    mov rax, rsi
    shr rax, 3
    mov ecx, esi
    and ecx, 7
    mov r8d, 1
    shl r8d, cl
    or byte ptr [rdi + rax], r8b
    inc rsi
    jmp 2b
3:  ret

__rt_set_union:                 # rdi = dst, rsi = a, rdx = b
    mov ecx, 4
1:  mov rax, qword ptr [rsi]
    or rax, qword ptr [rdx]
    mov qword ptr [rdi], rax
    add rdi, 8
    add rsi, 8
    add rdx, 8
    dec rcx
    jnz 1b
    ret

__rt_set_inter:
    mov ecx, 4
1:  mov rax, qword ptr [rsi]
    and rax, qword ptr [rdx]
    mov qword ptr [rdi], rax
    add rdi, 8
    add rsi, 8
    add rdx, 8
    dec rcx
    jnz 1b
    ret

__rt_set_diff:
    mov ecx, 4
1:  mov r8, qword ptr [rdx]
    not r8
    mov rax, qword ptr [rsi]
    and rax, r8
    mov qword ptr [rdi], rax
    add rdi, 8
    add rsi, 8
    add rdx, 8
    dec rcx
    jnz 1b
    ret

__rt_set_eq:                    # rdi = a, rsi = b; returns 1 if equal
    mov ecx, 4
1:  mov rax, qword ptr [rdi]
    cmp rax, qword ptr [rsi]
    jne 2f
    add rdi, 8
    add rsi, 8
    dec rcx
    jnz 1b
    mov eax, 1
    ret
2:  xor eax, eax
    ret

__rt_set_le:                    # rdi = a, rsi = b; returns 1 if a is a subset of b
    mov ecx, 4
1:  mov r8, qword ptr [rsi]
    not r8
    mov rax, qword ptr [rdi]
    and rax, r8
    jnz 2f
    add rdi, 8
    add rsi, 8
    dec rcx
    jnz 1b
    mov eax, 1
    ret
2:  xor eax, eax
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
