#!/bin/bash
# The OCaml front end against Python's, on every example and on bad programs.
#   Quad: frontdump X.pas  vs  python3 -m sable X.pas --emit-quad  (normalised by quadnorm.py)
#   Diagnostics: the same lines on stderr.
# Usage: bash test/front/front_vs_python.sh   (from SableOCaml/; Python is the oracle only)
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)              # SableOCaml/
sable=$(cd "$root/../Sable" && pwd)
build=${FRONT_BUILD:-$root/_build}
(cd "$root" && dune build --build-dir="$build" ./test/front/frontdump.exe) || exit 1
dump="$build/default/test/front/frontdump.exe"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0; fail=0

quad_same() {   # name src [args...]
  local name=$1 src=$2; shift 2
  local d="$work/$name"; mkdir -p "$d"
  if ! (cd "$sable" && python3 -m sable "$src" "$@" -O0 -o "$d/py.s" --emit-quad "$d/py.json" > /dev/null 2> "$d/py.err"); then
    echo "SKIP $name: Python rejects it: $(head -2 "$d/py.err")"; return
  fi
  if ! "$dump" "$@" "$src" "$d/ml.json" 2> "$d/ml.err"; then
    echo "FAIL $name: rejected: $(head -3 "$d/ml.err")"; fail=$((fail+1)); return
  fi
  python3 "$here/quadnorm.py" "$d/py.json" > "$d/py.n"; python3 "$here/quadnorm.py" "$d/ml.json" > "$d/ml.n"
  if cmp -s "$d/py.n" "$d/ml.n"; then pass=$((pass+1)); else
    echo "FAIL $name: Quad differs"; diff "$d/py.n" "$d/ml.n" | head -${DIFFN:-10}; fail=$((fail+1)); fi
}

diag_same() {   # name src [args...]
  local name=$1 src=$2; shift 2
  local d="$work/$name"; mkdir -p "$d"
  (cd "$sable" && python3 -m sable "$src" "$@" -O0 -o "$d/py.s" > /dev/null 2> "$d/py.err"); local pc=$?
  "$dump" "$@" "$src" "$d/ml.json" 2> "$d/ml.err"; local mc=$?
  if [ $pc -ne 0 ] && grep -q Traceback "$d/py.err"; then echo "SKIP $name: Python crashes"; return; fi
  if [ $pc -eq 0 ] && [ $mc -eq 0 ]; then quad_same "$name.q" "$src" "$@"; return; fi
  if [ $pc -ne $mc ] || ! cmp -s "$d/py.err" "$d/ml.err"; then
    echo "FAIL $name: diagnostics differ (python $pc, ocaml $mc)"; diff "$d/py.err" "$d/ml.err" | head -10; fail=$((fail+1))
  else pass=$((pass+1)); fi
}

for src in "$sable"/examples/*.pas "$sable"/lean/tests/front/*.pas; do
  # Real を使う例題は飛ばす：OCaml 版はまだ Real を移植していない
  grep -qx "$(basename "$src" .pas)" "$sable/examples/reals.list" && continue
  quad_same "$(basename "$src" .pas)" "$src"
done
if [ -d "$sable/examples/units" ]; then
  for src in "$sable"/examples/units/*.pas; do
    quad_same "units-$(basename "$src" .pas)" "$src"
  done
fi
# bad programs: one per file in bad/*.pas (made by collect_bad.py)
if [ -d "$here/bad" ]; then
  for src in "$here"/bad/*.pas; do
    case $(basename "$src" .pas) in b020|b021|b022|b160) continue ;; esac   # '/' と Real：まだ移植していない
    diag_same "bad-$(basename "$src" .pas)" "$src"
  done
fi
# units with errors: each directory of units/ holds main.pas and its units
# (and inc/, a directory for -I)
if [ -d "$here/units" ]; then
  for dir in "$here"/units/*/; do
    n=$(basename "$dir"); inc=()
    [ -d "$dir/inc" ] && inc=(-I "$dir/inc")
    if [ -f "$dir/args" ]; then for a in $(cat "$dir/args"); do
      if [ "$a" == "-I" ]; then inc+=(-I); else inc+=("$dir$a"); fi; done; fi
    diag_same "unit-$n" "$dir/main.pas" "${inc[@]}"
  done
fi
echo "front vs python: $pass passed, $fail failed"
[ "$fail" == 0 ]
