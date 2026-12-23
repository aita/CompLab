# Tayra 設計書 — 小さな HLS 言語から Verilog へ

2026-12-23 · Ryo Aita

Tayra は、ビット幅つき整数の小さな言語を Verilog-2001 の回路（FSM ＋データパス）に変える高位合成（HLS）コンパイラです。OCaml で書き、リポジトリ直下の `Tayra/` に置きます。この設計書は承認済みで、M0 から順に作っています。

要点は 3 つです。

- 入力は C23 のサブセットです。任意幅の整数は _BitInt(N) で書き、受け付けたプログラムは clang でもそのままコンパイルでき、同じ結果になります。再帰は拒否します。
- 教科書的な HLS の流れで作ります。CDFG（SSA）を作り、スケジューリング（リスト、反復モジュロ）、バインディング（演算器の共有、left-edge）、FSMD の生成を経て Verilog を出します。
- 参照インタプリタと iverilog のシミュレーションの一致を、全例とランダムなプログラムで確かめます。

## 1. 名前と実装言語

**Tayra**（タイラ、Eira barbara）は中南米のイタチ科の動物です。リポジトリの既存の名前（Badger、Ermine、Ferret、Grison、Marten、Mink、Otter、Polecat、Sable、Skunk、Stoat、Weasel、Wolverine）と重なりません。

**OCaml（dune）で書く理由**

- HLS の中身は、木（AST）からグラフ（CDFG）、表（スケジュール）、割り当てを経てテキスト（Verilog）へ進む変換の連鎖です。代数的データ型とパターンマッチが一番素直に書けます。
- SkunkML と SableOCaml のスタイルに揃えられます（関数 50 行以下、行 100 桁以下、`.mli` にドキュメントコメント、素直なレコードのフィールド名）。
- QCheck 0.21.3 がこの環境に入っているので、インタプリタとシミュレーションを比べる性質テストがすぐ書けます。
- 幅つき整数は OCaml の `int`（63 ビット）とマスクで 62 ビットまで扱います。それより広い幅が要るかは確認事項 Q3 です。

## 2. 言語

### 2.1 方針：C23 のサブセット

Tayra が受け付けるプログラムは、すべて正しい C23 のプログラムです。clang 18 でそのままコンパイルでき、同じ入力に同じ結果を返します。clang が二つ目の参照実装になるので、意味の取り違えをすぐ見つけられます。

- **任意幅の整数**は C23 の `_BitInt(N)` と `unsigned _BitInt(N)` で書きます。この環境の clang 18 で動くことを確かめました（gcc 13 は未対応）。
- **ヘッダ `tayra.h`** が `u1`〜`u62`、`i2`〜`i62` の typedef と、ビット操作とストリームのマクロを用意します。C コンパイラではマクロとして展開され、Tayra は同じ名前を組み込みとして直接解釈します。
- **指示子**は `#pragma tayra ...` です。C コンパイラは知らない pragma を無視するので、ソースはソフトウェアとしてもそのまま動きます。
- **サブセット**なので、C より多くを拒否してよい一方、受け付けたものの意味は C と同じでなければなりません。暗黙の型変換は C の規則（整数昇格と通常の算術変換）どおりに解釈し、紛らわしいものは拒否します（§2.4）。

### 2.2 例

最大公約数です。開始と完了のハンドシェイクを持つモジュールになります。

```c
#include "tayra.h"

u32 gcd(u32 a, u32 b) {
  u32 x = a, y = b;
  while (y != 0) {
    u32 t = x % y;           // % は資源制約で 1 個の除算器に
    x = y;
    y = t;
  }
  return x;
}
```

内積です。配列の引数は外部 RAM になり、指示子で資源とパイプラインを指定します。

```c
#include "tayra.h"

i40 dot(const i16 a[64], const i16 b[64]) {
#pragma tayra resource mul=1 add=2
#pragma tayra ram variable=a ports=1
  i40 acc = 0;
  for (int i = 0; i < 64; i++) {
#pragma tayra pipeline II=1
    acc += (i32)a[i] * b[i];   // 掛ける前に i32 へ広げる（C の規則どおり）
  }
  return acc;
}
```

