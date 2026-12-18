"""The run-time library, in Python, for the interpreters.

``runtime/rt.s`` is the same library in RISC-V assembly; the two must
behave identically, and the end-to-end tests compare them through every
example. Both are written against the calling convention: arguments in
order, one 64-bit result.

The book's chapter is doc/09-emit.md §5. Entry points: ``Runtime`` and
``Memory``, used by quadinterp.py.
"""

from __future__ import annotations

import struct
from collections.abc import Callable

MEM_SIZE = 1 << 25            # 32 MiB of guest memory
DATA_BASE = 0x10000
STACK_TOP = MEM_SIZE - 16

# The meaning of each run-time error code, as Turbo Pascal numbers them (the
# table of doc/09-emit.md §5); the program prints only "Runtime error N".
RUNTIME_ERRORS = {200: "Division by zero", 201: "Range check error",
                  203: "Heap overflow error", 204: "Invalid pointer operation",
                  106: "Invalid numeric format", 207: "Invalid floating point operation"}


class Exit(Exception):
    """The program stopped (halt, or a runtime error) with exit code ``code``."""

    def __init__(self, code: int) -> None:
        self.code = code


class Memory:
    """The guest's memory: MEM_SIZE bytes, little-endian, the first page unmapped."""

    def __init__(self) -> None:
        self.b = bytearray(MEM_SIZE)

    def check(self, a: int, n: int) -> None:
        """Fail unless the ``n`` bytes at ``a`` are all in mapped memory."""
        if not (0x1000 <= a and a + n <= MEM_SIZE):
            raise MemoryError(f"bad address {a:#x}")

    def load(self, a: int, w: int) -> int:
        """The byte (w = 1, unsigned) or the signed 64-bit word at ``a``."""
        self.check(a, w)
        if w == 1:
            return self.b[a]
        return int(struct.unpack_from("<q", self.b, a)[0])

    def store(self, a: int, v: int, w: int) -> None:
        """Write ``v`` at ``a`` as a byte (w = 1) or a 64-bit word, wrapping it."""
        self.check(a, w)
        if w == 1:
            self.b[a] = v & 255
        else:
            struct.pack_into("<q", self.b, a, ((v + (1 << 63)) % (1 << 64)) - (1 << 63))

    def pstr(self, a: int) -> bytes:
        """The Pascal string at ``a``: a length byte, then the characters."""
        n = self.load(a, 1)
        return bytes(self.b[a + 1:a + 1 + n])

    def set_pstr(self, a: int, s: bytes, maxlen: int) -> None:
        """Store ``s``, cut to ``maxlen`` characters, as a Pascal string at ``a``."""
        s = s[:maxlen]
        self.check(a, len(s) + 1)
        self.b[a] = len(s)
        self.b[a + 1:a + 1 + len(s)] = s


