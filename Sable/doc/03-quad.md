# 3. Quad IR と下降 — `quad.py`, `lower.py`, `quadinterp.py`

意味解析を通った構文木を、**三番地コード**（Quad）の制御フローグラフに変えます。ここから先の章は
全てこの表現の上の話です。SSA も最適化も Quad の上で行い、命令選択は Quad を RISC-V の命令に
1 対 1 に近い形で写します。

この章では、まず Quad IR の形と、その意味を決める 2 つのもの（算術の定義 `evaluate` と解釈実行器
`quadinterp.py`）を見ます。それから `lower.py` が Pascal の構文をどう Quad に下ろすかを、変数の
置き場所・条件式・`for`・`case`・実行時検査の順に追います。

| ファイル | 中身 |
|---|---|
| `quad.py` | 命令・ブロック・関数の定義、`evaluate`、ダンプの整形 |
| `lower.py` | 構文木から Quad へ（`lower`、`FnLower`） |
| `quadinterp.py` | Quad の解釈実行器。最適化の前後で出力が変わらないことの基準 |
| `runtime.py` | 解釈実行器が使うランタイムライブラリ（`runtime/rt.s` と同じ振る舞い） |
| `cfg.py` | 到達しないブロックの削除、ジャンプの短絡（`tidy`）、臨界辺の分割、並べ方 |

---

## 1. Quad IR の形

### 原子

被演算子は 2 種類しかありません。**temp**（`Temp = int`、ダンプでは `%34`）と**即値**（`Imm`、
ダンプでは数字そのもの）です。temp の 0〜31 は RISC-V の物理レジスタ x0〜x31 に予約されていて
（`assem.py`）、`lower.py` が作る temp は 32 から始まります（`FnLower.__init__` の
`Q.Function(..., 32, 0)`）。temp の個数に上限はなく、どれをレジスタに置きどれをメモリに追い出すかは
[8 章](08-regalloc.md)が決めます。

### 命令

| 命令 | ダンプ | 意味 |
|---|---|---|
| `Bin(dst, op, a, b)` | `%d = a op b` | 2 項演算（比較も含み、結果は 0 か 1） |
| `Copy(dst, src)` | `%d = a` | コピー |
| `Load(dst, base, off, width)` | `%d = load8 [%b + 8]` | メモリから 1 または 8 バイト |
| `Store(base, off, src, width)` | `store1 [%b + -2] = 0` | メモリへ |
| `FrameAddr(dst, slot, base)` | `%d = frameaddr fp slot2` | フレームスロットの番地。`base` があれば外側のフレームの |
| `Addr(dst, sym)` | `%d = addr G.a` | 静的データの番地 |
| `Call(dst, fn, args, link)` | `%d = call P.F(3, 0) link %36` | 呼び出し。`link` は静的リンク |
| `Check(code, rel, a, b)` | `check201 %37 <=u 19` | `a rel b` でなければ実行時エラー `code` |
| `Phi(dst, args)` | `%d = φ(B0: %32, B3: %44)` | SSA の φ（[4 章](04-ssa.md)） |

ブロックの最後には**ちょうど 1 つ**の終端命令があります。

| 終端 | ダンプ |
|---|---|
| `Branch(rel, a, b, then, else_)` | `if %33 != 0 goto B3 else B4` |
| `Jump(target)` | `jump B2` |
| `Ret(value)` | `ret %35` |

`Branch` は**両方の行き先を名前で持ちます**。「条件が偽なら次のブロックへ落ちる」という約束が
ないので、ブロックの並び順には意味がありません。順序を決めるのは命令選択の直前の
`cfg.layout` だけです（[7 章](07-select.md)）。最適化のパスはブロックを自由に足したり消したり
できます。

`Branch` が比較を直接持っているのも RISC-V に合わせた形です。`beq`/`bne`/`blt`/`bge`/`bltu`/`bgeu` は
2 つのレジスタを比べて飛ぶので、比較の結果を一度 0/1 にする必要がありません。比較演算子は符号付きの
6 つと符号なしの 4 つ（`<u` など）で、`quad.py` の `NEGATE`（否定）と `SWAP`（被演算子の入れ替え）の
表が付いています。

### ブロック、関数、モジュール

```python
class Block:      id, phis: list[Phi], body: list[Quad], term: Term
class Function:   name, params, link, entry, blocks: dict[BlockId, Block],
                  slots: dict[SlotId, Slot], next_temp, next_block, has_calls, loop_depth
class Module:     functions, data: list[Data], main
```

`slots` はフレームに置く領域（大きさと整列）で、番地は `FrameAddr` でしか取れません。具体的な
オフセットを決めるのは解釈実行器（`frame_layout`）と出力（[9 章](09-emit.md)）です。`Data` は
大域変数と文字列定数で、`init` が `None` なら `.bss` に置かれます。

パスが共通に使う道具も `quad.py` にあります。`successors`/`predecessors`、命令の使用と定義を返す
`uses`/`defs`、被演算子を一斉に書き換える `map_operands`、そして「定義する以外に効果がない」
ことを判定する `is_pure` です。

