# 0. 全体像 — gcd が回路になるまで

この章では、最大公約数の関数 1 つが Tayra の 10 の段を通り抜けて Verilog になり、シミュレータで
動くまでを追います。各段の中身は後の章で説明します。ここでは「どの段が何を決めるか」をつかんで
ください。

```c
#include "tayra.h"

u32 gcd(u32 a, u32 b) {
  u32 x = a, y = b;
  while (y != 0) {
    u32 t = x % y;
    x = y;
    y = t;
  }
  return x;
}
```

---

## 1. ソフトウェアとハードウェア

CPU 向けのコンパイラは、プログラムを**命令の列**にします。資源（ALU、レジスタ、メモリのポート）は
CPU が決めていて、コンパイラは命令を**時間**に並べるだけです。

HLS は、資源そのものを作ります。足し算を 3 つ同時にしたければ加算器を 3 つ置き、1 つで足りるなら
1 つを 3 回使います。値を覚えておくならレジスタを置き、何本置くかもコンパイラが決めます。HLS は
演算を**時間と空間**の両方に並べます。

この自由から、HLS の 3 つの問題が出てきます。

| 問題 | 決めること | Tayra の章 |
|---|---|---|
| スケジューリング | 各演算をどの制御ステップ（クロックサイクル）で実行するか | 3・4 章 |
| 割り当て（allocation） | 各種の演算器を何個置くか | 3 章（資源の上限）、5 章 |
| バインディング | 各演算をどの演算器で、各値をどのレジスタで扱うか | 5 章 |

3 つは互いに絡みます。演算器を減らせばスケジュールは長くなり、スケジュールを短くすれば演算器と、
同時に生きる値を覚えるレジスタが増えます。Tayra はこれを順に解きます（スケジュールが先、
バインディングが後）。

---

## 2. 10 の段

```text
gcd.c
  │ 1. 字句・構文解析            lexer.ml parser.ml        → AST
  │ 2. 型と幅の検査              check.ml                   → 型付き木（参照インタプリタが実行）
  │ 3. 展開                      unroll.ml lower.ml         → unroll、inline、partition
  │ 4. CDFG の構築              lower.ml build.ml           → SSA の基本ブロック
  │ 5. 片付け                    opt.ml ifconv.ml rotate.ml bitwidth.ml
  │ 6. スケジューリング          sched.ml modulo.ml         → 各演算の制御ステップ
  │ 7. バインディング            bind.ml pipe.ml            → 演算器とレジスタ
  │ 8. FSMD の生成              fsmd.ml                    → 状態ごとの動作
  │ 9. Verilog とテストベンチ    verilog.ml testbench.ml
  ▼ 10. シミュレーション         sim.ml（iverilog）         → 参照インタプリタと照合
gcd.v
```

### 段 1〜2：言語

`tayra check` は構文と型を確かめるだけ、`tayra run` は参照インタプリタで `//! test` 行の入力を
実行します。`tayra clang` は同じソースを clang でコンパイルして実行し、同じ印字を出します。

```text
$ tayra run examples/gcd.c
== test 0
return 6
== test 1
return 7
...
```

### 段 3〜5：CDFG

`tayra cdfg` は片付けの後の CDFG を出します。`%3` と `%9` が `y` と `x` の φ で、ループの
ヘッダ B1 に置かれています。`%` は 1 つの `mod` 命令です。

```text
B0:  ; preds
  %1:u32 = param a
  %2:u32 = param b
  %5:u32 = const 0
  jump B1
B1:  ; preds B0 B2  ; loop header
  %3:u32 = phi [B0: %2], [B2: %10]
  %9:u32 = phi [B0: %1], [B2: %3]
  %6:u1 = ne %3, %5
  branch %6, B2, B3
B2:  ; preds B1
  %10:u32 = mod %9, %3
  jump B1
B3:  ; preds B1
  return %9
```

C の `while (y != 0)` は `int` の比較の結果を `!= 0` で調べますが、片付けの段がこれを 1 ビットの
`ne` 1 つに縮めています（2 章）。

### 段 6：スケジューリング

`tayra sched` は各ブロックの長さ（ステップ数）と、各命令のステップと開始時刻（ns）を出します。

