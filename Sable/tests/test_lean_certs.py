"""The Lean checker on the hand-written certificates of lean/tests/: it accepts the
good ones and rejects each broken one for the expected reason (lean/tests/run.sh).
The broken ones include forged instruction metadata: a call whose defs are cut to
a0, a conditional branch without its taken label in jumps, an addi labelled move;
and forged rematerialisation (doc/08-regalloc.md §12): a load built again, a copy
that differs from its original (asm or slot), a label between a copy and its use,
fp redefined, a load from a global in the literal pool's shape; and a real temp
coloured with an integer register, or temps made registers by a forged
``physical`` (doc/23-real.md §5). The Python mirror of the regalloc checks
(tests/certcheck.py) must agree. A compiler whose ``Target.remat`` also takes loads miscompiles, and its
certificate is rejected."""

from __future__ import annotations

import copy
import json
import subprocess
from pathlib import Path
from typing import Any

import pytest

from sable.compiler import checker
from tests.certcheck import asm_labels, check_regalloc, places

LEAN = Path(__file__).resolve().parent.parent / "lean"


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
def test_run_sh() -> None:
    p = subprocess.run(["sh", str(LEAN / "tests" / "run.sh")], capture_output=True, text=True,
                       stdin=subprocess.DEVNULL, timeout=120)
    assert p.returncode == 0, p.stdout + p.stderr


@pytest.mark.parametrize("name,ok", [("call_ok", True), ("gcd_ok", True), ("bad_call_defs", False),
                                     ("bad_branch_jumps", False), ("bad_move_kind", False),
                                     ("bad_interference", False), ("bad_liveness", False),
                                     ("remat_ok", True), ("bad_remat_load", False), ("bad_remat_copy", False),
                                     ("bad_remat_slot", False), ("bad_remat_label", False), ("bad_remat_fp", False),
                                     ("bad_remat_value", False), ("bad_remat_notremat", False),
                                     ("bad_remat_missing", False), ("bad_remat_copies", False),
                                     ("bad_remat_entry", False), ("bad_spill_write", False),
                                     ("bad_spill_jump", False), ("bad_no_input", False),
                                     ("real_ok", True), ("bad_real_move", False), ("bad_real_classes", False),
                                     ("bad_real_operclass", False), ("bad_physical", False),
                                     ("real_remat_ok", True), ("bad_remat_pool", False),
                                     ("real_remat_ok_aarch64", True), ("bad_remat_pool_pair", False),
                                     ("bad_fmov_int", False)])
def test_python_mirror(name: str, ok: bool) -> None:
    cert = json.loads((LEAN / "tests" / f"{name}.json").read_text())
    rejected = False
    for f in cert["functions"]:
        try:
            check_regalloc(f["regalloc"])
        except AssertionError:
            rejected = True
    assert rejected != ok


def test_places_read_the_classes() -> None:
    """The class of each place of an asm (Coloring.lean's ``placesOf``): by the
    mnemonic and the register position; an address is an integer register."""
    assert places("riscv64", "feq.d `d0, `s0, `s1") == [(True, 0, "i"), (False, 0, "f"), (False, 1, "f")]
    assert places("riscv64", "fld `d0, {off}(`s0)") == [(True, 0, "f"), (False, 0, "i")]
    assert places("x86_64", "movsd qword ptr [`s1+8], `s0") == [(False, 1, "i"), (False, 0, "f")]
    assert places("aarch64", "cmp `s1, #0\n    fcvtzs `d0, `s0") == [(False, 1, "i"), (True, 0, "i"), (False, 0, "f")]
    assert places("aarch64", "ldr `d0, [`s0, #8]") == [(True, 0, "a"), (False, 0, "i")]