```python
def is_pure(q: Quad) -> bool:
    """No effect but defining its destination: may be removed if unused, moved if invariant."""
    return isinstance(q, (Bin, Copy, FrameAddr, Addr, Phi))
```

`Load` が純粋でないのは、メモリの内容が途中の `Store` や `Call` で変わるからです（使われない `Load` を
消すのは構いません。[5 章](05-scalar.md)の不要コード除去はそうしています）。`Check` は純粋では
ありません。失敗すればプログラムが止まるという効果があるからです。

---

## 2. 検査を命令にする理由

配列の添字の範囲検査は、普通に書けば「範囲外ならエラー処理へ飛ぶ」分岐です。Sable はそうせず、
`Check` という 1 つの命令にしています。`quad.py` の冒頭にその理由が書いてあります。

> Run-time checks are instructions of their own (``Check``) rather than branches to an error label,
> so that an optimisation that proves a check can never fail removes it by deleting one instruction.

分岐で書くと、検査 1 つごとにブロックが 2 つ増え（続きとエラー処理）、検査を消すには分岐を
ジャンプに変え、到達しなくなったブロックを消し、φ の引数を直す、という CFG の手術が要ります。
命令なら、その命令を消すだけです。実際、検査を消すパスは 3 つあり、どれも「消せると分かったら
リストから外す」だけで済んでいます。

- SCCP は、被演算子が両方定数で常に成り立つ `Check` を消します（[5 章](05-scalar.md)）。
- 値番号付けは、同じ `Check` に支配されている `Check` を消します（[5 章](05-scalar.md)）。
- ループ最適化は、帰納変数の範囲から成り立つと分かる `Check` を消します（[6 章](06-loops.md)）。

基本ブロックが長いままでいられるのも利点です。範囲検査がブロックを切らないので、ブロックの中の
値番号付けや命令選択がそのまま効きます。

範囲検査は**符号なし比較 1 回**で書きます。`lo ≤ i ≤ hi` は `0 ≤ i − lo ≤ hi − lo` と同じで、
`i − lo` を符号なしで見れば、負の数は巨大な正の数になるので、上限との比較 1 回で両側を確かめられます。

```
    %37 = %32 - 1
    check201 %37 <=u 19          ← a: array[1..20] の a[i]
```

エラーの番号は Turbo Pascal に合わせてあり、200 が 0 除算、201 が範囲、204 が nil です
（`runtime.py` の `RUNTIME_ERRORS`）。

---

## 3. 算術の意味 — `evaluate`

全ての 2 項演算子の意味は `quad.py` の `evaluate` 1 つで決まっています。基準は **RV64 がその演算を
どう計算するか**です。

```python
def evaluate(op: Op, a: int, b: int) -> int:
    """The meaning of every binary operator, as RV64 computes it."""
```

| 式 | `evaluate` の値 | 理由 |
|---|---|---|
| `7 div 0` | `-1` | RISC-V の `div` は 0 で割ると全ビット 1 |
| `7 rem 0` | `7` | `rem` は 0 で割ると被除数 |
| `-9223372036854775808 div -1` | `-9223372036854775808` | 溢れは被除数のまま |
| `-9223372036854775808 rem -1` | `0` | |
| `-7 div 2` | `-3` | 0 方向への切り捨て |
| `-7 rem 2` | `-1` | 余りの符号は被除数の符号 |
| `9223372036854775807 + 1` | `-9223372036854775808` | 64 ビット 2 の補数で巡回 |
| `1 shl 65` | `2` | シフト量は 64 の剰余 |
| `-1 <u 5` | `0` | 符号なしでは `-1` は最大値 |

（表の値は `evaluate` を実際に呼んで得たものです。）

なぜ機械に合わせるのか。理由は 2 つあります。

**定数畳み込みが機械と食い違ってはいけないからです。** SCCP（[5 章](05-scalar.md)）は定数どうしの
演算を `evaluate` で計算して即値に置き換えます。`evaluate` が機械と違う答えを出せば、`-O` と `-O0` で
プログラムの出力が変わってしまいます。意味を 1 か所で決め、それを機械と同じにしておけば、畳み込みは
いつでも正しい置き換えです。

**除算が全域関数になるからです。** RV64 では 0 除算も溢れも例外を起こさず、決まった値を返します。
だから `Bin(DIV)` は「失敗することのある命令」ではなく、ただの純粋な演算です。Pascal の
「0 で割るとエラー 200」は、その前に置いた `check200 b != 0` が受け持ちます。

```
    check200 %34 != 0
    %53 = %36 div %34
```

検査と演算を分けたことで、除算そのものは他の算術と同じく、使われなければ消せ、ループの外へ動かせます。
ループ不変式の移動が除算を**投機的に**ループの外へ出してよい理由はこれです（[6 章](06-loops.md)）。

### 実数の演算 — `evaluate_real`

実数（[23 章](23-real.md)）も temp には 64 ビットのビット列として入ります。`f+`・`f*`・`fsqrt`・`i2f`
などの演算子が、そのビット列を IEEE 754 の double として読み、`evaluate_real` が Python の `float` で
意味を決めます。ここでの基準は RV64 ではなく IEEE 754 そのものです（3 つの機械が同じ答えを出す演算
だけを選んだので、どれかに合わせる必要がありません）。NaN だけはビットを `0x7FF8000000000000` に
揃えます。

