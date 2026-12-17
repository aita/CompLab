# 7. 命令選択 — `select.py`, `assem.py`, `cfg.layout`

[SSA の解体](04-ssa.md)と最適化を終えた Quad IR を、RISC-V の命令の列に変えるパスです。出てくる
命令はまだ**仮想レジスタ（temp）**の上にあり、正しいけれど実行できません。実行できるものに変えるのは
[次章のレジスタ割り付け](08-regalloc.md)です。

この章のコードは 3 つのファイルにまたがります。

| ファイル | 中身 |
|---|---|
| `sable/assem.py` | 命令の形（`Oper`・`MoveI`・`LabelI`）、レジスタの番号と名前、色の順番 |
| `sable/select.py` | Quad 1 つを命令の列に落とす `Selector`、手続きの入口と出口の規約 |
| `sable/cfg.py` | ブロックの並べ方 `layout`（貪欲なトレース） |

---

## 1. 命令の形 — Appel の Assem

命令の表現は、Appel の *Modern Compiler Implementation* 9 章の `Assem` モジュールをそのまま写した
ものです（`assem.py`）。

```python
@dataclass(eq=False, slots=True)
class Oper:
    asm: str
    dst: list[int]
    src: list[int]
    jumps: list[str] | None = None   # None: falls through. A conditional branch lists both targets.
    slot: int | None = None          # a frame slot whose offset replaces {off}

@dataclass(eq=False, slots=True)
class MoveI:
    asm: str
    dst: int
    src: int

@dataclass(eq=False, slots=True)
class LabelI:
    asm: str
    label: str
```

命令の本体は `asm` という**雛形の文字列**で、レジスタの名前を含みません。``add `d0, `s0, `s1`` の
`` `d0`` は `dst[0]`、`` `s1`` は `src[1]` を指します。後段が見るのは `dst`・`src`・`jumps` の 3 つだけで、
文字列の中身は一切読みません。名前を埋めるのは最後の `format_instr`（と出力の `emit.py`）です。

この分け方には 3 つの利点があります。

- **割り付けは命令の意味を知らなくてよい。** 生存解析と干渉グラフに要るのは「何を定義し、何を使い、
  どこへ飛ぶか」だけです。`rem` と `div` の違いは割り付けには関係ありません。
- **割り付けの前後で文字列が変わらない。** 色を塗っても `asm` は同じなので、
  [Lean の検査器](11-lean.md)は「同じ文字列・同じ使用値なら同じ結果」という抽象的な意味論で割り付けの
  正しさを述べられます。
- **`MoveI` が特別扱いできる。** move は干渉の規則に例外があり（[8章 §2](08-regalloc.md)）、融合で
  消える候補です。普通の `Oper` と型で区別しておくと、どちらの性質も型で読めます。

`jumps` は制御の流れを明示します。`None` なら次の命令へ落ち、リストならそのラベルのどれかへ飛びます。
条件分岐は**落ちる先のラベルもリストに入れます**。後継を「次の命令」という暗黙の規則に頼らず
`jumps` から作れるので、Lean の検査器が同じ後継を自分で組み立てられます（`liveness.successors`）。
`ret` は `jumps = []`、つまり後継がありません。

### temp の番号

temp 0..31 は物理レジスタ x0..x31 そのもので、ハードウェアの番号と同じです。仮想の temp は 32 から
始まります。だから `dst` や `src` に物理レジスタが直接現れてもよく、呼び出し規約はそうやって
書きます（§5）。

```python
NAMES = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
         "a0", "a1", ..., "a7", "s2", ..., "s11", "t3", "t4", "t5", "t6"]
