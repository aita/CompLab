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
#
# For AArch64 and x86-64 (--target) it compares, at -O and -O0, with IRC at
# K max and K min (--k 9) and with the naive allocator: the assembly (the
# program's with the runtime, and each unit's), every --dump with --stats,
# and the executable that Sable's own assembler and linker make of it; and
# sableas --target alone on each example's Python .s (with the runtime) at -O.
#
#   IDENTITY_TARGETS="aarch64 x86_64" test/identity/compare.sh   (default: all three)
#
# Then it runs driver.sh (IDENTITY_NO_DRIVER=1 skips it): the command line,
# --interp, --emit-quad, -c, a unit as the source, --toolchain gnu, RISC-V
# dumps, running the programs, error messages and exit codes, and sableas
# on malformed assembly.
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
targets=${IDENTITY_TARGETS:-riscv64 aarch64 x86_64}
case " $targets " in *" riscv64 "*) riscv=1 ;; *) riscv=0 ;; esac
[ $riscv = 1 ] && for dir in "$here/examples" "$here/examples/units"; do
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
    # a program with reals comes with the SysReal unit's .s (doc/23-real.md)
    r=$(dirname "$s")/sysreal.s; [ -e "$r" ] || r=
    # shellcheck disable=SC2086
    (cd "$sable" && python3 -m sable.asm "$s" $r -o "$d/py") && "$sableas" "$s" $r -o "$d/ml" && same "sableas $name" "$d/py" "$d/ml"
  done
done
[ $riscv = 1 ] && for rt in rt.s ldsable.s; do
  (cd "$sable" && python3 -m sable.asm --shared "$here/runtime/$rt" -o "$tmp/py_$rt.so") &&
  "$sableas" --shared "$here/runtime/$rt" -o "$tmp/ml_$rt.so" --soname "py_$rt.so" && same "sableas --shared $rt" "$tmp/py_$rt.so" "$tmp/ml_$rt.so"
  cmp -s "$here/runtime/$rt" "$sable/sable/runtime/$rt" || echo "NOTE runtime/$rt differs from Sable's copy"
done
all=quad,ssa,opt,dessa,asm,alloc,peep,sched
for target in $targets; do
  [ "$target" = riscv64 ] && continue
  for dir in "$here/examples" "$here/examples/units"; do
    for out in "$dir"/*.out; do
      [ -e "$out" ] || continue
      name=$(basename "$out" .out)
      for cfg in "-O" "-O0" "-O --k 9" "-O0 --k 9" "-O --regalloc naive" "-O0 --regalloc naive"; do
        tag=$(echo "$target$name$cfg" | tr -c 'a-zA-Z0-9\n' '_')
        for who in py ml; do
          d="$tmp/$tag/$who"; mkdir -p "$d"
          cp "$dir"/*.pas "$d/"
          if [ $who = py ]; then c=py; else c="$sablec"; fi
          # shellcheck disable=SC2086
          $c "$d/$name.pas" --target $target $cfg -o "$d/$name.s" --exe "$d/$name" --dump $all --stats \
              >"$d/dump" 2>"$d/stats" || echo "$who failed: $name --target $target $cfg: $(cat "$d/stats")"
        done
        for f in "$tmp/$tag/py/"*.s "$tmp/$tag/py/$name" "$tmp/$tag/py/dump" "$tmp/$tag/py/stats"; do
          [ -e "$f" ] || continue
          rel=${f#"$tmp/$tag/py/"}
          same "$name --target $target $cfg $rel" "$f" "$tmp/$tag/ml/$rel"
        done
        s="$tmp/$tag/py/$name.s"
        if [ "$cfg" = "-O" ] && [ "$dir" = "$here/examples" ] && [ -e "$s" ]; then
          r=$(dirname "$s")/sysreal.s; [ -e "$r" ] || r=
          # shellcheck disable=SC2086
          (cd "$sable" && python3 -m sable.asm --target "$target" "$s" $r -o "$tmp/$tag/asm_py") &&
            "$sableas" --target "$target" "$s" $r -o "$tmp/$tag/asm_ml" &&
            same "sableas --target $target $name" "$tmp/$tag/asm_py" "$tmp/$tag/asm_ml"
        fi
        rm -rf "${tmp:?}/$tag"
      done
    done
  done
  for rt in crt0.s rt.s; do
    cmp -s "$here/runtime/$target/$rt" "$sable/sable/runtime/$target/$rt" || echo "NOTE runtime/$target/$rt differs from Sable's copy"
  done
done
echo "identity: $ok identical, $bad different"
# the driver, --interp, --run, the toolchains and sableas on bad input (driver.sh)
drv=0
if [ -z "${IDENTITY_NO_DRIVER:-}" ]; then
  bash "$(dirname "$0")/driver.sh" "$sable" || drv=1
fi
[ $bad -eq 0 ] && [ $drv -eq 0 ]