class Runtime:
    """The library's routines: ``rt_<name>`` implements ``__rt_<name>``."""

    def __init__(self, mem: Memory, heap: int, stdin: bytes) -> None:
        self.mem = mem
        self.heap = heap
        self.out = bytearray()
        self.inp = stdin
        self.ip = 0
        self.table: dict[str, Callable[..., int]] = {
            name[3:]: getattr(self, name) for name in dir(self) if name.startswith("rt_")}

    def call(self, name: str, args: list[int]) -> int:
        """Call the routine ``name`` (with or without its ``__rt_`` prefix); a procedure returns 0."""
        fn = self.table.get(name.removeprefix("__rt_"))
        if fn is None:
            raise KeyError(f"no runtime routine {name}")
        r = fn(*args)
        return 0 if r is None else r

    def fail(self, code: int) -> None:
        """Stop with a runtime error, as rt.s reports it."""
        self.out += f"Runtime error {code}\n".encode()
        raise Exit(code)

    # Output. Every writer right-aligns its text in a field of width w.
    def pad(self, s: bytes, w: int) -> None:
        self.out += b" " * max(0, w - len(s)) + s

    def rt_write_int(self, v: int, w: int) -> None:
        self.pad(str(v).encode(), w)

    def rt_write_char(self, c: int, w: int) -> None:
        self.pad(bytes([c & 255]), w)

    def rt_write_bool(self, b: int, w: int) -> None:
        self.pad(b"TRUE" if b & 255 else b"FALSE", w)

    def rt_write_str(self, a: int, w: int) -> None:
        self.pad(self.mem.pstr(a), w)

    def rt_writeln(self) -> None:
        self.out += b"\n"

    # Input, from the bytes given as stdin; peek is -1 at the end.
    def peek(self) -> int:
        return self.inp[self.ip] if self.ip < len(self.inp) else -1

    def rt_read_int(self) -> int:
        """Skip white space, then read an optionally signed decimal integer (error 106 if none)."""
        while self.peek() in (32, 9, 13, 10):     # " \t\r\n"; -1 at the end of the input
            self.ip += 1
        neg = False
        if self.peek() in (ord("-"), ord("+")):
            neg = self.peek() == ord("-")
            self.ip += 1
        if not (ord("0") <= self.peek() <= ord("9")):
            self.fail(106)
        v = 0
        while ord("0") <= self.peek() <= ord("9"):
            v = v * 10 + self.peek() - ord("0")
            self.ip += 1
        return -v if neg else v

    def rt_read_char(self) -> int:
        """The next character; at the end of the input, Ctrl-Z (26)."""
        c = self.peek()
        if c == -1:
            return 26
        self.ip += 1
        return c

    def rt_read_str(self, a: int, maxlen: int) -> None:
        """Read up to the end of the line (not past it), at most ``maxlen`` characters."""
        s = bytearray()
        while self.peek() not in (-1, ord("\n")) and len(s) < maxlen:
            s.append(self.peek())
            self.ip += 1
        self.mem.set_pstr(a, bytes(s), maxlen)

    def rt_readln(self) -> None:
        """Skip past the next end of line."""
        while self.peek() != -1:
            c = self.peek()
            self.ip += 1
            if c == ord("\n"):
                break

    # Strings: Pascal strings of at most 255 characters.
    def rt_str_assign(self, dst: int, maxlen: int, src: int) -> None:
        self.mem.set_pstr(dst, self.mem.pstr(src), maxlen)

    def rt_str_concat(self, dst: int, a: int, b: int) -> None:
        self.mem.set_pstr(dst, self.mem.pstr(a) + self.mem.pstr(b), 255)

    def rt_str_cmp(self, a: int, b: int) -> int:
        x, y = self.mem.pstr(a), self.mem.pstr(b)
        return (x > y) - (x < y)

    def rt_str_copy(self, dst: int, s: int, i: int, n: int) -> None:
        """Copy(s, i, n): n characters from position i (1-based), as many as there are."""
        src = self.mem.pstr(s)
        if i < 1:
            i = 1
        part = src[i - 1:i - 1 + max(0, n)] if i <= len(src) else b""
        self.mem.set_pstr(dst, part, 255)

    def rt_str_pos(self, sub: int, s: int) -> int:
        """Pos(sub, s): the 1-based position of sub in s, 0 if absent or empty."""
        x, y = self.mem.pstr(sub), self.mem.pstr(s)
        if not x:
            return 0
        return y.find(x) + 1

    def rt_int_str(self, v: int, dst: int, maxlen: int, w: int) -> None:
        """Str(v:w, dst): right-aligned in w columns, as Write does, then cut to maxlen."""
        d = str(v).encode()
        self.mem.set_pstr(dst, b" " * min(max(w - len(d), 0), 255) + d, maxlen)

    def rt_upcase(self, c: int) -> int:
        return c - 32 if ord("a") <= c <= ord("z") else c

    # Memory blocks and the heap, which only grows.
    def rt_memcpy(self, dst: int, src: int, n: int) -> None:
        self.mem.check(dst, n)
        self.mem.check(src, n)
        self.mem.b[dst:dst + n] = self.mem.b[src:src + n]

    def rt_memzero(self, dst: int, n: int) -> None:
        self.mem.check(dst, n)
        self.mem.b[dst:dst + n] = bytes(n)

    def rt_new(self, n: int) -> int:
        """New: n zeroed bytes from the heap, 8-byte aligned (error 203 when it meets the stack)."""
        a = self.heap
        self.heap += (max(n, 1) + 7) & ~7
        if self.heap >= STACK_TOP - (1 << 22):
            self.fail(203)
        self.rt_memzero(a, n)
        return a

    # Sets of 0..255, 32 bytes: bit x of byte x // 8.
    def bit(self, s: int, x: int) -> int:
        return (self.mem.b[s + (x >> 3)] >> (x & 7)) & 1

    def rt_set_in(self, x: int, s: int) -> int:
        return self.bit(s, x) if 0 <= x <= 255 else 0

    def rt_set_range(self, s: int, a: int, b: int) -> None:
        for x in range(max(a, 0), min(b, 255) + 1):
            self.mem.b[s + (x >> 3)] |= 1 << (x & 7)

    def binop(self, dst: int, a: int, b: int, f: Callable[[int, int], int]) -> None:
        """dst := f(a, b), byte by byte, for the 32 bytes of a set."""
        for k in range(32):
            self.mem.b[dst + k] = f(self.mem.b[a + k], self.mem.b[b + k]) & 255

    def rt_set_union(self, dst: int, a: int, b: int) -> None:
        self.binop(dst, a, b, lambda x, y: x | y)

    def rt_set_inter(self, dst: int, a: int, b: int) -> None:
        self.binop(dst, a, b, lambda x, y: x & y)

    def rt_set_diff(self, dst: int, a: int, b: int) -> None:
        self.binop(dst, a, b, lambda x, y: x & ~y)

    def rt_set_eq(self, a: int, b: int) -> int:
        return int(self.mem.b[a:a + 32] == self.mem.b[b:b + 32])

    def rt_set_le(self, a: int, b: int) -> int:
        return int(all(x & ~y == 0 for x, y in zip(self.mem.b[a:a + 32], self.mem.b[b:b + 32])))

    def rt_halt(self, n: int) -> None:
        raise Exit(n)
