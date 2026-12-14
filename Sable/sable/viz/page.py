"""--viz: one self-contained HTML page that replays what the compiler did.

The trace is embedded as JSON; the viewer is plain JavaScript and SVG with no
library and no network access, so the page opens from a file anywhere.
"""

from __future__ import annotations

import html
import json
from importlib import resources
from pathlib import Path
from typing import Any


def render(title: str, source: str, trace: dict[str, Any]) -> str:
    data = json.dumps({"title": title, "source": source, **trace}, ensure_ascii=False)
    data = data.replace("</", "<\\/")
    page = resources.files("sable.viz").joinpath("viewer.html").read_text()
    return page.replace("@@TITLE@@", html.escape(title)).replace("@@DATA@@", data)


def write_page(path: Path, title: str, source: str, trace: dict[str, Any]) -> None:
    path.write_text(render(title, source, trace))