ビット操作です。スライスは `tayra.h` のマクロで、連結はシフトと論理和で書きます。

```c
#include "tayra.h"

u6 popcount(u32 x) {
  u6 n = 0;
  for (int i = 0; i < 32; i++) {
#pragma tayra unroll
    n += TAYRA_BIT(x, i);      // u1
  }
  return n;
}

u16 swap_halves(u16 x) {
  return ((u16)TAYRA_SLICE(x, 7, 0) << 8) | TAYRA_SLICE(x, 15, 8);
}
```

ストリーム入出力です（任意の機能）。

```c
#include "tayra.h"

void fir(tayra_stream_i16 *xs, tayra_stream_i32 *ys, u16 n) {
  static const i16 taps[4] = {3, -1, 4, 1};
  i16 win[4] = {0, 0, 0, 0};
#pragma tayra partition variable=win complete
  for (u16 k = 0; k < n; k++) {
#pragma tayra pipeline II=1
    win[3] = win[2]; win[2] = win[1]; win[1] = win[0];
    win[0] = tayra_read(xs);
    i32 s = 0;
    for (int j = 0; j < 4; j++) {
#pragma tayra unroll
      s += (i32)win[j] * taps[j];
    }
    tayra_write(ys, s);
  }
}
```

### 2.3 型

| 型 | 意味 |
|---|---|
| `unsigned _BitInt(N)`（1 ≤ N ≤ 62）、別名 `uN` | 符号なし N ビット整数 |
| `_BitInt(N)`（2 ≤ N ≤ 62）、別名 `iN` | 2 の補数の N ビット整数 |
| `uint8_t`〜`uint32_t`、`int8_t`〜`int32_t`、`int`、`unsigned` | C の標準の整数型。整数昇格は C のとおり |
| `bool` | C23 の真偽値。ハードウェアでは 1 ビット |
| `T a[N]` | 固定長配列。関数の引数なら外部メモリのポート、ローカルなら内部 RAM、`static const` なら ROM |
| `tayra_stream_T *` | valid/ready のストリームポート。トップレベル関数の引数だけ |

### 2.4 幅と型変換の規則

意味は C23 のとおりで、Tayra はそれを回路に写すだけです。そのうえで、うっかりしやすいものは拒否します。

- `_BitInt` 型どうしの演算は整数昇格を受けず、広い方の型で計算します（C23 の規則）。ハードウェアの幅と C の意味が一致するので、`_BitInt` を使うことを勧めます。
- `uint8_t` などの標準の型は、C のとおり `int` に昇格してから計算します。回路が無駄に広くならないよう、幅の解析（§4.1）で必要な幅まで狭めます。
- 掛け算の結果は C のとおり、オペランドと同じ幅で切り捨てます。全幅が欲しいときは、例の `(i32)a[i] * b[i]` のように先にキャストします。
- 拒否するもの：符号付きと符号なしの比較（`-Wsign-compare` に当たるもの）、キャストのない縮小代入（`u8 x = y16;`）、幅を超えるリテラル（`u8 x = 300;`）。
- C で未定義の動作は Tayra でも誤りとして扱います。符号付きのあふれは折り返しで計算し、clang の参照実装は `-fwrapv` で同じ意味にそろえます。幅以上のシフトと範囲外の添字は、インタプリタが止めて報告し、clang 側は未定義動作の検出（トラップモード）で止めます。
- `TAYRA_SLICE(x, hi, lo)` は `unsigned _BitInt(hi-lo+1)`、`TAYRA_BIT(x, i)` は `u1` を返します。境界は定数式でなければなりません。

診断は clang と同じ形式で、位置付きです。

```text
dot.c:9:14: error: implicit narrowing from 'i40' to 'i32' in assignment
  hint: write an explicit cast: (i32)(...)
```

