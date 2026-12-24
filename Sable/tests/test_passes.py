"""The pass abstraction (passes.py) and the pipeline as data (pipeline.py):
--skip, --list-passes, the --stats counters of skipped passes, and
SABLE_CHECK_PASSES."""

from __future__ import annotations

from pathlib import Path

import pytest

from sable.__main__ import list_passes, main
from sable.compiler import Options, compile_source
from sable.passes import Fixpoint, Level, Pass, Runner
from sable.pipeline import NAMES, PIPELINE

EX = Path(__file__).resolve().parent.parent / "examples"


def test_names_are_unique_and_listed() -> None:
    assert len(NAMES) == len(set(NAMES))
    lines = list_passes().splitlines()
    assert [line.split()[0] for line in lines] == NAMES
    assert all(line.split()[1] in {lv.value for lv in Level} for line in lines)
    assert len(PIPELINE) == 6


def test_runner_skips_and_counts_in_order() -> None:
    seen: list[str] = []

    def counter(name: str, n: int) -> Pass[list[str]]:
        def run(log: list[str]) -> dict[str, int]:
            log.append(name)
            return {name: n}
        return Pass(name, Level.SSA, name, run, (name,))

    steps = [counter("a", 1), counter("b", 2), counter("c", 3)]
    stats: dict[str, int] = {}
    after: list[str] = []
    Runner(frozenset({"b"})).run(steps, seen, stats, after=lambda name, _: after.append(name))
    assert seen == ["a", "c"]
    assert list(stats.items()) == [("a", 1), ("b", 0), ("c", 3)]
    assert after == ["a", "b", "c"]


def test_fixpoint_stops_when_nothing_changes() -> None:
    left = [3]

    def shrink(x: list[int]) -> bool:
        if x[0] == 0:
            return False
        x[0] -= 1
        return True

    rounds: list[str] = []
    p = Pass("shrink", Level.SSA, "", shrink)
    assert Runner().run([Fixpoint(10, (p,))], left, {}, after=lambda name, _: rounds.append(name))
    assert left == [0] and len(rounds) == 4


def test_skipped_loop_passes_report_zeros() -> None:
    src = (EX / "tour.pas").read_text()
    out = compile_source(src, Options(skip=frozenset({"loops"})))
    st = out.stats["sable_main"]
    assert [st[k] for k in ("loops", "licm", "checks", "strength", "pointers", "lftr")] == [0] * 6
    assert list(st) == list(compile_source(src, Options()).stats["sable_main"])


def test_skip_on_the_command_line(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    s = tmp_path / "t.s"
    assert main([str(EX / "tour.pas"), "-o", str(s), "--skip", "licm,sched", "--stats"]) == 0
    assert "licm=0" in capsys.readouterr().err
    with pytest.raises(SystemExit):
        main([str(EX / "tour.pas"), "-o", str(s), "--skip", "nosuchpass"])
    assert "unknown pass(es) nosuchpass" in capsys.readouterr().err


@pytest.mark.parametrize("name", ["gcd", "tour", "divcheck"])
def test_skip_copyprop_leaves_one_argument_phis(name: str) -> None:
    """Without copyprop and gvn a φ with one argument reaches the way out of
    SSA, in a block entered from a branch: its copy goes at that block's start."""
    opts = Options(skip=frozenset({"copyprop", "gvn"}))
    assert compile_source((EX / f"{name}.pas").read_text(), opts).asm


def test_check_after_each_pass(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("SABLE_CHECK_PASSES", "1")
    assert compile_source((EX / "tour.pas").read_text(), Options()).asm
