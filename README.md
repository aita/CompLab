# CompLab

- [`MartenML/`](MartenML) — an ML-like language compiled to RISC-V, in OCaml, with
  graph-colouring register allocation.
- [`rvemu/`](rvemu) — an RV64GC user-mode emulator in C++, with a built-in
  assembler and a gdb stub. It runs what `MartenML` compiles.
- [`Otter/`](Otter) — a small statically typed language with modules, closures
  and an explicit C ABI, and a tree-walking interpreter for it in C++23, parsed
  with ANTLR.
- [`Ferret/`](Ferret) — a node-based visual editor in React Flow, and an OCaml
  compiler that turns the graph into WebAssembly bytes. The compiler runs in
  the browser through js_of_ocaml, so the page compiles and runs what you draw.
- [`Weasel/`](Weasel) — a WebAssembly runtime in C++23: the binary format, the
  text format, the validator, and an interpreter. The point it is arranged
  around is that validation is not a safety pass before execution but the
  compiler itself — type checking a function requires knowing the operand stack
  depth and every label's arity at each instruction, which is exactly what a
  branch needs at run time, so what the checker hands back is not a verdict but
  a flat instruction array in which `block`, `loop` and `end` no longer exist
  and every branch is a position, a count and a height. Two front ends read into
  one module and are required to print identically, `wat2wasm` being the
  referee; the expectations in the tests are checked against V8 as well as
  against Weasel. It runs what `Ferret` compiles. The book is in
  [`Weasel/doc/`](Weasel/doc/index.md), a chapter per concern, in Japanese.
- [`MinkML/`](MinkML) — one small ML with six interchangeable type systems:
  Hindley-Milner, higher-rank polymorphism, row polymorphism, refinement types
  with a solver, linear and session types, and dependent types. The syntax and
  the machine are shared, so what differs between them is only the type theory.
- [`Badger/`](Badger) — a Prolog, in OCaml: unification with a trail,
  backtracking on the host stack, the cut as an exception that names the frame
  it cuts back to, and definite clause grammars. The book is in
  [`Badger/doc/`](Badger/doc/index.md), a chapter per concern, in Japanese.
- [`SkunkML/`](SkunkML) — a Standard ML with modules and functors, in OCaml:
  Hindley-Milner with levels, semantic signatures and generative functors, and
  four intermediate languages — typed A-normal form, pattern matching compiled
  to decision trees, explicit join points, explicit closures. Two back ends
  share them: a CESK machine, and a compiler that turns those join points into
  the phi-functions of value SSA without ever computing a dominance frontier.
  The book is in [`SkunkML/doc/`](SkunkML/doc/index.md), a chapter per pass, in
  Japanese.
- [`WolverineML/`](WolverineML) — Tiger's language in SML's syntax, compiled to
  ARMv8: records, arrays and nested functions with static links, SSA built the
  textbook way with dominance frontiers, instructions chosen by covering a DAG
  of each block, and then the same function allocated two ways — by colouring
  the SSA in dominance order, because an SSA interference graph is chordal and
  there is no graph to build, and by leaving SSA and colouring the graph with
  iterated coalescing, so that the two can be measured against each other. The
  compiler is written six times, in Python, Kotlin, Go, OCaml, TypeScript and
  Haxe, each in its own language's idiom rather than as a transliteration, and
  every stage of every example dumps the same bytes out of any of them; the
  comparison between the two allocators is in the Python one. The book is in
  [`WolverineML/doc/`](WolverineML/doc/index.md), a chapter per pass, in
  Japanese.
- [`Ermine/`](Ermine) — a Forth. The kernel in C is 60 primitives, an inner
  interpreter, and just enough of an outer one to read one file; the other 210
  words of the system are Forth, in that file — the compiler, every control
  structure, `CREATE ... DOES>`, `CATCH`, the number formatter, the decompiler,
  and the outer interpreter you type at. `:` is defined twice, once in C so
  that the file can start and once in the file so that the rest of it, and
  everything you type afterwards, is compiled by Forth. The whole system is one
  flat array, so saving it is one `fwrite` and restarting from the image reads
  no source at all. Two builds differ only in how one word reaches the next —
  a computed goto pasted in at the end of every primitive, or a switch — and
  `make bench` measures them against each other. The book is in
  [`Ermine/doc/`](Ermine/doc/index.md), a chapter per concern, in Japanese.