### 2.5 文

- 宣言：ブロックの中の変数宣言は初期化を必須にします。
- 代入と複合代入（`+=` など）、`++`、`--`。
- `if`/`else` と、条件演算子 `?:`（そのまま mux になる）。
- `for`：`for (int i = lo; i < hi; i += step)` の正準形だけを受け付けます。`lo`、`hi`、`step` は定数式で、回数が静的に決まります。本体で `i` を書き換えることは拒否します。
- `while (c) { ... }`：回数は動的です。`#pragma tayra max_trip n` を書くと性能の見積もりに使います。
- `return`：関数の末尾だけです。
- `switch`、`goto`、`do`、`break`、`continue` は最初の版には入れません（確認事項 Q5）。

### 2.6 関数

- 再帰（直接も相互も）は、呼び出しグラフの閉路を見つけて拒否します。エラーには「ハードウェアにはスタックがない」と書きます。
- トップレベル関数がモジュールになります。`#pragma tayra top` を付けた関数か、`--top` で指定した関数で、どちらもなければ最後の関数です。
- ほかの関数の呼び出しは、最初の版ではすべてインライン展開します。共有のサブモジュールにする方式は確認事項 Q4 です。
- ポインタの引数は、配列の引数（`T a[N]`）とストリームだけを受け付けます。

### 2.7 拒否するもの

再帰、配列とストリーム以外のポインタ、`malloc` などの動的メモリ、可変長配列、浮動小数点、文字列、構造体と共用体（最初の版）、`static const` 以外の大域変数、関数ポインタ、標準ライブラリの呼び出し、プリプロセッサの `#include "tayra.h"`・`#define`（定数だけ）・`#pragma tayra` 以外の使い方、正準形でない `for`、§2.4 で挙げた型変換。

### 2.8 指示子

すべて `#pragma tayra` で、ループの指示子はループ本体の先頭に、関数の指示子は関数本体の先頭に書きます（Vivado HLS と同じ置き方）。

| 指示子 | 書く場所 | 効果 |
|---|---|---|
| `unroll` / `unroll factor=k` | `for` の本体 | 完全展開 / k 倍展開（端数は剰余ループ） |
| `pipeline II=n` | 最内の `for` の本体 | modulo scheduling で開始間隔 n を目指す。届かなければ II を上げて警告 |
| `partition variable=v complete`、`cyclic factor=k`、`block factor=k` | 関数本体 | 配列 v を k 個のバンク、またはレジスタ群に分ける |
| `ram variable=v ports=n`（n は 1 か 2） | 関数本体 | RAM のポート数（既定 1、読み出しは 1 サイクル遅れ） |
| `resource add=2 mul=1 div=1` | 関数本体 | 演算器の数の上限（既定：加算器と比較器は無制限、乗算器と除算器は 1 個） |
| `clock ns=10` | 関数本体 | 目標のクロック周期（既定 10 ns）。演算の連鎖の上限になる |
| `top` | 関数本体 | この関数をモジュールにする |
| `max_trip n` | `while` の本体 | 性能の見積もりに使う回数の上限 |

## 3. コンパイラのパイプライン

ソースは 10 の段を順に通って Verilog になります。参照インタプリタは型付き AST を直接実行し、シミュレーションの結果と比べる基準になります。

1. 字句解析と構文解析：`.c` ソースから AST を作る。プリプロセッサは tayra.h、定数の #define、#pragma tayra だけを扱う。
2. 型と幅の検査：幅の規則を確かめ、再帰を見つけて拒否する。型付き AST ができる。
3. 展開：inline、unroll、partition をこの順に行う。
4. CDFG の構築：SSA の制御データフローグラフを作る。
5. 片付け：定数畳み込み、DCE、幅の縮小、小さな if の mux への変換。
6. スケジューリング：ASAP/ALAP、リスト、ループには反復モジュロ。
7. バインディング：演算器の共有と mux、レジスタの left-edge 割り当て。
8. FSMD の生成：状態機械とデータパスを作り、資源とサイクルの報告も出す。
9. Verilog の出力と、テストベンチの生成。
10. シミュレーション：iverilog で動かし、参照インタプリタの結果と一致を確かめる。

