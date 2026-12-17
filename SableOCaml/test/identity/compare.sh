#!/bin/sh
# SableOCaml against the Python Sable, by behaviour (a development check, not
# a dune test: it needs Python and the Sable sources).
#
#   test/identity/compare.sh [SABLE_DIR]      (default: ../Sable next to SableOCaml)
#
# For every example with an expected output and every configuration it
# compiles the program with both compilers and runs both executables (under
# qemu where the host is another machine), with the example's input: their
# standard output and exit code must be the same, and the expected ones
# (.out, and .code or 0).
#
# On RISC-V: -O, -O0, --k 9 and the naive allocator, each linked statically
# and dynamically (--dynamic, with the shared libraries beside the
# executable); and sableas and Python's assembler alone on each example's
# Python .s, whose two executables must behave alike too.
# On AArch64 and x86-64 (--target): -O and -O0, with IRC at K max and K = 9
# and with the naive allocator, and sableas --target on Python's .s at -O.
#
#   IDENTITY_TARGETS="aarch64 x86_64" test/identity/compare.sh   (default: all three)
#
# The ports need not write the same bytes as Python (their instruction
# selection, allocation and layout may differ), so the assembly, executables,
# shared libraries, dumps and stats are compared for information only: the
# script counts the files that differ but does not fail on them.
#
# Then it runs driver.sh (IDENTITY_NO_DRIVER=1 skips it): the command line,
# --interp, --emit-quad, -c, a unit as the source, --toolchain gnu, running
# the programs, error messages and exit codes, and sableas on malformed
# assembly.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
sable=${1:-$here/../Sable}
sablec=${SABLEC:-$here/_build/default/bin/sablec.exe}
sableas=${SABLEAS:-$here/_build/default/bin/sableas.exe}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ok=0; bad=0; same_files=0; differ_files=0
py() { (cd "$sable" && python3 -m sable "$@"); }

# runner TARGET: how to run an executable of that machine on this host
runner() {
  case "$1-$(uname -m)" in
    riscv64-riscv64|aarch64-aarch64|x86_64-x86_64) echo "" ;;
    *) echo "qemu-$1" ;;
  esac
}

# behaves LABEL TARGET INPUT EXPECTED_OUT EXPECTED_CODE EXE...: every
# executable prints the expected output and exits with the expected code
behaves() {
  local label=$1 target=$2 input=$3 out=$4 code=$5; shift 5
  local run; run=$(runner "$target")
  for exe in "$@"; do
    if [ ! -x "$exe" ]; then
      bad=$((bad+1)); echo "NOT BUILT $label: $exe"; continue
    fi
    $run "$exe" <"$input" >"$tmp/got" 2>/dev/null
    local rc=$?
    if cmp -s "$tmp/got" "$out" && [ "$rc" = "$code" ]; then ok=$((ok+1))
    else bad=$((bad+1)); echo "BEHAVIOUR DIFFERS $label: $exe (exit $rc, expected $code)"
    fi
  done
}

# information: files of both sides that are not byte for byte the same
compare_files() {  # FILE1 FILE2
  if cmp -s "$1" "$2"; then same_files=$((same_files+1)); else differ_files=$((differ_files+1)); fi
}

# expected NAME DIR: sets input, out and code for the example
expected() {
  input=/dev/null; [ -f "$2/$1.in" ] && input="$2/$1.in"
  out="$2/$1.out"
  code=0; [ -f "$2/$1.code" ] && code=$(cat "$2/$1.code")
}