def test_asm_labels_inside_names() -> None:
    """A label whose routine name starts with L holds a second ".L" (`.LP.Lookup.B3`):
    the whole label is read, and a ".L" after a name character is not a label."""
    assert asm_labels("j .LP.Lookup.B3") == [".LP.Lookup.B3"]
    assert asm_labels("beq `s0, `s1, .LP.A.Li.B1 # x.Ly .Lz") == [".LP.A.Li.B1", ".Lz"]
    assert asm_labels("lea `d0, [rip + .LP.Loop1.frame]") == [".LP.Loop1.frame"]


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
@pytest.mark.parametrize("opt", [True, False])
@pytest.mark.parametrize("target", ["riscv64", "aarch64", "x86_64"])
def test_lnames_certificate(opt: bool, target: str, tmp_path: Path) -> None:
    """Routines named Lookup, List, Loop1 and a nested Li: Python's mirror and the Lean
    checker both accept the branch labels .LP.Lookup.B<n> (they used to be cut at the
    inner .L)."""
    from sable.compiler import Options, compile_source
    src = (Path(__file__).resolve().parent.parent / "examples" / "lnames.pas").read_text()
    res = compile_source(src, Options(optimize=opt, target=target))
    names = [f["name"] for f in res.cert["functions"]]
    assert "P.Lookup" in names
    for f in res.cert["functions"]:
        check_regalloc(f["regalloc"])
    c = tmp_path / "cert.json"
    c.write_text(json.dumps(res.cert))
    chk = checker()
    assert chk is not None
    p = subprocess.run([str(chk), str(c)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert p.returncode == 0, p.stdout


def lean_check(cert: dict[str, Any], tmp_path: Path) -> subprocess.CompletedProcess[str]:
    c = tmp_path / "cert.json"
    c.write_text(json.dumps(cert))
    chk = checker()
    assert chk is not None
    return subprocess.run([str(chk), str(c)], capture_output=True, text=True, stdin=subprocess.DEVNULL)


def mirror_rejects(cert: dict[str, Any]) -> list[str]:
    why = []
    for f in cert["functions"]:
        try:
            check_regalloc(f["regalloc"])
        except AssertionError as e:
            why.append(f"{f['name']}: {e}")
    return why


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
def test_bad_remat_is_rejected(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A wrong rematerialisation predicate (a review's: every ``ld`` into a virtual
    temp counts as rematerialisable) builds the loads of Queens' array again after
    the stores that change it, at K=9: the program prints something else, and both
    checkers reject the certificate, because a load is not a pure shape."""
    from sable.assem import Oper
    from sable.compiler import Options, compile_source, link_own, run_exe
    from sable.quadinterp import run
    from sable.driver import front
    from sable.target import Target
    orig = Target.remat

    def bad(self: Target, i: Any) -> bool:
        return orig(self, i) or (isinstance(i, Oper) and i.jumps is None and len(i.dst) == 1
                                 and i.dst[0] >= 32 and i.asm.startswith("ld "))
    src = (Path(__file__).resolve().parent.parent / "examples" / "queens.pas").read_text()
    monkeypatch.setattr(Target, "remat", bad)
    out = compile_source(src, Options(k=9))
    monkeypatch.setattr(Target, "remat", orig)
    loads = [r for f in out.cert["functions"] for r in f["regalloc"].get("remat", [])
             if r["def"]["asm"].startswith("ld ")]
    assert loads
    exe = tmp_path / "exe"
    exe.write_bytes(link_own(out.program))
    exe.chmod(0o755)
    _, m = front(src)
    want = run(m, b"")
    assert run_exe(exe, b"") != (want.output, want.code)
    assert any("is not rematerialisable" in w for w in mirror_rejects(out.cert))
    p = lean_check(out.cert, tmp_path)
    assert p.returncode == 1
    assert "regalloc FAIL: rematerialised instruction is not a pure shape of the target" in p.stdout
    # the same program, compiled right, rebuilds constants and frame addresses only
    good = compile_source(src, Options(k=9))
    assert any(f["regalloc"].get("remat") for f in good.cert["functions"])
    assert mirror_rejects(good.cert) == []
    assert lean_check(good.cert, tmp_path).returncode == 0


def recolour(r: dict[str, Any]) -> None:
    """``result`` again from ``instrs`` and ``color`` (as regalloc.apply_colour), so
    that a forged ``instrs`` fails only the rematerialisation checks."""
    col = dict((t, c) for t, c in r["color"])
    out = []
    for i in r["instrs"]:
        if i["kind"] == "label":
            out.append(i)
            continue
        j = dict(i, defs=[col.get(t, t) for t in i["defs"]], uses=[col.get(t, t) for t in i["uses"]])
        if i["kind"] != "move" or j["defs"] != j["uses"]:
            out.append(j)
    r["result"] = out


def forge(cert: dict[str, Any], how: str) -> dict[str, Any]:
    """One rematerialised copy of ``cert`` (the first function that has one), forged."""
    c = copy.deepcopy(cert)
    for f in c["functions"]:
        r = f["regalloc"]
        if not r.get("remat") or not r["remat"][0]["copies"]:
            continue
        e = r["remat"][0]
        x = e["copies"][0]
        ins = r["instrs"]
        k = next(k for k, i in enumerate(ins) if i["kind"] != "label" and x in i["defs"])
        if how == "value":
            # the copies and their original agree with each other, not with the input
            for i in [e["def"]] + [i for i in ins if i["kind"] != "label" and set(i["defs"]) & set(e["copies"])]:
                i.update(asm="li `d0, 12345", uses=[])
                i.pop("slot", None)
            recolour(r)
        elif how == "notremat":
            # a temp the input computes (an add or a load) said to be a constant built again
            t = next(i["defs"][0] for i in r["input"] if i["kind"] == "oper" and len(i["defs"]) == 1
                     and i["defs"][0] >= 32 and i["asm"].split()[0] in ("add", "ld", "lea", "ldr"))
            r["remat"].append({"temp": t, "def": dict(e["def"], defs=[t]), "copies": []})
        elif how == "missing":
            del r["remat"][0]
        elif how == "copies":
            e["copies"] = e["copies"][1:]
        elif how == "removed":
            r.pop("removed", None)
        elif how == "asm":
            ins[k]["asm"] = "li `d0, 12345"
        elif how == "orig":
            e["def"]["asm"] = "ld `d0, 0(`s0)"
            e["def"]["uses"] = [5]
        elif how == "occurs":
            e["temp"] = x
        elif how == "twice":
            ins.insert(k + 1, dict(ins[k]))
            ins[k + 1]["kind"] = "oper"
            ins.insert(k + 2, {"kind": "oper", "asm": "mv `d0, `s0", "defs": [5], "uses": [x], "jumps": None})
        return c
    raise AssertionError("no rematerialisation")


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
@pytest.mark.parametrize("how,why", [("asm", "copy differs"), ("orig", "not a pure shape"),
                                     ("occurs", "rematerialised temp still occurs"),
                                     ("twice", "copy differs"),
                                     ("value", "regalloc FAIL: rematerialised temp is not defined in input by its original"),
                                     ("notremat", "rematerialised temp is not defined in input by its original"),
                                     ("missing", "instrs is not input with rematerialisation and spill code"),
                                     ("copies", "instrs is not input with rematerialisation and spill code"),
                                     ("removed", "instrs is not input with rematerialisation and spill code")])
def test_forged_remat(how: str, why: str, tmp_path: Path) -> None:
    """Forged rematerialisation in a real certificate (examples/remat.pas at K=9):
    a copy whose asm differs, an original that loads, an original temp that still
    occurs, a copy used twice; against the input (doc/08-regalloc.md §12): copies
    and original that agree but build another value than the input's definition,
    a temp the input computes listed as rebuilt, an entry or a copy or the removed
    definitions left out. Both checkers reject it."""
    from sable.compiler import Options, compile_source
    src = (Path(__file__).resolve().parent.parent / "examples" / "remat.pas").read_text()
    cert = compile_source(src, Options(k=9)).cert
    bad = forge(cert, how)
    assert mirror_rejects(bad)
    p = lean_check(bad, tmp_path)
    assert p.returncode == 1 and why in p.stdout, p.stdout
    if how == "value":      # only the check against the input sees it
        assert "FAIL: rematerialised temp is not defined in input by its original\n" in p.stdout + "\n", p.stdout


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
@pytest.mark.parametrize("target", ["riscv64", "aarch64", "x86_64"])
def test_every_remat_is_recorded(target: str, monkeypatch: pytest.MonkeyPatch) -> None:
    """Every temp that ``rewrite`` rebuilds at -O, in every example at the largest
    and the smallest K, has its entry in the certificate's ``remat``, and every
    temp of the allocator's input whose definition ``dead_defs`` removes is in
    ``removed``; the certificates carry ``input`` and both checkers accept them
    (the alignment would reject a copy or a removed definition left out)."""
    import sable.regalloc as RA
    from sable.assem import defs
    from sable.compiler import Options, compile_source
    from sable.target import get
    orig_rewrite, orig_dead = RA.rewrite, RA.dead_defs
    rounds: list[tuple[set[int], set[int]]] = []

    def rewrite(f: Any, code: Any, spilled: Any, fresh: Any, *a: Any) -> Any:
        before = set(fresh)
        out = orig_rewrite(f, code, spilled, fresh, *a)
        cheap, remat = (a[2] or set()), (a[1] or {})
        gone = orig_dead(code, [t for t in spilled if t in cheap and t in remat], remat)
        rounds.append(({t for t in spilled if t in cheap and t in remat},
                       {d for k in gone for d in defs(code[k]) if d not in before}))
        return out
    monkeypatch.setattr(RA, "rewrite", rewrite)
    tg = get(target)
    n = 0
    for src in sorted((Path(__file__).resolve().parent.parent / "examples").glob("*.pas")):
        for k in (tg.kmax, tg.kmin):
            rounds.clear()
            cert = compile_source(src.read_text(), Options(k=k, target=target)).cert
            rebuilt = {t for r, _ in rounds for t in r}
            removed = {t for _, g in rounds for t in g}
            listed = {e["temp"] for f in cert["functions"] for e in f["regalloc"].get("remat", [])}
            gone = {t for f in cert["functions"] for t in f["regalloc"].get("removed", [])}
            assert rebuilt == listed, src.name
            assert removed == gone, src.name
            assert all("input" in f["regalloc"] for f in cert["functions"])
            assert mirror_rejects(cert) == [], src.name
            n += len(listed)
    assert n > 50
