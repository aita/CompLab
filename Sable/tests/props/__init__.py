"""Property-based tests: shared settings.

Profiles, chosen with ``SABLE_HYPOTHESIS_PROFILE``:

* ``dev`` (the default): few examples, a deadline loose enough for a laptop;
* ``ci``: the same counts, derandomized (the same examples on every run), no
  example database, no deadline (shared runners are slow and noisy);
* ``thorough``: ten times the examples, no deadline. For a night, not for CI.

Each test asks for ``examples(n)``: ``n`` scaled by the profile.
"""

from __future__ import annotations

import os
from datetime import timedelta

from hypothesis import HealthCheck, settings

PROFILE = os.environ.get("SABLE_HYPOTHESIS_PROFILE", "dev")

settings.register_profile("dev", deadline=timedelta(seconds=5), print_blob=True)
settings.register_profile("ci", deadline=None, derandomize=True, database=None, print_blob=True,
                          suppress_health_check=[HealthCheck.too_slow])
settings.register_profile("thorough", deadline=None, print_blob=True,
                          suppress_health_check=[HealthCheck.too_slow])
settings.load_profile(PROFILE)

_SCALE = {"dev": 1, "ci": 1, "thorough": 10}.get(PROFILE, 1)


def examples(n: int) -> int:
    return max(1, n * _SCALE)