ZERO, RA, SP, FP, T2, T6 = 0, 1, 2, 8, 7, 31
```

役割の決まっているレジスタは次のとおりです。

| レジスタ | 役割 |
|---|---|
| `s0` | フレームポインタ（[9章](09-emit.md)）。色には使わない |
| `t2` | 静的リンク（入れ子の手続きを呼ぶとき）。それ以外は普通の一時レジスタ |
| `t6` | 出力段の作業用（大きなオフセット、エピローグ）。色には使わない |
| `zero`, `ra`, `sp`, `gp`, `tp` | 色には使わない |

---

## 2. なぜ「タイル張り」が 1 quad 1 match になるのか

教科書の命令選択は、式の**木**を機械命令の**タイル**で覆う問題です。Appel の Maximal Munch は、
根から大きいタイルを貪欲に当てていきます。`MEM(BINOP(PLUS, e, CONST c))` を `ld rd, c(rs)` 1 つで
覆えるのが大きいタイルの旨味です。

Sable ではこの問題がほぼ消えています。[Quad IR](03-quad.md) がもう RISC-V の形をしているからです。

- 被演算子は**アトム**（temp か即値）で、入れ子の式がありません。
- メモリは最初から `load8 [%b + off]` の形、つまり**ベースとオフセット**です。
- 比較と分岐は `if a < b goto B1 else B2` のように**最初から融合**しています。

大きいタイルで得をする組み合わせは、lowering の時点で既に 1 つの quad になっています。残る仕事は、
quad 1 つを見て、**即値がそのまま入るか**を決めることだけです。`Selector.quad` はそういう
`match` 1 つです。

```python
def quad(self, q: Q.Quad) -> None:
    match q:
        case Q.Bin(dst=d, op=op, a=a, b=b):
            self.binop(d, op, a, b)
        case Q.Copy(dst=d, src=s):
            self.to(d, s)
        case Q.Load(dst=d, base=b, off=o, width=w):
            ...
```

木を作り直してタイル張りをすれば、たとえば `%62 = %60 + %78` と `load8 [%62 + -8]` を
`add` + `ld` 以上にまとめることはできません（RISC-V にはレジスタ + レジスタのアドレス指定がない
からです）。RISC-V のように命令の種類が少なく、どれも 1 語の機械では、quad の粒度がちょうど
命令の粒度に一致します。

---

## 3. 即値と比較

### 12 ビットの即値

RISC-V の I 形式の命令（`addi`, `andi`, `ori`, `xori`, `slti`, `sltiu`, `ld` のオフセットなど）は、
符号付き 12 ビット、つまり −2048..2047 の即値しか持てません（`fits12`）。

`binop` の規則は次のとおりです。

- 可換な演算で即値が左にあれば、左右を入れ替える（`1 + x` → `x + 1`）。
- `x - c` は `c` の符号を反転して入るなら `addi x, -c`（`sub` には即値形式がない）。
- `add`・`and`・`or`・`xor` は即値が入れば `addi` などの即値形式。
- シフトは量を `& 63` して `slli`・`srli`・`srai`（量は常に 6 ビットに収まる）。
- それ以外（`mul`・`div`・`rem`、収まらない即値）は、即値を `li` で新しい temp に作る（`reg`）。
  ただし **0 は `zero` レジスタ**で済ませ、`li` を出しません。

分岐命令には即値の形式がないので、`if 1 > %56` のような分岐は `li %96, 1` を作ってから比べます（§6 の例）。

### 値としての比較

分岐の条件でない比較、つまり `p := x < y` のように値になる比較は、RISC-V に直接はありません。
あるのは `slt`（より小さければ 1）とその即値・符号なし版だけです。`compare` はこれだけで
6 種の比較を作ります。

| Quad | 命令 |
|---|---|
| `a < b` | `slt d, a, b`（即値なら `slti`） |
| `a >= b` | `slt t, a, b` ; `xori d, t, 1` |
| `a > b`, `a <= b` | 左右を入れ替えて `<`, `>=` に |
| `a = b` | `xor t, a, b` ; `seqz d, t`（`b` が 0 なら `seqz d, a` だけ） |
| `a <> b` | `xor t, a, b` ; `snez d, t` |

符号なしの比較（集合や範囲検査で使う `<u` など）は `sltu` を使います。次の関数で確かめます。

```pascal
function F(x, y: Integer): Boolean;
var p, q, r: Boolean;
begin
  p := x < y;
  q := x >= 5;
  r := x = y;
  F := p and q or r
end;
```

`--dump=asm` の該当部分です（入口の move は省略）。

```
.LP.F.B0:
    slt %46, %32, %33
    slti %69, %32, 5
    xori %48, %69, 1
    xor %70, %32, %33
    seqz %50, %70
    bne %46, zero, .LP.F.B6