| 式 | 値 |
|---|---|
| `1.0 f/ 0.0` | +∞ |
| `0.0 f/ 0.0` | NaN |
| `nan f= nan` | 0 |
| `-0.0 f= 0.0` | 1 |
| `f2i 1e300` | 最小の整数（その前の `check207` が必ず失敗するので、使われない） |

`Sqrt`・`Ln`・`Trunc`・`Round` のエラー 207 も、除算と同じく前に置いた検査（`check207`）が受け持ち、
演算そのものは全域です。`Sin` などは `SysReal` ユニットの関数の呼び出しに下降します。

```
    %80 = 0.0 f<= %79
    check207 %80 != 0
    %81 = fsqrt %79
```

---

## 4. 下降の骨組み — `FnLower`

`lower.lower` は、まず全ての脱出する変数に置き場所（大域データかフレームスロット）を割り当て、
それから手続きごとに `FnLower(ms, r).run()` で 1 つの `Function` を作ります。置き場所を先に全部
決めるのは、入れ子の手続きが親のスロット番号を知っている必要があるからです。

`FnLower` は「今書いているブロック」`self.cur` を持ち、命令を `emit` で足していきます。

```python
    def end(self, t: Q.Term) -> None:
        """Terminate the current block; code after it goes into a fresh, unreachable one."""
        self.cur.term = t
        self.cur = self.f.new_block()
```

`end` は終端を置いたあと、**どこからも飛んでこない新しいブロック**を開きます。`Exit` や `Break` の後ろの
文は、このどこからも到達しないブロックに書かれます。下降はそれを気にせず書き進め、後で
`cfg.tidy` がまとめて消します（§12）。これで下降の側に「ここはもう到達しないか」という判断が
要りません。

手続きの出口は 1 つです（`self.exit`）。`Exit` はそこへのジャンプで、出口ブロックが関数の結果を
読んで `Ret` します。局所変数は全て 0 で始まります（Sable の規則）。temp に住む変数は
`Copy(t, 0)`、メモリに住む変数は 0 の `Store` か `__rt_memzero` で初期化します。

---

## 5. 変数の置き場所

変数をどこに置くかは、[意味解析](02-semant.md)の脱出解析（Appel 6.2 の FindEscape）が決めた
`escapes` から決まります。`lower.py` の 4 つの場所です。

| 場所 | どの変数 | 読み書き |
|---|---|---|
| `Reg(temp)` | 自分の手続きの中だけで使われるスカラー | `Copy` と temp そのもの |
| `Frame(slot, level)` | 手続きで宣言された、それ以外の変数 | `FrameAddr` で番地を作って `Load`/`Store` |
| `Global(label)` | 主プログラムで宣言された、それ以外の変数と型付き定数 | `Addr` で番地を作って `Load`/`Store` |
| `Ref(ptr)` | `var` 引数、const の集成体、文字列関数の隠れた結果 | 番地が `ptr`（`Reg` か `Frame`）に入っている |

`Reg` の変数だけが SSA と最適化の対象になり、レジスタに載ります。脱出した変数はいつもメモリに
あり、読むたびに `Load` します。メモリの値は[値番号付け](05-scalar.md)でも同じ値と見なさないので、
脱出するかどうかは最適化の効き方を大きく変えます。

1 バイトの型（`Boolean`、`Char`、256 個以下の列挙型、0..255 に収まる部分範囲型）の変数を temp に
置くときは、即値でない値を代入するたびに `and 255` で下位 8 ビットに切ります（`store`）。メモリに
置いた変数なら 1 バイトの `Store` で上位が落ちるので、それと同じ振る舞いにするためです。`Inc` も
同じ `store` を通ります。§7 と §10 のダンプに出てくる `%34 = %37 and 255` がそれです。

### 静的リンクと `frame_of`

次のプログラムで見ます。`Inner` は 2 段外側の `Outer` の変数 `acc` と引数 `n` を使うので、この 2 つは
脱出し、`Outer` のフレームに置かれます。

```pascal
program Nest;
var total: Integer;

procedure Outer(n: Integer);
var acc: Integer;
  procedure Mid;
    procedure Inner;
    begin
      acc := acc + n
    end;
  begin
    Inner
  end;
  procedure Twice(var x: Integer);
  begin
    x := x * 2
  end;
begin
  acc := 1;
  Mid;
  Twice(acc);
  total := acc
end;

begin
  Outer(5);
  WriteLn(total)
end.
```

