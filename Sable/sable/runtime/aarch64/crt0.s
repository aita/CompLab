// Sable start-up code, AArch64: the entry point of every executable.
// The kernel jumps here with sp at argc; nothing else is set.
// __rt_init and __rt_exit are in rt.s, sable_main in the program.

    .text
    .globl _start
_start:
    bl __rt_init                // the heap starts at the break
    bl sable_main
    mov x0, #0
    b __rt_exit
