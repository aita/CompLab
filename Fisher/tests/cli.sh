#!/bin/sh
# 本に載せた出力。cli.expected と比べる。更新は dune promote。
f=$1; ex=$2
t() { printf '$ fisher %s\n' "$*" | sed "s|$ex/|examples/lambda/|"; "$f" "$@" 2>&1; echo "[$?]"; }
t capture "$ex/capture.lam"
t run "$ex/capture.lam"
t index "$ex/capture.lam"
t index -e '\f. (\x. f (x x)) (\x. f (x x))'
t run "$ex/tour.lam"
t run "$ex/omega.lam"
t run -s applicative -n 3 "$ex/omega.lam"
t run -s value -n 3 "$ex/omega.lam"
t run -s name -e '\x. (\y. y) x'
t graph "$ex/diamond.lam"
t graph "$ex/omega.lam"
t graph -n 3 -e '(\x. x x x) (\x. x x x)'
t develop "$ex/diamond.lam"
t develop -e '(\f. f a) (\x. x)'
t run -q -n 5 -e '(\x. x x x) (\x. x x x)'
t run -e '\x x'
t run -e '(x'
t run -e 'x = y; x'
t run -e 'x # y'
t run -s lazy -e x
t run missing.lam
