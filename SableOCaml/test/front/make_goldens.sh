#!/bin/bash
# Record Python's diagnostics next to each bad program, for test_front.ml
# (which then needs no Python): bad/NAME.err and units/DIR/main.err. A file
# Python accepts gets no .err; one it crashes on is skipped.
#
#   test/front/make_goldens.sh [SABLE_DIR]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sable=${1:-$here/../../../Sable}
sable=$(cd "$sable" && pwd)
cd "$here"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
record() {  # out.err src [args...]
  local out=$1; shift
  rm -f "$out"
  if ! PYTHONPATH="$sable" python3 -m sable "$@" -O0 -o "$tmp/py.s" > /dev/null 2> "$tmp/err"; then
    grep -q Traceback "$tmp/err" && { echo "skip $1: Python crashes"; return; }
    cp "$tmp/err" "$out"
  fi
}
for src in bad/*.pas; do record "${src%.pas}.err" "$src"; done
for dir in units/*/; do
  dir=${dir%/}; args=()
  [ -d "$dir/inc" ] && args=(-I "$dir/inc")
  if [ -f "$dir/args" ]; then for a in $(cat "$dir/args"); do
    if [ "$a" == "-I" ]; then args+=(-I); else args+=("$dir/$a"); fi; done; fi
  record "$dir/main.err" "$dir/main.pas" "${args[@]}"
done
echo "goldens: $(ls bad/*.err units/*/main.err 2>/dev/null | wc -l) .err files"
