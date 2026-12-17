"""The peephole optimiser (-O, doc/21-backopt.md §17): a window of one or two
instructions slides over the allocated code, and a table of rules rewrites
what it sees.

It works on the instructions over temps that the allocator returns, with
their colours. The certificate (doc/08-regalloc.md §10, §12) stays the
allocator's: it describes the code before this pass and the scheduler, which
nothing certifies (doc/21-backopt.md §19). Every rule asks the colours, never the temps' numbers, whether two operands
are the same register, so the decisions do not depend on how temps are
named.

First the moves whose two ends got the same colour, which the emitter drops,
are taken out by naming their two temps alike (``merge_moves``): two
instructions that are next to each other in the output are then next to each
other in the code. Then the rules, at each instruction ``identity`` first, then the window of
two, ``reload`` and then the rest in this order:

* ``reload``    (window 2) a spill slot loaded right after it is stored:
  a move from the stored register (none, if it is the same register).
* ``identity``  (window 1) an operation that does nothing, ``addi d, s, 0``,
  a shift by 0, ``andi d, s, -1``, ``imul d, s, 1``: a move (none at all if
  ``d`` and ``s`` share a register).
* ``fold``      (window 2) two additions of constants to one register, the
  second reading what the first wrote into the same register: one addition
  of the sum, a move if the sum is 0. The immediate must fit.
* ``lea``       (x86-64) ``mov d, a`` and ``add d, b`` (or ``add d, n``):
  ``lea d, [a+b]`` (``lea d, [a+n]``).
* ``index``     (AArch64) ``add p, b, i`` and a load or a store at ``[p, #0]``
  where ``p`` is not live after it: ``[b, i]``.
* ``scaled``    (AArch64) ``lsl t, i, #3`` and a 64-bit load or store at
  ``[b, t]`` where ``t`` is not live after it: ``[b, i, lsl #3]``.

None of them looks at the flags: a compare and the branch or set that reads
it are one instruction (``Oper``) on every target, so the flags never live
from one instruction to the next. None touches an instruction with a slot,
a jump, or the stack or frame pointer or the zero register.

Entry point: ``peephole``; the rules are the methods of ``Rules``.
"""

from __future__ import annotations

from collections.abc import Callable

from .assem import Instr, LabelI, MoveI, Oper
from .liveness import liveness
from .target import Target

type Colour = dict[int, int]
type PairRule = Callable[[Instr, Instr, set[int]], Instr | None]

# The templates of the operations that do nothing to their one source, per target.
IDENTITIES = {
    "riscv64": frozenset({"addi `d0, `s0, 0", "ori `d0, `s0, 0", "xori `d0, `s0, 0", "slli `d0, `s0, 0",
                          "srli `d0, `s0, 0", "srai `d0, `s0, 0", "andi `d0, `s0, -1"}),
    "aarch64": frozenset({"add `d0, `s0, #0", "sub `d0, `s0, #0", "lsl `d0, `s0, #0", "lsr `d0, `s0, #0",
                          "asr `d0, `s0, #0"}),
    "x86_64": frozenset({"add `d0, 0", "sub `d0, 0", "or `d0, 0", "xor `d0, 0", "shl `d0, 0", "shr `d0, 0",
                         "sar `d0, 0", "and `d0, -1", "imul `d0, `s0, 1"}),
}


def merge_moves(code: list[Instr], colour: Colour, copies: set[int]) -> list[Instr]:
    """The temps joined by moves whose ends have one colour become one temp: the
    least of them, but never a copy of a rematerialised temp (whose single use
    the certificate checks) when another can be. The moves go."""
    parent: dict[int, int] = {}

    def find(t: int) -> int:
        while t in parent:
            t = parent[t]
        return t

    for i in code:
        if isinstance(i, MoveI) and colour.get(i.dst, i.dst) == colour.get(i.src, i.src):
            a, b = find(i.dst), find(i.src)
            if a != b:
                # the representative: not a copy if possible, then the smaller number
                lo, hi = (a, b) if (a in copies, a) < (b in copies, b) else (b, a)
                parent[hi] = lo

    out: list[Instr] = []
    for i in code:
        if isinstance(i, MoveI):
            d, s = find(i.dst), find(i.src)
            if d != s:
                out.append(MoveI(i.asm, d, s))
        elif isinstance(i, Oper):
            out.append(Oper(i.asm, [find(t) for t in i.dst], [find(t) for t in i.src], i.jumps, i.slot))
        else:
            out.append(i)
    return out


def number(s: str) -> int | None:
    """A decimal integer, perhaps negative, and nothing else."""
    digits = s[1:] if s.startswith("-") else s
    return int(s) if digits and all("0" <= c <= "9" for c in digits) else None


def after(asm: str, prefix: str) -> int | None:
    """The number that follows ``prefix`` in ``asm`` and ends it, if that is what ``asm`` is."""
    return number(asm[len(prefix):]) if asm.startswith(prefix) else None


