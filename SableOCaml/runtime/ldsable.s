# ld-sable.so — the dynamic loader of Sable's dynamically linked programs.
#
# The kernel (or qemu) reads PT_INTERP from the executable, maps the executable
# and this file, and jumps here (to _start, at whatever address this file was
# put) with sp as the program would have seen it:
#
#     sp ->  argc
#            argv[0] ... argv[argc-1]  0
#            envp[0] ... 0
#            auxv: (type, value) pairs ... (AT_NULL, 0)
#
# The loader then
#   1. reads the auxiliary vector: AT_PHDR and AT_PHNUM (the executable's
#      program headers, already in memory), AT_ENTRY (where the executable
#      starts) and AT_EXECFN (its file name, for $ORIGIN);
#   2. finds the executable's PT_DYNAMIC and makes it object 0 of the list of
#      loaded objects;
#   3. goes through the list from the front (breadth first): for each
#      DT_NEEDED of an object that is not loaded yet, looks for the file in
#      the directories of *that object's* DT_RUNPATH, maps it, and appends it;
#   4. applies every object's relocations (DT_RELA and DT_JMPREL), looking each
#      symbol up, by the DT_HASH table, in the objects in list order;
#   5. puts sp back where it was and jumps to AT_ENTRY.
#
# This file is position-independent and has no relocations of its own: every
# reference is PC-relative (call, la, branches), so it works wherever it is
# mapped without relocating itself first. It is linked with
#     python3 -m sable.asm --shared --no-origin ldsable.s -o ld-sable.so
#
# Errors print one line, "ld-sable: ...", on standard error and exit with 127.
#
# Conventions inside: arguments in a0.., results in a0 (and a1); t0..t6 and
# a0..a7 are scratch; s0..s11 are preserved by every routine, as in compiled
# code. Linux system calls: number in a7, arguments in a0..a5, result in a0
# (a negative errno on failure, -4095..-1).

    .text
    .globl _start

# ---------------------------------------------------------------- constants
# (our assembler has no .equ: the numbers are written out where they are used)
#
# record of a loaded object, 64 bytes, in objtab:
#     0  base       load bias: run-time address = base + address in the file
#     8  dynamic    run-time address of its .dynamic
#    16  strtab     run-time address of DT_STRTAB
#    24  symtab     run-time address of DT_SYMTAB
#    32  hash       run-time address of DT_HASH
#    40  runpath    run-time address of the DT_RUNPATH string, or 0
#    48  name       the name it was asked for by (a DT_NEEDED string), or the program's path
#    56  path       the path it was opened by (for $ORIGIN)
# at most 64 objects; a path is at most 511 bytes.
#
# system calls: openat 56, close 57, write 64, pread64 67, exit_group 94, mmap 222
# auxv types:   AT_PHDR 3, AT_PHNUM 5, AT_ENTRY 9, AT_EXECFN 31
# p_type:       PT_LOAD 1, PT_DYNAMIC 2, PT_PHDR 6
# d_tag:        DT_NEEDED 1, DT_PLTRELSZ 2, DT_HASH 4, DT_STRTAB 5, DT_SYMTAB 6,
#               DT_RELA 7, DT_RELASZ 8, DT_JMPREL 23, DT_RUNPATH 29
# r_type:       R_RISCV_64 2, R_RISCV_RELATIVE 3, R_RISCV_JUMP_SLOT 5

# =================================================================== 1. start
_start:
    la t0, entry_sp
    sd sp, 0(t0)                # keep the original sp: the program gets it back
    ld t1, 0(sp)                # argc
    slli t1, t1, 3
    add t1, sp, t1
    addi t1, t1, 16             # skip argc, argv[0..argc-1] and argv's 0: envp
skip_env:
    ld t2, 0(t1)
    addi t1, t1, 8
    bnez t2, skip_env           # t1 = the auxiliary vector

    li s1, 0                    # AT_PHDR
    li s2, 0                    # AT_PHNUM
    li s3, 0                    # AT_ENTRY
    li s4, 0                    # AT_EXECFN