ディレクトリの案です。

```text
Tayra/
  bin/main.ml            tayra build|run|sim|report
  src/  syntax/{lexer,parser,ast}   ty.ml   check.ml   interp.ml
        cdfg.ml  lower.ml  opt.ml  bitwidth.ml
        cost.ml  sched.ml  modulo.ml  bind.ml  fsmd.ml  verilog.ml  testbench.ml  report.ml
  examples/*.c           test/  doc/  README.md
```

### 3.1 各段のデータ構造

**型付き AST**：`expr = { desc; ty; loc }`。型は `UInt of int | SInt of int | Bool | Array of ty * int | Stream of ty * dir` です。

**CDFG**：基本ブロックのグラフで、各ブロックは SSA の命令列と終端を持ちます。

```ocaml
type value = { id : int; width : int; signed : bool }
type op =
  | Const of int | Bin of binop * value * value | Un of unop * value
  | Slice of value * int * int | Concat of value list | Ext of ext * int * value
  | Mux of value * value * value          (* if 変換の後の選択 *)
  | Load of mem * value | Store of mem * value * value
  | Recv of port | Send of port * value | Phi of (block_id * value) list
type instr = { dst : value option; op : op }
type term = Jump of block_id | Branch of value * block_id * block_id | Return of value option
type block = { id : block_id; instrs : instr list; term : term; loop : loop_info option }
type loop_info = { header : block_id; pipeline : int option; trip : int option }
type func = { blocks : block array; entry : block_id; mems : mem list; ports : port list }
```

小さな `if` は if 変換（述語化）で `Mux` にし、1 つのブロックにまとめます。パイプライン化するループの本体はこれが前提です。副作用のある `Store` と `Send` には述語を付けます。

**スケジュール**：ブロックごとに、命令から制御ステップへの `step : int array` と `n_steps` を持ちます。パイプライン化するループは、さらに `{ ii; stages; slot }`（slot = step mod II）を持ちます。

**バインディング**：命令から演算器への表 `fu_of`、演算器の一覧 `fus : { kind; width } array`、値からレジスタへの表 `reg_of`、レジスタの一覧 `regs : { width } array` です。

**FSMD**：状態はスケジュールの（ブロック、ステップ）です。

```ocaml
type state = { sid : int; actions : action list; next : next }
and action = Load_reg of reg_id * src | Fu_input of fu_id * int * src | Mem_req of mem_req
and next = Goto of int | If of src * int * int | Done
type fsmd = { states : state array; regs; fus; muxes : mux list; mems; ports }
```

レジスタと演算器の入力ポートごとに「どの状態でどのソースを選ぶか」を集めたものが、マルチプレクサになります。

## 4. 段ごとのアルゴリズム

本筋はリストスケジューリングと反復モジュロスケジューリング、バインディングは left-edge です。外部のソルバが要る方式（ILP、SDC）は採らず、本で紹介するだけにします。

### 4.1 前処理

- 順番は inline、unroll、partition、SSA の構築です。SSA は Braun ほか 2013（Simple and Efficient Construction of SSA Form）で、構造化された AST から支配木なしで作れます。代案の Cytron の支配辺境は Sable でやっているので、重複を避けます。
- 最適化は控えめにします。定数畳み込み、コピー伝播、DCE、ブロック内の共通部分式削除です。
- 幅の縮小（bit-width analysis）を入れます。値の範囲を区間で前向きに伝え（ループは widening で打ち切る）、使われる上位ビットを後ろ向きに伝えます（Stephenson ほか 2000、Budiu ほかの BitValue）。宣言より狭くできる演算器とレジスタを狭め、効果を「縮小あり／なし」の資源表で測ります。

### 4.2 スケジューリング

