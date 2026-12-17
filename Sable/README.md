# Sable

A compiler from a Turbo-Pascal-like language to RISC-V (RV64IM), in typed
Python, built from the textbook algorithms: an LL(1) recursive-descent parser,
three-address code, SSA with sparse conditional constant propagation and
value numbering, loop optimisations, and George and Appel's iterated register
coalescing. Two things are added to the usual shape:

- **A visualiser.** `--viz out.html` writes one self-contained page that
  replays what the compiler did to each routine: the IR before and after SSA
  and optimisation, the CFG with its dominator tree and dominance frontiers,
  liveness, and the register allocator step by step — simplify, coalesce,
  freeze, spill, select — on the interference graph, with the reason for each
  step. `--serve` runs the same viewer as a local web application with an
  editor: change the program, press Ctrl+Enter, and every tab shows the new
  compilation, and the program's output from the interpreter.
- **A checker in Lean.** The Python is not trusted. Each stage that decides
  something checkable writes it into a certificate, and `lean/` holds a checker
  with proofs that what it accepts is right: that the dominator tree's
  ancestors dominate, that the SSA is strict, that the sequence of moves
  implements the parallel copy, and that the allocated program simulates the
  original. `--verify` runs it. The grammar's LL(1) table is proved to have
  exactly the two conflicts the parser resolves on purpose.

It also has its own **assembler and linker** (`sable/asm/`): two passes,
relocations, a static ELF64. Its `.text` is byte-for-byte what GNU `as` and
`ld --no-relax` produce for every example, apart from `la` pairs. With
`--dynamic` the runtime and each unit become shared libraries, loaded at
start-up by `ld-sable.so`, a dynamic loader hand-written in RISC-V assembly
(PLT and GOT, SysV hash lookup, `DT_RUNPATH` with `$ORIGIN`, no glibc).

It also compiles for **AArch64** and **x86-64** (Linux), with `--target`:
the back end takes a description of the machine (`sable/target/`) — its
registers, calling convention, instruction selector, frames and runtime —
and the allocator, liveness and the Lean checker work on all three
unchanged. These two are assembled and linked with GNU `as` and `ld`
([chapter 18](doc/18-targets.md)).

`lean/` also holds **`sablec`**, a second compiler written in Lean alone: the
whole compiler from source to RISC-V assembly, units and `-O` included, whose
programs behave as the Python's do (the same output, exit codes and
diagnostics; the Python is the reference, and the port need not write its
bytes), and whose SSA (at `-O`) and register allocation go through the proved
checkers on every run ([chapter 17](doc/17-sablec.md)). And **property tests**
(`tests/props/`, Hypothesis) generate random programs and require every
configuration to agree with the interpreter ([chapter 16](doc/16-props.md)). A **fuzzer**
(`tests/fuzz/`) feeds broken input — bytes, mutated programs, ill-typed
programs, trees of units — to the front ends of all three compilers and
requires a clean diagnostic, the same in each ([chapter 22](doc/22-fuzz.md)).

The write-up, a chapter per stage, is in [`doc/`](doc/index.md), in Japanese;
[`doc/00-guide.md`](doc/00-guide.md) is a learner's guide to it and to the code
(what to read in which order, the `-O0` path through the sources, exercises).

```
python3 -m sable examples/queens.pas --run          # compile, assemble, run under qemu
python3 -m sable examples/queens.pas --viz q.html   # and look at what happened
python3 -m sable --serve                            # the same, as a local app with an editor
python3 -m sable examples/gcd.pas --dump=quad,ssa,opt,alloc
python3 -m sable examples/sieve.pas --verify        # check the certificate in Lean
python3 -m sable examples/gcd.pas --exe gcd         # a static RISC-V executable
python3 -m sable examples/units/rects.pas --run     # a program and the units it uses
python3 -m sable -c examples/units/shapes.pas       # one unit alone, to shapes.s (-I DIR: where units are)
python3 -m sable examples/gcd.pas --exe gcd --dynamic --run   # + libsablert.so, ld-sable.so
python3 -m sable.asm a.s b.s -o a.out               # the assembler and linker on their own
python3 -m sable examples/queens.pas --target aarch64 --run   # AArch64, under qemu-aarch64
python3 -m sable examples/queens.pas --target x86_64 --run    # x86-64, natively on an x86-64 host
python3 -m bench.big                                # timings (doc/12-speed.md)
python3 -m bench.run --quick                        # generated code against gcc (doc/20-bench.md)

python3 -m pytest                                   # every example, every configuration
python3 -m tests.fuzz.cross --n 2000                # the fuzzer, against the OCaml and Lean sablec
mypy                                                # --strict, see pyproject.toml
(cd lean && lake build && sh tests/run.sh)          # the proofs, and the checker's own tests
```

