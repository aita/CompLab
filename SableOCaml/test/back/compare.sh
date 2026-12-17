#!/bin/sh
# The OCaml back end against Python Sable, program by program: the same
# behaviour (standard output and exit code) on RISC-V, AArch64 and x86-64, at
# -O and -O0, with IRC at K max and K = 9 and with the naive allocator.
#
#   test/back/compare.sh [ORACLE_DIR...]
#
# The oracle files come from test/back/oracle.py: NAME.json, the Quad IR that
# Python's front end lowered, and Python's assembly and dumps for every
# configuration. Without a directory, oracle.py is run here into a new one, on
# every example of Sable/examples (an oracle left from an earlier run would
# miss the examples added since, so none is reused).
#
# Each NAME.json is compiled by sablec in each configuration and run (--run,
# under qemu where the host is another machine). The expected behaviour is
# Sable/examples/NAME.out and NAME.code (exit code 0 without one) for an
# example, and otherwise Python's Quad interpreter on the same JSON
# (python3 -m sable NAME.json --interp). Only a different behaviour fails.
#
# The port need not write the same assembly as Python (the ports are free to
# choose other instructions), so the assembly and dumps of test/back/backc.exe
# are compared with Python's for information only: the script counts them.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SABLE=$(cd "$ROOT/../Sable" && pwd)
if [ $# -eq 0 ]; then
  set -- "$(mktemp -d "${TMPDIR:-/tmp}/sable-oracle.XXXXXX")"
  PYTHONPATH="$SABLE${PYTHONPATH:+:$PYTHONPATH}" python3 "$HERE/oracle.py" "$1"
  for pas in "$SABLE"/examples/*.pas; do
    [ -e "$1/$(basename "$pas" .pas).json" ] || { echo "no oracle for $(basename "$pas")"; exit 1; }
  done
fi
(cd "$ROOT" && dune build ./test/back/backc.exe ./bin/sablec.exe)
BACKC="$ROOT/_build/default/test/back/backc.exe"
SABLEC="$ROOT/_build/default/bin/sablec.exe"
OUT=$(mktemp -d "${TMPDIR:-/tmp}/sable-compare.XXXXXX")
same=0; wrong=0; asm_same=0; asm_differ=0

# expected NAME JSON INPUT: Python's behaviour into $OUT/NAME.want and .want_rc
expected() {
  if [ -e "$SABLE/examples/$1.out" ]; then
    cp "$SABLE/examples/$1.out" "$OUT/$1.want"
    if [ -e "$SABLE/examples/$1.code" ]; then cat "$SABLE/examples/$1.code"; else echo 0; fi >"$OUT/$1.want_rc"
  else
    set +e
    (cd "$SABLE" && python3 -m sable "$2" --interp <"$3" >"$OUT/$1.want" 2>/dev/null)
    echo $? >"$OUT/$1.want_rc"
    set -e
  fi
}

for DIR in "$@"; do for json in "$DIR"/*.json; do
  name=$(basename "$json" .json)
  input=/dev/null; [ -e "$SABLE/examples/$name.in" ] && input="$SABLE/examples/$name.in"
  expected "$name" "$json" "$input"
  for tk in riscv64:25 aarch64:27 x86_64:14; do target=${tk%:*}; kmax=${tk#*:}
  [ "$target" = riscv64 ] && pre="" || pre="$target."
  [ -e "$DIR/$name.${pre}O.irc.$kmax.s" ] || continue      # an oracle written before the targets
  for o in O O0; do for ra in irc naive; do for k in $kmax 9; do
    cfg="$pre$o.$ra.$k"
    # information: the assembly and dumps against Python's
    if "$BACKC" --target "$target" "$json" "-$o" "$ra" "$k" "$OUT/$name.$cfg.s" "$OUT/$name.$cfg.dump" 2>/dev/null \
       && cmp -s "$OUT/$name.$cfg.s" "$DIR/$name.$cfg.s" && cmp -s "$OUT/$name.$cfg.dump" "$DIR/$name.$cfg.dump"; then
      asm_same=$((asm_same+1))
    else
      asm_differ=$((asm_differ+1))
    fi
    # the test: the program's behaviour
    run="$OUT/run"; rm -rf "$run"; mkdir -p "$run"; cp "$json" "$run/$name.json"
    set +e
    (cd "$run" && "$SABLEC" "$name.json" --target "$target" "-$o" --regalloc "$ra" --k "$k" --run \
       <"$input" >"$OUT/$name.$cfg.got" 2>"$OUT/$name.$cfg.err")
    rc=$?
    set -e
    if cmp -s "$OUT/$name.$cfg.got" "$OUT/$name.want" && [ "$rc" = "$(cat "$OUT/$name.want_rc")" ]; then
      same=$((same+1))
    else
      echo "BEHAVIOUR DIFFERS $name $cfg (exit $rc, expected $(cat "$OUT/$name.want_rc"))"; wrong=$((wrong+1))
    fi
  done; done; done; done
done; done
rm -rf "$OUT/run"
echo "behaviour: $same same, $wrong different (outputs in $OUT)"
echo "information: assembly and dumps as Python's in $asm_same configurations, different in $asm_differ"
[ $wrong -eq 0 ]