1. ASAP と ALAP（連鎖込み）で、各演算の可動域（mobility）を求めます。
2. 資源制約付きのリストスケジューリング（Hu 1961、De Micheli 5 章）です。優先度は ALAP の余裕の小ささで、同点なら後続の数で決めます。資源は `#[resource]` の個数と RAM のポート数です。
3. 連鎖（chaining）では、組合せ遅延の和がクロック周期に収まる限り、依存する演算を同じステップに置きます。各演算はステップ内の開始時刻（ns）を持ちます。
4. 任意で Force-directed scheduling（Paulin と Knight 1989）を入れます。ステップ数を固定して資源を最小にする方式で、比較用です。実装は M8 です。
5. 検討して採らなかったもの：ILP（Hwang ほか 1991）は外部ソルバが要ります。SDC スケジューリング（Cong と Zhang 2006、LegUp と Vivado の実際の方式）は LP ソルバが要るので、本で「実務はこちら」と紹介するだけにします。

### 4.3 ループのパイプライン化

Rau 1994（Iterative Modulo Scheduling）に従います。

- ResMII は、各資源 r について「r の使用回数 ÷ r の個数」の切り上げの最大です。RAM のポートも資源に数えます。
- RecMII は、依存の閉路 c ごとの「遅延の和 ÷ 距離の和」の切り上げの最大です。ループを運ぶ依存は SSA の φ（距離 1）と、同じ配列への Store から Load への依存から作ります。添字がアフィンなら距離を計算し、わからなければ距離 1 とみなします。閉路は小さいので、Floyd–Warshall 型の最長路で求めます。
- MII = max(ResMII, RecMII, 指定の II) から始め、高さに基づく優先度で配置します。モジュロ予約表（MRT）がぶつかったら追い出し、予算を使い切ったら II を 1 上げます。
- プロローグとエピローグは明示せず、段ごとの有効フラグ（シフトレジスタ）で制御します（LegUp の方式）。ループを運ぶ値の寿命が II を越えるときは、遅延レジスタの列を入れます（modulo variable expansion に相当）。
- `while` のパイプライン化は最初の版ではせず、`for` だけにします（確認事項 Q5）。

### 4.4 バインディング

- 演算器：同じ種類の演算で、使うステップが重ならないものを同じ演算器に割り当てます。リストスケジューリングの後はステップ内の個数が上限以下なので、空いている演算器に左から詰めれば足ります。mux を減らすため、入力元が同じ演算を同じ演算器に寄せる貪欲法（Huang ほか 1990 の考え方）を入れます。幅の違う同種の演算は、最大幅の演算器を共有します。
- レジスタ：値の生存区間（定義から最後の使用まで。ブロックをまたぐ値はループの間ずっと）を作り、left-edge アルゴリズム（Kurdahi と Parker 1987）で割り当てます。区間グラフなので最適で、必要なレジスタ数は最大クリーク数に等しくなります。パイプライン部分は円弧グラフになるので、展開した区間で近似します。
- 連鎖で同じステップの中で使い切る値は、レジスタにせず配線にします。

### 4.5 コントローラとデータパス

- 状態はスケジュールの各ステップと、`IDLE`、`DONE` です。ブロック末尾の分岐は、最後のステップの次状態の選択になります。
- データパスはレジスタ、演算器、マルチプレクサ、メモリからなります。マルチプレクサは「状態からソースへの表」を `case (state)` の組合せ回路にしたものです。
- Verilog は 2 プロセスの書き方にします。`always @(posedge clk)` で状態とレジスタを更新し、`always @*` で演算器の入力を選びます。合成可能な Verilog-2001 の部分集合だけを使い、`initial` は ROM の初期化だけに使います。

## 5. コストモデル

遅延とレイテンシは `cost.ml` の単純な表で決めます。値は ASIC 寄りの目安で、比べるための相対値です。