```
$ python3 -m sable nest.pas -O0 --dump=quad
function P.Outer(%32)
B0:
    %33 = frameaddr fp slot2
    store8 [%33 + 0] = %32          ← 脱出する引数 n をフレームへ
    %34 = frameaddr fp slot1
    store8 [%34 + 0] = 0            ← acc は 0 で始まる
    %35 = frameaddr fp slot1
    store8 [%35 + 0] = 1            ← acc := 1
    %36 = frameaddr fp
    call P.Outer.Mid() link %36     ← 自分のフレームポインタを静的リンクに
    %37 = frameaddr fp slot1
    %38 = frameaddr fp
    call P.Outer.Twice(%37) link %38    ← var 引数には acc の番地
    ...

function P.Outer.Mid() link %32
B0:
    %33 = frameaddr fp slot3
    store8 [%33 + 0] = %32          ← 受け取った静的リンクを自分の link スロットへ
    %34 = frameaddr fp
    call P.Outer.Mid.Inner() link %34
    ...

function P.Outer.Mid.Inner() link %32
B0:
    %34 = frameaddr %32 slot3       ← Mid のフレームの link スロット
    %33 = load8 [%34 + 0]           ← これが Outer のフレームポインタ
    %35 = frameaddr %33 slot1       ← Outer の acc
    %36 = load8 [%35 + 0]
    %38 = frameaddr %32 slot3
    %37 = load8 [%38 + 0]
    %39 = frameaddr %37 slot2       ← Outer の n
    %40 = load8 [%39 + 0]
    %41 = %36 + %40
    ...
    store8 [%44 + 0] = %41

function P.Outer.Twice(%33) link %32
B0:
    %34 = load8 [%33 + 0]           ← var 引数 x は番地 %33 を通して読み書き
    %35 = %34 * 2
    store8 [%33 + 0] = %35
```

（ダンプは関係する部分だけを抜き出しています。以下も同様です。）

入れ子の深さ（`level`）は主プログラムが 0、`Outer` が 1、`Mid` が 2、`Inner` が 3 です。深さ 1 の
`Outer` の親は主プログラムで、その変数は大域データなので静的リンクは要りません。深さ 2 以上の手続きは
親のフレームポインタを静的リンク（`Call` の `link`、関数の `link` temp）として受け取ります。
そのうち `Mid` のように内側に手続きを持つものは、内側から辿れるように、受け取ったリンクを自分の
フレームの link スロットに保存します（`ms.link_slot`）。内側に手続きを持たない `Twice` は、リンクを
受け取りますが保存しません（使いもしません）。

外側の変数の番地を作るのが `frame_of(level)` です。

```python
    def frame_of(self, level: int) -> Temp | None:
        """The frame pointer of the enclosing routine at ``level`` (None: our own)."""
        if level == self.r.level:
            return None
        fp = self.f.link
        r = self.r.parent
        while r.level > level:
            d = self.tmp()
            self.emit(Q.Load(d, self.slot_addr(self.ms.link_slot[r], fp), 0, 8))
            fp = d
            r = r.parent
        return fp
```

自分の link temp は親（深さが 1 つ浅い手続き）のフレームポインタです。目的の深さに着くまで、そのフレームの
link スロットを `Load` して 1 段ずつ外へ出ます。`Inner` から深さ 1 の `acc` へは 1 回の `Load` です。
番地は `FrameAddr(dst, slot, base)` の `base` に外側のフレームポインタを入れて作ります。

`Inner` では `acc` を読むときと書くときで link を 2 回読み直しています。`frame_of` は呼ばれるたびに
命令を出すだけで、使い回しはしません。それは最適化の仕事です。`-O` で見ると、`frameaddr %32 slot3`
は[値番号付け](05-scalar.md)で 1 つになりますが、`load8` は 3 回のまま残ります（メモリの値は番号付け
しないからです）。

```
function P.Outer.Mid.Inner() link %32
B0:
    %45 = frameaddr %32 slot3
    %46 = load8 [%45 + 0]
    %47 = frameaddr %46 slot1
    %48 = load8 [%47 + 0]
    %50 = load8 [%45 + 0]
    ...
    %55 = load8 [%45 + 0]
```

### `var` 引数

`var` 引数は呼び出し側が**番地**を渡します（`call_expr` で `self.address(a.expr)`）。受け取った側では
`Ref(Reg(pt))` で、番地は引数の temp に入ったままです。その `var` 引数自身が内側の手続きから使われる
（脱出する）ときだけ、番地をフレームに保存して `Ref(Frame(...))` にします。`var` 引数に渡された変数は
番地を取られたので、意味解析の `address_taken` で脱出扱いになり、メモリに置かれています（上の `acc`）。

---

## 6. 集成体、文字列、集合

**配列とレコードは値として扱いません。** `value(e)` は集成体については**番地**を返し、代入は
`__rt_memcpy(dst, src, size)` になります（`assign`）。値渡しの集成体引数は、意味解析が脱出扱いに
するので（`semant.py` の `escapes = not v.is_ref and not T.is_scalar(t)`）、手続きの入口で自分の
フレームへ `memcpy` されます（`FnLower.run`）。呼び出し側の配列を書き換えてしまわないためです。

**文字列はランタイム呼び出しです。** Sable の文字列は Turbo Pascal と同じ長さ付き（先頭 1 バイトが
長さ）で、`string[20]` は 21 バイトを占めます。代入は最大長を渡す `__rt_str_assign`、連結は
フレームに確保した 256 バイトの作業領域（`temp_slot(256, 1, "concat")`）への `__rt_str_concat`、
比較は `__rt_str_cmp` の結果を 0 と比べる分岐です。文字列が要る所に `Char` が来たら、2 バイトの
作業領域に 1 文字の文字列を作ります（`string_addr`）。

