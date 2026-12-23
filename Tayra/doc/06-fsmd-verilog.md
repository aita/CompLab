# 6. FSMD と Verilog — 状態機械とデータパス

スケジュールとバインディングが決まれば、回路の形は決まっています。この章では、それを FSMD
（finite-state machine with datapath）というデータ構造にし、Verilog-2001 に書き出すところを見ます。

ファイルは `fsmd.ml`、`verilog.ml`、`testbench.ml` です。

---

## 1. FSMD

状態は、各ブロックの各ステップ（パイプライン化したループはカーネルの II 状態と drain、4 章）に、
`IDLE` と `DONE` を足したものです。状態は次の動作を持ちます。

```ocaml
type state = {
  sets : (int * node * node option) list;      (* レジスタへの書き込み（条件付き） *)
  fu_in : fu_input list;                       (* 演算器の入力と操作の選択 *)
  mem_reqs : mem_req list;                     (* メモリのポートの要求 *)
  recvs : (int * node option) list;            (* ストリームの受信 *)
  sends : (int * node * node option) list;     (* ストリームの送信 *)
  next : next;                                 (* Goto / If / Finish *)
}
```

`node` は組合せ回路の節で、葉がレジスタ、演算器の出力、メモリの読み出しデータ、ストリームの
入力、定数で、内部の節がインラインの演算（ビット演算、シフト、延長、mux、共有しない加算と比較）
です。

```ocaml
type node =
  | N_const of int * int | N_reg of int | N_fu of int * int | N_mem of int * int
  | N_stream of int | N_param of int
  | N_bin of Cdfg.binop * bool * int * node * node
  | N_not of int * node | N_ext of bool * int * int * node | N_mux of int * node * node * node
```

値 v を状態 (b, s) で読むときの節は（`Fsmd.src`）：定数ならその値、v が使えるようになる状態
そのものなら v を作る組合せの節（演算器の出力、メモリの読み出しデータ、インラインの演算）、
それ以外ならレジスタです。2 つの φ のコピーなど、同じ状態の書き込みはすべて状態の終わりに同時に
起きるので、並行コピーの意味になります。分岐する状態の φ のコピーには、分岐の条件か、その否定が
付きます。

---

## 2. インタフェース

トップレベル関数 1 つが、開始と完了のハンドシェイクを持つモジュール 1 つになります（設計書 §6）。
dot の場合：

```verilog
module dot (
  input wire clk,
  input wire rst,
  input wire start,
  output wire done,
  output wire idle,
  output reg [39:0] result,
  output reg [5:0] a_addr0,
  output reg a_ce0,
  input wire [15:0] a_q0,
  output reg [5:0] b_addr0,
  output reg b_ce0,
  input wire [15:0] b_q0
);
```

- `start` が 1 のサイクルに、スカラの引数を取り込んで動き出します。`done` は結果が出たサイクル
  だけ 1、`result` はその後も保ちます（Vivado HLS の `ap_ctrl_hs` に相当）。
- 配列の引数は外部メモリのポート（`addr`、`ce`、書くなら `we` と `d`、読むなら `q`）で、
  ポート数の分だけ `_0`、`_1` と並びます。読み出しは `ce` の 1 サイクル後に `q` に出ます。
  partition した配列は、バンクごとに別のポートの組になります（`a_b0_addr0` …）。
- ストリームは `data`、`valid`、`ready` の組です。

局所の配列は、モジュールの中のレジスタの配列（`reg [W-1:0] t_x [0:D-1]`）と、ポートごとの
同期読み出しの `always` ブロックです。ROM は `initial` で初期化します。`initial` を使うのはここ
だけです。

---

## 3. 2 つのプロセス

- `always @(posedge clk)`：状態とレジスタの更新。`case (t_state)` の各状態で `sets` を書き、
  次の状態を決めます。`IDLE` で `start` を待ち、`Finish` で `result` を書いて `DONE` へ。
