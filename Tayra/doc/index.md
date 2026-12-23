# Tayra — 小さな HLS 言語から Verilog へ

C23 のサブセットを Verilog-2001 の回路（状態機械＋データパス）に変える高位合成（HLS）コンパイラの
解説です。コンパイラは OCaml で、使っているのは教科書どおりのアルゴリズムです：Braun らの SSA 構築、
リストスケジューリングと連鎖、Rau の反復モジュロスケジューリング、left-edge によるレジスタ割り当て、
force-directed スケジューリング。1 章が 1 つの段に対応し、どの章も**実際に動かした出力**を載せています。

この処理系の主張は 1 つです。**ソフトウェアのコンパイラは命令を時間に並べ、HLS は演算を時間と空間に
並べる。** 同じ C の関数から、1 反復 5 サイクルの回路も、毎サイクル 1 反復を始める回路も作れます。
どちらを作るかは指示子で選び、選んだ結果の資源とサイクル数は表で確かめます。

もう 1 つの柱は検証です。入力は正しい C23 なので clang でも動き、参照インタプリタ、clang、CDFG の
インタプリタ、FSMD のサイクル精度のインタプリタ、iverilog の 5 つが、全例とランダムなプログラムで
一致することを毎回確かめます。

設計の決定は [design.md](design.md) に、使い方は [README](../README.md) にあります。

## 目次

| | | |
|---|---|---|
| 0 | [全体像](00-pipeline.md) | gcd が 10 の段を通って回路になるまで。ソフトウェアとハードウェアの違い、HLS の 3 つの問題 |
| 1 | [言語](01-language.md) | C23 のサブセット。`_BitInt`、型と変換の規則、拒否するもの、指示子、参照インタプリタ |
| 2 | [CDFG](02-cdfg.md) | SSA の構築、インライン展開、unroll と partition、if 変換、片付け、幅の縮小 |
| 3 | [スケジューリング](03-scheduling.md) | コストモデル、ASAP と ALAP、連鎖、リストスケジューリング、force-directed、SDC |
| 4 | [ループのパイプライン化](04-modulo.md) | 回転、ResMII と RecMII、反復モジュロスケジューリング、段の制御 |
| 5 | [バインディング](05-binding.md) | 演算器の共有と mux、生存区間と left-edge、再計算 |
| 6 | [FSMD と Verilog](06-fsmd-verilog.md) | 状態機械とデータパス、インタフェース、メモリ、ストリーム、出力の形 |
| 7 | [検証](07-verification.md) | 5 つの実行系、テストベンチ、QCheck、スケジュールの検査器、lint |
| 8 | [結果](08-results.md) | 測定結果と考察。どの指示子が何を得て何を支払うか |

## コードの地図

```text
src/syntax/  lexer.ml parser.ml ast.ml     字句と構文（1 章）
src/         ty.ml ops.ml check.ml tast.ml  型と検査、演算子の意味（1 章）
             interp.ml vectors.ml cref.ml   参照インタプリタ、試験の入力、clang 照合（1・7 章）
             unroll.ml lower.ml build.ml    展開、下降、SSA 構築（2 章）
             cdfg.ml hwops.ml opt.ml        CDFG とその意味、片付け（2 章）
             ifconv.ml bitwidth.ml          if 変換、幅の縮小（2 章）
             cost.ml sched.ml fds.ml        コストモデル、リスト、force-directed（3 章）
             rotate.ml modulo.ml pipe.ml    回転、モジュロスケジューリング、段のレジスタ（4 章）
             bind.ml                        バインディング（5 章）
             fsmd.ml verilog.ml testbench.ml  FSMD と Verilog、テストベンチ（6 章）
             cdfg_interp.ml fsmd_interp.ml schedcheck.ml sim.ml tools.ml  検証（7 章）
             report.ml directives.ml compile.ml  測定、指示子の上書き、段のつなぎ（8 章）
```