```text
B0: 1 step(s)
B1: 1 step(s)
    0   0.00- 2.10 ns  %6
B2: 34 step(s)
    0   0.00- 0.00 ns  %10
B3: 1 step(s)
```

`ne` は 32 ビットの比較器で 2.1 ns（3 章のコスト表）。`mod` は逐次除算器で、33 サイクル後に
結果が出るので、B2 は 34 ステップになります。

### 段 7〜8：バインディングと FSMD

`tayra fsmd` は状態ごとの動作を出します。ステップ 1 つが状態 1 つです。

```text
S0 (B0.0):
  r0 <= r1
  r1 <= r0
  -> S1
S1 (B1.0):
  -> (r0 ne 32'd0) ? S2 : S36
S2 (B2.0):
  fu0(ext33(r1), ext33(r0)) sel 0
  -> S3
...
S35 (B2.33):
  r0 <= ext32(fu0.1)
  r1 <= r0
  -> S1
S36 (B3.0):
  -> done r1
```

レジスタは 2 本（`r0`、`r1`）、除算器（`fu0`）は 1 個です。S2 で除算器に被除数と除数を入れ、
33 サイクル後の S35 で余り（出力 1）を `r0` に書き、同時に `r1 <= r0` で `x = y` をします。2 つの
書き込みは状態の終わりに同時に起きるので、`r1` には古い `r0` が入ります。φ の並行コピーそのもの
です。

S0 の `r0 <= r1; r1 <= r0` は入れ替えです。開始時に引数 `a`、`b` を `r0`、`r1` に入れますが、
レジスタの割り当て（5 章）が φ の `y` と `x` をその逆に置いたためです。1 サイクルの無駄で、φ と
引数のレジスタをそろえる融合（coalescing）を入れれば消えます。

### 段 9〜10：Verilog とシミュレーション

`tayra build` が Verilog を、`tayra sim` がテストベンチを作って iverilog で走らせます。状態機械は
`always @(posedge clk)` の `case` です（6 章）。

```verilog
        S_IDLE: if (start) begin
            t_r0 <= a;
            t_r1 <= b;
            t_state <= S_B0_0;
          end
        S_DONE: t_state <= S_IDLE;
        S_B0_0: begin
          t_r0 <= t_r1;
          t_r1 <= t_r0;
          t_state <= S_B1_0;
        end
        S_B1_0: begin
          t_state <= t_n3 ? S_B2_0 : S_B3_0;
        end
```

```text
$ tayra sim examples/gcd.c
== test 0
return 6
...
cycles: 109 39 109 809 249
```

結果は参照インタプリタと一致し、サイクル数は「除算 1 回あたり 35 サイクル × 回数＋数サイクル」です。
引き算版の `gcd_sub` は除算器を使わず、反復は増えても 1 反復 1 サイクル近くで回ります（8 章）。

---

## 3. 指示子が変えるもの

同じソースでも、指示子で別の回路になります。内積 `dot` の 64 要素で比べると（8 章の表から）：

| 指示子 | 状態 | サイクル | II |
|---|---|---|---|
| なし（逐次） | 9 | 324 | - |
| `unroll factor=4` | 12 | 132 | - |
| `pipeline II=2` | 7 | 134 | 2 |
| `pipeline II=1` | 6 | 71 | 1 |

`pipeline II=1` は、毎サイクル新しい反復を始めます（4 章）。前の反復の乗算と、次の反復の読み出しが
重なって動き、64 反復が 71 サイクルで終わります。

---

## 演習

1. `gcd` の S2〜S35 の間、除算器以外は何もしていません。この時間を使うには、どんな書き換えが
   考えられるでしょうか。
2. `tayra sched` で `gcd_sub` のスケジュールを出し、`gcd` と比べてください。1 反復は何サイクルですか。
3. `tayra fsmd examples/popcount.c` を出し、なぜ 3 状態に分かれるのかを、3 章のコスト表から
   説明してください（ヒント：加算器 31 個の連鎖）。

## 参考文献

- G. De Micheli, *Synthesis and Optimization of Digital Circuits*, McGraw-Hill, 1994（1・5 章）。
- D. Gajski ほか, *High-Level Synthesis: Introduction to Chip and System Design*, Kluwer, 1992。
- P. Coussy, A. Morawiec 編, *High-Level Synthesis: From Algorithm to Digital Circuit*, Springer, 2008。
