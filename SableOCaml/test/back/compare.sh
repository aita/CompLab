#!/bin/sh
# Compare the OCaml back end with Python Sable on every example, in every
# configuration, on RISC-V, AArch64 and x86-64: byte-identical assembly and dumps.
#   test/back/compare.sh [ORACLE_DIR...]
# The oracle files come from test/back/oracle.py. Without a directory, it is
# run here into a new one, on every example of Sable/examples: an oracle left
# from an earlier run would not have the examples added since (the Real
# examples were missed that way), so none is reused.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
if [ $# -eq 0 ]; then
  set -- "$(mktemp -d "${TMPDIR:-/tmp}/sable-oracle.XXXXXX")"
  PYTHONPATH="$HERE/../../../Sable${PYTHONPATH:+:$PYTHONPATH}" python3 "$HERE/oracle.py" "$1"
  for pas in "$HERE"/../../../Sable/examples/*.pas; do
    [ -e "$1/$(basename "$pas" .pas).json" ] || { echo "no oracle for $(basename "$pas")"; exit 1; }
  done
fi
(cd "$ROOT" && dune build ./test/back/backc.exe)
BACKC="$ROOT/_build/default/test/back/backc.exe"
OUT=$(mktemp -d "${TMPDIR:-/tmp}/sable-compare.XXXXXX")
ok=0; bad=0
for DIR in "$@"; do for json in "$DIR"/*.json; do
  name=$(basename "$json" .json)
  for tk in riscv64:25 aarch64:27 x86_64:14; do target=${tk%:*}; kmax=${tk#*:}
  [ "$target" = riscv64 ] && pre="" || pre="$target."
  [ -e "$DIR/$name.${pre}O.irc.$kmax.s" ] || continue      # an oracle written before the targets
  for o in O O0; do for ra in irc naive; do for k in $kmax 9; do
    cfg="$pre$o.$ra.$k"
    if "$BACKC" --target "$target" "$json" "-$o" "$ra" "$k" "$OUT/$name.$cfg.s" "$OUT/$name.$cfg.dump" 2>"$OUT/err" \
       && cmp -s "$OUT/$name.$cfg.s" "$DIR/$name.$cfg.s"; then
      if cmp -s "$OUT/$name.$cfg.dump" "$DIR/$name.$cfg.dump"; then ok=$((ok+1)); else echo "DUMP DIFFERS $name $cfg"; bad=$((bad+1)); fi
    else
      echo "ASM DIFFERS $name $cfg"; bad=$((bad+1))
    fi
  done; done; done; done
done; done
echo "identical: $ok, different: $bad (outputs in $OUT)"