添字を付けられる文字列は、変数だけではありません。文字列の定数 `C[i]` や、引数のない文字列関数
`G[3]`（自分の本体の中では、`G` と同じく `G` の呼び出し）にも付けられます。`place` は名前が変数でも
`with` のフィールドでもなければ、最後の場合と同じく値を作業領域に置いてその番地を返します。以前は
変数だと決めつけて落ちていました（[16 章](16-props.md)のバグ 11）。代入の左辺にはならないので
（`cannot assign to this expression`）、作業領域を書き換えることはありません。

**集合は大きさで 2 通りです。** 要素が 0..63 に収まる集合（`is_small_set`）は 64 ビットの 1 語で、
レジスタに載ります。和・積・差は `or`・`and`・`and not` で、`in` は範囲の確認と 1 ビットの取り出しです。
それより大きい集合（`set of Char` など）は 32 バイトの領域で、全てランタイム呼び出しです。

```pascal
{$R+}
type Small = set of 0..63;
var s, t: string[20];
    cs: set of Char;
...
  sm := [1, 3, n];                    { 関数 Kind の中、sm: Small }
  if 3 in sm then k := k + 100;
...
  s := 'ab'; t := s + 'cd';
  cs := ['a'..'z'];
  if t[1] in cs then ...
```

```
$ python3 -m sable misc.pas -O0 --dump=quad
function sable_main()
B0:
    %32 = addr S.0
    %33 = addr G.s
    call __rt_str_assign(%33, 20, %32)
    %34 = addr G.s
    %35 = addr S.1
    %36 = frameaddr fp slot1
    call __rt_str_concat(%36, %34, %35)     ← 連結は作業領域へ
    %37 = addr G.t
    call __rt_str_assign(%37, 20, %36)      ← そこから t へ（最大長 20 で切る）
    %38 = frameaddr fp slot2
    call __rt_memzero(%38, 32)
    call __rt_set_range(%38, 97, 122)       ← ['a'..'z']
    %39 = addr G.cs
    call __rt_memcpy(%39, %38, 32)
    %40 = addr G.cs
    %41 = addr G.t
    %42 = load1 [%41 + 1]                   ← t[1]: 定数の添字は検査なしで番地に畳む
    %43 = call __rt_set_in(%42, %40)
    if %43 != 0 goto B2 else B1

function P.Kind(%32, %33)
B2:
    %40 = 1 shl 1
    %41 = 0 or %40
    %42 = 1 shl 3
    %43 = %41 or %42
    %44 = 1 shl %33
    %45 = %43 or %44
    %35 = %45                               ← sm := [1, 3, n]
    %46 = 3
    if %46 <u 64 goto B12 else B11          ← 3 in sm：まず 0..63 に入るか
B12:
    %47 = %35 shr %46
    %48 = %47 and 1
    if %48 != 0 goto B10 else B11
```

`1 shl 1` や `%46 <u 64` のように定数で決まる計算も、下降はそのまま書きます。畳むのは
[SCCP](05-scalar.md) の仕事で、`-O` の後には `%70 = 10 or %69` と `%73 = %70 shr 3` だけが残ります。

---

## 7. 条件式は値にしない — `cond`

`lower.py` の冒頭にあるとおり、条件式の扱いは Appel の 7 章（`Cx`）を木なしでやったものです。

> a condition is never turned into a value unless a value is wanted; ``cond(e, t, f)`` emits branches
> to the two blocks it is given, and ``and``/``or``/``not`` only rearrange those targets, which is
> short-circuit evaluation.

`cond(e, t, f)` は「`e` が真なら `t` へ、偽なら `f` へ飛ぶ」コードを出します。

| `e` | 出すもの |
|---|---|
| 定数 | `jump t` か `jump f` |
| `not x` | `cond(x, f, t)`（行き先を入れ替えるだけ。命令は出ない） |
| `l and r` | 新しいブロック `mid` を作り、`cond(l, mid, f)`、`mid` で `cond(r, t, f)` |
| `l or r` | `cond(l, t, mid)`、`mid` で `cond(r, t, f)` |
| スカラーの比較 | `Branch(rel, a, b, t, f)` |
| 集合の比較、`in`、文字列の比較 | それぞれの分岐（`set_compare`、`in_`、`__rt_str_cmp`） |
| それ以外（Boolean の変数など） | `Branch(NE, x, 0, t, f)` |

`and` で左が偽なら右を評価せずに `f` へ飛ぶので、短絡評価はこの規則から自然に出てきます。
逆に、条件の値そのものが欲しいとき（`p := a > 0 and b <> 0`）は `as_bool` が 2 つのブロックで 1 と 0 を
同じ temp に書き、合流させます。

```pascal
function F(a, b: Integer): Integer;
var p: Boolean;
    r: Integer;
begin
  p := (a > 0) and (b <> 0);
  if (a > 0) and not (b = 0) or (a = b) then r := 1 else r := 2;
  if p then r := r + 10;
  F := r
end;
```

