"""An interpreter for Quad IR, before or after SSA (doc/03-quad.md §11).

Entry point: ``run(m, stdin)``, which gives a ``Result``. ``frame_layout``
is the frame the back end builds too (doc/09-emit.md).

It is the reference the optimisations are tested against: every pass must
leave what this prints unchanged. φ-functions are evaluated at the entry of
their block, all at once, with the values on the edge just taken.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass

from . import quad as Q
from .quad import Imm, Operand
from .runtime import DATA_BASE, Exit, Memory, Runtime


@dataclass(slots=True)
class Result:
    """What a run printed, its exit code, and how many instructions it executed."""
    output: bytes
    code: int
    steps: int
    fault: str = ""         # a bad address: the machine code gets SIGSEGV (code -11)


# The most instructions a run may execute before it is stopped.
FUEL = 50_000_000
SIGSEGV = -11
STACK_SIZE = 1 << 23        # 8 MiB, as the machine's stack
PAGE_SIZE = 4096            # the stack and the heap start on pages of their own


class OutOfFuel(Exception):
    """The run executed more instructions than its fuel allows."""


def outgoing_size(f: Q.Function) -> int:
    """The bytes at the bottom of the frame where the routine stores the
    arguments past the eighth of its calls (8 each, at sp, sp+8, ...): as
    many as its largest call needs."""
    n = 0
    for b in f.blocks.values():
        for q in b.body:
            if isinstance(q, Q.Call):
                n = max(n, len(q.args) - 8)
    return 8 * n


def frame_layout(f: Q.Function) -> tuple[dict[int, int], int]:
    """Offsets of slots below the frame pointer (ra and the old fp take 16
    bytes), and the size of the frame: the slots and, below them, at the
    stack pointer, the outgoing arguments (``outgoing_size``)."""
    off = 16
    offsets: dict[int, int] = {}
    for sid, s in f.slots.items():
        off += s.size
        off = (off + s.align - 1) // s.align * s.align
        offsets[sid] = -off
    return offsets, (off + outgoing_size(f) + 15) // 16 * 16


class Interp:
    """Runs a module on a simulated memory, with a Python model of the runtime."""

    def __init__(self, m: Q.Module, stdin: bytes, fuel: int) -> None:
        self.m = m
        self.funcs = {f.name: f for f in m.functions}

        # The static data is laid out from DATA_BASE, as the linker does; the
        # stack (STACK_SIZE) follows on pages of its own, then the heap, which
        # grows (runtime.Memory.grow) up to MEM_LIMIT. The machine code has the
        # stack at the top of the address space instead; no program sees where.
        self.labels: dict[str, int] = {}
        a = DATA_BASE
        for d in m.data:
            a = (a + d.align - 1) // d.align * d.align
            self.labels[d.label] = a
            a += d.size
        self.stack_top = (a + PAGE_SIZE - 1) // PAGE_SIZE * PAGE_SIZE + STACK_SIZE
        heap = self.stack_top + PAGE_SIZE
        self.mem = Memory(heap)
        for d in m.data:
            if d.init is not None:
                a = self.labels[d.label]
                self.mem.b[a:a + len(d.init)] = d.init
        self.rt = Runtime(self.mem, heap, stdin)

        self.layouts = {f.name: frame_layout(f) for f in m.functions}
        self.slot_offset: dict[int, int] = {}
        for f in m.functions:
            self.slot_offset.update(self.layouts[f.name][0])
        self.sp = self.stack_top
        self.fuel = fuel
        self.steps = 0

    def run(self) -> Result:
        """Run the main program to its end, a Halt, a run-time error or a bad address."""
        # A Pascal call is a Python call: room for as many as the 8 MiB stack holds.
        limit = sys.getrecursionlimit()
        sys.setrecursionlimit(max(limit, 1_000_000))
        fault = ""
        try:
            self.call(self.funcs[self.m.main], [], None)
            code = 0
        except Exit as e:
            code = e.code
        except MemoryError as e:            # a bad address or a stack overflow
            code, fault = SIGSEGV, str(e)
        finally:
            sys.setrecursionlimit(limit)
        return Result(bytes(self.rt.out), code, self.steps, fault)

    def call(self, f: Q.Function, args: list[int], link: int | None) -> int:
        """Run function f with these arguments and static link; its result (0 for a procedure)."""
        # A new frame below the caller's.
        size = self.layouts[f.name][1]
        fp = self.sp
        self.sp -= size
        if self.sp < self.stack_top - STACK_SIZE:
            raise MemoryError("stack overflow")
        env: dict[int, int] = dict(zip(f.params, args))
        if f.link is not None:
            assert link is not None
            env[f.link] = link

        prev: int | None = None         # the block control came from, for the φs
        b = f.blocks[f.entry]
        try:
            while True:
                if b.phis:
                    assert prev is not None
                    new = {p.dst: _value(env, p.args[prev]) for p in b.phis}
                    env.update(new)
                for q in b.body:
                    self.tick()
                    self.execute(q, env, fp)

                self.tick()                     # a loop of empty blocks must stop too
                match b.term:
                    case Q.Branch(rel=r, a=x, b=y, then=bt, else_=be):
                        nxt = bt if Q.evaluate(r, _value(env, x), _value(env, y)) else be
                    case Q.Jump(target=tg):
                        nxt = tg
                    case Q.Ret(value=v):
                        return 0 if v is None else _value(env, v)
                prev = b.id
                b = f.blocks[nxt]
        finally:
            self.sp = fp

    def tick(self) -> None:
        """Count one instruction executed; stop the run when the fuel is spent."""
        self.steps += 1
        if self.steps > self.fuel:
            raise OutOfFuel()

    def execute(self, q: Q.Quad, env: dict[int, int], fp: int) -> None:
        """Execute one instruction of a block body, in the frame at fp."""
        def val(o: Operand) -> int:
            return o.value if isinstance(o, Imm) else env[o]

        match q:
            case Q.Bin(dst=d, op=op, a=x, b=y):
                env[d] = Q.evaluate(op, val(x), val(y))
            case Q.Copy(dst=d, src=x):
                env[d] = val(x)
            case Q.Load(dst=d, base=bs, off=o, width=w):
                env[d] = self.mem.load(env[bs] + o, w)
            case Q.Store(base=bs, off=o, src=x, width=w):
                self.mem.store(env[bs] + o, val(x), w)
            case Q.FrameAddr(dst=d, slot=s, base=bs):
                base = fp if bs is None else env[bs]
                env[d] = base + (0 if s is None else self.slot_offset[s])
            case Q.Addr(dst=d, sym=n):
                env[d] = self.labels[n]
            case Q.Call(dst=d, fn=fn, args=xs, link=lk):
                vs = [val(x) for x in xs]
                if fn in self.funcs:
                    r = self.call(self.funcs[fn], vs, None if lk is None else val(lk))
                else:
                    r = self.rt.call(fn, vs)
                if d is not None:
                    env[d] = r
            case Q.Check(code=c, rel=r, a=x, b=y):
                if not Q.evaluate(r, val(x), val(y)):
                    self.rt.fail(c)
            case Q.Phi():
                raise AssertionError("φ inside a block body")


def _value(env: dict[int, int], o: Operand) -> int:
    """The value of an operand in a frame's environment."""
    return o.value if isinstance(o, Imm) else env[o]


def run(m: Q.Module, stdin: bytes = b"", fuel: int = FUEL) -> Result:
    """Run a module with this input."""
    return Interp(m, stdin, fuel).run()
