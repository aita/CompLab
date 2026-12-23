# 1. 言語 — C23 のサブセット

Tayra の入力は C23 のサブセットです。Tayra が受け付けるプログラムは、どれも正しい C23 のプログラムで、
clang 18 でそのままコンパイルでき、同じ入力に同じ結果を返します。この章では、何を受け付けて何を
拒否するか、型と幅の規則、指示子、そして意味の基準になる参照インタプリタを説明します。

ファイルは `src/syntax/lexer.ml`・`parser.ml`（字句と構文）、`ty.ml`（型と変換の規則）、`ops.ml`（演算子の
意味）、`check.ml`（検査）、`tast.ml`（型付き木）、`interp.ml`（参照インタプリタ）、`cref.ml`（clang に
よる照合）です。

---

## 1. なぜ C のサブセットか

HLS の入力言語には、新しい言語を作る道と、既存の言語を削る道があります。Tayra は後者を選びました。
理由は**二つ目の参照実装がただで手に入る**からです。同じソースを clang でコンパイルして走らせれば、
Tayra のインタプリタが C の意味を取り違えていないかを、全例で機械的に確かめられます（§6）。

困るのは、C の整数が回路の幅と合わないことです。`uint8_t` どうしの足し算は `int` に昇格してから
計算され、結果は 32 ビットです。C23 の **`_BitInt(N)`** はこの問題を解きます。`_BitInt` は整数昇格を
受けないので、`unsigned _BitInt(6)` どうしの足し算は 6 ビットのまま計算されます。ハードウェアの幅と
C の意味が一致します。

`tayra.h` は `u1`〜`u62`（`unsigned _BitInt(N)`）と `i2`〜`i62`（`_BitInt(N)`）の typedef を用意します。
C コンパイラにはただの typedef とマクロで、Tayra は同じ名前を組み込みとして読みます。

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

## 2. 字句と構文

字句解析器（`lexer.ml`）は小さなプリプロセッサを兼ねます。扱うのは 3 つだけです。

| 指令 | 扱い |
|---|---|
| `#include "tayra.h"`、`<stdint.h>`、`<stdbool.h>` | 読み飛ばす（中身は組み込み） |
| `#define NAME tokens` | 定数のマクロ。名前が出てくるたびに字句の列で置き換える |
| `#pragma tayra ...` | 1 つの字句 `PRAGMA` になる。`k = v` は 1 語 `k=v` にまとめる |

ほかの `#` 指令、関数形式のマクロ、文字列は誤りです。`#pragma` でも `tayra` 以外は、C コンパイラと
同じく黙って無視します。

整数定数は C23 のとおりに型が決まります。接尾辞のない 10 進は `int`（入らなければ誤り。C では `long`
になるが、Tayra に `long` はない）、16 進・8 進・2 進は `int` か `unsigned int`、`u` は `unsigned int`、
C23 の `wb` と `uwb` は値が入る最小の `_BitInt` です。

構文解析器（`parser.ml`）は再帰下降で、二項演算子は優先順位で上る方式（precedence climbing）です。
`tayra.h` の計算するマクロ 2 つは、C コンパイラが見るのと同じ形にここで展開します。

| マクロ | 展開 |
|---|---|
| `TAYRA_BIT(x, i)` | `(u1)(x >> i)` |
| `TAYRA_SLICE(x, hi, lo)` | `(unsigned _BitInt(hi - lo + 1))(x >> lo)` |

`_BitInt` の幅は式のまま構文木に残し、検査器が定数として畳みます。

---

## 3. 型と変換

型は 1 つのレコードです（`ty.ml`）。

```ocaml
type kind = Bitint | Std | Boolean
type t = { width : int; signed : bool; kind : kind }
```

`kind` は昇格と順位（rank）を決めるためだけにあります。C23 の規則を、Tayra は次のように実装します。

- **整数昇格**（`Ty.promote`）：`Std` と `Boolean` で `int` より狭いものは `int` になる。`Bitint` は
  そのまま。
- **順位**：幅の広いほうが上。同じ幅なら標準の型が `_BitInt` より上。`bool` が一番下。
- **通常の算術変換**（`Ty.common`）：昇格の後、符号が同じなら順位の高いほう。違えば、符号なしの
  順位が高いか等しければ符号なし、符号付きが符号なしの値を全部表せれば符号付き、どちらでもなければ
  符号付きに対応する符号なしの型。

たとえば `u32` と `int` を比べると、`int` のほうが順位が高いのに `u32` の値を全部は表せないので、
共通の型は `unsigned int` です。clang で確かめた結果と一致します。

検査器（`check.ml`）は、暗黙の変換を全部 `Conv` の節として型付き木に書き込みます。後の段は、演算の
オペランドがすでに演算の型を持っていると仮定してよくなります。

### C に足した制限

意味は C のままで、うっかりしやすいものだけを拒否します（確認事項 Q2）。

1. **キャストのない縮小**。代入・初期化・引数・戻り値で、元の型の値が行き先の型に入りきらない
   とき。値が分かる定数なら、その値が入れば通します（`u6 n = 0;` は通る）。複合代入 `x op= e` は
   右辺 `e` の型だけを見ます（`x += 1` を通すため）。
