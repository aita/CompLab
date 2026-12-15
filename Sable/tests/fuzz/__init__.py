"""Fuzzing the front end (lexer, parser, type checker, unit loading).

Generators of hostile inputs (``mutate``), Hypothesis tests on the Python
front end in-process (``tests/test_fuzz_front.py``), and a campaign that runs
the same inputs through the three compilers and compares them (``cross``).
Chapter: doc/22-fuzz.md.

Profiles, chosen with ``SABLE_FUZZ_PROFILE`` (separate from the property
tests' ``SABLE_HYPOTHESIS_PROFILE``, and never loaded globally, so the two
do not change each other's settings):

* ``fast`` (the default): a few dozen inputs per generator, for every run of
  pytest;
* ``thorough``: fifty times as many, no deadline. For a night.
"""

from __future__ import annotations

import os
from datetime import timedelta
from typing import Any, Callable, TypeVar

from hypothesis import HealthCheck, settings

PROFILE = os.environ.get("SABLE_FUZZ_PROFILE", "fast")
_SCALE = {"fast": 1, "thorough": 50}.get(PROFILE, 1)

F = TypeVar("F", bound=Callable[..., Any])


def fuzz_settings(n: int) -> Callable[[F], F]:
    """Hypothesis settings for a fuzz test of ``n`` examples (scaled)."""
    thorough = PROFILE == "thorough"
    s = settings(max_examples=max(1, n * _SCALE),
                 deadline=None if thorough else timedelta(seconds=10),
                 suppress_health_check=[HealthCheck.too_slow, HealthCheck.data_too_large,
                                        HealthCheck.filter_too_much, HealthCheck.large_base_example],
                 print_blob=True)
    return s
