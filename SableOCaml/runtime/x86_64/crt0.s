# Sable start-up code, x86-64: the entry point of every executable.
# The kernel jumps here with rsp at argc (16-byte aligned); nothing else is set.
# __rt_init and __rt_exit are in rt.s, sable_main in the program.

    .intel_syntax noprefix
    .text
    .globl _start
_start:
    call __rt_init              # the heap starts at the break
    call sable_main
    xor edi, edi
    jmp __rt_exit
