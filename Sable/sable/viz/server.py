"""--serve: the visualiser as a local web application with an editor.

The page is the same viewer that ``--viz`` writes, with one more tab in
which the program can be edited. Compiling sends the source to this server,
which runs the whole pipeline with tracing on and answers with the new page
data; the program is also run, in the Quad IR interpreter (with a step limit),
so no RISC-V toolchain is needed.

The server listens on 127.0.0.1 only and uses nothing but the standard
library.
"""

from __future__ import annotations

import json
import time
import traceback
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from ..compiler import Options, compile_module
from ..driver import front
from ..quadinterp import OutOfFuel, run
from ..source import CompileError
from .page import render

EXAMPLES = Path(__file__).resolve().parent.parent.parent / "examples"
MAX_SOURCE = 200_000
FUEL = 20_000_000


def build(title: str, source: str, stdin: str, optimize: bool, k: int) -> dict[str, Any]:
    t0 = time.perf_counter()
    try:
        _, m = front(source)
    except CompileError as e:
        return {"errors": [f"{p}: {msg}" for p, msg in e.diags]}
    note = ""
    try:
        r = run(m, stdin.encode(), FUEL)
        output, code = r.output.decode(errors="replace"), r.code
    except OutOfFuel:
        output, code, note = "", 0, f"{FUEL:,} ステップで打ち切った"
    except (MemoryError, RecursionError) as e:
        output, code, note = "", 0, f"実行できなかった：{type(e).__name__}"
    # The interpreter does not change the module, so the same one is compiled.
    out = compile_module(m, Options(optimize=optimize, k=max(9, min(25, k)), trace=True))
    assert out.trace is not None
    page = {"title": title, "source": source, **out.trace}
    return {"page": page, "output": output, "code": code, "note": note,
            "stats": out.stats, "ms": round((time.perf_counter() - t0) * 1000)}


class Handler(BaseHTTPRequestHandler):
    initial: dict[str, Any] = {}

    def send(self, status: int, body: bytes, ctype: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def json(self, obj: Any, status: int = 200) -> None:
        self.send(status, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8")

    def do_GET(self) -> None:
        path = self.path.split("?")[0]
        if path in ("/", "/index.html"):
            d = self.initial
            html = render(d["title"], d["source"], {k: v for k, v in d.items() if k not in ("title", "source")})
            self.send(200, html.encode(), "text/html; charset=utf-8")
        elif path == "/examples":
            self.json(sorted(p.name for p in EXAMPLES.glob("*.pas")))
        elif path.startswith("/examples/"):
            name = Path(path.removeprefix("/examples/")).name
            p = EXAMPLES / name
            if p.suffix != ".pas" or not p.exists():
                self.json({"error": "no such example"}, 404)
                return
            inp = p.with_suffix(".in")
            self.json({"source": p.read_text(), "stdin": inp.read_text() if inp.exists() else ""})
        else:
            self.json({"error": "not found"}, 404)

    def do_POST(self) -> None:
        if self.path != "/compile":
            self.json({"error": "not found"}, 404)
            return
        n = int(self.headers.get("Content-Length", "0"))
        if n > MAX_SOURCE:
            self.json({"errors": ["プログラムが大きすぎる"]}, HTTPStatus.REQUEST_ENTITY_TOO_LARGE)
            return
        try:
            req = json.loads(self.rfile.read(n))
            self.json(build(str(req.get("title", "edited.pas")), str(req["source"]), str(req.get("stdin", "")),
                            bool(req.get("optimize", True)), int(req.get("k", 25))))
        except Exception as e:                      # a compiler bug must not kill the server
            traceback.print_exc()
            self.json({"errors": [f"内部エラー：{type(e).__name__}: {e}"]}, 500)

    def log_message(self, format: str, *args: Any) -> None:
        pass


def serve(source: Path | None, port: int) -> int:
    src = source if source is not None else EXAMPLES / "gcd.pas"
    first = build(src.name, src.read_text(), "", True, 25)
    if "errors" in first:
        for e in first["errors"]:
            print(f"{src}:{e}")
        first = build("empty.pas", "program Empty;\nbegin\nend.\n", "", True, 25)
    Handler.initial = {**first["page"], "server": True}
    httpd = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"Sable visualiser: http://127.0.0.1:{port}/   (Ctrl+C to stop)")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
    return 0