`--run` needs `qemu-riscv64` (`apt install qemu-user`). It assembles and links
with Sable's own tools; `--toolchain gnu` uses `riscv64-linux-gnu-as` and
`riscv64-linux-gnu-ld` instead. Without qemu, `--interp` runs the
intermediate code in Python. `--verify` needs the checker built with
`lake build` in `lean/` (Lean 4.15, no Mathlib). `--target aarch64` and
`--target x86_64` are assembled and linked with Sable's own tools too
(`--toolchain gnu`: `aarch64-linux-gnu-as`/`-ld` from
`apt install binutils-aarch64-linux-gnu`, or the host's `as` and `ld`);
AArch64 programs run under `qemu-aarch64`, x86-64 ones natively. `--k`
ranges over 9..25 on RISC-V, 9..27 on AArch64 and 9..14 on x86-64; `--dynamic`
and `--serve` are RISC-V only.

## The language

```pascal
program Queens;
procedure Solve(n: Integer);
var row: array[1..12] of Integer;
    solutions: Integer;

  function Safe(r, c: Integer): Boolean;     { nested: sees row through the static link }
  var k: Integer;
  begin
    Safe := True;
    for k := 1 to r - 1 do
      if (row[k] = c) or (Abs(row[k] - c) = r - k) then
      begin
        Safe := False;
        Exit
      end
  end;
  ...
```

Integers are 64-bit; Boolean, Char, enumerations and subranges; arrays of
any dimension, records with `with`, sets (`set of 0..63` is one word, larger
ones 32 bytes), pointers with `New`, ShortStrings with the string builtins;
value, `var` and `const` parameters; nested routines with static links;
`case ... else`, `break`, `continue`, `exit`; short-circuit `and`/`or`;
`{$R+}` range and nil checks with Turbo Pascal's run-time error numbers;
Turbo Pascal's units (`unit`/`interface`/`implementation`, `uses`, qualified
names `U.x`), each compiled to its own assembly. `Real` is IEEE 754 double,
with `Sqrt`, `Sin`, `Cos`, `ArcTan`, `Exp`, `Ln`, `Trunc`, `Round` and Turbo
Pascal's `Write` formats; the math functions and the formatting are written in
Pascal, so that every implementation and every machine prints the same bits
([chapter 23](doc/23-real.md)). There are no files. [Appendix A](doc/A-language.md) has all of it;
[chapter 14](doc/14-units.md) is about units.

## The pipeline

```
source ─ lexer ─ parser ─ semant ─ lower ──► Quad IR (three-address code, CFG)
  ─ in-place updates of strings and sets; tail recursion to loops, inlining
    of small leaf routines, nested ones included (doc/21)
  ─ register promotion of the variables nested routines share (doc/19)
  ─ SSA (Cooper–Harvey–Kennedy dominators, pruned φ, renaming)
  ─ SCCP ─ copy propagation ─ dominator-based value numbering
    ─ redundant loads ─ division by powers of two, zero checks ─ DCE
  ─ loops: preheaders, LICM, range-check elimination, strength reduction,
    pointer induction variables and linear-function test replacement
  ─ out of SSA (critical edges, parallel copies) ─ merging of latch copies
  ─ shrink-wrapping (with the loop's test copied to the entry)
  ─ instruction selection (loop rotation, constants built before loops)
  ─ liveness ─ iterated register coalescing (weighing callee-saved saves,
    rematerialisation, biased colouring)
  ─ frames ─ RV64 assembly + runtime
```

`-O0` skips the SSA part; `--regalloc=naive` keeps every temp in memory, the
yardstick the real allocator is tested against; `--k N` gives the allocator
fewer registers to make it spill. The interpreter of the intermediate code is
the reference semantics: the tests run every example after every pass and
require the same output, then run the machine code under qemu in four
configurations and send every certificate to the Lean checker.

| | |
|---|---|
| `sable/lexer.py`, `parser.py` | tokens; one function per grammar rule |
| `sable/semant.py`, `types.py`, `constfold.py` | scopes, types, constants (folded in `constfold.py`), escape analysis |
| `sable/driver.py` | units: finding them, reading each interface once, a module each |
| `sable/quad.py`, `lower.py`, `quadinterp.py` | the IR, lowering, the interpreter |
| `sable/ssa/` | dominators, SSA construction and destruction |
| `sable/opt/`, `sable/loop/` | the scalar and loop optimisations |
| `sable/opt/promote.py` | register promotion of the variables nested routines share |
| `sable/opt/inplace.py` | in-place updates of strings and sets (-O) |
| `sable/opt/inline.py` | tail recursion to loops and inlining, nested routines included (-O) |
| `sable/opt/loads.py`, `opt/arith.py` | redundant loads; division by constants, zero checks proved away (-O) |
| `sable/select.py`, `liveness.py`, `regalloc/` | instructions, liveness, IRC (one module per phase: `irc.py`, `spill.py`, `loopdepth.py`, ...) |
| `sable/emit.py`, `runtime/rt.s` | frames and data; the run-time library in assembly |
| `sable/target/`, `runtime/aarch64/`, `runtime/x86_64/` | the machines: RISC-V, AArch64, x86-64 |
| `sable/asm/` | the assembler and the linker, static and dynamic |
| `sable/runtime/ldsable.s` | the dynamic loader |
| `sable/trace.py`, `viz/` | the visualiser |
| `lean/` | the certificate checker and its proofs ([format](lean/CERT.md)) |