auxv:
    ld t2, 0(t1)                # type
    ld t3, 8(t1)                # value
    addi t1, t1, 16
    beqz t2, auxv_done          # AT_NULL ends it
    li t4, 3
    bne t2, t4, 1f
    mv s1, t3
1:  li t4, 5
    bne t2, t4, 2f
    mv s2, t3
2:  li t4, 9
    bne t2, t4, 3f
    mv s3, t3
3:  li t4, 31
    bne t2, t4, auxv
    mv s4, t3
    j auxv
auxv_done:
    la t0, at_entry
    sd s3, 0(t0)
    bnez s4, 4f                 # no AT_EXECFN: call the program "" (its $ORIGIN is then ".")
    la s4, empty
4:

# ============================================ 2. the executable is object 0
# Its program headers are in memory at AT_PHDR. The load bias is AT_PHDR minus
# PT_PHDR's p_vaddr (0 for Sable's executables, which are ET_EXEC at 0x10000).
# A program header is 56 bytes: p_type 0, p_flags 4, p_offset 8, p_vaddr 16,
# p_paddr 24, p_filesz 32, p_memsz 40, p_align 48.
    li s5, 0                    # base
    li s6, 0                    # p_vaddr of PT_DYNAMIC
    mv t0, s1
    mv t1, s2
exe_phdrs:
    beqz t1, exe_phdrs_done
    lwu t2, 0(t0)
    li t3, 6
    bne t2, t3, 1f
    ld t4, 16(t0)
    sub s5, s1, t4              # PT_PHDR: base = AT_PHDR - p_vaddr
1:  li t3, 2
    bne t2, t3, 2f
    ld s6, 16(t0)               # PT_DYNAMIC
2:  addi t0, t0, 56
    addi t1, t1, -1
    j exe_phdrs
exe_phdrs_done:
    bnez s6, 3f
    la a0, msg_static
    li a1, 0
    j fail
3:  la a0, objtab
    mv a1, s5
    add a2, s5, s6              # run-time address of the executable's .dynamic
    mv a3, s4                   # its name and its path are both AT_EXECFN
    mv a4, s4
    call set_object
    la t0, nobjs
    li t1, 1
    sd t1, 0(t0)

# ======================================= 3. load the DT_NEEDED, breadth first
# s7 = index of the object whose DT_NEEDED entries are being loaded. The list
# grows behind it, so each new object's own DT_NEEDED come later, in order.
    li s7, 0
bfs:
    la t0, nobjs
    ld t0, 0(t0)
    bge s7, t0, relocate_all
    la s8, objtab
    slli t1, s7, 6
    add s8, s8, t1              # s8 = its record
    ld s9, 8(s8)                # s9 walks its .dynamic, 16 bytes an entry
bfs_dyn:
    ld t0, 0(s9)                # d_tag
    beqz t0, bfs_next           # DT_NULL
    li t1, 1
    bne t0, t1, 1f
    ld t1, 8(s9)                # DT_NEEDED: d_val is an offset into its string table
    ld t2, 16(s8)
    add a0, t2, t1
    mv a1, s8
    call need
1:  addi s9, s9, 16
    j bfs_dyn
bfs_next:
    addi s7, s7, 1
    j bfs

# =========================================================== 4. relocation
relocate_all:
    li s7, 0
reloc_obj:
    la t0, nobjs
    ld t0, 0(t0)
    bge s7, t0, start_program
    la s8, objtab
    slli t1, s7, 6
    add s8, s8, t1
    ld a0, 8(s8)
    li a1, 7                    # DT_RELA
    call dyn_get
    mv s9, a0
    ld a0, 8(s8)
    li a1, 8                    # DT_RELASZ
    call dyn_get
    mv a2, a0
    mv a0, s8
    mv a1, s9
    call relocate
    ld a0, 8(s8)
    li a1, 23                   # DT_JMPREL
    call dyn_get
    mv s9, a0
    ld a0, 8(s8)
    li a1, 2                    # DT_PLTRELSZ
    call dyn_get
    mv a2, a0
    mv a0, s8
    mv a1, s9
    call relocate
    addi s7, s7, 1
    j reloc_obj

