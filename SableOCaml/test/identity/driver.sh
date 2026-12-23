#!/bin/bash
# The driver, the interpreter, the toolchains and sableas against Python
# (a development check, like compare.sh, which runs it at the end).
#
#   test/identity/driver.sh [SABLE_DIR]      (default: ../Sable next to SableOCaml)
#
# Each case runs `python3 -m sable ARGS` and `sablec ARGS` (or sable.asm and
# sableas) in a copy of the same directory (at the same path, one after the
# other), with the same stdin, and compares the behaviour: the exit code,
# standard output (a program's output, the interpreter's, a diagnostic) and
# standard error. Standard error is compared whole, except where Python
# prints a traceback or argparse its usage (the usage lists options sablec
# does not have): there only its last line. "sablec:" and "sableas:" are
# read as "sable:" and "sable.asm:".
#
# The ports need not write the same assembly as Python, so what depends on
# it is compared for information only, counted but never failing: the files
# written (assembly, executables), and with --dump or --stats the dumps on
# standard output and, when the compiler succeeds, the stats on standard
# error. The Quad JSON of --emit-quad is the front end's output, not
# assembly: it must be the same JSON value as Python's (a failure if not).
# A case whose point is a value (an immediate, an offset, an encoding) has a
# --run (or, for Quad JSON, --interp) twin, so a wrong value fails; the
# accepted sableas reproducers are linked by both assemblers, wrapped so that
# _start calls them, prints the registers they return with and exits with
# rax / x0, and run (asmrun).
#
# Covered: the fuzzer's regression cases, a unit as the source (without
# -c), -c, --emit-quad, --interp (output, exit code, faults, deep
# recursion), --toolchain gnu executables,
# RISC-V --dump with --stats, --skip and --list-passes, running the programs
# (--run) on the three targets (exit codes, a signal, input), bad command
# lines and files, Quad
# JSON written by hand (cases/json), and
# malformed assembly and command lines for sableas. IDENTITY_SLOW=1 adds the
# --run timeout (a minute on each side).
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
sable=$(cd "${1:-$here/../Sable}" && pwd)
sablec=${SABLEC:-$here/_build/default/bin/sablec.exe}
sableas=${SABLEAS:-$here/_build/default/bin/sableas.exe}
cases=$here/test/identity/cases
ex=$here/examples
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ok=0; bad=0; n=0; info=0
all=quad,ssa,opt,dessa,asm,alloc,peep,sched

