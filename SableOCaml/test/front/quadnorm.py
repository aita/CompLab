"""Print a Quad JSON file normalised (see quadnorm_lib.norm)."""
import json
import sys

from quadnorm_lib import norm

print(json.dumps(norm(json.load(open(sys.argv[1]))), indent=1, sort_keys=True))