# ===================================================== 5. start the program
# The stack is exactly as the kernel left it for the program. a0 = 0 says
# "no function to register with atexit" (the ELF ABI); crt0.s ignores it.
start_program:
    la t0, at_entry
    ld t0, 0(t0)
    la t1, entry_sp
    ld sp, 0(t1)
    li a0, 0
    li ra, 0
    jalr zero, 0(t0)

# ============================================================== the routines

# set_object(a0 = record, a1 = base, a2 = dynamic, a3 = name, a4 = path):
# fill in a record, reading the addresses of the tables from .dynamic.
# DT_RUNPATH is an offset into DT_STRTAB, which may come later: keep it in t5.
set_object:
    sd a1, 0(a0)
    sd a2, 8(a0)
    sd zero, 16(a0)
    sd zero, 24(a0)
    sd zero, 32(a0)
    sd zero, 40(a0)
    sd a3, 48(a0)
    sd a4, 56(a0)
    li t5, -1                   # DT_RUNPATH's offset, -1 if none
1:  ld t0, 0(a2)
    ld t1, 8(a2)
    addi a2, a2, 16
    beqz t0, 6f
    add t2, a1, t1              # base + d_ptr
    li t3, 5
    bne t0, t3, 2f
    sd t2, 16(a0)               # DT_STRTAB
2:  li t3, 6
    bne t0, t3, 3f
    sd t2, 24(a0)               # DT_SYMTAB
3:  li t3, 4
    bne t0, t3, 4f
    sd t2, 32(a0)               # DT_HASH
4:  li t3, 29
    bne t0, t3, 1b
    mv t5, t1                   # DT_RUNPATH
    j 1b
6:  bltz t5, 7f
    ld t0, 16(a0)
    add t0, t0, t5
    sd t0, 40(a0)
7:  ret

# dyn_get(a0 = dynamic, a1 = tag) -> a0 = d_val of the first entry with that tag, or 0
dyn_get:
1:  ld t0, 0(a0)
    beqz t0, 2f
    beq t0, a1, 3f
    addi a0, a0, 16
    j 1b
2:  li a0, 0
    ret
3:  ld a0, 8(a0)
    ret

# need(a0 = name, a1 = the record of the object that needs it):
# load the shared object `name` unless it is in the list already.
need:
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s1, 48(sp)
    sd s2, 40(sp)
    sd s3, 32(sp)
    sd s4, 24(sp)
    sd s5, 16(sp)
    sd s6, 8(sp)
    mv s1, a0                   # name
    mv s2, a1                   # requester

    # --- loaded already? (compare with the names the objects were asked for by)
    la s3, objtab
    la t0, nobjs
    ld s4, 0(t0)
1:  beqz s4, 2f
    mv a0, s1
    ld a1, 48(s3)
    call strcmp
    beqz a0, need_done
    addi s3, s3, 64
    addi s4, s4, -1
    j 1b
2:  la t0, nobjs                # s3 = the next free record
    ld t0, 0(t0)
    li t1, 64
    blt t0, t1, 3f
    la a0, msg_toomany
    li a1, 0
    j fail
3:  la s4, paths                # s4 = its path buffer, 512 bytes
    slli t0, t0, 9
    add s4, s4, t0

    # --- try each directory of the requester's DT_RUNPATH in turn
    ld s5, 40(s2)               # the runpath string, or 0
    beqz s5, need_notfound
try_dir:
    mv a0, s4
    mv a1, s5
    ld a2, 56(s2)               # the requester's path, for $ORIGIN
    mv a3, s1
    call make_path              # s4 = "<dir>/<name>"; a0 = the end of this directory in the runpath
    mv s5, a0
    li a0, -100                 # AT_FDCWD: a relative path is from the current directory
    mv a1, s4
    li a2, 0x80000              # O_RDONLY | O_CLOEXEC
    li a3, 0
    li a7, 56                   # openat
    ecall
    bgez a0, need_open
    lbu t0, 0(s5)
    beqz t0, need_notfound      # that was the last directory
    addi s5, s5, 1              # skip the ':'
    j try_dir