```
$ python3 -m sable cond.pas -O0 --dump=quad
function P.F(%32, %33)
B0:
    %34 = 0
    %35 = 0
    %36 = 0
    if %32 > 0 goto B5 else B3          ← p := ... は as_bool で値に
B2:
    %37 = 1
    jump B4
B3:
    %37 = 0
    jump B4
B4:
    %34 = %37 and 255                   ← 1 バイトの変数は 255 で切る
    if %32 > 0 goto B13 else B12        ← if の条件は値にならない
B5:
    if %33 != 0 goto B2 else B3
B9:
    %35 = 1                             ← then
    jump B10
B10:
    if %34 != 0 goto B18 else B19       ← if p：Boolean 変数は 0 と比べる
B11:
    %35 = 2                             ← else
    jump B10
B12:
    if %32 == %33 goto B9 else B11      ← or の右側
B13:
    if %33 == 0 goto B12 else B9        ← not (b = 0)：行き先が入れ替わっただけ
```

`not (b = 0)` の `not` は命令になっていません。`B13` の `if %33 == 0 goto B12 else B9` は、
`b = 0` が**真なら**偽の行き先（`or` の右側 `B12`）へ飛ぶ、という形で `not` を表しています。
比較の結果を 0/1 の値にしてから `xor 1` する、というコードはどこにも出てきません。

ブロック番号が飛んでいるのは、`--dump=quad` が `cfg.tidy`（§12）の後の形だからです。`jump` だけの
中継ぎのブロックと、`end` が開いたまま使われなかったブロックが消えています。

---

## 8. ループ

`while` は「判定ブロック → 本体 → 判定ブロックへ戻る」、`repeat` は「本体 → 判定」の形で、
どちらも `cond` で判定を出します。`self.loops` に `(break の行き先, continue の行き先)` を積んでおき、
`Break`/`Continue` はその先頭へのジャンプになります。

`for` 文は少し凝っています（`for_`）。`examples/swap.pas` の最初のループです。

```pascal
  a := 1; b := 2; n := 7;
  for i := 1 to n do
  begin
    t := a; a := b; b := t;
    Write(a, b, ' ')
  end;
```

```
$ python3 -m sable examples/swap.pas --dump=quad
B0:
    ...
    %36 = 7
    %41 = %36                       ← 上限 n をコピー：上限は 1 度だけ評価する
    %35 = 1                         ← i := 1
    if %35 > %41 goto B5 else B2    ← 1 回も回らないなら飛び越す
B2:                                 ← 本体
    %34 = %32
    %32 = %33
    %33 = %34
    call __rt_write_int(%32, 0)
    call __rt_write_int(%33, 0)
    call __rt_write_char(32, 0)
    jump B3
B3:                                 ← continue の行き先
    if %35 == %41 goto B5 else B4   ← 上限に着いたら抜ける（増やす前に）
B4:
    %42 = %35 + 1
    %35 = %42
    jump B2
```

形の理由は 3 つです。

**上限は 1 度だけ評価します。** Pascal の規則です。上限が変数なら、その変数が本体で書き換えられても
回数は変わりません。そのため上限の値を新しい temp にコピーします（`copy_of`）。上限が即値なら
コピーは要りません。

**出口の判定は `==` で、増やす前に行います。** `i > hi` を増やした後で判定すると、`hi` が `MaxInt` の
とき `i + 1` が巡回して負になり、ループが止まりません。`i = hi` を増やす前に判定すれば溢れは
起きません。実際に試すとこうなります。

```pascal
  n := 0;
  for i := MaxInt - 2 to MaxInt do n := n + 1;
  WriteLn(n, ' ', i)
```

```
$ python3 -m sable maxint.pas --interp
3 9223372036854775807
```

（`-O0 --run` と `-O --run` でも同じ出力でした。）ループを抜けた後の `i` は上限の値です。

**入口の判定と出口の判定が別です。** 入口で 1 回だけ `i > hi` を調べ、あとは毎回 `i == hi` だけを
調べます。この形は [6 章](06-loops.md)の帰納変数の解析にも都合がよく、「`i` は `[lo, hi]` の中にある」
ことを出口の `==` 判定から読み取ります。

`downto` は比較が `<`、増分が `- 1` になるだけです。

---

## 9. `case`

`case` は**比較の連鎖**です。跳躍表は作りません。各ラベルを順に比べ、範囲ラベル `a..b` は §2 と
同じ符号なしの引き算 1 回で調べます。

```pascal
  case n of
    0: k := 1;
    1, 5: k := 2;
    10..19: k := 3
  else
    k := 4
  end;
```

```
B0:
    if %33 == 0 goto B3 else B4
B3:
    %36 = 1
    jump B2
B4:
    if %33 == 1 goto B5 else B7
B5:
    %36 = 2
    jump B2
B6:
    %39 = %33 - 10
    if %39 <=u 9 goto B8 else B9      ← 10..19
B7:
    if %33 == 5 goto B5 else B6
B8:
    %36 = 3
    jump B2
B9:
    %36 = 4                           ← else
    jump B2
```

選択子は最初に 1 度だけ評価し、temp に入れておきます（`as_temp`）。定数の集合に対する `in`
（`c in ['a'..'z', '_']`）も、`in_` が同じ比較の連鎖にします。

