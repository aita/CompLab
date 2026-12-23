# Fisher

Lambda calculus, the semantics of programming languages, and *Types and
Programming Languages*, worked through one chapter at a time. A chapter is
three things: a small implementation in OCaml that shows every step it takes, a
proof in Lean of the theorem the chapter is about, and an explanation in
Japanese in [`doc/`](doc/index.md).

Two chapters exist so far, both on the untyped lambda calculus: substitution,
and confluence. The [index](doc/index.md) lists what is planned.

```
$ fisher run -e '(\x y. x) y'
(λx y. x) y
    (λx y. x) y
  → λy1. y
  1 step, normal form
```

## Build and run

```sh
dune build
dune test                                       # random properties, and the output shown in the book
dune exec src/fisher.exe -- run examples/lambda/tour.lam

cd lean && lake build                           # checks the proofs; Lean 4.15.0, no mathlib
```

The OCaml side needs OCaml 4.14 and dune 3.0 or newer, and nothing else.

| command | what it prints |
|---|---|
| `run` | the reduction, a line per step (`-s normal`, `applicative`, `name` or `value`) |
| `index` | the term with de Bruijn indices |
| `graph` | every term reachable by β, and which leads to which |
| `develop` | complete developments: every visible redex contracted at once |
| `capture` | for a redex, what naive substitution would give beside the right answer |

Each takes a file or `-e TERM`. `-n` limits the steps (100 by default), or the
number of terms for `graph`; `-q` makes `run` print only where it ended.

A file is a sequence of `name = term;` and `term;`. A definition is closed and
is expanded into the terms after it. `λ` is also written `\`, and `--` starts a
comment.

## What is proved, and what is tested

The proofs are about the definitions in `lean/`, not about the OCaml code. The
two are written to match line for line where they can be, and the property tests
check the OCaml side on random terms.

| | Lean | OCaml |
|---|---|---|
| TAPL's shift-and-substitute is simultaneous substitution | `tapl_beta` | implements TAPL's |
| substitution lemma | `substitution_lemma` | |
| confluence, Church–Rosser, unique normal forms | `confluence`, `church_rosser`, `normal_unique` | tested up to a step limit |
| normal order takes β steps and stops only at normal forms | `normalStep_sound`, `normalStep_none` | tested |
| named and de Bruijn substitution agree | not proved | tested |
| normal order finds a normal form whenever there is one | not proved | not tested |