need_notfound:
    la a0, msg_cannot_open
    mv a1, s1
    j fail
need_open:
    mv s6, a0                   # fd
    mv a1, s1
    call map_object             # a0 = base, a1 = its .dynamic
    mv s5, a0
    mv s2, a1
    mv a0, s6
    li a7, 57                   # close: the mappings stay
    ecall
    mv a0, s3
    mv a1, s5
    mv a2, s2
    mv a3, s1
    mv a4, s4
    call set_object
    la t0, nobjs                # append it to the list
    ld t1, 0(t0)
    addi t1, t1, 1
    sd t1, 0(t0)
need_done:
    ld s6, 8(sp)
    ld s5, 16(sp)
    ld s4, 24(sp)
    ld s3, 32(sp)
    ld s2, 40(sp)
    ld s1, 48(sp)
    ld ra, 56(sp)
    addi sp, sp, 64
    ret

# make_path(a0 = buffer (512 bytes), a1 = a directory in a runpath (ends at ':' or NUL),
#           a2 = the requester's path, a3 = the name) -> a0 = where the directory ends
# Writes "<directory>/<name>" with $ORIGIN replaced by the requester's directory
# (its path up to the last '/', or "." if there is none). An empty directory is ".".
make_path:
    mv t0, a0                   # where to write
    addi t6, a0, 510            # the last byte a character may go to (one more for the NUL)
    mv t1, a1                   # where to read
mp_dir:
    lbu t2, 0(t1)
    beqz t2, mp_dir_end
    li t3, 58                   # ':'
    beq t2, t3, mp_dir_end
    li t3, 36                   # '$'
    bne t2, t3, mp_plain
    # does "ORIGIN" follow the '$'?
    la t4, str_origin
    addi t5, t1, 1
1:  lbu t3, 0(t4)
    beqz t3, mp_origin          # all of "ORIGIN" matched
    lbu a5, 0(t5)
    bne a5, t3, mp_plain
    addi t4, t4, 1
    addi t5, t5, 1
    j 1b
mp_origin:
    mv t1, t5                   # continue after "$ORIGIN"
    li t4, 0                    # t4 = the last '/' in the requester's path
    mv t5, a2
2:  lbu t3, 0(t5)
    beqz t3, 3f
    li a5, 47                   # '/'
    bne t3, a5, 4f
    mv t4, t5
4:  addi t5, t5, 1
    j 2b
3:  bnez t4, 5f
    li t3, 46                   # no '/': the current directory
    bgt t0, t6, mp_long
    sb t3, 0(t0)
    addi t0, t0, 1
    j mp_dir
5:  mv t5, a2                   # copy the path up to (not including) its last '/'
6:  beq t5, t4, mp_dir
    lbu t3, 0(t5)
    bgt t0, t6, mp_long
    sb t3, 0(t0)
    addi t0, t0, 1
    addi t5, t5, 1
    j 6b
mp_plain:
    bgt t0, t6, mp_long
    sb t2, 0(t0)
    addi t0, t0, 1
    addi t1, t1, 1
    j mp_dir
mp_dir_end:
    bne t1, a1, 7f              # an empty entry is the current directory (not an empty
                                # $ORIGIN: the requester's directory is "/" for "/h")
    li t3, 46
    sb t3, 0(t0)
    addi t0, t0, 1
7:  li t3, 47                   # '/'
    bgt t0, t6, mp_long
    sb t3, 0(t0)
    addi t0, t0, 1
8:  lbu t3, 0(a3)               # the name
    beqz t3, 9f
    bgt t0, t6, mp_long
    sb t3, 0(t0)
    addi t0, t0, 1
    addi a3, a3, 1
    j 8b
9:  sb zero, 0(t0)
    mv a0, t1
    ret
mp_long:
    la a0, msg_long
    mv a1, a3
    j fail