| 演算 | 遅延（ns） | レイテンシ（サイクル） | 備考 |
|---|---|---|---|
| `+`、`-`、比較 | 0.5 + 0.05 × 幅 | 0（連鎖できる） | 加算器 |
| ビット演算、スライス、連結、定数シフト、拡張 | 0.1 または 0 | 0 | 配線と LUT |
| 可変シフト | 0.3 × log2 幅 | 0 | バレルシフタ |
| mux | 0.2 | 0 |  |
| `*` | — | 2（幅 16 以下は 1） | パイプライン化した乗算器（II 1） |
| `/`、`%` | — | 幅と同じ | 逐次除算器で、その間は占有 |
| RAM 読み出し | — | 1 | 同期読み出し |
| RAM 書き込み | 0.5 | 0 | ステップの終わりに書く |
| `recv`、`send` | — | ハンドシェイク待ち | valid と ready がそろうまで状態を止める |

既定のクロックは 10 ns です。`#[clock]` を変えると連鎖の量が変わり、状態数と周期のトレードオフが表に出ます。最後に yosys の `synth -flatten; stat` のセル数を参考値として並べます。

## 6. 生成する Verilog のインタフェース

トップレベル関数 1 つが、start/done のハンドシェイクを持つモジュール 1 つになります。内積 `dot` の例です。

```verilog
module dot (
  input  wire        clk, rst,          // 同期リセット、High で有効
  input  wire        start,             // 1 サイクルのパルスで開始。引数はこのとき取り込む
  output reg         done,              // 結果が有効な 1 サイクルだけ 1
  output wire        idle,
  output reg  [39:0] result,
  // 配列引数 a：外部 RAM のポート（ports=1 なので 1 組）
  output wire [5:0]  a_addr0,
  output wire        a_ce0,
  input  wire [15:0] a_q0,              // 読み出しは ce の 1 サイクル後
  output wire        a_we0, output wire [15:0] a_d0,  // 書く引数のときだけ出る
  ...
);
```

- スカラ引数は `input wire [w-1:0] x` で、`start` のサイクルに取り込みます。
- 戻り値は `result` と `done` です（Vivado HLS の ap_ctrl_hs に相当）。
- 配列引数は外部メモリのポート（`addr`、`ce`、`we`、`d`、`q`）で、ポート数の分だけ `_0`、`_1` と並びます。メモリの振る舞いモデルはテストベンチ側に置きます。
- ローカル配列は、生成した `tayra_ram #(W, DEPTH, PORTS)` モジュールのインスタンスです。`partition(complete)` ならレジスタ群になり、定数配列は `initial` で初期化した ROM になります。
- ストリームは `xs_data`、`xs_valid`（入力）、`xs_ready`（出力）で、出力のストリームは向きが逆です。valid と ready がそろったサイクルに 1 つ渡り、待つ間は FSM 全体が止まります。

```text
 clk    _/‾\_/‾\_/‾\_/‾\_ ... _/‾\_/‾\_
 start  __/‾‾‾\______________________
 state  IDLE | S0 | S1 | ... | Sk |DONE
 done   _____________________/‾‾‾\___
 result ======================< r >==
```

## 7. 検証

参照インタプリタの結果を基準にして、iverilog のシミュレーションが同じ値を出すことを、全例とランダムなプログラムで確かめます。

- **参照インタプリタ**（`interp.ml`）：型付き AST を直接実行します。幅付きの算術はマスクと符号拡張で正確に再現します。サイクル数は数えず、意味の基準だけを担います。
- **シミュレータ**：apt で iverilog 12.0、Verilator 5.020、yosys 0.33 が入ることを確認しました（まだ入れていません）。役割は次のとおりです。
    - iverilog：既定のシミュレータ。コンパイルが速く、性質テストを大量に回せる。
    - Verilator：`-Wall --lint-only` で合成できるかと幅の警告がないかを確かめる。大きい例では速度も比べる。
    - yosys：合成してセル数を出す（任意）。
