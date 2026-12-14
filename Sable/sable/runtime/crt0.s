# Sable start-up code: the entry point of every executable, static or dynamic.
# The kernel (or ld-sable.so) jumps here with sp at argc; nothing else is set.
# __rt_init and __rt_exit are in rt.s (libsablert.so), sable_main in the program.

    .text
    .globl _start
_start:
    call __rt_init              # the heap starts at the break
    call sable_main
    li a0, 0
    j __rt_exit
