#!/bin/sh
# sable-check を tests/ の証明書に走らせ、期待どおりに受理・拒否するかを見る。
# 使い方: lean/ で `sh tests/run.sh`（先に `lake build`）
cd "$(dirname "$0")/.." || exit 2
BIN=.lake/build/bin/sable-check
[ -x "$BIN" ] || { echo "build first: lake build"; exit 2; }
pass=0; fail=0
# expect <file> <exit code> <pattern that must appear in the output>
expect() {
  out=$("$BIN" "tests/$1" 2>&1); code=$?
  if [ "$code" = "$2" ] && printf '%s\n' "$out" | grep -q -- "$3"; then
    pass=$((pass+1)); echo "PASS $1"
  else
    fail=$((fail+1)); echo "FAIL $1 (exit $code, want $2 and /$3/)"; printf '%s\n' "$out" | sed 's/^/    /'
  fi
}
expect gcd_ok.json              0 "Gcd regalloc ok"
expect bad_interference.json    1 "regalloc FAIL: interference violated"
expect bad_liveness.json        1 "regalloc FAIL: live_out is not a post-fixpoint"
expect bad_result.json          1 "regalloc FAIL: result differs"
expect bad_uncolored.json       1 "regalloc FAIL: some virtual temp has no color"
expect bad_label.json           1 "regalloc FAIL: undefined jump label"
expect bad_dom.json             1 "dom FAIL: edge"
expect bad_ssa_use.json         1 "ssa FAIL: use not dominated"
expect bad_ssa_double_def.json  1 "ssa FAIL: some temp is defined more than once"
expect bad_ssa_phi_pred.json    1 "ssa FAIL: phi argument"
expect bad_pcopy.json           1 "pcopy FAIL: #1: sequentialization differs"
# 命令のメタデータ（asm と defs・jumps・種類の対応）。call_ok.json が元で、どれも 1 か所だけ偽る
expect call_ok.json             0 "F regalloc ok"
expect bad_call_defs.json       1 "regalloc FAIL: call that does not define every caller-saved allocatable register"
expect bad_branch_jumps.json    1 "regalloc FAIL: label in asm missing from jumps"
expect bad_move_kind.json       1 "regalloc FAIL: move whose asm is not the target's register move"
# 再実体化（-O）。remat_ok.json が元（定数とフレームの番地を 1 つずつ作り直す。input つき）で、どれも 1 か所だけ偽る
expect remat_ok.json            0 "R regalloc ok"
expect bad_remat_load.json      1 "regalloc FAIL: rematerialised instruction is not a pure shape of the target"
expect bad_remat_copy.json      1 "regalloc FAIL: copy differs from its original"
expect bad_remat_slot.json      1 "regalloc FAIL: copy differs from its original"
expect bad_remat_label.json     1 "regalloc FAIL: copy differs from its original, or is not used once right after it"
expect bad_remat_fp.json        1 "regalloc FAIL: operand of a rematerialised instruction is redefined"
# 割付けに渡された命令列（input）と照らす。どれも remat_ok.json を 1 か所だけ偽る
expect bad_remat_value.json     1 "regalloc FAIL: rematerialised temp is not defined in input by its original$"
expect bad_remat_notremat.json  1 "regalloc FAIL: rematerialised temp is not defined in input by its original$"
expect bad_remat_missing.json   1 "regalloc FAIL: instrs is not input with rematerialisation and spill code$"
expect bad_remat_copies.json    1 "regalloc FAIL: instrs is not input with rematerialisation and spill code$"
# 第 5 回の見直しの偽造（review5 forge1〜4）：鎖に入口の値（a0）を持つ temp、a0 を書く「スピルのコード」、
# 入力の命令を飛ばす分岐を「スピルのコード」と偽る、input を remat・removed ごと落とした IRC の証明書
expect bad_remat_entry.json     1 "regalloc FAIL: rematerialised temp is not defined in input by its original$"
expect bad_spill_write.json     1 "regalloc FAIL: instrs is not input with rematerialisation and spill code$"
expect bad_spill_jump.json      1 "regalloc FAIL: instrs is not input with rematerialisation and spill code$"
expect bad_no_input.json        1 "regalloc FAIL: certificate without input names a virtual temp$"
# 実数（doc/23-real.md §5）：レジスタのクラスが 2 つ。real_ok.json が元
expect real_ok.json             0 "F regalloc ok"
expect bad_real_move.json       1 "regalloc FAIL: move whose asm is not the target's register move of its class"
expect bad_real_classes.json    1 "regalloc FAIL: classes are not the integer and the floating-point registers"
# 第 7 回の見直し：浮動小数点の temp（fmul.d の定義）に整数のレジスタを塗る、整数だけの関数で physical を 64 と
# 偽る（temp 32..34 がレジスタになる）、リテラルプールの形で大域変数を読む、AArch64 の adrp と :lo12: のラベルが違う
expect bad_real_operclass.json  1 "regalloc FAIL: register of the wrong class in result$"
expect bad_physical.json        1 "regalloc FAIL: .*register of the wrong class in result$"
expect real_remat_ok.json       0 "P.Down regalloc ok"
expect bad_remat_pool.json      1 "regalloc FAIL: rematerialised instruction is not a pure shape of the target$"
expect real_remat_ok_aarch64.json 0 "P.Ten regalloc ok"
expect bad_remat_pool_pair.json 1 "regalloc FAIL: rematerialised instruction is not a pure shape of the target$"
# 第 8 回の見直し：AArch64 の fmov の両方に整数のレジスタ（fmov x9, x9）。SysReal$RemPio2 の temp 114 を d18 から x9 に
expect bad_fmov_int.json        1 "regalloc FAIL: register of the wrong class in result$"
expect mixed.json               1 "Gcd2 regalloc FAIL"
expect mixed.json               1 "Gcd regalloc ok"
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