- [`PolecatML/`](PolecatML) — a small strict ML compiled to a stack machine, in
  OCaml: Hindley-Milner inference, and then a machine whose state is an operand
  stack, a frame stack and a program counter — CEK's continuation with the
  statically known part compiled away. The tail call is its own instruction, so
  it is stated by the compiler rather than recognised by the machine; captures
  are copies, so a recursive group rebuilds its members out of the one capture
  vector they share, and no cell or back-patch appears anywhere; and a verifier
  walks the operand stack's height over every path before anything runs. There
  is a tree-walking evaluator beside the machine, and every test demands the two
  print the same characters.
- [`GrisonML/`](GrisonML) — an interpreter for a modern ML dialect, written from
  a grammar and nothing else: the EBNF is in
  [`GrisonML/spec/`](GrisonML/spec/grammar.ebnf) and the README says where the
  implementation had to decide something the file leaves open or states twice.
  In OCaml, with ocamllex and menhir. Hindley-Milner with levels underneath,
  and above it the whole module layer the grammar asks for — `sig`, `mod`,
  parameterized `mod`, `where type` — where a signature is elaborated twice
  against the module it matches, once with its abstract types realized so that
  the values can be checked, and once with them fresh so that the rest of the
  program cannot see through them; a functor keeps its body as syntax and
  elaborates it again at every application, which is what makes it generative.
  The two places the grammar contradicts itself are the interesting ones: the
  operator ladder is written into the productions and also declarable with
  `infixl`, so the parser has neither and hands over a flat chain; and `+` is
  written for both `int` and `real` with no way to say so, so a type variable
  carries a class, which — unlike Standard ML, which must default it to `int` —
  is quantified, because the primitive dispatches on the value anyway. Records
  are rows, so `r.x` asks only that `r` have an `x` and the open record type it
  infers, which the file has no syntax for, gets one.
- [`Sable/`](Sable) — a Turbo-Pascal-like language compiled to RISC-V, in typed
  Python, from the textbook algorithms: LL(1) recursive descent, SSA with SCCP
  and value numbering, loop optimisations, and iterated register coalescing.
  `--viz` writes a page that replays the algorithms step by step, and every
  stage that decides something checkable writes a certificate that a checker
  in Lean, with proofs, accepts or rejects. It has its own assembler and
  linker, and `--serve` runs the visualiser as a local app. It also compiles
  for AArch64 and x86-64 (`--target`), has Turbo Pascal units with static and
  dynamic linking (a hand-written loader), and a second compiler written in
  Lean alone (`sablec`) whose allocation passes the proved checker on every
  run. The book is in [`Sable/doc/`](Sable/doc/index.md), in Japanese.
- [`SableOCaml/`](SableOCaml) — `Sable` again, independently, in OCaml, held to
  writing the same bytes as the Python one: the same assembly, and — through an
  assembler, a static linker and a dynamic linker of its own — the same
  executables and shared libraries, which is checked by `cmp` and by running
  each implementation's libraries under the other's executables. Units compile
  one module each and link either statically or as `lib<unit>.so` files that
  Sable's hand-written loader maps, with a PLT, a GOT and a SysV hash table.
  Every example runs under qemu at every optimisation level and allocator,
  statically and dynamically; property tests check `li` against a small RV64
  model, the assembler against GNU as, and the loader against random sets of
  libraries that call one another. It has the same AArch64 and x86-64
  targets, byte-identical to Python's assembly. The book is in
  [`SableOCaml/doc/`](SableOCaml/doc/index.md), in Japanese.
- [`Tayra/`](Tayra) — a high-level synthesis compiler, in OCaml, from a subset
  of C23 with bit-precise integers (`_BitInt(N)`) to synthesizable Verilog-2001:
  a state machine with a datapath. The textbook flow end to end — SSA built
  without a dominator tree, if-conversion, list scheduling with chaining,
  iterative modulo scheduling for pipelined loops (valid flags per stage,
  register chains, delay lines), left-edge register allocation, bit-width
  analysis — and every accepted program is valid C, so the same source runs
  through a reference interpreter, clang, a CDFG interpreter, a cycle-accurate
  FSMD interpreter and iverilog, and all five must agree, on every example and
  on random programs. The book is in [`Tayra/doc/`](Tayra/doc/index.md), a
  chapter per stage, in Japanese.