# map_object(a0 = fd, a1 = name) -> a0 = base, a1 = run-time address of its .dynamic
# Reads the ELF header and the program headers, reserves address space for all
# of the PT_LOAD segments at once (so that the kernel picks a place where they
# all fit, at the distances the linker gave them), then maps each one there.
map_object:
    addi sp, sp, -80
    sd ra, 72(sp)
    sd s1, 64(sp)
    sd s2, 56(sp)
    sd s3, 48(sp)
    sd s4, 40(sp)
    sd s5, 32(sp)
    sd s6, 24(sp)
    sd s7, 16(sp)
    sd s8, 8(sp)
    mv s1, a0                   # fd
    mv s2, a1                   # name
    la s3, ehbuf                # the first 1024 bytes of the file
    mv a1, s3
    li a2, 1024
    li a3, 0
    li a7, 67                   # pread64(fd, ehbuf, 1024, 0)
    ecall
    li t0, 64
    blt a0, t0, not_so          # shorter than an ELF header (or an error)
    mv s4, a0                   # bytes read
    # e_ident: 7f 'E' 'L' 'F', ELFCLASS64 (2), ELFDATA2LSB (1)
    lwu t0, 0(s3)
    li t1, 0x464c457f
    bne t0, t1, not_so
    lbu t0, 4(s3)
    li t1, 2
    bne t0, t1, not_so
    lbu t0, 5(s3)
    li t1, 1
    bne t0, t1, not_so
    lhu t0, 16(s3)              # e_type: ET_DYN
    li t1, 3
    bne t0, t1, not_so
    lhu t0, 18(s3)              # e_machine: EM_RISCV
    li t1, 243
    bne t0, t1, not_so
    lhu t0, 54(s3)              # e_phentsize
    li t1, 56
    bne t0, t1, not_so
    ld t0, 32(s3)               # e_phoff
    lhu s6, 56(s3)              # s6 = e_phnum
    li t1, 56
    mul t1, t1, s6
    add t1, t1, t0
    bgtu t1, s4, not_so         # the program headers must be in what was read
    add s5, s3, t0              # s5 = the program headers

    # --- the extent of the PT_LOAD segments, in whole pages: [t3, t4)
    li t3, -1
    li t4, 0
    mv t0, s5
    mv t1, s6
1:  beqz t1, 3f
    lwu t2, 0(t0)
    li a5, 1
    bne t2, a5, 2f
    ld a5, 16(t0)               # p_vaddr
    li a6, -4096
    and a6, a5, a6              # rounded down to a page
    bgeu a6, t3, 4f
    mv t3, a6
4:  ld a6, 40(t0)               # p_memsz
    add a5, a5, a6
    li a6, 4095
    add a5, a5, a6
    li a6, -4096
    and a5, a5, a6              # end, rounded up to a page
    bleu a5, t4, 2f
    mv t4, a5
2:  addi t0, t0, 56
    addi t1, t1, -1
    j 1b
3:  bgeu t3, t4, not_so         # no PT_LOAD at all
    mv s7, t3                   # lowest page
    li a0, 0
    sub a1, t4, t3
    li a2, 0                    # PROT_NONE
    li a3, 0x22                 # MAP_PRIVATE | MAP_ANONYMOUS
    li a4, -1
    li a5, 0
    li a7, 222                  # mmap: reserve the whole range
    ecall
    li t0, -4096
    bgeu a0, t0, map_failed
    sub s7, a0, s7              # s7 = base = where it went - the lowest p_vaddr page

    # --- map each PT_LOAD over the reservation, and find PT_DYNAMIC
    li s4, 0                    # run-time address of .dynamic
    mv s8, s5
5:  beqz s6, 7f
    lwu t2, 0(s8)
    li t0, 1
    bne t2, t0, 6f
    mv a0, s8
    mv a1, s7
    mv a2, s1
    call map_segment
    j 8f
6:  li t0, 2
    bne t2, t0, 8f
    ld s4, 16(s8)
    add s4, s4, s7
8:  addi s8, s8, 56
    addi s6, s6, -1
    j 5b
7:  beqz s4, not_so             # a shared object must have a .dynamic
    mv a0, s7
    mv a1, s4
    ld s8, 8(sp)
    ld s7, 16(sp)
    ld s6, 24(sp)
    ld s5, 32(sp)
    ld s4, 40(sp)
    ld s3, 48(sp)
    ld s2, 56(sp)
    ld s1, 64(sp)
    ld ra, 72(sp)
    addi sp, sp, 80
    ret
