#!/bin/sh
# Compare the OCaml back end with Python Sable on every example, in every
# configuration: byte-identical assembly and dumps.
#   test/back/compare.sh [ORACLE_DIR...]
# The oracle files come from test/back/oracle.py (run here if the directory is missing).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
if [ $# -eq 0 ]; then
  set -- "${TMPDIR:-/tmp}/sable-oracle"
  [ -d "$1" ] || python3 "$HERE/oracle.py" "$1"
fi
(cd "$ROOT" && dune build ./test/back/backc.exe)
BACKC="$ROOT/_build/default/test/back/backc.exe"
OUT=$(mktemp -d "${TMPDIR:-/tmp}/sable-compare.XXXXXX")
ok=0; bad=0
for DIR in "$@"; do for json in "$DIR"/*.json; do
  name=$(basename "$json" .json)
  for o in O O0; do for ra in irc naive; do for k in 25 9; do
    cfg="$o.$ra.$k"
    if "$BACKC" "$json" "-$o" "$ra" "$k" "$OUT/$name.$cfg.s" "$OUT/$name.$cfg.dump" 2>"$OUT/err" \
       && cmp -s "$OUT/$name.$cfg.s" "$DIR/$name.$cfg.s"; then
      if cmp -s "$OUT/$name.$cfg.dump" "$DIR/$name.$cfg.dump"; then ok=$((ok+1)); else echo "DUMP DIFFERS $name $cfg"; bad=$((bad+1)); fi
    else
      echo "ASM DIFFERS $name $cfg"; bad=$((bad+1))
    fi
  done; done; done
done; done
echo "identical: $ok, different: $bad (outputs in $OUT)"
