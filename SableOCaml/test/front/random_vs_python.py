"""Random well-typed programs from Sable's own generator (Sable/tests/props/gen.py),
compiled by both front ends: the Quad JSON must be the same.

    python3 test/front/random_vs_python.py FRONTDUMP [N] [SEED]

Python is the oracle only: it makes the programs and lowers them; the OCaml
front end (frontdump) lowers the same text."""
import json
import random
import subprocess
import sys
import tempfile
from pathlib import Path

here = Path(__file__).resolve().parent
sable = here.parent.parent.parent / "Sable"
sys.path.insert(0, str(sable))
sys.path.insert(0, str(here))

from hypothesis import HealthCheck, given, settings, strategies as st  # noqa: E402

from sable.driver import front  # noqa: E402
from sable.quadjson import module_json  # noqa: E402
from tests.props.gen import programs  # noqa: E402

dump = sys.argv[1]
n = int(sys.argv[2]) if len(sys.argv) > 2 else 200
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 1

from quadnorm_lib import norm  # noqa: E402

work = Path(tempfile.mkdtemp())
results = {"pass": 0, "fail": 0}


def check(src: str) -> None:
    k = results["pass"] + results["fail"]
    pas = work / f"r{k}.pas"
    pas.write_text(src)
    _, m = front(src)
    want = norm(json.loads(json.dumps(module_json(m))))
    p = subprocess.run([dump, "--string", str(pas), str(work / "ml.json")], capture_output=True, text=True)
    if p.returncode != 0:
        print(f"FAIL {pas}: rejected: {p.stderr[:300]}")
        results["fail"] += 1
        return
    got = norm(json.loads((work / "ml.json").read_text()))
    if got != want:
        print(f"FAIL {pas}: Quad differs")
        results["fail"] += 1
    else:
        results["pass"] += 1
        pas.unlink()


@settings(max_examples=n, derandomize=False, database=None, deadline=None,
          suppress_health_check=list(HealthCheck))
@given(programs(), st.booleans())
def prop(p, hoist) -> None:
    check(p.pascal(hoist=hoist))


random.seed(seed)
prop()
print(f"random vs python: {results['pass']} passed, {results['fail']} failed")
sys.exit(1 if results["fail"] else 0)
