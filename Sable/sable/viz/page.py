"""--viz: one self-contained HTML page that replays what the compiler did.

The trace is embedded as JSON; the viewer is plain JavaScript and SVG with no
library and no network access, so the page opens from a file anywhere.

The book's chapter is doc/10-viz.md §2. Entry points: ``render`` and
``write_page``.
"""

from __future__ import annotations

import html
import json
from importlib import resources
from pathlib import Path
from typing import Any


def render(title: str, source: str, trace: dict[str, Any]) -> str:
    """The viewer page with the title, the source and the trace filled in."""
    data = json.dumps({"title": title, "source": source, **trace}, ensure_ascii=False)
    data = data.replace("</", "<\\/")            # so that no "</script>" ends the data early
    page = resources.files("sable.viz").joinpath("viewer.html").read_text()
    return page.replace("@@TITLE@@", html.escape(title)).replace("@@DATA@@", data)


def write_page(path: Path, title: str, source: str, trace: dict[str, Any]) -> None:
    """Write the page that ``render`` makes to ``path``."""
    path.write_text(render(title, source, trace))
