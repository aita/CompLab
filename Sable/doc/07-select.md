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
for i, a in enumerate(args):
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

引数は 8 個まで（`a0`..`a7`）です。意味解析が「at most 8 parameters (Sable passes them all in a0..a7)」
として 9 個目以降を拒否するので、スタックで引数を渡す仕組みはありません。入れ子の手続きを呼ぶときは、
静的リンク（外側の手続きのフレームポインタ）を `t2` で渡します。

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

### 実例

`examples/queens.pas` の入れ子の関数 `Safe` を `--dump=asm` で見ます。まず解体後の Quad IR
（`--dump=dessa`）の入口と最初のブロックです。

```
function P.Solve.Safe(%33, %34) link %32
B0:
    %56 = %33 - 1
    if 1 > %56 goto B13 else B12
...
B12:
    %60 = frameaddr %32 slot1
    %59 = 1
    %78 = 8
    jump B2
B2:
    %62 = %60 + %78
    %63 = load8 [%62 + -8]
    if %63 == %34 goto B6 else B8
```

選択後です。

```
P.Solve.Safe:
    mv %85, s1
    mv %86, s2
    ...
    mv %95, s11
    mv %33, a0
    mv %34, a1
    mv %32, t2
.LP.Solve.Safe.B0:
    addi %56, %33, -1
    li %96, 1
    bgt %96, %56, .LP.Solve.Safe.B13
.LP.Solve.Safe.B12:
    addi %60, %32, {off}
    li %59, 1
    li %78, 8
.LP.Solve.Safe.B2:
    add %62, %60, %78
    ld %63, -8(%62)
    beq %63, %34, .LP.Solve.Safe.B6
.LP.Solve.Safe.B8:
    ...
.LP.Solve.Safe.B1:
    mv a0, %76
    mv s1, %85
    ...
    mv s11, %95
    ret
```

読みどころを挙げます。

- 入口で `s1`..`s11` を `%85`..`%95` に、引数を `a0`, `a1` から、静的リンクを `t2` から写しています。
- `%33 - 1` は `addi %56, %33, -1`（`sub` に即値形式がないので符号を反転）。
- `if 1 > %56` は分岐に即値がないので `li %96, 1` を作ります。`bgt` は `blt` の左右を入れ替えた
  アセンブラの擬似命令です（`ble`, `bgtu`, `bleu` も同様）。
- 外側の `row` 配列のアドレスは、静的リンク `%32` を基準にした `addi %60, %32, {off}` です。
  `frameaddr %32 slot1` の `slot1` は外側の手続き `Solve` の枠なので、ベースが `s0` ではなく `%32` に
  なっています。

---

## 6. 実行時検査 — `Check`

`Q.Check` は「条件が成り立たなければ実行時エラー」です。範囲検査（201）、0 除算（200）、`nil` の
参照（204）が lowering で入ります。RISC-V の `div` と `rem` は 0 で割っても例外を出さない（結果は
−1 と被除数）ので、0 除算も明示的な検査が要ります。

検査は**成り立てば飛び越える分岐と、エラー処理への `j`** の 1 つの `Oper` になります。

```python
self.op(f"{BRANCH[r]} `s0, `s1, 1f\n    j __rt_error{c}\n1:", [], [ra, rb])
```

`examples/ranges.pas` の範囲検査です。

```
    addi %124, %122, -1
    li %182, 19
    bleu %124, %182, 1f
    j __rt_error201
1:
    slli %125, %124, 3
```

これが 1 つの命令であることに意味があります。`jumps` は `None`、つまり**この命令は次へ落ちるだけ**と
宣言しています。`__rt_error201` へ飛んだら二度と戻らない（[9章](09-emit.md)のランタイムが
"Runtime error 201" を出して終了する）ので、生存解析がその辺を知る必要はありません。辺を作らないので、
エラー処理のために余計に生きる値もありません。

`1f`（前方の局所ラベル `1:`）は GNU as の数字ラベルで、同じ名前を何度定義してもよいので、検査を
いくつ並べてもぶつかりません。`j` を挟むのは、条件分岐の届く範囲が ±4 KiB しかないのに対し、
`j` は ±1 MiB 届くからです。`__rt_error201` はランタイムの末尾にあり、関数が大きいと条件分岐では
届かないことがあります。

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
def select(f: Q.Function, callee_saved: list[int]) -> list[Instr]:
    out = Selector(f, callee_saved, False).run()
    if len(out) > 900:        # a conditional branch reaches only ±4 KiB
        out = Selector(f, callee_saved, True).run()
    return out
```

900 を超えたら、その関数の全ての条件分岐を「**反転した条件で `j` を飛び越える**」形にして選び直します。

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

`j` は ±1 MiB 届きます。判断は割り付けの前の命令数でするので、スピルで命令が増える分には
余裕（900 と 1024 の差）で備えています。全部を長い形にするのは粗いのですが、
分岐ごとに距離を測って直す反復（いわゆる branch relaxation）は、アセンブラの仕事に近く、
この規模のコンパイラでは見合いません。

（この判断は割り付けの前の長さによるので、スピルで 900 から 1024 を越えて伸びる関数は届かないことが
ありました。今は割り付けの後の長さの上限も見て、足りなければ長い分岐で選び直します。
[18 章 §7](18-targets.md) を見てください。）

---

## 9. まとめ

- Quad IR が RISC-V の形をしているので、タイル張りは quad ごとの 1 つの `match` になる。
  残るのは即値が 12 ビットに入るかの判断だけ。
- 命令は `asm` の雛形と `dst`・`src`・`jumps` で、割り付けは文字列を読まない。
- 呼び出しは caller-saved を全部定義する 1 命令。callee-saved は入口で temp に写し、出口で戻す。
  保存するかどうかは割り付けが決める。
- 検査は「飛び越える分岐 + `j __rt_errorN`」の 1 命令で、エラーへの辺を生存解析に見せない。
- 並べ方は貪欲なトレース。落ちる先は必ずラベルで明示し、900 命令を超える関数は長い分岐で選び直す。

---

[← 6. ループ最適化](06-loops.md) ／ [目次](index.md) ／ [8. レジスタ割り付け →](08-regalloc.md)