# check MODE DIR STDIN WHO ARGS...: WHO is sable or asm; MODE full, last or
# code (standard error: whole, its last line, or not at all: a Python
# exception whose name OCaml cannot give); DIR is copied for each side.
check() {
  local mode=$1 dir=$2 input=$3 who=$4; shift 4
  n=$((n+1))
  local w="$tmp/c$n"
  # both in the same directory, one after the other: an absolute path
  # (PT_INTERP of --dynamic) is the same for both
  mkdir -p "$w/run"; cp -r "$dir"/. "$w/run/"
  if [ "$who" = sable ]; then
    (cd "$w/run" && PYTHONPATH="$sable" timeout 300 python3 -m sable "$@" <"$input" >../py.out 2>../py.err; echo $? >../py.rc)
  else
    (cd "$w/run" && PYTHONPATH="$sable" timeout 300 python3 -m sable.asm "$@" <"$input" >../py.out 2>../py.err; echo $? >../py.rc)
  fi
  mv "$w/run" "$w/py"; mkdir -p "$w/run"; cp -r "$dir"/. "$w/run/"
  if [ "$who" = sable ]; then
    (cd "$w/run" && timeout 300 "$sablec" "$@" <"$input" >../ml.out 2>../ml.err; echo $? >../ml.rc)
    sed -i 's/^sablec: /sable: /' "$w/ml.err"
  else
    (cd "$w/run" && timeout 300 "$sableas" "$@" <"$input" >../ml.out 2>../ml.err; echo $? >../ml.rc)
    sed -i 's/^sableas: /sable.asm: /; s/^usage: sableas /usage: sable.asm /' "$w/ml.err" "$w/ml.out"
  fi
  mv "$w/run" "$w/ml"
  # with --dump or --stats, stdout and (on success) stderr show the code
  local listing=0
  case " $* " in *" --dump "*|*" --stats "*) listing=1 ;; esac
  local why="" differs=""
  cmp -s "$w/py.rc" "$w/ml.rc" || why="$why exit($(cat "$w/py.rc")/$(cat "$w/ml.rc"))"
  if cmp -s "$w/py.out" "$w/ml.out"; then :
  elif [ $listing = 1 ]; then differs="$differs stdout"
  else why="$why stdout"
  fi
  local errs=same
  if [ "$mode" = full ]; then
    cmp -s "$w/py.err" "$w/ml.err" || errs=differ
  elif [ "$mode" = last ]; then
    [ "$(tail -n 1 "$w/py.err")" = "$(tail -n 1 "$w/ml.err")" ] || errs=differ
  fi
  if [ $errs = differ ]; then
    if [ $listing = 1 ] && [ "$(cat "$w/py.rc")" = 0 ]; then differs="$differs stats"; else why="$why stderr"; fi
  fi
  rm -rf "$w/py/__pycache__"
  # --emit-quad FILE: the same JSON value
  local a prev="" q=""
  for a in "$@"; do [ "$prev" = --emit-quad ] && q=$a; prev=$a; done
  if [ -n "$q" ] && [ -f "$w/py/$q" ]; then
    python3 -c 'import json, sys; sys.exit(json.load(open(sys.argv[1])) != json.load(open(sys.argv[2])))' \
      "$w/py/$q" "$w/ml/$q" 2>/dev/null || why="$why quad-json"
  fi
  diff -rq "$w/py" "$w/ml" >/dev/null 2>&1 || differs="$differs files"
  [ -n "$differs" ] && info=$((info+1))
  if [ -z "$why" ]; then ok=$((ok+1))
  else
    bad=$((bad+1)); echo "DIFFER ($who${why}): $* [in $(basename "$dir")]"
    [ -n "${IDENTITY_VERBOSE:-}" ] && { diff "$w/py.out" "$w/ml.out" | head -5; diff "$w/py.err" "$w/ml.err" | head -5; }
  fi
  rm -rf "$w"
}

# asmrun TARGET FILE...: the files (in $d) linked by sable.asm and by sableas
# with a harness whose _start calls theirs (renamed body), writes the
# registers it returns with (rax rbx rcx rdx rsi rdi; x0-x3) to stdout and
# exits with the low byte of rax or x0 (the harness enters with rcx = the
# address after the call, for x11's push rcx ... ret, and x1 = a byte 0x5a
# on the stack, x2 = 0, for a8's ldrb); both executables run (stdin
# /dev/null, 10 s): Python's link must succeed, and the link's exit code, the
# program's stdout and exit code (or signal) must be the same.
asmrun() {
  local t=$1; shift
  n=$((n+1))
  local w="$tmp/r$n" f side
  mkdir -p "$w/src"
  for f in "$@"; do sed 's/\b_start\b/body/g' "$d/$f" > "$w/src/$f"; done
  if [ "$t" = x86_64 ]; then
    printf '    .text\n    .globl _start\n_start:\n    lea rcx, [rip+land]\n    call body\nland:\n%s\n    mov rsi, rsp\n    mov rdi, 1\n    mov rdx, 48\n    mov rax, 1\n    syscall\n    pop rdi\n    mov rax, 60\n    syscall\n' \
      "$(printf '    push %s\n' rdi rsi rdx rcx rbx rax)" > "$w/src/h.s"
  else
    printf '    .text\n    .globl _start\n_start:\n    sub sp, sp, #16\n    mov x9, #0x5a\n    str x9, [sp]\n    mov x1, sp\n    mov x2, #0\n    bl body\n    sub sp, sp, #32\n    stp x0, x1, [sp]\n    stp x2, x3, [sp, #16]\n    mov x1, sp\n    mov x0, #1\n    mov x2, #32\n    mov x8, #64\n    svc #0\n    ldr x0, [sp]\n    mov x8, #93\n    svc #0\n' > "$w/src/h.s"
  fi
  for side in py ml; do
    cp -r "$w/src" "$w/$side"
    if [ $side = py ]; then
      (cd "$w/$side" && PYTHONPATH="$sable" python3 -m sable.asm --target "$t" h.s "$@" -o out >/dev/null 2>&1; echo $? > ../$side.link)
    else
      (cd "$w/$side" && "$sableas" --target "$t" h.s "$@" -o out >/dev/null 2>&1; echo $? > ../$side.link)
    fi
    : > "$w/$side.out"; echo none > "$w/$side.rc"
    if [ -x "$w/$side/out" ]; then
      (cd "$w/$side" && timeout 10 "qemu-$t" ./out </dev/null >../$side.out 2>/dev/null; echo $? > ../$side.rc) 2>/dev/null
    fi
  done
  # the cases are ones Python accepts: a link that fails is a broken harness
  if [ "$(cat "$w/py.link")" = 0 ] && cmp -s "$w/py.link" "$w/ml.link" && cmp -s "$w/py.rc" "$w/ml.rc" &&
     cmp -s "$w/py.out" "$w/ml.out"; then
    ok=$((ok+1))
  else
    bad=$((bad+1))
    echo "DIFFER (asmrun: link $(cat "$w/py.link")/$(cat "$w/ml.link"), run $(cat "$w/py.rc")/$(cat "$w/ml.rc")): --target $t $*"
  fi
  [ -n "${IDENTITY_VERBOSE:-}" ] && echo "asmrun --target $t $*: link $(cat "$w/py.link"), run $(cat "$w/py.rc")"
  rm -rf "$w"
}