---

## 10. `{$R+}` の検査

`{$R+}` が効いている所では、構文解析器が式や代入に `rcheck` の印を付けています（呼び出しは `(` の
所で付けます）。下降はそれを見て `Check` を出します。

| 何を | どこで | 検査 |
|---|---|---|
| 配列・文字列の添字 | `place` の `A.Index` | `check201 i - lo <=u hi - lo` |
| 部分範囲型・列挙型への代入 | `assign` → `range_check` | `check201 v - lo <=u hi - lo` |
| 部分範囲型・列挙型の値引数と `const` 引数 | `argument` → `range_check` | 同じ |
| 部分範囲型の変数への `Read` | `read` → `range_check` | 同じ（`__rt_read_int`・`__rt_read_char` の結果） |
| ポインタの参照外し | `place` の `A.Deref` | `check204 p != 0` |
| `div`・`mod` | `binary` | `check200 b != 0`（`{$R}` に関係なく、いつも） |

```pascal
{$R+}
type Digit = 0..9;
...
  d := k mod 10;            { d: Digit }
  Kind := k div d
...
function Head(p: PNode): Integer;
begin
  Head := p^.v
end;
```

```
B18:
    check200 10 != 0
    %52 = %36 rem 10
    check201 %52 <=u 9          ← Digit への代入
    %34 = %52 and 255
    check200 %34 != 0
    %53 = %36 div %34
    %38 = %53

function P.Head(%32)
B0:
    %33 = 0
    check204 %32 != 0           ← p^ の前に nil の検査
    %34 = load8 [%32 + 0]
```

`check200 10 != 0` のように、成り立つと分かりきった検査も下降はそのまま出します。消すのは
SCCP です（`-O` の後には `check201 %86 <=u 9`、`%87 = %86 and 255`、`check200 %87 != 0` が残ります）。

値引数を渡すのも `Read` で読むのも代入なので、代入と同じ検査を付けます。以前は付けておらず、
`procedure P(x: Small)`（`Small = 1..10`）を `P(t * 3)`（t = 5）と呼ぶと 15 が、`Read(v)` に 11 を読むと 11 が、そのまま
入っていました（[16 章](16-props.md)のバグ 17）。

`const` の文字列引数（最大長 n）は、呼ばれた側が値引数と同じく、n 文字で切られ `s[n]` まで定まった
n + 1 バイトを見られるように渡します（`lower.const_string`）。最大長がちょうど n の文字列の変数は
番地で渡します。ただし `var` の文字列引数は除きます。`procedure V(var v: S3)` には `string[10]` も
渡せる（[2 章](02-semant.md)）ので、型の最大長は持っている文字数の上限になりません（`var_string_param`）。定数は n + 1 バイトまで 0 で埋めて読み出し専用の領域に置き（`ModuleState.string` の
大きさの引数）、その番地を渡します。他は 0 にしたフレームの作業領域に `__rt_memzero` と
`__rt_str_assign` で写します。以前は番地をそのまま渡していたので、`procedure P(const s: S5)` に
`string[10]` を渡すと `Length(s) = 10` と `High(s) = 5` が食い違い、`P('ab')` の `s[5]` はリテラルの
隣の読み出し専用のデータを読んで、解釈実行器と機械語で値が違いました（バグ 20）。
`k mod 10` は負にもなりうるので、`Digit` への範囲検査は本当に必要です。

添字の番地計算は、検査があるかどうかで少し形が変わります（`place`）。検査があるときは、検査に使った
`k = i − lo` をそのまま縮尺して足します。ないときは `i` を縮尺し、`−lo × 大きさ` を定数オフセットに
畳み込みます（`examples/sieve.pas` の `store1 [%36 + -2] = 0` がそれです）。添字が定数なら、検査も
計算もせずオフセットに畳みます（§6 の `load1 [%41 + 1]`）。

`load`/`store` のオフセットは、番地と同じ **64 ビットの 2 の補数**です。`−lo × 大きさ`、定数の添字、
レコードの欄のオフセットを足したものは、64 ビットに収まらなければ 2^64 を法として折り返します（`Q.signed`。
下限が `2^62` 近い 8 バイトの要素の配列では `−lo × 8` が 64 ビットに収まりません）。番地の計算
`base + scaled + off` も 2^64 を法とするので、折り返しても指す番地は同じです。以前は Python の多倍長整数のまま
オフセットに入れていたので、出力が `li t0, -36893488147419103232` のような組み立てられない即値になり、
解釈実行器も「bad address」で止まっていました。OCaml 版はもともと `Int64` で 2^64 を法としていたので、
今は両者が同じ出力です（`examples/hugeoffset.pas`。同じものが `SableOCaml/test/identity/cases/hugeoffset.pas`
にあります。[SableOCaml の 2 章](../../SableOCaml/doc/02-ir-back.md)）。Quad IR の JSON を読むとき
（`quadjson.py`）も同じく折り返します。

---

## 11. 解釈実行器 — 意味の基準

`quadinterp.py` は Quad IR をそのまま実行します。SSA の前でも後でも動き、φ はブロックの入口で、
通ってきた辺の値を**一斉に**読んで代入します。

