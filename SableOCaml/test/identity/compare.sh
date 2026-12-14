#!/bin/sh
# Byte-identity of SableOCaml against the Python Sable (a development check,
# not a dune test: it needs Python and the Sable sources).
#
#   test/identity/compare.sh [SABLE_DIR]      (default: ../Sable next to SableOCaml)
#
# For every example and configuration it compiles with both compilers and
# compares the assembly (.s), the static executable, and the dynamic
# executable with every shared library written beside it (libsablert.so,
# lib<unit>.so, ld-sable.so). It also runs the assembler alone on each
# Python .s (sableas against python3 -m sable.asm), static and --shared.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
sable=${1:-$here/../Sable}
sablec=${SABLEC:-$here/_build/default/bin/sablec.exe}
sableas=${SABLEAS:-$here/_build/default/bin/sableas.exe}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ok=0; bad=0
same() {  # label file1 file2
  if cmp -s "$2" "$3"; then ok=$((ok+1)); else bad=$((bad+1)); echo "DIFFER $1: $2 $3"; fi
}
py() { (cd "$sable" && python3 -m sable "$@"); }
for dir in "$here/examples" "$here/examples/units"; do
  for out in "$dir"/*.out; do
    [ -e "$out" ] || continue
    name=$(basename "$out" .out)
    for cfg in "-O" "-O0" "--k 9" "-O0 --regalloc naive"; do
      tag=$(echo "$name$cfg" | tr -c 'a-zA-Z0-9\n' '_')
      for who in py ml; do
        d="$tmp/$tag/$who"; mkdir -p "$d/dyn"
        cp "$dir"/*.pas "$d/"; cp "$dir"/*.pas "$d/dyn/"
        if [ $who = py ]; then c=py; else c="$sablec"; fi
        # shellcheck disable=SC2086
        $c "$d/$name.pas" $cfg -o "$d/$name.s" --exe "$d/$name" >/dev/null 2>"$d/err" || echo "$who failed: $name $cfg: $(cat "$d/err")"
        # shellcheck disable=SC2086
        $c "$d/dyn/$name.pas" $cfg -o "$d/dyn/$name.s" --exe "$d/dyn/$name" --dynamic \
            --dynamic-linker /usr/lib/sable/ld-sable.so >/dev/null 2>"$d/err" || echo "$who failed: $name $cfg --dynamic: $(cat "$d/err")"
      done
      for f in "$tmp/$tag/py/"*.s "$tmp/$tag/py/$name" "$tmp/$tag/py/dyn/$name" "$tmp/$tag/py/dyn/"*.so; do
        [ -e "$f" ] || continue
        rel=${f#"$tmp/$tag/py/"}
        same "$name $cfg $rel" "$f" "$tmp/$tag/ml/$rel"
      done
    done
    # the assembler and linkers alone, on Python's assembly (a program
    # with units needs the units' .s too: those are covered above)
    [ "$dir" = "$here/examples" ] || continue
    d="$tmp/asm_$name"; mkdir -p "$d"
    s="$tmp/$(echo "$name-O" | tr -c 'a-zA-Z0-9\n' '_')/py/$name.s"
    [ -e "$s" ] || continue
    (cd "$sable" && python3 -m sable.asm "$s" -o "$d/py") && "$sableas" "$s" -o "$d/ml" && same "sableas $name" "$d/py" "$d/ml"
  done
done
for rt in rt.s ldsable.s; do
  (cd "$sable" && python3 -m sable.asm --shared "$here/runtime/$rt" -o "$tmp/py_$rt.so") &&
  "$sableas" --shared "$here/runtime/$rt" -o "$tmp/ml_$rt.so" --soname "py_$rt.so" && same "sableas --shared $rt" "$tmp/py_$rt.so" "$tmp/ml_$rt.so"
  cmp -s "$here/runtime/$rt" "$sable/sable/runtime/$rt" || echo "NOTE runtime/$rt differs from Sable's copy"
done
echo "identity: $ok identical, $bad different"
[ $bad -eq 0 ]