targets=${IDENTITY_TARGETS:-riscv64 aarch64 x86_64}
case " $targets " in *" riscv64 "*) riscv=1 ;; *) riscv=0 ;; esac
[ $riscv = 1 ] && for dir in "$here/examples" "$here/examples/units"; do
  for out in "$dir"/*.out; do
    [ -e "$out" ] || continue
    name=$(basename "$out" .out)
    expected "$name" "$dir"
    for cfg in "-O" "-O0" "--k 9" "-O0 --regalloc naive"; do
      tag=$(echo "$name$cfg" | tr -c 'a-zA-Z0-9\n' '_')
      for who in py ml; do
        d="$tmp/$tag/$who"; mkdir -p "$d/dyn"
        cp "$dir"/*.pas "$d/"; cp "$dir"/*.pas "$d/dyn/"
        if [ $who = py ]; then c=py; else c="$sablec"; fi
        # shellcheck disable=SC2086
        $c "$d/$name.pas" $cfg -o "$d/$name.s" --exe "$d/$name" >/dev/null 2>"$d/err" || echo "$who failed: $name $cfg: $(cat "$d/err")"
        # shellcheck disable=SC2086
        $c "$d/dyn/$name.pas" $cfg -o "$d/dyn/$name.s" --exe "$d/dyn/$name" --dynamic >/dev/null 2>"$d/err" \
          || echo "$who failed: $name $cfg --dynamic: $(cat "$d/err")"
      done
      behaves "$name $cfg" riscv64 "$input" "$out" "$code" \
        "$tmp/$tag/py/$name" "$tmp/$tag/ml/$name" "$tmp/$tag/py/dyn/$name" "$tmp/$tag/ml/dyn/$name"
      for f in "$tmp/$tag/py/"*.s "$tmp/$tag/py/$name" "$tmp/$tag/py/dyn/"*.so; do
        [ -e "$f" ] && compare_files "$f" "$tmp/$tag/ml/${f#"$tmp/$tag/py/"}"
      done
    done
    # the assembler and linker alone, on Python's assembly (a program with
    # units needs the units' .s too: those are covered above)
    [ "$dir" = "$here/examples" ] || continue
    d="$tmp/asm_$name"; mkdir -p "$d"
    s="$tmp/$(echo "$name-O" | tr -c 'a-zA-Z0-9\n' '_')/py/$name.s"
    [ -e "$s" ] || continue
    # a program with reals comes with the SysReal unit's .s (doc/23-real.md)
    r=$(dirname "$s")/sysreal.s; [ -e "$r" ] || r=
    # shellcheck disable=SC2086
    (cd "$sable" && python3 -m sable.asm "$s" $r -o "$d/py"); "$sableas" "$s" $r -o "$d/ml"
    behaves "sableas $name" riscv64 "$input" "$out" "$code" "$d/py" "$d/ml"
    compare_files "$d/py" "$d/ml"
  done
done
[ $riscv = 1 ] && for rt in rt.s ldsable.s; do
  (cd "$sable" && python3 -m sable.asm --shared "$here/runtime/$rt" -o "$tmp/py_$rt.so") &&
  "$sableas" --shared "$here/runtime/$rt" -o "$tmp/ml_$rt.so" --soname "py_$rt.so" && compare_files "$tmp/py_$rt.so" "$tmp/ml_$rt.so"
  cmp -s "$here/runtime/$rt" "$sable/sable/runtime/$rt" || echo "NOTE runtime/$rt differs from Sable's copy"
done
all=quad,ssa,opt,dessa,asm,alloc,peep,sched
for target in $targets; do
  [ "$target" = riscv64 ] && continue
  for dir in "$here/examples" "$here/examples/units"; do
    for out in "$dir"/*.out; do
      [ -e "$out" ] || continue
      name=$(basename "$out" .out)
      expected "$name" "$dir"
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
        behaves "$name --target $target $cfg" "$target" "$input" "$out" "$code" "$tmp/$tag/py/$name" "$tmp/$tag/ml/$name"
        for f in "$tmp/$tag/py/"*.s "$tmp/$tag/py/$name" "$tmp/$tag/py/dump" "$tmp/$tag/py/stats"; do
          [ -e "$f" ] && compare_files "$f" "$tmp/$tag/ml/${f#"$tmp/$tag/py/"}"
        done
        s="$tmp/$tag/py/$name.s"
        if [ "$cfg" = "-O" ] && [ "$dir" = "$here/examples" ] && [ -e "$s" ]; then
          r=$(dirname "$s")/sysreal.s; [ -e "$r" ] || r=
          # shellcheck disable=SC2086
          (cd "$sable" && python3 -m sable.asm --target "$target" "$s" $r -o "$tmp/$tag/asm_py")
          # shellcheck disable=SC2086
          "$sableas" --target "$target" "$s" $r -o "$tmp/$tag/asm_ml"
          behaves "sableas --target $target $name" "$target" "$input" "$out" "$code" "$tmp/$tag/asm_py" "$tmp/$tag/asm_ml"
          compare_files "$tmp/$tag/asm_py" "$tmp/$tag/asm_ml"
        fi
        rm -rf "${tmp:?}/$tag"
      done
    done
  done
  for rt in crt0.s rt.s; do
    cmp -s "$here/runtime/$target/$rt" "$sable/sable/runtime/$target/$rt" || echo "NOTE runtime/$target/$rt differs from Sable's copy"
  done
done
echo "behaviour: $ok runs as expected, $bad not"
echo "information: $same_files files byte-identical to Python's, $differ_files different"
# the driver, --interp, --run, the toolchains and sableas on bad input (driver.sh)
drv=0
if [ -z "${IDENTITY_NO_DRIVER:-}" ]; then
  bash "$(dirname "$0")/driver.sh" "$sable" || drv=1
fi
[ $bad -eq 0 ] && [ $drv -eq 0 ]