- **テストベンチの生成**：各例に固定と乱数の入力を作り、インタプリタで期待値を計算して `tb_*.v` に埋め込みます。`$display` で結果と start から done までのサイクル数を出し、OCaml 側で照合します。配列の引数は、終了時の中身まで比べます。
- **段ごとのインタプリタ**：CDFG のインタプリタと、スケジュール済み FSMD のサイクル精度のインタプリタも持ちます。不一致がどの段（AST、CDFG、FSMD、Verilog）で生じたかを二分できます。
- **性質テスト**（QCheck 0.21.3）：小さな型の正しいプログラムをランダムに作ります。幅をランダムに選び、ext と trunc を挿んで型を合わせ、指示子もランダムに付けます。インタプリタ、CDFG の解釈、FSMD の解釈、iverilog の 4 つが一致することを確かめ、失敗例は縮小して `test/regress/` に保存します。
- **スケジュールの検査器**：依存、資源、MRT の制約を、スケジューラとは独立に検査する関数を作り、全例で毎回走らせます。スケジューラのバグを、Verilog に届く前に捕まえます。

**clang による照合**：ソースは正しい C23 なので、同じファイルを clang 18 で `-std=c23 -fwrapv -fsanitize=undefined -fsanitize-trap=undefined` を付けてコンパイルし、実行します。`tayra.h` のストリームはソフトウェアでは FIFO として動きます。参照インタプリタ、clang、iverilog の 3 つが一致することを確かめるので、Tayra が C の意味を取り違えた場合も見つかります。未定義動作はトラップで止めます（この環境には UBSan の実行時ライブラリがないためで、この組み合わせで動くことは確かめました）。

## 8. 例題と測定

8 つの例題を、指示子を変えながら測ります。

| 例 | 見たいこと |
|---|---|
| `gcd` | `while` と動的な回数。除算器 1 個（`%`）の版と引き算の版の比較 |
| `dot`（64 要素） | 逐次、`unroll(4)`、`pipeline(ii=1)`、`ii=2` の比較。乗算器の数と RAM のポート数で ResMII が変わる |
| `fir`（8 タップ） | ストリーム入出力、`partition(complete)`、II=1 |
| `matmul`（8×8） | 3 重ループの最内をパイプライン化し、`partition(cyclic, k)` で RAM のポート不足を解消 |
| `popcount`、`crc32` | スライスと連結。unroll と連鎖で 1〜数サイクル。幅の縮小の効果 |
| `sort8` | ソーティングネットワーク（bitonic）。完全展開での比較器の数と段数 |
| `prefix_sum` | ループを運ぶ依存で RecMII が II を決める例。II=1 を要求しても上がる |
| `isqrt` | 逐次のアルゴリズムで、制御が主体 |

`tayra report` が Markdown で出す報告表の列は、例、指示子、状態数、サイクル数、II、加算器、乗算器、除算器、比較器、レジスタ（本数とビット数）、mux（個数と入力の総数）、RAM、yosys のセル数、インタプリタとの一致です。

ほかに 3 つの表を作ります。

- クロック周期を 5、10、20 ns と変えたときの「状態数 × 周期 = 実時間」
- 幅の縮小のありとなし
- リストスケジューリングと force-directed の資源の比較

## 9. 本の章立て

`Tayra/doc/index.md` と 9 章です。Sable と SkunkML の本に合わせ、各章は「何をするか、データ構造、アルゴリズム、実装の要所、例、演習と参考文献」の順に書きます。

1. `00-pipeline.md`：全体像。ソフトウェアとハードウェアの違い（時間と空間）、HLS の 3 つの問題（スケジューリング、割り当て、バインディング）
2. `01-language.md`：言語。幅の規則、拒否するもの、指示子、参照インタプリタ
3. `02-cdfg.md`：CDFG と SSA、if 変換、unroll と partition、定数畳み込み、DCE、幅の解析
4. `03-scheduling.md`：ASAP と ALAP、連鎖、リストスケジューリング、force-directed、SDC の紹介
5. `04-modulo.md`：ループのパイプライン化、ResMII と RecMII、反復モジュロスケジューリング、段の制御
6. `05-binding.md`：演算器の共有と mux、left-edge によるレジスタの割り当て
7. `06-fsmd-verilog.md`：FSM とデータパス、インタフェース、メモリ、ストリーム、Verilog の出力
8. `07-verification.md`：インタプリタ、段ごとのインタプリタ、テストベンチ、QCheck、スケジュールの検査器
9. `08-results.md`：測定結果と考察。どの指示子が何を得て何を支払うか