not_so:
    mv a0, s2
    la a1, msg_not_so
    j fail
map_failed:
    mv a0, s2
    la a1, msg_map
    j fail

# map_segment(a0 = program header, a1 = base, a2 = fd)
# The file's bytes [p_offset, p_offset + p_filesz) go to base + p_vaddr; mmap
# works in whole pages, so the mapping starts at the page boundary below, from
# the same distance below p_offset (the linker made p_offset = p_vaddr modulo
# the page size). Past p_filesz up to p_memsz is .bss, which must read as 0:
# the rest of the last file page is cleared by hand (it holds whatever follows
# in the file), and whole pages after it are mapped anonymous (zero) memory.
map_segment:
    ld t0, 16(a0)               # p_vaddr
    ld t1, 8(a0)                # p_offset
    ld t2, 32(a0)               # p_filesz
    ld t3, 40(a0)               # p_memsz
    lwu t4, 4(a0)               # p_flags: PF_X 1, PF_W 2, PF_R 4
    li t5, 0                    # -> prot: PROT_READ 1, PROT_WRITE 2, PROT_EXEC 4
    andi t6, t4, 4
    beqz t6, 1f
    ori t5, t5, 1
1:  andi t6, t4, 2
    beqz t6, 2f
    ori t5, t5, 2
2:  andi t6, t4, 1
    beqz t6, 3f
    ori t5, t5, 4
3:  mv a6, a1                   # base
    mv a7, t3
    mv t3, a2                   # fd
    slli t6, t0, 52             # the segment's offset within its first page:
    srli t6, t6, 52             # the low 12 bits (andi takes only -2048..2047)
    add t4, a6, t0
    sub t4, t4, t6              # where the mapping starts
    add a1, t2, t6              # its length
    beqz a1, 4f                 # nothing from the file
    addi sp, sp, -64
    sd ra, 56(sp)
    sd t0, 48(sp)
    sd t2, 40(sp)
    sd t5, 32(sp)
    sd a6, 24(sp)
    sd a7, 16(sp)
    mv a0, t4
    mv a2, t5
    li a3, 0x12                 # MAP_PRIVATE | MAP_FIXED
    mv a4, t3
    sub a5, t1, t6
    li a7, 222                  # mmap(start, length, prot, flags, fd, p_offset - page offset)
    ecall
    ld ra, 56(sp)
    ld t0, 48(sp)
    ld t2, 40(sp)
    ld t5, 32(sp)
    ld a6, 24(sp)
    ld a7, 16(sp)
    addi sp, sp, 64
    li t1, -4096
    bgeu a0, t1, map_failed_seg
4:  bleu a7, t2, 9f             # no .bss
    add t0, a6, t0              # run-time p_vaddr
    add t1, t0, t2              # the .bss starts here
    add t2, t0, a7              # and ends here
    li t3, 4095
    add t3, t1, t3
    li t4, -4096
    and t3, t3, t4              # the next page boundary
    andi t4, t5, 2
    beqz t4, 6f                 # a .bss in a read-only segment cannot be cleared: leave it
5:  bgeu t1, t3, 6f             # clear up to the page boundary (or the end)
    bgeu t1, t2, 6f
    sb zero, 0(t1)
    addi t1, t1, 1
    j 5b
6:  bleu t2, t3, 9f             # whole pages beyond: anonymous memory, which is zero
    mv a0, t3
    sub a1, t2, t3
    mv a2, t5
    li a3, 0x32                 # MAP_PRIVATE | MAP_FIXED | MAP_ANONYMOUS
    li a4, -1
    li a5, 0
    li a7, 222
    ecall
    li t1, -4096
    bgeu a0, t1, map_failed_seg
9:  ret
map_failed_seg:
    la a0, msg_map_seg
    li a1, 0
    j fail