```

`q := x >= 5` が `slti` + `xori` の 2 命令、`r := x = y` が `xor` + `seqz` の 2 命令です。
`p and q or r` のほうは短絡評価の分岐になっています（`bne %46, zero, ...`）。

---

## 4. ロード・ストアと大きなオフセット

`Load` と `Store` は、オフセットが 12 ビットに収まれば `ld rd, off(rb)` 1 つです。収まらなければ、
オフセットを `li` で作ってベースに足し、オフセット 0 で読みます。幅 1 のアクセス（`Char`・`Boolean`）は
`lbu`・`sb`、それ以外は `ld`・`sd` です。

```pascal
procedure Big;
var a: array[0..599] of Integer;
    i: Integer;
begin
  for i := 0 to 599 do a[i] := i;
  g[700] := a[599];          { g は大域の array[0..999] of Integer }
  ...
```

`a[599]` はオフセット 4792、`g[700]` は 5600 で、どちらも 2047 を超えます。

```
.LP.Big.B5:
    li %85, 4792
    add %85, %48, %85
    ld %58, 0(%85)
    la %59, G.g
    li %86, 5600
    add %86, %59, %86
    sd %58, 0(%86)
```

フレーム上の変数のアドレスは `FrameAddr` から作り、ここではオフセットがまだ決まっていません。
スピルの枠は割り付けが終わるまで増え続けるので、フレームの大きさも各枠のオフセットも、
出力の段にならないと分からないからです。そこで命令は ``addi `d0, `s0, {off}`` という**穴の空いた雛形**と
枠の番号（`slot`）を持ち、[9章](09-emit.md)の `emit_function` が穴を埋めます。

```
.LP.Big.B0:
    addi %48, s0, {off}
```

---

## 5. 呼び出しと手続きの入口・出口

### 呼び出しは 1 命令

`Q.Call` は次のように落ちます。

```python
for i, a in enumerate(args[8:]):   # 9 個目からはスタックへ（後述）
    self.quad(Q.Store(R.SP, 8 * i, a, 8))
for i, a in enumerate(args[:8]):
    self.to(R.ARGS[i], a)          # 引数を a0.. へ
    used.append(R.ARGS[i])
if lk is not None:
    self.to(R.T2, lk)              # 静的リンクを t2 へ
    used.append(R.T2)
self.op(f"call {fn}", list(R.CALLER), used)
if d is not None:
    self.mv(d, R.ARGS[0])          # 結果を a0 から
```

鍵は `call` 命令の `dst` です。**呼び出しは caller-saved レジスタ（`t0`..`t5`, `a0`..`a7`）を全部
定義する命令**として書かれています。呼ばれた側がそれらを壊してよいという規約を、そのまま
「定義」として表したものです。すると[生存解析](08-regalloc.md)は、呼び出しをまたいで生きている
temp を、これら 14 本すべてと自動的に干渉させます。そういう temp は callee-saved レジスタか
スタックへ追いやられ、割り付けの中に「呼び出し規約」という特別扱いは 1 行もありません。

`src` のほうは実際に使う引数レジスタだけです。使わない `a5` を `src` に入れると、`a5` が呼び出しの
直前で生きていることになり、無駄な干渉が生まれます。

入れ子の手続きを呼ぶときは、静的リンク（外側の手続きのフレームポインタ）を `t2` で渡します。

### 9 個目からの引数はスタックで

8 個目までは `a0`..`a7` で、9 個目からはスタックで渡します。置き場所は、どのターゲットでも同じ
次の約束で決まります。

- **呼ぶ側**は、9 個目を自分の `sp` に、10 個目を `sp+8` に、…と `call` の直前に書きます。書くのは
  `a0`..`a7` を埋めるより前です（引数はもう temp に評価してあるので、順序はこれで決まります）。
- **呼ばれる側**のフレームポインタは入口での `sp` です（[9章](09-emit.md)）。それは呼ぶ側が `call` を
  実行したときの `sp` そのものなので、9 個目は `fp`、10 個目は `fp+8`、… にあります。入口で、
  レジスタの引数を temp に写すのに続けて、これらを `ld` で temp に読みます。

```python
for i, p in enumerate(f.params[:8]):
    self.mv(p, R.ARGS[i])
for i, p in enumerate(f.params[8:]):       # 呼ぶ側の sp、つまりこちらの fp から
    self.quad(Q.Load(p, R.FP, 8 * i, 8))
