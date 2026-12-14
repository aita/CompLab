"""Normalise a Quad JSON file (QUAD.md) for comparison: blocks and slots
sorted by id, immediates folded to signed 64 bits. Prints the result."""
import json
import sys


def fold(v):
    if isinstance(v, dict):
        if set(v) == {"imm"}:
            x = v["imm"] & ((1 << 64) - 1)
            return {"imm": x - (1 << 64) if x >> 63 else x}
        return {k: fold(x) for k, x in v.items()}
    if isinstance(v, list):
        return [fold(x) for x in v]
    return v


def norm(m):
    m = fold(m)
    for f in m["functions"]:
        f["blocks"].sort(key=lambda b: b["id"])
        f["slots"].sort(key=lambda s: s[0])
    m.pop("exports", None)
    return m