class Rules:
    """The rules for one target, and what they need to know of it."""

    def __init__(self, tg: Target, colour: Colour, spills: set[int]) -> None:
        self.tg, self.colour, self.spills = tg, colour, spills
        self.load, self.store = tg.spill_load(0, 0).asm, tg.spill_store(0, 0).asm
        # the registers no rule touches: fp, the zero register, and sp where it is a temp
        sp = {"riscv64": 2, "x86_64": 5}.get(tg.name)
        self.fixed = {tg.fp} | ({tg.zero} if tg.zero is not None else set()) | ({sp} if sp is not None else set())

    def reg(self, t: int) -> int:
        """The register of temp ``t``."""
        return self.colour.get(t, t)

    def plain(self, *ts: int) -> bool:
        """Whether none of ``ts`` is in a register that no rule may touch."""
        return all(self.reg(t) not in self.fixed for t in ts)

    def move(self, d: int, s: int) -> MoveI:
        """A register move, of the floating-point registers' kind if ``d`` is in
        one (doc/23-real.md §5: AArch64 spills both kinds with the same asm)."""
        return MoveI(self.tg.fmove_asm if self.reg(d) >= 32 else self.tg.move_asm, d, s)

    def identity(self, i: Instr) -> Instr | None:
        """Window 1: an operation that leaves its source as it is becomes a move."""
        if not (isinstance(i, Oper) and i.jumps is None and i.slot is None and len(i.dst) == 1 and len(i.src) == 1
                and self.plain(i.dst[0], i.src[0])):
            return None
        if i.asm not in IDENTITIES.get(self.tg.name, IDENTITIES["x86_64"]):
            return None
        return self.move(i.dst[0], i.src[0])

    def reload(self, x: Instr, y: Instr) -> Instr | None:
        """A spill slot read back right after it is written: the value is still in
        the register that was stored. Only the load changes (into a move); the
        store stays for the later loads."""
        if not (isinstance(x, Oper) and isinstance(y, Oper) and x.asm == self.store and y.asm == self.load
                and x.slot is not None and x.slot == y.slot and x.slot in self.spills
                and self.reg(x.src[1]) == self.reg(y.src[0])):
            return None
        return self.move(y.dst[0], x.src[0])

    def addend(self, i: Instr) -> int | None:
        """``n`` if ``i`` adds the constant ``n`` to one register into one."""
        if not (isinstance(i, Oper) and i.jumps is None and i.slot is None and len(i.dst) == 1 and len(i.src) == 1):
            return None
        name = self.tg.name
        if name == "riscv64":
            return after(i.asm, "addi `d0, `s0, ")
        if name == "aarch64":
            n = after(i.asm, "add `d0, `s0, #")
            if n is not None:
                return n
            n = after(i.asm, "sub `d0, `s0, #")
            return None if n is None else -n
        n = after(i.asm, "add `d0, ")
        if n is not None:
            return n
        n = after(i.asm, "sub `d0, ")
        return None if n is None else -n

    def add_imm(self, d: int, s: int, n: int) -> Instr | None:
        """d := s + n in one instruction, if the immediate fits."""
        if n == 0:
            return self.move(d, s)
        name = self.tg.name
        if name == "riscv64":
            return Oper(f"addi `d0, `s0, {n}", [d], [s]) if -2048 <= n < 2048 else None
        if name == "aarch64":
            if not -4096 < n < 4096:
                return None
            return Oper(f"add `d0, `s0, #{n}" if n > 0 else f"sub `d0, `s0, #{-n}", [d], [s])
        return Oper(f"add `d0, {n}", [d], [s]) if -(1 << 31) <= n < 1 << 31 else None

    def fold(self, x: Instr, y: Instr, live: set[int]) -> Instr | None:
        """Two additions of constants to one register: one addition of the sum."""
        a, b = self.addend(x), self.addend(y)
        if a is None or b is None or not isinstance(x, Oper) or not isinstance(y, Oper):
            return None
        r = self.reg(x.dst[0])
        if self.reg(y.src[0]) != r or self.reg(y.dst[0]) != r or not self.plain(x.dst[0], x.src[0]):
            return None
        return self.add_imm(y.dst[0], x.src[0], a + b)

    def lea(self, x: Instr, y: Instr, live: set[int]) -> Instr | None:
        """x86-64: ``mov d, a`` then ``add d, b`` (or ``add d, n``) is one ``lea``."""
        if not (self.tg.name == "x86_64" and isinstance(x, MoveI) and isinstance(y, Oper)
                and y.jumps is None and y.slot is None and len(y.dst) == 1 and y.src):
            return None
        d, a = x.dst, x.src
        r = self.reg(d)
        if self.reg(a) == r or self.reg(y.dst[0]) != r or self.reg(y.src[0]) != r or not self.plain(d, a):
            return None
        if y.asm == "add `d0, `s1" and len(y.src) == 2:
            b = a if self.reg(y.src[1]) == r else y.src[1]
            return Oper("lea `d0, [`s0+`s1]", [y.dst[0]], [a, b]) if self.plain(b) else None
        if len(y.src) != 1:
            return None
        n = after(y.asm, "add `d0, ")
        if n is None:
            m = after(y.asm, "sub `d0, ")
            n = None if m is None else -m
        if n is None or n == 0 or not -(1 << 31) <= n < 1 << 31:
            return None
        return Oper(f"lea `d0, [`s0{'+' if n > 0 else '-'}{abs(n)}]", [y.dst[0]], [a])

    # AArch64's addressing modes that take the address computation in: a load or
    # store at [p, #0] where p = b + i, and one at [b, t] where t = i << 3.
    INDEX = {"ldr `d0, [`s0, #0]": "ldr `d0, [`s0, `s1]", "ldrb `d0.w, [`s0, #0]": "ldrb `d0.w, [`s0, `s1]",
             "str `s0, [`s1, #0]": "str `s0, [`s1, `s2]", "strb `s0.w, [`s1, #0]": "strb `s0.w, [`s1, `s2]"}
    SCALED = {"ldr `d0, [`s0, `s1]": "ldr `d0, [`s0, `s1, lsl #3]",
              "str `s0, [`s1, `s2]": "str `s0, [`s1, `s2, lsl #3]"}

    def address(self, x: Instr, y: Instr, live: set[int], shape: str, table: dict[str, str]) -> Instr | None:
        """``x`` computes ``p`` from ``b`` and ``i`` (the shape); ``y`` loads or
        stores at the address ``p`` (its last source), and ``p`` dies there."""
        if not (self.tg.name == "aarch64" and isinstance(x, Oper) and isinstance(y, Oper) and x.asm == shape
                and x.jumps is None and x.slot is None and y.jumps is None and y.slot is None
                and len(x.dst) == 1 and y.asm in table):
            return None
        p = x.dst[0]
        r = self.reg(p)
        if not self.plain(p, *x.src) or self.reg(y.src[-1]) != r:
            return None
        if y.dst:                                       # a load: p dies if the load overwrites it
            if not (self.reg(y.dst[0]) == r or p not in live):
                return None
        elif p in live or any(self.reg(t) == r for t in y.src[:-1]):
            return None
        return Oper(table[y.asm], list(y.dst), y.src[:-1] + x.src)

    def index(self, x: Instr, y: Instr, live: set[int]) -> Instr | None:
        """AArch64: ``add p, b, i`` and an access at ``[p, #0]``: ``[b, i]``."""
        if not isinstance(y, Oper) or len(y.src) != (1 if y.dst else 2):
            return None
        return self.address(x, y, live, "add `d0, `s0, `s1", self.INDEX)

    def scaled(self, x: Instr, y: Instr, live: set[int]) -> Instr | None:
        """AArch64: ``lsl t, i, #3`` and an access at ``[b, t]``: ``[b, i, lsl #3]``."""
        if not isinstance(y, Oper) or len(y.src) != (2 if y.dst else 3) or not isinstance(x, Oper) or len(x.dst) != 1:
            return None
        if self.reg(y.src[-2]) == self.reg(x.dst[0]):   # the base is the shifted register too
            return None
        return self.address(x, y, live, "lsl `d0, `s0, #3", self.SCALED)

    def pairs(self) -> list[PairRule]:
        """The rules of window 2 after ``reload``, in the order they are tried."""
        return [self.fold, self.lea, self.index, self.scaled]