```

どちらも普通の `Q.Store`・`Q.Load` の選択をそのまま使うので、新しい命令の形はありません。
`sd %t, 0(sp)` の `sp` は物理レジスタ（temp 2）で、割り付けにとっては `s0` と同じく色の付かない
precolored な temp です。naive 割り付けは `%t` を `t0` に読んでから書き、証明書の検査器にとっても
ただのメモリ操作です。読み込んだ引数の temp は、ほかの temp と同じくレジスタに載るか spill されます。
番地を取られる引数（`var` 実引数にする、内側の手続きが読む）は、これまでどおり Quad IR の段で入口から
フレームのスロットへ写されるので、スタックの引数でも何も変わりません。`var` 引数や `const`・値渡しの
集成体は番地を、`Byte`・`Char` は 64 ビットに広げた値を、レジスタのときと同じく 8 バイトで置きます。

呼ぶ側のフレームの底には、この**外向きの引数の領域**が要ります。大きさは、その手続きの呼び出しのうち
最も引数の多いものに合わせた `8 × (引数の数 − 8)` バイトで（`quadinterp.outgoing_size`）、
`frame_layout` がスロットの下に足してから 16 バイトに揃えます。9 個以上の引数の呼び出しを持たない
手続きでは 0 なので、フレームも出力も以前のままです。

`examples/manyargs.pas` の `Sum9(x, y, x, y, x, y, x, y, x)` を呼ぶところと、`Sum9` の入口です（`-O`）。
選択した順では `sd` が先ですが、大域変数を読む `ld` は融合で直接 `a0`.. に入るので、割り付けの後は
`sd` が後ろに見えます。干渉は生存解析が見ているので、順序が入れ替わって見えても正しさは変わりません。

```
    ld a0, 0(s8)            # x：Quad の ld が a0 へ融合された
    ld a1, 0(s7)            # y
    ...
    ld a7, 0(s7)
    ld t0, 0(s8)
    sd t0, 0(sp)            # 9 個目
    call P.Sum9
...
P.Sum9:
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s0, 0(sp)
    addi s0, sp, 16
    ld t1, 0(s0)            # 9 個目：呼ぶ側の sp