# relocate(a0 = record, a1 = first Elf64_Rela, a2 = size in bytes)
# An Elf64_Rela is r_offset (8), r_info (8: symbol index << 32 | type), r_addend (8).
relocate:
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s1, 48(sp)
    sd s2, 40(sp)
    sd s3, 32(sp)
    sd s4, 24(sp)
    sd s5, 16(sp)
    mv s1, a0
    ld t0, 0(s1)
    add s2, t0, a1              # the table's run-time address
    add s3, s2, a2              # its end
    beqz a1, reloc_done         # no such table
reloc_next:
    bgeu s2, s3, reloc_done
    ld t0, 0(s2)                # r_offset
    ld t1, 8(s2)                # r_info
    ld s5, 16(s2)               # r_addend
    ld t2, 0(s1)
    add s4, t2, t0              # s4 = the place: base + r_offset
    slli t3, t1, 32
    srli t3, t3, 32             # type
    srli t1, t1, 32             # symbol index
    beqz t3, reloc_skip         # R_RISCV_NONE
    li t4, 3
    bne t3, t4, 1f
    add t0, t2, s5              # R_RISCV_RELATIVE: base + addend
    j reloc_store
1:  li t4, 2
    beq t3, t4, 2f
    li t4, 5
    beq t3, t4, 2f
    ld a0, 48(s1)
    la a1, msg_reloc
    j fail
2:  li t0, 0                    # R_RISCV_64, R_RISCV_JUMP_SLOT: S + addend
    beqz t1, 3f                 # symbol 0 is no symbol: S = 0
    li t4, 24                   # the symbol's name: symtab[index].st_name in strtab
    mul t4, t4, t1
    ld t5, 24(s1)
    add t5, t5, t4
    lwu t4, 0(t5)
    ld t5, 16(s1)
    add a0, t5, t4
    call lookup
    mv t0, a0
3:  add t0, t0, s5
reloc_store:
    sd t0, 0(s4)
reloc_skip:
    addi s2, s2, 24
    j reloc_next
reloc_done:
    ld s5, 16(sp)
    ld s4, 24(sp)
    ld s3, 32(sp)
    ld s2, 40(sp)
    ld s1, 48(sp)
    ld ra, 56(sp)
    addi sp, sp, 64
    ret

# lookup(a0 = name) -> a0 = the run-time address of the first definition of
# `name` in list order (the executable, then the libraries breadth first).
# DT_HASH: nbucket, nchain, bucket[nbucket], chain[nchain], all 32-bit. The
# symbols whose hash is h mod nbucket are bucket[h mod nbucket], then chain[]
# of that, and so on until 0. An undefined symbol (st_shndx 0) is skipped.
lookup:
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s1, 48(sp)
    sd s2, 40(sp)
    sd s3, 32(sp)
    sd s4, 24(sp)
    sd s5, 16(sp)
    sd s6, 8(sp)
    mv s1, a0
    call elf_hash
    mv s2, a0                   # s2 = hash
    la s3, objtab               # s3 = record
    la t0, nobjs
    ld s4, 0(t0)                # s4 = records left
lk_obj:
    beqz s4, lk_undefined
    ld s5, 32(s3)               # DT_HASH
    beqz s5, lk_next_obj
    lwu t0, 0(s5)               # nbucket
    remu t1, s2, t0
    slli t1, t1, 2
    add t1, s5, t1
    lwu s6, 8(t1)               # s6 = bucket[hash mod nbucket]: a symbol index
lk_chain:
    beqz s6, lk_next_obj
    li t0, 24
    mul t0, t0, s6
    ld t1, 24(s3)
    add t1, t1, t0              # its Elf64_Sym: st_name 0, st_info 4, st_other 5,
    lhu t2, 6(t1)               # st_shndx 6, st_value 8, st_size 16
    beqz t2, lk_next_sym        # undefined here
    lwu t2, 0(t1)
    ld t3, 16(s3)
    add a0, t3, t2
    mv a1, s1
    call strcmp
    bnez a0, lk_next_sym
    li t0, 24                   # found: base + st_value
    mul t0, t0, s6
    ld t1, 24(s3)
    add t1, t1, t0
    ld a0, 8(t1)
    ld t0, 0(s3)
    add a0, a0, t0
    ld s6, 8(sp)
    ld s5, 16(sp)
    ld s4, 24(sp)
    ld s3, 32(sp)
    ld s2, 40(sp)
    ld s1, 48(sp)
    ld ra, 56(sp)
    addi sp, sp, 64
    ret