2. **符号の混在した比較**。共通の型が符号なしで、符号付きのオペランドが非負の定数でないとき
   （clang の `-Wsign-compare` と同じ条件）。
3. **入らない定数**と、**幅以上の定数シフト**。

```text
test/diag/narrow_compound.c:5:8: error: implicit narrowing from 'u16' to 'u8' in compound assignment
  hint: write an explicit cast: (u8)(...)
test/diag/sign_compare.c:4:12: error: comparison of integers of different signs: 'u32' and 'int'
  hint: cast one side so that both have the same signedness
```

### 拒否するもの

再帰（直接も相互も）、配列とストリーム以外のポインタ、浮動小数点、構造体と共用体、`static const` 以外の
大域変数、`switch`・`break`・`continue`・`goto`・`do`、正準形でない `for`、関数の途中の `return`。
再帰は呼び出しグラフの閉路として見つけます。

```text
test/diag/mutual.c:7:1: error: recursion is not supported (even -> odd -> even)
  hint: hardware has no stack; write the recursion as a loop
```

`for` は `for (T i = lo; i < hi; i++)`（または `i += k`、`k` は正の定数）の形だけで、本体は `i` を
書き換えられません。`while` の回数は動的です。

---

## 4. 型付き木

`tast.ml` の木は、名前がすべて一意な id を持つ変数・配列・ストリームに解決されています。

```ocaml
type expr = { desc : desc; ty : Ty.t; loc : Diag.loc }
and desc =
  | Const of int | Var of var | Conv of expr | Unop of Ast.unop * expr
  | Binop of Ast.binop * expr * expr | Cond of expr * expr * expr
  | Load of arr * expr list | Assign of lval * expr | Incdec of bool * bool * lval
  | Call of string * arg list | Read of stream
```

配列は記憶の場所を持ちます：引数なら `Arg`（外部メモリ）、局所なら `Local`（内部 RAM）、`static const`
なら `Rom`。ストリームの向き（読むか書くか）は、関数本体と、ストリームを渡した先の関数の本体を
たどって決めます。両方なら誤りです。

指示子は、関数本体の先頭とループ本体の先頭に書いたものだけを読み、レコードにします（`func_pragma`、
`loop_pragma`）。ほかの場所の `#pragma tayra` は誤りです。

---

## 5. 演算子の意味と参照インタプリタ

値は OCaml の `int`（63 ビット）で、いつも型の範囲に正規化しておきます（`Ty.convert`）。符号なしは
`0`〜`2^w-1`、符号付きは符号拡張した値です。こうしておけば、比較は OCaml の比較そのもので、ビット
演算は符号拡張を保ち、掛け算は 63 ビットであふれても下位 62 ビットは正しいので、最後に正規化すれば
足ります。

演算子の意味は `ops.ml` の 1 か所で決め、検査器の定数畳み込み、参照インタプリタ、後の CDFG の
インタプリタがすべてこれを使います。符号付きのあふれは折り返し（clang の `-fwrapv` と同じ）、
C で未定義のもの（0 での除算、`INT_MIN / -1`、幅以上のシフト）は例外 `Ops.Undefined` です。
符号付きの左シフトが折り返すことは、`-fwrapv` の clang で確かめました。

参照インタプリタ（`interp.ml`）は型付き木を直接実行します。サイクルは数えず、意味の基準だけを担い
ます。範囲外の添字、空のストリームからの読み出し、燃料（既定 1000 万回のループ）切れで止まります。

---

## 6. clang との照合

例題には、試験の入力をコメントで書きます（`vectors.ml`）。

```c
//! test a=48 b=18
//! test a=rand b=rand
```

`rand` は型の範囲で一様、`rand(lo,hi)`、`iota`（0, 1, 2, ...）、`[1,2,3]` が書けます。乱数は試験の
番号で種を決めるので、毎回同じ値です。

`cref.ml` は、ソースを `#include` して各試験の入力で関数を呼ぶ `main` を生成し、
`clang -std=c23 -fwrapv -fsanitize=undefined -fsanitize-trap=undefined` でコンパイルして走らせます
（標準入力は `/dev/null`）。印字の形はインタプリタの `show_output` と同じなので、文字列として比べるだけ
です。

```text
$ tayra run examples/gcd.c
== test 0
return 6
== test 1
return 7
== test 2
return 21
...
```

`dune test` は 10 本の例題すべてで「インタプリタ = clang」を確かめ、`test/diag/` の 26 本で診断の
位置と文面を確かめます。

---

## 演習

1. `u8 x = 0; x = x + 1;` は通るでしょうか。`x + 1` の型を考えてから、`tayra check` で確かめて
   ください。通らないなら、通る書き方を 2 つ挙げてください。
2. `u32` と `i40` を比べたときの共通の型は何でしょうか。符号の混在した比較として拒否されますか。
3. `TAYRA_SLICE(x, hi, lo)` の `hi` と `lo` が定数でなければならないのはなぜでしょうか。

## 参考文献

- ISO/IEC 9899:2024（C23）、6.3.1.1（順位と整数昇格）、6.3.1.8（通常の算術変換）、6.2.5（`_BitInt`）。
- A. Ballman ほか、N2763「Adding a Fundamental Type for N-bit Integers」（`_BitInt` の提案）。