ほかに英語の `README.md` と、リポジトリ最上位の README.md への 1 項目を足します。

## 10. マイルストーン

M0 から M9 まで、この順に作り、各段でコミットします。M3 で小さいながら端から端まで動く HLS になるので、そこで一度お見せできます。

| # | 内容 | 完了の条件 |
|---|---|---|
| M0 | 雛形。apt で iverilog、Verilator、yosys を入れる | `dune build` が通り、`iverilog -V` が動く |
| M1 | 字句解析、構文解析、型と幅の検査、再帰の検出、参照インタプリタ | 全例がインタプリタで正しい値を出し、clang でコンパイルした結果と一致する。診断のテストが通る |
| M2 | CDFG（SSA）の構築、CDFG のインタプリタ、定数畳み込みと DCE | AST と CDFG のインタプリタが一致する（QCheck） |
| M3 | ASAP/ALAP と資源制約なしの逐次スケジュール、FSMD、Verilog、テストベンチ | gcd と dot が iverilog で一致する（初めて端から端まで動く） |
| M4 | 連鎖とリストスケジューリング、演算器のバインディングと mux、left-edge | 資源表が出る。スケジュールの検査器が通る |
| M5 | 配列と RAM、partition、unroll、inline | matmul、sort8、popcount が一致する |
| M6 | 反復モジュロスケジューリングと段の制御 | dot、fir、matmul の II=1 と 2、prefix_sum の RecMII |
| M7 | ストリームと幅の解析 | fir がストリームで動く。幅の縮小の表が出る |
| M8 | force-directed（任意）、yosys のセル数、全段の QCheck | 結果の表がそろう |
| M9 | 本と README | 全章がそろう |

## 11. 確認事項

次の 9 点は、すべて案のとおりに決まりました（2026-12-23）。Q2 は「符号の混在した比較とキャストのない縮小代入を拒否する」、Q3 は 62 ビット、Q4 はすべてインライン展開、Q5 は最初の版から外す、Q6〜Q9 は案のとおりです。

1. **Q1 構文**：C23 のサブセットに決定。任意幅は `_BitInt(N)`、指示子は `#pragma tayra` とする。
2. **Q2 型変換**：C の意味は変えず、符号の混在した比較とキャストのない縮小代入を拒否する、という線引きでよいか。もっと厳しく、`_BitInt` 以外の整数型（整数昇格の起きる型）を禁止する手もある。
3. **Q3 最大幅**：62 ビットで足りるか（OCaml の `int` で簡単に作れる）。64 ビット（`uint64_t`）以上が要るなら zarith を入れる。
4. **Q4 関数呼び出し**：最初の版はすべてインライン展開でよいか。共有のサブモジュール（呼び出しのハンドシェイク）まで欲しいか。
5. **Q5 範囲**：`switch`、`break`、`continue`、構造体、`while` のパイプライン化、データフロー（タスク並列）を最初の版から外してよいか。
6. **Q6 シミュレータ**：iverilog を主に、Verilator を lint と速度の比較に、yosys をセル数に使う分担でよいか。FPGA の実機やベンダツールでのタイミングは範囲外とする。
7. **Q7 コストモデル**：抽象的な ns の表でよいか。yosys の結果から係数を較正するところまでやるか。
8. **Q8 スケジューラ**：本筋をリストと反復モジュロにし、force-directed は任意、SDC（LP ソルバが要る）は紹介だけでよいか。
9. **Q9 名前**：Tayra でよいか。