def peephole(code: list[Instr], colour: Colour, tg: Target, copies: set[int],
             spills: set[int]) -> tuple[list[Instr], int]:
    """The rewritten code and the number of rewrites. ``spills``: the routine's
    spill slots, which only the allocator's spill code reads and writes."""
    code = merge_moves(code, colour, copies)
    live = liveness(code) if tg.name == "aarch64" else None
    rules = Rules(tg, colour, spills)
    pairs = rules.pairs()
    out: list[Instr] = []
    rewrites = 0
    for k, i in enumerate(code):
        single = rules.identity(i)
        if single is not None:
            rewrites += 1
            i = single
        out.append(i)
        live_here = live[k] if live is not None else set()

        # the last two of the output, as long as a rule rewrites them (a joined
        # instruction may join the one before it in turn)
        while len(out) >= 2 and not isinstance(out[-2], LabelI) and not isinstance(out[-1], LabelI):
            new = rules.reload(out[-2], out[-1])
            if new is not None:
                out[-1] = new
                rewrites += 1
                continue
            for rule in pairs:
                new = rule(out[-2], out[-1], live_here)
                if new is not None:
                    out[-2:] = [new]
                    rewrites += 1
                    break
            else:
                break

    # the moves the rules made whose ends share a register go too
    return merge_moves(out, colour, copies), rewrites