- `always @*`：演算器の入力、メモリの信号、ストリームの信号を、状態ごとの `case` で選びます。
  これがマルチプレクサです。既定値は 0 です。

FSMD の節は、**1 つの節を 1 本の名前付きの wire** にします（同じ節は 1 回だけ）。幅を wire の宣言で
明示するので、Verilog の式の幅の規則（文脈で幅が決まる）に悩まずに済みます。

```verilog
  wire [31:0] t_n0 = {{16{b_q0[15]}}, b_q0};
```

演算器は 2 つのライブラリモジュールを使います。

- `tayra_mul #(W, L)`：L 段のパイプライン乗算器。毎サイクル新しい積を受け付けます。
- `tayra_div #(W)`：引き戻し法の逐次除算器。`go` で始めると、W サイクル後に商と余り（C と同じく
  0 方向への切り捨て）が出ます。被除数と除数の絶対値で割り、符号を後で直します。

加算器と比較器を共有するときは、その場の組合せ回路（`sel` で足すか引くか、どの比較かを選ぶ）
です。

---

## 4. ストリームと停止

ストリームの操作がある状態は、相手がそろうまで**機械全体を止めます**。`t_stall` が 1 の間、
`t_en` が 0 になり、状態もレジスタもメモリへの書き込みも、乗算器のパイプラインも除算器も、すべて
止まります。

1 つの状態に別々のストリームの操作が複数あると、片方だけが完了して状態が進まない、という事故が
起きえます（データが 1 つ消える）。そこで、各ハンドシェイクの信号（受信の `ready`、送信の
`valid`）を、**同じ状態のほかのハンドシェイクが全部そろうときだけ**上げます。fir のパイプライン
化したカーネルでは：

```verilog
        xs_ready = t_r1 && (!t_r4 || ys_ready);
        ys_valid = t_r4 && (!t_r1 || xs_valid);
  ...
  assign t_stall = (t_state == S_B1_k0 && !((!t_r1 || xs_valid) && (!t_r4 || ys_ready)));
```

`t_r1` と `t_r4` は受信と送信の段の有効フラグです。送信の `valid` が自分の `ready` に依存しない
ことに注意してください（valid/ready の規約では、valid が ready を待つとデッドロックの元になります）。

---

## 5. テストベンチ

`testbench.ml` は、テストごとに入力を与えて `start` を立て、`done` までのサイクルを数え、結果を
参照インタプリタと同じ形で印字するテストベンチを作ります。外部メモリはテストベンチ側のモデル
（読み出し 1 サイクル、書き込みはサイクルの終わり）で、ストリームは 16 ビットの LFSR で `valid` と
`ready` をランダムに落とし、停止の経路も毎回試します。

---

## 6. lint

生成した Verilog は `verilator --lint-only -Wall` で警告が出ません（7 章のテスト）。幅の不一致の
警告（WIDTH）は、節ごとに幅を明示したことで出ません。一部のビットしか使わない wire（ビットの
取り出しの元になるシフト結果など）は、意図したものなので `lint_off UNUSEDSIGNAL` で囲みます。
書くだけの外部メモリには `q` のポートを出しません。

---

## 演習

1. `t_stall` が 1 の間に、メモリの `ce` も落とさなければならないのはなぜでしょうか（ヒント：読み
   出しデータのレジスタ）。
2. 除算器の W サイクルの間、ほかの状態が同じ除算器に `go` を出すと何が起きますか。それを防いで
   いるのはどの段ですか。
3. 演算器の入力の既定値を 0 にしているのはなぜでしょうか。`x`（不定）にするとどうなるでしょうか。

## 参考文献

- D. Gajski ほか, *High-Level Synthesis*, 1992（FSMD）。
- Xilinx, *Vivado Design Suite User Guide: High-Level Synthesis* (UG902)（インタフェースの規約）。
- ARM, *AMBA AXI and ACE Protocol Specification*（valid/ready の規約）。
