# Tayra

A small high-level synthesis (HLS) compiler, in OCaml. It turns a subset of
C23 into synthesizable Verilog-2001: a finite-state machine with a datapath,
one module per top-level function, with a start/done handshake.

Every program Tayra accepts is a valid C23 program — arbitrary-width integers
are `_BitInt(N)` (`u1`..`u62`, `i2`..`i62` in [`include/tayra.h`](include/tayra.h)),
directives are `#pragma tayra ...` — so clang compiles the same source and must
compute the same results.

```c
#include "tayra.h"

i40 dot(const i16 a[64], const i16 b[64]) {
#pragma tayra resource mul=1 add=2
  i40 acc = 0;
  for (int i = 0; i < 64; i++) {
#pragma tayra pipeline II=1
    acc += (i32)a[i] * b[i];
  }
  return acc;
}
```

That loop becomes a 4-stage pipeline starting one iteration per cycle: 71
cycles for 64 elements, against 324 without the directive.

## The pipeline

| Stage | Files | What |
|---|---|---|
| Front end | `src/syntax/`, `ty.ml`, `check.ml` | C23 integer rules; refuses mixed-sign comparisons, narrowing without a cast, recursion, non-canonical `for` |
| Expansion | `unroll.ml`, `lower.ml` | unroll, inline, array partitions (banks or registers) |
| CDFG | `build.ml`, `opt.ml`, `ifconv.ml`, `rotate.ml`, `bitwidth.ml` | SSA (Braun et al.), clean-up, if-conversion, loop rotation, bit-width reduction |
| Scheduling | `cost.ml`, `sched.ml`, `modulo.ml`, `fds.ml` | list scheduling with chaining; iterative modulo scheduling (ResMII, RecMII); force-directed for comparison |
| Binding | `bind.ml`, `pipe.ml` | unit sharing, left-edge registers, pipeline registers |
| Output | `fsmd.ml`, `verilog.ml`, `testbench.ml` | the FSMD, two-process Verilog-2001, a self-checking test bench |

## Verification

Five executions of the same program must agree: the reference interpreter of
the typed tree, clang 18 (`-std=c23 -fwrapv`, undefined behaviour trapped), the
CDFG interpreter, a cycle-accurate FSMD interpreter, and iverilog. Random
programs (QCheck) are checked across all five, and the FSMD interpreter's cycle
counts must equal iverilog's. An independent checker re-derives every
dependence, resource and binding constraint of each schedule on every
compilation. The generated Verilog is clean under `verilator --lint-only -Wall`.

## Using it

Needs OCaml (4.14) with dune and QCheck, clang 18, Icarus Verilog 12, and,
for some commands, Verilator and yosys (`apt install ocaml-nox ocaml-dune
libqcheck-ocaml-dev clang iverilog verilator yosys`).

```sh
dune build
dune test                                  # all the checks
dune exec tayra -- run examples/gcd.c      # the //! test lines on the interpreter
dune exec tayra -- clang examples/gcd.c    # the same, compiled by clang
dune exec tayra -- cdfg examples/gcd.c     # the CDFG
dune exec tayra -- sched examples/dot.c    # the schedule (II, stages)
dune exec tayra -- fsmd examples/dot.c     # the state machine
dune exec tayra -- build examples/dot.c    # the Verilog
dune exec tayra -- sim examples/dot.c      # simulate with iverilog
dune exec tayra -- report examples/*.c     # resource and cycle table
dune exec tayra -- tables examples         # the tables of the book's results chapter
```

`--set "loop=pipeline II=2"`, `--set "func=resource mul=2"`, `--set nopartition`
and `--no-narrow` change the directives from the command line.

## The book

[`doc/index.md`](doc/index.md), in Japanese: one chapter per stage, each with the
real output of the compiler, and a results chapter that measures what each
directive buys and costs. The approved design is [`doc/design.md`](doc/design.md).