```

AArch64 と x86-64 も同じ形です（[18章](18-targets.md)）。AArch64 は `sp` が temp でないので
`str x8, [sp, #0]` とテンプレートに直接書きます。

### callee-saved は temp に写す（Appel の方式）

関数の入口で callee-saved レジスタ `s1`..`s11` を新しい temp に写し、`ret` の直前で書き戻します。
`ret` は `a0`（戻り値があれば）と `s1`..`s11` を `src` に持つので、これらは関数の最後まで生きています。

```python
for s in self.callee_saved:          # 入口
    t = self.tmp()
    self.saves.append((s, t))
    self.mv(t, s)
...
case Q.Ret(value=v):                 # 出口
    if v is not None:
        self.to(R.ARGS[0], v)
    for s, t_ in self.saves:
        self.mv(s, t_)
    src = ([R.ARGS[0]] if v is not None else []) + [s for s, _ in self.saves]
    self.op("ret", [], src, [])
```

これは Appel の本の 12 章の方式です。命令選択は「`s1` を保存すべきか」を決めません。

- 関数が `s1` を使わなければ、`mv %t, s1` と `mv s1, %t` は**融合で消えます**。`%t` が `s1` そのものに
  なるからです。
- 関数が `s1` を使いたければ（呼び出しをまたぐ値があれば）、`%t` は関数全体で生きていて邪魔なので
  **スピルされます**。スピルされた `%t` の move は、そのまま `sd s1, off(s0)` と `ld s1, off(s0)` に
  なります。これが保存と復元です。

どちらになるかは割り付けが費用で決めます。実例は [8章 §8](08-regalloc.md) にあります。
`s0` はフレームポインタなのでこの列に入らず、[9章](09-emit.md)のプロローグが保存します。

入口ではさらに、引数を `a0`.. から temp へ、静的リンクを `t2` から temp へ写します。

手続き 1 つの選択（`Selector.run`）は、この順の 4 つの手順に分けてあります。

```python
def run(self) -> list[Instr]:
    order = self.block_order()          # ブロックの並び（§7。-O ではループを回転）
    ...
    self.entry(wrap)                    # 入口：callee-saved・引数・静的リンクを temp へ
    ...
    at = self.select_blocks(order, wrap)  # ブロックごとに quad と終端を選ぶ
    self.place_hoisted(at)              # -O：ループの前に出した定数を置く
    return self.out
```

`-O0` で読むのは `block_order` の `layout_order`（§7）と `entry`・`select_blocks` だけです。`wrap` と
`place_hoisted` は `-O` の工夫（shrink-wrapping と定数の前出し。[21 章 §2・§3](21-backopt.md)）で、
`-O0` では何もしません。

### 実例

`examples/queens.pas` の入れ子の関数 `Safe` を `--dump=asm` で見ます（`-O`）。まず解体後の Quad IR
（`--dump=dessa`）の入口と、ループに入るまでのブロックです。

```
function P.Solve.Safe(%33, %34) link %32
B0:
    %56 = %33 - 1
    if 1 > %56 goto B13 else B17
...
B12:
    %60 = frameaddr %88 slot1
    %79 = %60 + 8
    %80 = %79 + -8
    %59 = 1
    %81 = %80
    jump B2
B13:
    %76 = 1
    ret %76
...
B17:
    %88 = %32
    %89 = %33
    %90 = %34
    %91 = %56
    jump B12
```

選択後です。

```
P.Solve.Safe:
    mv %33, a0
    mv %34, a1
    mv %32, t2
.LP.Solve.Safe.B0:
    addi %56, %33, -1
    li %103, 1
    ble %103, %56, .LP.Solve.Safe.B17
.LP.Solve.Safe.B13:
    li %76, 1
    mv a0, %76
    ret
.LP.Solve.Safe.B17:
.LP.Solve.Safe.frame:
    mv %92, s1
    ...
    mv %102, s11
    mv %88, %32
    mv %89, %33
    mv %90, %34
    mv %91, %56
.LP.Solve.Safe.B12:
    addi %60, %88, {off}
    addi %79, %60, 8
    addi %80, %79, -8
    li %59, 1
    mv %81, %80
    j .LP.Solve.Safe.B2
...
.LP.Solve.Safe.B1:
    mv a0, %76
    mv s1, %92
    ...
    mv s11, %102
    ret
```

読みどころを挙げます。

- 入口で引数を `a0`, `a1` から、静的リンクを `t2` から写しています。`s1`..`s11` を `%92`..`%102` に写すのは
  入口ではなく、フレームを作るブロック（`.frame`）です。`1 > %56`（`for` を 1 度も回らない）で早く返る経路 `B13` は、
  フレームも保存もなしに `ret` します（`-O` の shrink-wrapping、[21 章 §3・§9](21-backopt.md)。`-O0` では
  入口で写します）。
- `%33 - 1` は `addi %56, %33, -1`（`sub` に即値形式がないので符号を反転）。
- `if 1 > %56` は分岐に即値がないので `li %103, 1` を作ります。`B13` を落下先に置いたので、分岐は条件を
  反転して `B17` へ飛ぶ `ble` です。`ble` は `bge` の左右を入れ替えたアセンブラの擬似命令です
  （`bgt`, `bgtu`, `bleu` も同様）。
- 外側の `row` 配列のアドレスは、静的リンクを基準にした `addi %60, %88, {off}` です（`%88` は静的リンク
  `%32` の写し）。`frameaddr %88 slot1` の `slot1` は外側の手続き `Solve` の枠なので、ベースが `s0` では
  なく静的リンクになっています。

### 実数の引数と結果

実数（[23 章](23-real.md)）を使うモジュールでは、D 拡張の浮動小数点のレジスタ `ft0`〜`ft11`、`fa0`〜`fa7`、
`fs0`〜`fs11` が temp 32..63 になり、仮想の temp は 64 から始まります。どの temp がどちらのレジスタに入るかは、
`fclass.real_temps` が `Copy` と φ でつながった temp の組ごとに決めます（23 章 §4）。

引数は LP64D の呼び出し規約どおり、整数は `a0`〜`a7`、実数は `fa0`〜`fa7` に、**種類ごとに前から**入ります。
どちらかが 8 個を超えた分は、引数の順にスタックへ積みます（`select.arg_places`）。実数の結果は `fa0` です。
`fs0`〜`fs11` は callee-saved で、実数を使う関数だけが、割り付けが使ったものを保存します。

```
P.Norm:                               （function Norm(x, y: Real; n: Integer): Real）
    fmul.d ft1, fa0, fa0              ← x は fa0、y は fa1
    fmul.d ft0, fa1, fa1
    ...
    fcvt.d.l ft0, a0                  ← n は a0。整数を実数に
    fadd.d fa0, ft1, ft0              ← 結果は fa0
    ret
```

実数の演算は `fadd.d` などの 1 命令に、比較は `feq.d`・`flt.d`・`fle.d`（結果は整数のレジスタ）に、`Trunc` は
`fcvt.l.d rd, fs, rtz` になります。実数の定数は `li t6, ビット` と `fmv.d.x` で作ります。

---

## 6. 実行時検査 — `Check`

`Q.Check` は「条件が成り立たなければ実行時エラー」です。範囲検査（201）、0 除算（200）、`nil` の
参照（204）が lowering で入ります。RISC-V の `div` と `rem` は 0 で割っても例外を出さない（結果は
−1 と被除数）ので、0 除算も明示的な検査が要ります。

検査は**成り立てば飛び越える分岐と、エラー処理への `call`** の 1 つの `Oper` になります。

```python
self.op(f"{BRANCH[r]} `s0, `s1, 1f\n    call __rt_error{c}\n1:", [], [ra, rb])
```

`examples/ranges.pas` の範囲検査です（`%188` はループの前ヘッダで `li` した 19。[21 章 §2](21-backopt.md)）。

```
    addi %124, %122, -1
    bleu %124, %188, 1f
    call __rt_error201
1:
    slli %125, %124, 3
```

これが 1 つの命令であることに意味があります。`jumps` は `None`、つまり**この命令は次へ落ちるだけ**と
宣言しています。`__rt_error201` へ飛んだら二度と戻らない（[9章](09-emit.md)のランタイムが
"Runtime error 201" を出して終了する）ので、生存解析がその辺を知る必要はありません。辺を作らないので、
エラー処理のために余計に生きる値もありません。

`1f`（前方の局所ラベル `1:`）は GNU as の数字ラベルで、同じ名前を何度定義してもよいので、検査を
いくつ並べてもぶつかりません。条件分岐で `__rt_error201` へ直接飛ばないのは、届く範囲が ±4 KiB しか
ないからです。`__rt_error201` はランタイムの中、つまりプログラムの本文の全ての後ろにあります。

`j`（±1 MiB）ではなく `call`（`auipc` + `jalr`、±2 GiB）なのも同じ理由です。本文が 1 MiB を超える
プログラムでは、`j` も先頭の方の関数から届きません（Sable のリンカは
`__rt_error201 is out of reach ... does not fit in 21 bits`、GNU ld は
`relocation truncated to fit: R_RISCV_JAL` で止まっていました）。どこまで届けばよいかは全ての関数を
並べてみるまで分からないので、いつも遠くまで届く形にしています。`call` は `ra` を壊しますが、
`__rt_error201` は戻らないので構いません。代わりに検査 1 つにつき命令が 1 つ（4 バイト）増えますが、
検査が成り立つ普通の道で実行するのは分岐 1 つだけで、`j` のときと変わりません。

なお、関数の**中**の `j`（ブロックへのジャンプと、§8 の長い分岐）は ±1 MiB のままです。1 つの関数が
1 MiB（約 26 万命令）を超えると届きませんが、そこまで大きな関数は扱いません（AArch64 の `b.cond` も
同じく ±1 MiB です。[18 章](18-targets.md)）。

---

## 7. ブロックの並べ方 — `cfg.layout`

命令は 1 列なので、ブロックをどの順に並べるかを決めなければなりません。分岐の行き先の一方が
すぐ次に来れば、そちらへは**落ちる**だけでよく、`j` が要りません。`cfg.layout` は貪欲な
**トレース**で並べます。

```python
def layout(f: Q.Function) -> list[int]:
    order: list[int] = []
    placed: set[int] = set()
    rpo = reachable(f)
    for start in rpo:
        b = start
        while b not in placed:
            order.append(b)
            placed.add(b)
            t = f.blocks[b].term
            match t:
                case Q.Branch(else_=e):
                    b = e
                case Q.Jump(target=tg):
                    b = tg
                case _:
                    break
    return order
```

逆後行順に起点を選び、置いたブロックから「好ましい後継」（分岐なら else、ジャンプなら行き先）を
まだ置いていない限り続けます。ループでは本体を辿って先頭へ戻ろうとしたところでトレースが切れ、
先頭への `j` が残ります。これがループの後退ジャンプです。

終端の選択（`Selector.term`）は並びを見て命令を決めます。

- `Jump` は、行き先が次のブロックなら何も出しません。
- `Branch` は、then が次のブロックなら**条件を反転**して else へ分岐し、then へ落ちます（`Q.NEGATE`）。
- else が次のブロックなら、then へ分岐して else へ落ちます。

### 落ちる先のラベル ".f"

then も else も次のブロックでないときは、分岐のあとに `j else` が要ります。このとき条件分岐の
`jumps` には「落ちる先」として、その `j` の前に置く新しいラベルを入れます。名前は then のラベルに
`.f` と命令の番号を付けたものです。

```python
fall = le if el == nxt else lt + ".f" + str(len(self.out))
```

`examples/` の全ての例を `-O`（既定）で選択してみると、`.f` のラベルは 1 つも出ませんでした。
`-O0` では `quicksort.pas` に 1 つ出ます。次の `repeat` ループも `-O0` で出ます。

```pascal
  repeat
    i := i + 1;
    if i mod 3 = 0 then s := s + i
    else if i mod 3 = 1 then s := s - 1;
  until (i > 20) or (s > 50);
```

```
.Lsable_main.B13:
    li %56, 50
    bgt %33, %56, .Lsable_main.B4
.Lsable_main.B4.f37:
    j .Lsable_main.B2
```

`B13` の分岐は then が `B4`（ループの出口）、else が `B2`（ループの先頭、もう置いてある）で、
どちらも次ではありません。`.Lsable_main.B4.f37` は「`B4` への分岐が落ちる先」という意味の名前です。
ラベルを付けるのは、`jumps` で後継を明示する約束（§1）を守るためです。

---

## 8. 長い分岐への退避

条件分岐（`beq` など）の届く範囲は ±4 KiB、つまり ±1024 命令です。関数が大きいと、
分岐の行き先が届かないことがあります。`select` は命令数で判断します。

```python
LONG_ROUTINE = 900          # a conditional branch reaches only ±4 KiB

def select(f: Q.Function, callee_saved: list[int], ...) -> list[Instr]:
    out = Selector(f, callee_saved, False, ...).run()
    if len(out) > LONG_ROUTINE:
        out = Selector(f, callee_saved, True, ...).run()
    return out
```

（`...` は `-O` の工夫に渡す引数です。）900（`LONG_ROUTINE`）を超えたら、その関数の全ての条件分岐を「**反転した条件で `j` を飛び越える**」形にして選び直します。

```python
self.op(f"{BRANCH[Q.NEGATE[r]]} `s0, `s1, 1f\n    j {lt}\n1:", [], [ra, rb], [lt, fall])
```

`if` を 250 個並べたループで試すと、`sable_main` が 900 命令を超えて、分岐が次のようになります。

```
    bne %289, %1770, 1f
    j .Lsable_main.B12
1:
.Lsable_main.B759:
```

`j` は ±1 MiB 届きます。全部を長い形にするのは粗いのですが、
分岐ごとに距離を測って直す反復（いわゆる branch relaxation）は、アセンブラの仕事に近く、
この規模のコンパイラでは見合いません。

判断は割り付けの前の命令数でします。スピルで増える分は 900 と 1024 の差で見込んでいますが、naive の割り付けのように何倍にも伸びると足りません。そこで今は、割り付けの後の長さの上限も調べ、届かない恐れがあれば長い分岐で選び直します（[18 章 §7](18-targets.md)）。

---

## 9. まとめ

- Quad IR が RISC-V の形をしているので、タイル張りは quad ごとの 1 つの `match` になる。
  残るのは即値が 12 ビットに入るかの判断だけ。
- 命令は `asm` の雛形と `dst`・`src`・`jumps` で、割り付けは文字列を読まない。
- 呼び出しは caller-saved を全部定義する 1 命令。callee-saved は入口で temp に写し、出口で戻す。
  保存するかどうかは割り付けが決める。
- 検査は「飛び越える分岐 + `call __rt_errorN`」の 1 命令で、エラーへの辺を生存解析に見せない。
- 並べ方は貪欲なトレース。落ちる先は必ずラベルで明示し、900 命令を超える関数は長い分岐で選び直す。

---

[← 6. ループ最適化](06-loops.md) ／ [目次](index.md) ／ [8. レジスタ割り付け →](08-regalloc.md)