# a directory with only the given files
only() {  # NAME FILE...
  local d="$tmp/src_$1"; shift
  mkdir -p "$d"; cp "$@" "$d/"; echo "$d"
}

# --- a unit as the source, without -c: that unit alone (B1)
for u in shapes top; do
  check full "$ex/units" /dev/null sable "$u.pas" --dump $all --stats --emit-quad q.json
done
check full "$ex/units" /dev/null sable shapes.pas --target x86_64 --dump asm
# --- -c: a program without its units, a unit
check full "$ex/units" /dev/null sable rects.pas -c --dump $all --stats -o c.s
check full "$ex/units" /dev/null sable geometry.pas -c --emit-quad g.json

# --- --emit-quad bytes and --interp (output, exit code, stderr) for every example
for f in "$ex"/*.pas; do
  name=$(basename "$f" .pas)
  input=/dev/null; [ -f "$ex/$name.in" ] && input="$ex/$name.in"
  d=$(only "$name" "$f")
  check full "$d" /dev/null sable "$name.pas" -c --emit-quad "$name.json" -o "$name.s"
  check full "$d" "$input" sable "$name.pas" --interp
done
for name in callmany diamond qualified records rects; do
  check full "$ex/units" /dev/null sable "$name.pas" --interp --emit-quad q.json
done
# deep recursion (B2), a stack overflow (a fault), Read at the end of the input (C1)
for name in deeprec stkovf readeof; do
  check full "$cases" /dev/null sable "$name.pas" --interp
done
# offsets past 64 bits (lo × size of an array beyond 2^64): wrapped alike, at -O0 and -O, by the
# interpreter and the executable, and on the other machines
for cfg in -O0 -O; do
  check full "$cases" /dev/null sable hugeoffset.pas $cfg --interp
  check full "$cases" /dev/null sable hugeoffset.pas $cfg --dump quad,opt,alloc --stats -o h.s
  check full "$cases" /dev/null sable hugeoffset.pas $cfg --run
  for t in aarch64 x86_64; do
    check full "$cases" /dev/null sable hugeoffset.pas $cfg --target "$t" -o h.s
    check full "$cases" /dev/null sable hugeoffset.pas $cfg --target "$t" --run
  done
done
# rematerialisation at -O (Sable/doc/08-regalloc.md §12): constants of every width and
# addresses live across calls, at K max and K = 9, on the three machines
for k in 25 9; do
  check full "$cases" /dev/null sable remat.pas --k $k --dump alloc --stats -o r.s
  check full "$cases" /dev/null sable remat.pas --k $k --run
done
for t in aarch64 x86_64; do
  check full "$cases" /dev/null sable remat.pas --target "$t" --dump alloc --stats -o r.s
  check full "$cases" /dev/null sable remat.pas --target "$t" --k 9 --dump alloc --stats -o r.s
  check full "$cases" /dev/null sable remat.pas --target "$t" --run
  check full "$cases" /dev/null sable remat.pas --target "$t" --k 9 --run
done
# out of fuel: the output so far, then the message, exit 124
check full "$cases" /dev/null sable forever.pas --interp
# out of time under --run (60 s each side): IDENTITY_SLOW=1
if [ -n "${IDENTITY_SLOW:-}" ]; then
  check full "$cases" /dev/null sable forever.pas --run
fi
# the Quad IR read back
d=$(only quadback "$ex/gcd.pas")
(cd "$d" && "$sablec" gcd.pas -c --emit-quad gcd.json -o /dev/null)
check full "$d" /dev/null sable gcd.json --interp
check full "$d" /dev/null sable gcd.json --dump $all --stats
# Quad JSON written by hand (cases/json): calls with more or fewer arguments
# than parameters (Python's zip), immediates beyond 64 bits or with a
# fraction (Python's int, wrapped), an address minus -2^63 folded into an
# offset, a negative temp; each also interpreted and run at -O and -O0 (the
# value printed: zip_none, which reads an argument that was not passed, a
# register's leftover, is not run; addrfold_min's x is undefined, so
# addrfold_run defines it); then malformed files,
# where Python ends in a traceback (KeyError, ValueError) and we print the
# exception: the exit code only
for j in zip_extra zip_none zip_tail imm_2e70 imm_2e63 imm_below imm_fraction imm_1e30 imm_neg_fraction imm_neg_float addrfold_min; do
  check full "$cases/json" /dev/null sable "$j.json" --dump $all --stats
done
for j in zip_extra zip_tail imm_2e70 imm_2e63 imm_below imm_fraction imm_1e30 imm_neg_fraction imm_neg_float; do
  check full "$cases/json" /dev/null sable "$j.json" --interp
  check full "$cases/json" /dev/null sable "$j.json" --run
  check full "$cases/json" /dev/null sable "$j.json" -O0 --run
done
check full "$cases/json" /dev/null sable addrfold_min.json --run
for t in riscv64 aarch64; do
  check full "$cases/json" /dev/null sable addrfold_run.json --target $t --run
done
check full "$cases/json" /dev/null sable negative_temp.json -O0
check full "$cases/json" /dev/null sable negative_temp.json -O0 --run
check full "$cases/json" /dev/null sable negative_temp.json --run
for j in no_block no_entry bad_op bad_version; do
  check code "$cases/json" /dev/null sable "$j.json"
done
for j in no_main undefined; do
  check code "$cases/json" /dev/null sable "$j.json" --interp
done

# --- the fuzzer's regression cases (Sable/tests/fuzz/cases, doc/22-fuzz.md):
# diagnostics, or the assembly and the run
for f in "$sable"/tests/fuzz/cases/*.pas; do
  [ -e "$f" ] || continue
  check full "$sable/tests/fuzz/cases" /dev/null sable "$(basename "$f")" -o out.s
  check full "$sable/tests/fuzz/cases" /dev/null sable "$(basename "$f")" --run
  check full "$sable/tests/fuzz/cases" /dev/null sable "$(basename "$f")" -O0 --interp
done
# --- RISC-V --dump with --stats
for name in gcd queens quicksort sieve words list; do
  for cfg in -O -O0 "-O --regalloc naive" "-O --k 9"; do
    # shellcheck disable=SC2086
    check full "$(only "$name" "$ex/$name.pas")" /dev/null sable "$name.pas" $cfg --dump $all --stats
  done
done

# --- --toolchain gnu: one module (prog.s, B3) and with units (m<k>.s)
for name in gcd queens; do
  check full "$(only "$name" "$ex/$name.pas")" /dev/null sable "$name.pas" --toolchain gnu --exe "$name"
done
check full "$ex/units" /dev/null sable rects.pas --toolchain gnu --exe rects

# --- running: output, exit code, a signal (245), input, on the three targets
for target in riscv64 aarch64 x86_64; do
  for name in gcd divzero ranges readsum errors hanoi; do
    input=/dev/null; [ -f "$ex/$name.in" ] && input="$ex/$name.in"
    check full "$(only "$name" "$ex/$name.pas")" "$input" sable "$name.pas" --target $target --run
  done
  check full "$cases" /dev/null sable segv.pas --target $target --run
  check full "$cases" /dev/null sable readeof.pas --target $target --run
  check full "$ex/units" /dev/null sable rects.pas --target $target --run
done
check full "$ex/units" /dev/null sable rects.pas --dynamic --run
check full "$ex/units" /dev/null sable rects.pas --dynamic -rpath /opt/x --exe r
# a unit named Sablert with --dynamic (C4)
check full "$cases/rtunit" /dev/null sable usert.pas --dynamic --exe u
check full "$cases/rtunit" /dev/null sable usert.pas --run

# --- the command line and files: argparse's forms and messages, Python's exit codes
d=$(only args "$ex/gcd.pas")
mkdir -p "$d/sub"
printf 'program P;\nbegin\n  x := 1\nend.\n' > "$d/bad.pas"
printf 'program P;\nbegin\n  WriteLn(%s)\nend.\n' "$(printf '9%.0s' $(seq 4301))" > "$d/big.pas"
printf "program P;\nbegin\n  WriteLn(#%s)\nend.\n" "$(printf '7%.0s' $(seq 4400))" > "$d/bigchar.pas"
cp "$ex/gcd.pas" "$d/foo."; cp "$ex/gcd.pas" "$d/.hidden"
while IFS= read -r args; do
  case "$args" in "#"*|"") continue ;; esac
  eval "set -- $args"
  check last "$d" /dev/null sable "$@"
done <<'EOF'
# prefixes, attached values, --opt=value, int(), --
--reg naive --stat -ogcd2.s gcd.pas
-o=x.s --regalloc=naive gcd.pas
-cO0 gcd.pas
-Oc gcd.pas
-co x.s gcd.pas
--k 1_2 gcd.pas
--k ' 12 ' gcd.pas
--k +12 gcd.pas
--k=-3 gcd.pas
--k 0x10 gcd.pas
--k 1__2 gcd.pas
--k "it's" gcd.pas
--k 99999999999999999999999 gcd.pas
--dyn gcd.pas
--s gcd.pas
--v gcd.pas
--d x gcd.pas
--dynamic-l /x --dynamic gcd.pas --exe g
-r d --dynamic gcd.pas --exe g
-rpath=d --dynamic gcd.pas --exe g
-- -x
gcd.pas -- -y
-- gcd.pas
gcd.pas --
-- gcd.pas y
gcd.pas q.pas
-O -O0 gcd.pas
-O0 -O gcd.pas
-O -O gcd.pas
-c=1 gcd.pas
-c= gcd.pas
--run=1 gcd.pas
--run= gcd.pas
-o -x gcd.pas
-o -1 gcd.pas
-o - gcd.pas
-o -- gcd.pas
-Ofoo gcd.pas
-O0x gcd.pas
---x gcd.pas
"-x y" gcd.pas
-x
gcd.pas -
gcd.pas -1
-I
-Isub -I=sub gcd.pas
--target arm gcd.pas
--toolchain=x gcd.pas
--port 9000 gcd.pas
--port x gcd.pas
--emit gcd.pas
--emit-q q.json gcd.pas
--int gcd.pas
--interp=yes gcd.pas
--dump bogus gcd.pas
--skip bogus,licm gcd.pas
--skip licm,sched,inline gcd.pas
--sk dce gcd.pas
--list-passes
--list gcd.pas
--l
--dump ssa,bogus,zz gcd.pas
--k 8 gcd.pas
--k 26 gcd.pas
--target x86_64 --k 15 gcd.pas
--target aarch64 --toolchain sable gcd.pas
--target aarch64 --dynamic gcd.pas
--dynamic --toolchain gnu gcd.pas
-c --run gcd.pas
-c --exe x gcd.pas
-c --interp gcd.pas
# empty strings are no file
-o '' gcd.pas
--exe '' gcd.pas
--emit-quad '' gcd.pas
--dynamic --dynamic-linker '' --exe g gcd.pas
# no source, a missing one, a directory, bad programs
--run
missing.pas
sub
bad.pas
big.pas
bigchar.pas
--dump bogus missing.pas
# file names: pathlib's (foo. keeps its dot in Python 3.13), unwritable outputs
foo.
foo. --run
.hidden
.hidden --run
./gcd.pas -o .//sub//g.s
gcd.pas -o sub
gcd.pas -o nodir/x.s
gcd.pas --emit-quad nodir/q.json
gcd.pas --exe nodir/x
gcd.pas --exe sub
gcd.pas --dynamic --exe nodir/x
EOF

# --- sableas: malformed assembly, numbers beyond 64 bits, absurd directives, its command line
d="$tmp/src_asm"; mkdir -p "$d"
k=0
while IFS= read -r line; do
  case "$line" in "#"*|"") continue ;; esac
  k=$((k+1))
  printf '%b\n' "    .text\n    .globl _start\n_start:\n$line" > "$d/m$k.s"
done <<'EOF'
    add t0, t1
    add t0 t1 t2
    addi t0 a0 5
    addi t0, a0, 99999999999999999999999
    addi t0, a0, 0x7fffffffffffffffff
    addi t0, a0, -99999999999999999999999
    addi t0, a0, 4611686018427387903
    lui t0, 9223372036854775808
    li t0, 99999999999999999999999
    li t0
    slli t0, t0, 99999999999999999999
    ld t0, 99999999999999999999(t1)
    ld t0, (t1
    bgt t0, t1
    bgt zz, t1, x
    beqz t0
    jal
    mv q, r
    .align -1
    .align 99
    .align 64
    .align 17
    .balign 0
    .balign 3
    .balign 65536
    .zero -1
    .zero 99999999999999999999
    .zero 268435457
    .bss\n    .zero 1099511627776
    .bss\n    .zero 1099511627777
    .data\n    .byte 99999999999999999999999
    .data\n    .quad 0x1ffffffffffffffffff
    .data\n    .word sym
    .string "abc
    .section .foo
    .p2align
    .zero 010
    .zero 1.5
    .bogus
    frob t0
    fadd.d fa0, fa1, fa2, rtz
    fadd.d fa0, fa1, fa2, xyz
    fmv.d fa0, fa1, fa2
    fsqrt.d fa0, fa1, rup, rtz
    li t0, -0x10
    addi t0, t0, 2048
    add t0, t1, t2\v    add t0, t1, t9
    add t0, t1, t2\r    add q
    add t0, t1, t2\xc2\x85    add q
    j 1f
1:\n1:\n    j 1b\n    j 2f
x:\nx:
EOF
printf '\xff\n' > "$d/u1.s"; printf 'nop\n\xe2\x28\xa1\n' > "$d/u2.s"; printf 'nop\n\xe2\x82' > "$d/u3.s"
printf '    .text\n    .globl _start\n_start:\n    nop\n' > "$d/ok.s"
for f in "$d"/*.s; do
  check last "$d" /dev/null asm "$(basename "$f")" -o out
done
# AArch64 and x86-64 (--target): bad instructions, operands out of range,
# macros, branches that do not reach
start='    .text\n    .globl _start\n_start:\n'
printf "$start"'    add x0, x1, #4096\n' > "$d/a1.s"
printf "$start"'    and x0, x1, #5\n' > "$d/a2.s"
printf "$start"'    ldr x0, [x1, #3]\n    b nowhere\n' > "$d/a3.s"
printf "$start"'    .macro m a\n    mov x0, \\a\n' > "$d/a4.s"
printf "$start"'    cbz x0, 1f\n    .zero 1048576\n1:  ret\n' > "$d/a5.s"
printf "$start"'    mov x0, #0x12340000\n    movk x0, #1, lsl 48\n    orr x1, x2, #0xff00ff00ff00ff00\n    ret\n' > "$d/aok.s"
printf "$start"'    mov rax, [rbx+rsp*2]\n' > "$d/x1.s"
printf "$start"'    add eax, 4294967296\n' > "$d/x2.s"
printf "$start"'    jmp 1f\n    .zero 200\n1:  frob rax\n' > "$d/x3.s"
printf "$start"'    mov al, 300\n' > "$d/x4.s"
printf "$start"'    .p2align 3\n    lea rax, [rip+msg]\n' > "$d/x5.s"
printf "$start"'    imul rax, rbx, 5\n    call foo\n' > "$d/x6.s"
printf "$start"'    jmp 1f\n    .zero 100\n1:  mov rax, 60\n    xor edi, edi\n    syscall\n' > "$d/xok.s"
# the reproducers of a review: a tab and a space after the mnemonic, a .bss of
# 1 TiB, jumps across alignments, padding after data and of 88 bytes or more,
# byte moves, an AArch64 object of an odd size, what AArch64 must refuse
printf "$start"'    add\t rax, 1\n    .byte\t 1\n    ret\n' > "$d/x7.s"
printf "$start"'    ret\n    .bss\n    .zero 0x10000000000\n' > "$d/x8.s"
printf "$start"'    jne L1\n    .p2align 3\n    jb L1\n    je L1\n    jmp L0\nL0: je L1\n    .zero 115\n    jg L1\n    .p2align 4\nL1: ret\n' > "$d/x9.s"
printf "$start"'L1: .zero 127\n    jg L1\n    .zero 122\n    jmp L6\n    .p2align 3\n    je L1\n    .zero 105\n    jne L1\nL6: ret\n' > "$d/x10.s"
printf "$start"'    push rcx\n    .zero 0\n    .p2align 2\n    .ascii ""\n    .p2align 3\n    .byte\n    .p2align 9\n    nop\n    .p2align 8\n    mov al, 5\n    mov sil, 1\n    ret\n' > "$d/x11.s"
printf '    .text\n    .byte 1\n' > "$d/a6.s"
printf "$start"'    mov x0, #7\n    mov x8, #93\n    svc #0\n' > "$d/a7.s"
k=0
for insn in 'mov x0, #0x1ffffffffffffffff' 'and x0, x1, #0x10000000000000001' 'br' 'tst x0' \
           'add x0, x0, :lo12:foo, lsl #12' 'sub x0, x0, :lo12:foo' 'cset x0, al' 'ldur x0, [x1, x2]' \
           'ldur x0, [x1], #8' 'ldr x0, [x1, x2, lsl #03]' 'str xzr, [x10, #,]'; do
  k=$((k+1)); printf "$start"'    %s\n' "$insn" > "$d/ab$k.s"
done
printf "$start"'    ldrb w0, [x1, x2, lsl #0]\n    ret\n    .byte 1\n    .p2align 4\n    ret\n' > "$d/a8.s"
printf "$start"'    ret\n    .globl b, a\n' > "$d/a9.s"
while IFS= read -r args; do
  case "$args" in "#"*) continue ;; esac
  eval "set -- $args"
  check last "$d" /dev/null asm "$@"
done <<'EOF'

ok.s -o
ok.s -oout
--dyn ok.s
--dynamic --shared ok.s
--shared --dynamic ok.s
ok.s -o x m1.s
missing.s
ok.s lib.so
ok.s -o nodir/x
--sh ok.s -o l.so
--so x --shared ok.s -o l.so
--soname= --shared ok.s -o y.so
--no ok.s
-e
-e foo ok.s
-- -x
-r d --dynamic ok.s
--dynamic-linker=/x --dynamic ok.s
--target arm ok.s
--target x86_64 --dynamic ok.s
--target aarch64 --shared ok.s
--tar aarch64 a1.s -o out
--target aarch64 a2.s -o out
--target aarch64 a3.s -o out
--target aarch64 a4.s -o out
--target aarch64 a5.s -o out
--target x86_64 x1.s -o out
--target x86_64 x2.s -o out
--target x86_64 x3.s -o out
--target x86_64 x4.s -o out
--target x86_64 x5.s -o out
--target x86_64 x6.s -o out
--target x86_64 ok.s -o out
--target x86_64 x1.s xok.s -o out
--target aarch64 aok.s -o out
--target x86_64 x7.s -o out
--target x86_64 x8.s -o out
--target aarch64 x8.s -o out
--target x86_64 x9.s -o out
--target x86_64 x10.s -o out
--target x86_64 x11.s -o out
--target aarch64 a6.s a7.s -o out
--target aarch64 a8.s -o out
--target aarch64 a9.s -o out
--target aarch64 ab1.s -o out
--target aarch64 ab2.s -o out
--target aarch64 ab3.s -o out
--target aarch64 ab4.s -o out
--target aarch64 ab5.s -o out
--target aarch64 ab6.s -o out
--target aarch64 ab7.s -o out
--target aarch64 ab8.s -o out
--target aarch64 ab9.s -o out
--target aarch64 ab10.s -o out
--target aarch64 ab11.s -o out
EOF
# the accepted ones, run (asmrun)
for f in x7 x8 x9 x10 x11 xok; do asmrun x86_64 "$f.s"; done
for f in aok a8; do asmrun aarch64 "$f.s"; done
asmrun aarch64 a6.s a7.s

echo "driver: $ok cases behave alike, $bad not"
echo "information: $info cases wrote other files, dumps or stats than Python"
[ $bad -eq 0 ]