lk_next_sym:
    lwu t0, 0(s5)               # chain[] follows the nbucket buckets
    slli t0, t0, 2
    add t0, s5, t0
    slli t1, s6, 2
    add t0, t0, t1
    lwu s6, 8(t0)
    j lk_chain
lk_next_obj:
    addi s3, s3, 64
    addi s4, s4, -1
    j lk_obj
lk_undefined:
    la a0, msg_undefined
    mv a1, s1
    j fail

# elf_hash(a0 = name) -> a0: the SysV hash, in 32-bit arithmetic
#     h = (h << 4) + c;  g = h & 0xf0000000;  h ^= g >> 24;  h &= ~g
elf_hash:
    li a1, 0
    li t3, 0xf0000000
1:  lbu t0, 0(a0)
    beqz t0, 2f
    slli a1, a1, 4
    add a1, a1, t0
    slli a1, a1, 32             # keep 32 bits
    srli a1, a1, 32
    and t1, a1, t3
    srli t2, t1, 24
    xor a1, a1, t2
    not t1, t1
    and a1, a1, t1
    addi a0, a0, 1
    j 1b
2:  mv a0, a1
    ret

# strcmp(a0, a1) -> a0 = 0 if the two strings are equal
strcmp:
1:  lbu t0, 0(a0)
    lbu t1, 0(a1)
    bne t0, t1, 2f
    beqz t0, 3f
    addi a0, a0, 1
    addi a1, a1, 1
    j 1b
2:  li a0, 1
    ret
3:  li a0, 0
    ret

# fail(a0, a1): write "ld-sable: " a0 a1 "\n" to standard error (either may be 0)
# as one line, and exit with 127. Does not return.
fail:
    mv s1, a0
    mv s2, a1
    la t0, msgbuf
    addi t6, t0, 500            # leave room for the newline
    la a0, msg_prefix
    call fail_copy
    mv a0, s1
    call fail_copy
    mv a0, s2
    call fail_copy
    li t1, 10
    sb t1, 0(t0)
    addi t0, t0, 1
    la a1, msgbuf
    sub a2, t0, a1
    li a0, 2
    li a7, 64                   # write(2, msgbuf, length)
    ecall
    li a0, 127
    li a7, 94                   # exit_group(127)
    ecall
fail_copy:                      # append the string a0 (if not 0) at t0, up to t6
    beqz a0, 2f
1:  lbu t1, 0(a0)
    beqz t1, 2f
    bgeu t0, t6, 2f
    sb t1, 0(t0)
    addi t0, t0, 1
    addi a0, a0, 1
    j 1b
2:  ret

# ================================================================ data
    .section .rodata
msg_prefix:      .asciz "ld-sable: "
msg_cannot_open: .asciz "cannot open "
msg_undefined:   .asciz "undefined symbol: "
msg_not_so:      .asciz ": not a RISC-V shared object"
msg_map:         .asciz ": cannot map"
msg_map_seg:     .asciz "cannot map a segment"
msg_reloc:       .asciz ": unsupported relocation type"
msg_static:      .asciz "the program has no PT_DYNAMIC"
msg_toomany:     .asciz "too many shared objects"
msg_long:        .asciz "path too long for "
str_origin:      .asciz "ORIGIN"
empty:           .asciz ""

    .bss
    .p2align 3
entry_sp:   .zero 8             # sp on entry: argc
at_entry:   .zero 8             # the program's entry point
nobjs:      .zero 8             # number of records in use
objtab:     .zero 4096          # 64 records of 64 bytes
ehbuf:      .zero 1024          # ELF header and program headers of the file being loaded
msgbuf:     .zero 512           # the error line
paths:      .zero 32768         # 64 paths of 512 bytes