```python
                if b.phis:
                    new = {p.dst: val(p.args[prev]) for p in b.phis}
                    env.update(new)
```

「一斉に」が肝心です。φ を 1 つずつ順に代入すると、先に書いた φ の値を後の φ が読んでしまいます。
[4 章](04-ssa.md)の「交換の問題」は、まさにこの違いの話です。

メモリはバイト列（`runtime.Memory`）で、`0x10000` からデータ、その後ろのページから 8 MiB の
スタック、その上がヒープです。ヒープは `New` に合わせて伸びます（`Memory.grow`。`rt.s` が `brk` で
ブレークを伸ばすのと同じく 64 KiB 余分に）。以前は 32 MiB に固定していたので、64 MiB の変数や
1 MiB の `New` 40 回のような正しいプログラムが解釈実行だけ「bad address」や
Runtime error 203 で止まっていました（`examples/bigmem.pas`）。機械語のヒープはカーネルが許す
限り伸び、触らないページは場所を取りませんが、解釈実行器のバイト列は全てのページを持つので、
メモリ全体を 1 GiB まで（`MEM_LIMIT`。いちばん大きな変数の 16 倍）とし、その先の `New` は 203 に
します。機械語ではスタックが番地の空間の上の端にありますが、Pascal のプログラムからは番地の
大小は見えないので、この違いは出力に表れません。

フレームのオフセットは `frame_layout` が決め、
ランタイム呼び出し（`__rt_...`）は `runtime.py` の Python 版が受け持ちます。`runtime/rt.s` の
アセンブリ版と同じ振る舞いをすることは、全ての例を機械語と解釈実行の両方で走らせて確かめています。

この解釈実行器は**最適化の正しさの基準**です。`tests/test_examples.py` の
`test_each_pass_keeps_meaning` は、全ての例について、下降の直後、SSA 構築の後、**最適化のパスを 1 つ
かけるごとに**、そして SSA を出た後に、解釈実行の出力と終了コードが期待どおりであることを確かめます。
パスが意味を壊せば、どのパスで壊れたかまで分かります。

`steps` は実行した本体の命令と終端命令の数です（φ は数えません）。[5 章](05-scalar.md)と
[6 章](06-loops.md)の効果の測定にはこれを使います。コマンドラインからは `--interp` で使えます。

```
$ python3 -m sable examples/gcd.pas --interp
```

---

## 12. 形を整える — `cfg.tidy`

`compile_module` は下降の直後に `cfg.tidy` をかけます。

```python
def tidy(f: Q.Function) -> None:
    thread_jumps(f)
    remove_unreachable(f)
```

`thread_jumps` は、`jump B` だけのブロックへの飛び込みを、その先へ直接飛ぶように付け替えます
（入口と、φ を持つブロックは除きます）。`remove_unreachable` は入口から辿れないブロックを消します。
§4 の `end` が作った「到達しないブロック」はここで消えます。

到達しないブロックを残しておけないのは、[支配木](04-ssa.md)の計算が困るからです。入口から
到達しないブロックには支配者がいません。`cfg.py` の冒頭のとおりです。

> They would confuse the dominator computation — a block that cannot be reached has no dominator —
> so they go first.

`cfg.py` には他に、SSA を出るときに使う臨界辺の分割（`split_critical_edges`、[4 章](04-ssa.md)）と、
命令選択の前にブロックの並びを決める `layout`（[7 章](07-select.md)）があります。

---

## まとめ

- Quad IR は temp と即値だけを被演算子に持つ三番地コードで、ブロックの順序に意味はありません。
- 実行時検査は `Check` という 1 つの命令で、消すことは命令を 1 つ消すことです。
- 算術の意味は RV64 と同じで、除算は全域です。定数畳み込みが機械と食い違わず、除算を動かせます。
- 変数は脱出解析に従って temp・フレーム・大域・番地越しのどれかに置かれ、外側のフレームは静的リンクを
  辿って見つけます。
- 条件式は分岐の行き先を組み替えるだけで、値になるのは値が要るときだけです。
- `for` は上限を 1 度だけ評価し、増やす前に `==` で抜けるので、`MaxInt` でも止まります。
- 解釈実行器が意味の基準で、テストは全てのパスの後でこれと突き合わせます。

| 場所 | 中身 |
|---|---|
| `quad.py` `evaluate` | 全ての演算子の意味 |
| `quad.py` `is_pure`・`map_operands` | パスが共通に使う判定と書き換え |
| `lower.py` `FnLower.run` | 引数・局所変数の置き場所と初期化 |
| `lower.py` `frame_of` | 静的リンクを辿る |
| `lower.py` `place` | 番地の計算と添字・nil の検査 |
| `lower.py` `cond`・`as_bool` | 条件式 |
| `lower.py` `for_`・`case` | `for` と `case` の形 |
| `quadinterp.py` `Interp.call` | 解釈実行 |
| `cfg.py` `tidy` | ジャンプの短絡と到達しないブロックの削除 |

---

[← 2. 意味解析](02-semant.md) ／ [目次](index.md) ／ [4. SSA →](04-ssa.md)
