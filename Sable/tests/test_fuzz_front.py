"""Fuzzing the front end (doc/22-fuzz.md).

On the Python front end, in-process, with Hypothesis: for any input the
front end (and, for a program it accepts, the back end at -O) ends with a
CompileError or a result, within a time limit; no other exception. The
inputs come from tests/fuzz/mutate.py: random bytes, token mutants of the
examples, grammar-aware mutants, random ill-typed programs, and directories
of units. ``SABLE_FUZZ_PROFILE=thorough`` runs fifty times as many.

Then the same against the OCaml and Lean compilers, when built: a few
inputs of each family through ``tests.fuzz.cross`` (exit code, standard
error and files the same as Python's, and an accepted whole program, run
under qemu, prints and exits as Python's), and the regression cases of
tests/fuzz/cases, the minimised inputs that the campaign found.
"""

from __future__ import annotations

import random
import signal
import sys
import tempfile
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from types import FrameType

import pytest
from hypothesis import given
from hypothesis import strategies as st

from sable.compiler import Options, compile_module
from sable.driver import front_file
from sable.source import CompileError
from tests.fuzz import fuzz_settings
from tests.fuzz import cross
from tests.fuzz.mutate import (SABLE, RandomChooser, Tree, any_input, corpus, grammar_mutant,
                               random_bytes, random_program, token_mutant, unit_tree, write_tree)

TEXTS = corpus()
# The parser raises the limit to 20000 on its first use; raised here first,
# Hypothesis does not warn that the limit changed under it.
sys.setrecursionlimit(max(sys.getrecursionlimit(), 20000))
LIMIT = 60          # seconds for one input: a hang is a failure


class DataChooser:
    """Draws from Hypothesis, so that the inputs shrink."""

    def __init__(self, data: st.DataObject) -> None:
        self.data = data

    def below(self, n: int) -> int:
        return self.data.draw(st.integers(0, n - 1))


class Hang(Exception):
    pass


@contextmanager
def time_limit(seconds: int) -> Iterator[None]:
    def on_alarm(signum: int, frame: FrameType | None) -> None:
        raise Hang(f"more than {seconds} s")
    old = signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(seconds)
    try:
        yield
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)


def compiles_or_rejects(tree: Tree) -> None:
    """The property: a CompileError, or a compilation; nothing else."""
    with tempfile.TemporaryDirectory(prefix="sable-fuzz-") as d:
        write_tree(tree, Path(d))
        with time_limit(LIMIT):
            try:
                parts = front_file(Path(d) / "main.pas", [Path(d) / i for i in tree.include])
            except CompileError as e:
                assert e.diags and all(m for _, m in e.diags)
                return
            except UnicodeDecodeError:
                return              # the driver's "not a UTF-8 text file"
            for p in parts:
                compile_module(p.module, Options())


def text_tree(text: str | bytes) -> Tree:
    return Tree({"main.pas": text if isinstance(text, bytes) else text.encode()})


@fuzz_settings(100)
@given(st.binary(max_size=2000))
def test_random_bytes(data: bytes) -> None:
    compiles_or_rejects(text_tree(data))


@fuzz_settings(50)
@given(st.data())
def test_bytes_in_programs(data: st.DataObject) -> None:
    c = DataChooser(data)
    compiles_or_rejects(text_tree(random_bytes(c, TEXTS[c.below(len(TEXTS))])))


@fuzz_settings(100)
@given(st.data())
def test_token_mutants(data: st.DataObject) -> None:
    c = DataChooser(data)
    compiles_or_rejects(text_tree(token_mutant(c, TEXTS[c.below(len(TEXTS))], TEXTS[c.below(len(TEXTS))])))


@fuzz_settings(100)
@given(st.data())
def test_grammar_mutants(data: st.DataObject) -> None:
    c = DataChooser(data)
    compiles_or_rejects(text_tree(grammar_mutant(c, TEXTS[c.below(len(TEXTS))])))


@fuzz_settings(100)
@given(st.data())
def test_random_programs(data: st.DataObject) -> None:
    c = DataChooser(data)
    compiles_or_rejects(text_tree(random_program(c)))


@fuzz_settings(50)
@given(st.data())
def test_unit_trees(data: st.DataObject) -> None:
    compiles_or_rejects(unit_tree(DataChooser(data)))


# ------------------------------------------------- the three implementations

CASES = sorted((SABLE / "tests/fuzz/cases").glob("*.pas"))
OTHERS = sorted(set(cross.compilers()) - {"py"})
needs_others = pytest.mark.skipif(not OTHERS, reason="neither the OCaml nor the Lean sablec is built")


def same_everywhere(tree: Tree, args: list[str], tag: str) -> None:
    with tempfile.TemporaryDirectory(prefix="sable-fuzz-") as d:
        why, runs = cross.check(0, tree, args, cross.compilers(), Path(d))
    assert why is None, f"{tag}: {why}\n" + "\n".join(f"--- {k} (exit {r.code})\n{r.err}" for k, r in runs.items())


@pytest.mark.parametrize("case", CASES, ids=[p.stem for p in CASES])
def test_regressions_python(case: Path) -> None:
    """Each minimised input the campaign found, on the Python front end alone."""
    compiles_or_rejects(text_tree(case.read_bytes()))


@needs_others
@pytest.mark.parametrize("case", CASES, ids=[p.stem for p in CASES])
def test_regressions(case: Path) -> None:
    """Each minimised input the campaign found: clean, and the same in all three."""
    same_everywhere(text_tree(case.read_bytes()), [], case.name)


@needs_others
@pytest.mark.parametrize("seed", range(4))
def test_cross_sample(seed: int) -> None:
    """A few inputs of the campaign (python3 -m tests.fuzz.cross runs many)."""
    for i in range(10):
        tree, args = cross.draw(seed, i, TEXTS)
        same_everywhere(tree, args, f"seed {seed} input {i}")


def test_choosers_agree() -> None:
    """The generators are deterministic in their draws."""
    a = any_input(RandomChooser(random.Random(7)), TEXTS)
    b = any_input(RandomChooser(random.Random(7)), TEXTS)
    assert a == b
