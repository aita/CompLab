"""The optimisations, run at -O (pipeline.py says in which order).

The textbook scalar passes on SSA are sccp.py and simple.py (doc/05-scalar.md).
The rest is advanced (doc/19-promote.md, doc/21-backopt.md, doc/23-real.md):
promote, inplace, inline and sincos run before SSA; loads and arith on SSA.
"""
