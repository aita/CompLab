# SableOCaml

An independent OCaml implementation of [Sable](../Sable), a Turbo-Pascal-like
language compiled to RISC-V (RV64IM, Linux user mode), and also to AArch64 and
x86-64 (`--target`, assembled and linked with GNU as and ld). The Python Sable is the
reference: given the same source, SableOCaml is meant to write the same bytes —
the same assembly, the same executables, the same shared libraries. It shares no
code with Sable or with the other OCaml compilers in this repository, and needs
no Python to build or to run.

The pipeline is Sable's: an LL(1) parser and a checker, lowering to Quad IR, SSA
with SCCP, value numbering and loop optimisations (and, at `-O`, strings and
sets updated in place, tail recursion to loops, inlining, pointer induction variables, redundant
loads, shifts for division by powers of two, division-by-zero checks proved away, loop rotation and
shrink-wrapping), instruction selection (x86-64 divides by other constants with a reciprocal at `-O`),
iterated register coalescing that weighs a callee-saved register's save and restore at `-O` (or a naive allocator), and then an assembler and
linkers of its own:

- **an assembler** in two passes — numeric labels, the pseudo-instructions the
  compiler and the runtime use, the standard `li` expansion — that leaves every
  reference to a symbol as a relocation (branch, `jal`, `call`, `la`, 64-bit
  absolute);
- **a static linker** that writes an ELF64 executable at `0x10000`, with
  section headers and a symbol table so that `objdump` can read it;
- **a dynamic linker**: `ET_DYN` shared libraries and dynamically linked
  executables with GOT and PLT (a `la` of another file's symbol becomes an
  `auipc`/`ld` through the GOT), `DT_NEEDED`, `DT_RUNPATH` with `$ORIGIN`,
  `DT_SONAME`, a SysV hash table and `BIND_NOW`. The loader is Sable's own
  hand-written `ld-sable.so`; the runtime, the start-up code and the loader are
  target assembly, copied from Sable into `runtime/` and embedded in the
  compiler by a dune rule.

**Units** (Turbo Pascal's separate compilation, Sable's appendix B) compile to
one module each: `--exe` links them statically, `--dynamic` makes each unit a
`lib<unit>.so` next to the executable, with `libsablert.so` and `ld-sable.so`.

## Building and running

OCaml 4.14, dune 3, qcheck-core; `qemu-riscv64` to run what it compiles, and
the GNU RISC-V binutils for some cross-checks; for the other targets,
`aarch64-linux-gnu-as`/`ld` with `qemu-aarch64`, and the host's `as`/`ld` on x86-64.

```
dune build
./_build/default/bin/sablec.exe examples/gcd.pas -o /tmp/gcd.s --run   # without -o: examples/gcd.s and examples/gcd
./_build/default/bin/sablec.exe examples/units/diamond.pas --run --dynamic
./_build/default/bin/sablec.exe examples/gcd.pas --target aarch64 --run </dev/null   # qemu-aarch64
./_build/default/bin/sablec.exe examples/gcd.pas --target x86_64 --run </dev/null    # natively on x86-64
./_build/default/bin/sablec.exe examples/queens.pas -O0 --regalloc naive --dump alloc
./_build/default/bin/sableas.exe prog.s -o prog         # the assembler and linker alone
dune test
```

`sablec` takes Python's options: `-o`, `-O`/`-O0`, `--regalloc irc|naive`,
`--target riscv64|aarch64|x86_64`, `--k N`, `--dump`, `--stats`, `--interp`, `--exe`, `--run`, `-c`, `-I`,
`--dynamic`, `--dynamic-linker`, `-rpath`, `--toolchain gnu`, `--emit-quad`. The command
lines of `sablec` and `sableas` are parsed as Python's argparse parses them
(`lib/asm/pyargparse.ml`): option prefixes, `-ofoo`, `--opt=value`, `--`, and
the same error messages and exit codes. `--viz`, `--cert`, `--verify` and
`--serve` are Python's only.

## Tests

- **End to end**: every example, through the command line, at `-O` (K=25),
  `-O0`, `--k 9`, the naive allocator, the Quad interpreter, and dynamically
  linked at `-O` and `--k 9`, run under qemu against its expected output and
  exit code; the unit examples the same way. A rebuilt shared library changes
  what an old executable does; `readelf` reads every file without a warning.
- **Property tests** (QCheck): `li` sequences compute their value in a small
  RV64 model; encoding and decoding are inverse; random instruction streams
  assemble and link to the same `.text` as GNU as/ld; random multi-object
  programs link with every relocation reaching its symbol and every segment
  aligned; and random sets of shared libraries calling one another through PLT,
  GOT and data pointers run under qemu, which shows the loader resolved every
  slot.
- **Other targets**: every example and unit example with `--target aarch64`
  and `--target x86_64` at `-O`, `-O0`, `--k 9` and with the naive allocator,
  run against its expected output (skipped when the tools are missing).
- **Against Python**: `test/identity/compare.sh` compares the assembly,
  executables and shared libraries byte for byte, and for AArch64 and x86-64
  the assembly, every dump and the GNU-linked executables; `test_interop` runs
  Python-built libraries under SableOCaml-built executables and the other way
  round. `test/identity/driver.sh` (run at the end of `compare.sh`) compares
  standard output, standard error, exit codes and every file written for a
  unit as the source, `-c`, `--emit-quad`, `--interp` (faults, fuel, deep
  recursion), `--toolchain gnu`, RISC-V dumps, `--run` on the three targets,
  about 90 bad or unusual command lines and files, and malformed assembly for
  `sableas`.

The book is in [`doc/`](doc/index.md), a chapter per part, in Japanese;
the targets are [chapter 4](doc/04-targets.md).
