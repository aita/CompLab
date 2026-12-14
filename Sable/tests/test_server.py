"""The server mode's compile endpoint, without the network."""

from __future__ import annotations

from sable.viz.server import build


def test_compiles_runs_and_traces() -> None:
    r = build("t.pas", "program T;\nvar i, s: Integer;\nbegin\n  for i := 1 to 10 do s := s + i * i;\n  WriteLn(s)\nend.\n",
              "", True, 25)
    assert r["output"] == "385\n" and r["code"] == 0
    f = r["page"]["functions"][0]
    assert f["regalloc"]["rounds"] and f["dom"]["rpo"]


def test_reports_errors() -> None:
    r = build("t.pas", "program T; begin x := 1 end.", "", True, 25)
    assert any("not declared" in e for e in r["errors"])


def test_runaway_program_is_stopped() -> None:
    r = build("t.pas", "program T; begin while True do end.", "", False, 9)
    assert "打ち切った" in r["note"]
