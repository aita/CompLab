# 13. アセンブラとリンカ — `sable/asm/`

[9章](09-emit.md)までで、Sable はアセンブリの文字列を出します。それを実行ファイルにするのは、
もとは GNU の `as` と `ld` でした。この章の `sable/asm/` は、その 2 つを置き換える 750 行ほどの
Python です。コンパイラが出す RV64IM の部分集合だけを扱い、静的にリンクした ELF64 の実行ファイルを
書きます。`--run` と `--exe` は既定でこちらを使います。

共有ライブラリと動的リンク（`--dynamic`、`asm/dynamic.py`）は [15章](15-dynlink.md) で扱います。
この章のリンカの配置・記号・命令の書き換えは、そのまま動的リンクでも使います。

| ファイル | 中身 |
|---|---|
| `sable/asm/isa.py` | 6 つの命令形式の符号化、命令の表、`li` の展開 |
| `sable/asm/assembler.py` | 2 パスのアセンブラ。テキストから再配置可能なオブジェクト（`Object`）へ |
| `sable/asm/linker.py` | 配置、記号の解決、再配置、ELF の書き出し |
| `sable/asm/dynamic.py` | 共有ライブラリと動的な実行ファイル（[15章](15-dynlink.md)） |
| `sable/asm/__main__.py` | `python3 -m sable.asm a.s -o a.out` |

---

## 1. 使い方

単独のツールとして使えます。

```
$ python3 -m sable examples/gcd.pas -o gcd.s
$ python3 -m sable.asm gcd.s -o gcd.one
$ qemu-riscv64 ./gcd.one
21 1 9
385 338350
```

複数の `.s` を渡せば、それぞれをアセンブルしてからリンクします（`-e` で入口の記号を変えられます。
既定は `_start`）。

コンパイラからは 2 通りに使えます。

| オプション | 意味 |
|---|---|
| `--exe FILE` | 実行ファイルを書く（Sable のアセンブラとリンカで） |
| `--run` | 実行ファイルを作って qemu で動かす |
| `--toolchain sable` | 既定。`compiler.link_own` |
| `--toolchain gnu` | GNU の `as` と `ld --no-relax`（`compiler.link`、[9章 §6](09-emit.md)） |

`compiler.link_own` は、プログラムとランタイムを**別々のオブジェクト**としてリンクします
（今はランタイムが `crt0.s` と `rt.s` の 2 つに分かれていて、オブジェクトは 3 つです。
[9章 §5](09-emit.md)、[15章 §8](15-dynlink.md)）。下はその前の形です。

```python
_runtime_object: "Object | None" = None

def link_own(program: str) -> bytes:
    """Our assembler and linker: the program and the runtime as two objects."""
    from .asm import assemble, link as link_objects
    from .emit import runtime_source
    global _runtime_object
    if _runtime_object is None:
        _runtime_object = assemble(runtime_source())
    return link_objects([assemble(program), _runtime_object])
```

ランタイム（`rt.s`、694 行）は全てのプログラムで同じなので、1 度だけアセンブルしてプロセスの中に
取っておきます。テストや `--serve` のように何度もコンパイルする場面で効きます。リンカは
オブジェクトを書き換えない（各節を新しいバッファに写してから再配置する）ので、同じ `Object` を
何度使っても構いません。`Output.program` がランタイム抜きのプログラム、`Output.asm` が GNU 用に
ランタイムまで連結した 1 つのファイルです。

別々のオブジェクトに分けても 1 つのファイルとしてリンクしても、結果は同じです。`gcd.pas` で、
`python3 -m sable.asm gcd.s`（1 つのオブジェクト）と `--exe`（3 つのオブジェクト：プログラム、`crt0.s`、`rt.s`）の実行ファイルを
`cmp` で比べると、バイト単位で一致しました。

---

## 2. 命令の符号化 — `isa.py`

RISC-V の命令はどれも 32 ビットで、6 つの形式のどれかです。形式の違いは**即値のビットをどこに置くか**
だけで、レジスタの欄（`rd` は 11:7、`rs1` は 19:15、`rs2` は 24:20）と `opcode`（6:0）、`funct3`（14:12）の
位置はどの形式でも同じです。

```
 31        25 24    20 19    15 14  12 11         7 6       0
┌────────────┬────────┬────────┬──────┬────────────┬─────────┐
│   funct7   │  rs2   │  rs1   │funct3│     rd     │ opcode  │ R
├────────────┴────────┼────────┼──────┼────────────┼─────────┤
│      imm[11:0]      │  rs1   │funct3│     rd     │ opcode  │ I
├────────────┬────────┼────────┼──────┼────────────┼─────────┤
│ imm[11:5]  │  rs2   │  rs1   │funct3│  imm[4:0]  │ opcode  │ S
├─┬──────────┼────────┼────────┼──────┼────────┬───┼─────────┤
│ │imm[10:5] │  rs2   │  rs1   │funct3│imm[4:1]│[11]│ opcode │ B   (31 = imm[12])
├─┴──────────┴────────┴────────┴──────┼────────┴───┼─────────┤
│              imm[31:12]             │     rd     │ opcode  │ U
├─┬──────────────┬─┬──────────────────┼────────────┼─────────┤
│ │  imm[10:1]   │ │   imm[19:12]     │     rd     │ opcode  │ J   (31 = imm[20], 20 = imm[11])
└─┴──────────────┴─┴──────────────────┴────────────┴─────────┘
```

B と J の即値がばらばらに見えるのは、**符号ビットを常に 31 番に置き**、他のビットもなるべく I と S の
形式と同じ位置に置くためです。ハードウェアは即値の符号拡張を、形式によらず 31 番のビットから
できます。分岐と `jal` の行き先は 2 バイト境界なので、最下位ビットは書きません（B は 13 ビット、
J は 21 ビットの範囲を、12 ビットと 20 ビットの欄で表します）。

`isa.py` の符号化は形式ごとに 1 関数で、範囲を外れた値は `EncodeError` にします（`check`）。

```python
def b_type(op: int, f3: int, rs1: int, rs2: int, off: int) -> int:
    check(off, 13, True, "branch offset")
    if off & 1:
        raise EncodeError("branch offset is odd")
    o = off & 0x1FFF
    return (((o >> 12) & 1) << 31) | (((o >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) \
        | (((o >> 1) & 0xF) << 8) | (((o >> 11) & 1) << 7) | op
```

命令の表（`R_OPS`, `I_OPS`, `SHIFTS`, `LOADS`, `STORES`, `BRANCHES`）は、命令名から opcode と
funct3・funct7 を引くだけのものです。RV64 の `*w` 命令（`addiw`, `addw` など、opcode 0x1B と 0x3B）も
入っています。

---

## 3. 2 つのパス — `assembler.py`

教科書どおりの 2 パスです。

**パス 1** は 1 行ずつ読み、ラベルを記号表に登録し、指令（`.text`, `.section .rodata`, `.data`,
`.bss`, `.globl`, `.p2align`, `.zero`, `.byte`, `.dword`, `.ascii` など）を処理し、命令の**大きさだけ**を
決めて場所を空けておきます。大きさが被演算子で変わる命令は `li` だけで、その被演算子は数なので、
アドレスを知らなくても大きさが決まります（`instr_words`）。`la` と `call` は常に 2 語です。
ラベルのアドレスはその時点の節の大きさなので、パス 1 の終わりには全ての記号の位置が分かります。

**パス 2** は空けておいた場所に命令を符号化して埋めます（`encode`）。

`.p2align` は `.text` では `nop`（`0x00000013`）で、他の節では 0 で埋めます。`.bss` には中身がなく、
大きさ（`bss_size`）だけを数えます。

ばかげた値でメモリを使い尽くさないよう、指令の値には上限があります。`.p2align`（`.align`）は 0〜16、
`.balign` は 1〜65536 の 2 の冪、`.zero`（`.space`）は 0 以上で、`.bss` では 1 TiB（大きさを数えるだけ）、
他の節では 256 MiB（そのバイト数を本当に書く）までです。外れると `bad alignment: 99 (...)`、
`bad size: -1 (...)` という `AsmError` になります（以前は `OverflowError` や `MemoryError` で落ちていました）。

### 数字のラベル

ランタイムと[検査の命令](07-select.md)は、GNU as の**数字のラベル**を使います。`1:` は何度定義しても
よく、`1f` は「この後で最初に定義される `1`」、`1b` は「この前で最後に定義された `1`」です。
パス 1 は数字のラベルを見るたびに通し番号を振って `.L{n}.{k}` という一意の名前に替え、
パスの終わりに `1f` と `1b` をその名前に置き換えます。

`rt.s` をアセンブルした `Object` の記号の先頭は次のとおりでした。

```
['.L1.1', '.L1.2', '.L1.3', '.L2.4', '.L1.5', '.L2.6', '.L1.7', '.L1.8']
```

`.L` で始まる名前は GNU と同じく局所記号で、リンカは実行ファイルの記号表に入れません。

### 擬似命令

コンパイラとランタイムが使う擬似命令を、RISC-V のアセンブリの手引きどおりに展開します。

| 擬似命令 | 展開 |
|---|---|
| `mv rd, rs` | `addi rd, rs, 0` |
| `not rd, rs` | `xori rd, rs, -1` |
| `neg rd, rs` | `sub rd, zero, rs` |
| `seqz rd, rs` | `sltiu rd, rs, 1` |
| `snez rd, rs` | `sltu rd, zero, rs` |
| `bgt a, b, L` など | `blt b, a, L`（左右を入れ替える。`ble`, `bgtu`, `bleu` も） |
| `beqz a, L` など | `beq a, zero, L`（`blez`, `bgtz` は左右を入れ替える） |
| `j L` | `jal zero, L` |
| `ret` | `jalr zero, 0(ra)` |
| `call f` | `auipc ra, hi` ; `jalr ra, lo(ra)` |
| `la rd, s` | `auipc rd, hi` ; `addi rd, rd, lo` |
| `li rd, v` | 1〜8 命令（下） |

### `li` の展開

`isa.li_sequence` は、任意の 64 ビットの値を作る標準的な再帰です。

- 12 ビットに入れば `addi rd, zero, v`。
- 32 ビットに入れば `lui rd, hi` と `addiw rd, rd, lo`（`lo` が 0 なら `lui` だけ）。
  `hi = (v + 0x800) >> 12` と丸めるのは、`lo` が符号付きで負になりうるからです（§5 の `hi_lo` と同じ理屈）。
  `addi` でなく `addiw` なのは、和を 32 ビットで折り返して符号拡張する必要があるからです。
  `v = 0x7fffffff` では `lui` が `0x80000` を置いて `0xffffffff80000000` になり、`addiw -1` で
  32 ビットの `0x7fffffff` に戻ります。`addi` では `0xffffffff7fffffff` になってしまいます。
- それより大きければ、下 12 ビット `lo` を除いた上の部分を、末尾の 0 を落としてから再帰で作り、
  `slli` で戻して `addi lo` を足します。

この再帰の**内側の最初の命令は、値が 12 ビットに入っても `addiw rd, zero, v`** にします（`top=False`）。
`addi` でも値は同じですが、GNU as がそう出すので、バイト列が一致するようにしてあります。
同じ `li` を GNU as と Sable でアセンブルした結果です（GNU の `objdump -d`）。

```
   0:	7ff00513          	li	a0,2047
   4:	00001537          	lui	a0,0x1
   8:	80000537          	lui	a0,0x80000
   c:	fff5051b          	addiw	a0,a0,-1 # 7fffffff <_start+0x7fffffff>
  10:	0010051b          	addiw	a0,zero,1
  14:	01f51513          	slli	a0,a0,0x1f
  18:	00247537          	lui	a0,0x247
  1c:	8ad5051b          	addiw	a0,a0,-1875 # 2468ad <_start+0x2468ad>
  20:	00e51513          	slli	a0,a0,0xe
  24:	c4d50513          	addi	a0,a0,-947
  28:	00c51513          	slli	a0,a0,0xc
  2c:	5e750513          	addi	a0,a0,1511
  30:	00d51513          	slli	a0,a0,0xd
  34:	ef050513          	addi	a0,a0,-272
```

元は `li a0, 2047`, `4096`, `0x7fffffff`, `0x80000000`, `0x123456789abcdef0` です。Sable の
アセンブラが出した語の列は次のとおりで、16 語すべてが一致しました。

```
7ff00513 00001537 80000537 fff5051b 0010051b 01f51513 00247537 8ad5051b
00e51513 c4d50513 00c51513 5e750513 00d51513 ef050513 05d00893 00000073
```

`0x80000000` は 32 ビットの符号付きの範囲を 1 だけ超えるので、`1` を作って 31 ビット左へずらします。
その `1` が `addiw a0, zero, 1` です。

**2⁶³ の近く。** 上の部分 `hi` は `(v - lo) >> 12` ですが、`v - lo` は 64 ビットで折り返して
（符号付きに戻して）からずらさなければなりません。`v` が `0x7ffffffffffff800` から `MaxInt` までの
とき、`lo` は負（`MaxInt` なら −1）で、`v - lo` はちょうど 2⁶³ になり、64 ビットの符号付きの範囲を
超えます。Python の整数は折り返さないので、以前の実装は `hi` を正の 2⁵¹ とし、`1` を作って
63 ビットずらしていました（`addiw a0, zero, 1` ; `slli a0, a0, 63` ; `addi a0, a0, -1`）。GNU as は
2⁶³ を −2⁶³ と読むので −1 を作ります（`addiw a0, zero, -1` ; `slli a0, a0, 63` ; `addi a0, a0, -1`）。
63 ビットずらすと最下位ビットしか残らないので、`1` でも `-1` でも値は同じで、動作は正しかったのですが、
語が 1 つ違いました。[16 章](16-props.md)の性質に基づく試験が、ランダムな値で GNU as と比べて
見つけたものです。今は `hi = sext(v - lo, 64) >> 12` と折り返してから計算するので、GNU as と
同じ語になります（`tests/test_props_asm.py` の `test_li_near_maxint_as_gnu`）。

**`li zero, v` の違い。** 1 つだけ、今も GNU as と違う場合があります。書き込み先が `zero` で、`v` が
32 ビットに入り、下 12 ビットが 0 で、12 ビットには入らない（`lui` だけで作れる）ときです。

```
li zero, -2147483648   GNU: lui zero, 0x80000 ; addiw zero, zero, 0    Sable: lui zero, 0x80000
li zero, 4096          GNU: lui zero, 0x1     ; addiw zero, zero, 0    Sable: lui zero, 0x1
li t0, 4096            GNU: lui t0, 0x1                                 Sable: lui t0, 0x1
```

GNU as（`tc-riscv.c` の `load_const`）は「`addiw` を足すのは `lo` が 0 でないとき、または
まだ何も書いていないとき」と判定し、「何も書いていない」を「元のレジスタが `zero` か」で見ています。
`li rd, 0` を `addi rd, zero, 0` にするための判定ですが、`rd` 自身が `zero` だと `lui` の後でも成り立って
しまい、余分な `sext.w zero, zero`（= `addiw zero, zero, 0`）が付きます。`zero` への書き込みは
捨てられるので、どちらも何もしない命令の列で、コンパイラが `li zero` を出すこともありません。
GNU の癖に合わせる理由はないと判断し、この違いはそのまま残しています
（`test_li_zero_as_gnu` が xfail で記録しています）。

---

## 4. 記号への参照は全て再配置にする

アセンブラは、記号を参照する命令を**1 つも解決しません**。すぐ次の行への分岐でもです。
参照ごとに再配置（`Reloc`）を記録し、命令の即値の欄は 0 のままにしておきます。

```python
@dataclass(slots=True)
class Reloc:
    section: str
    offset: int
    kind: str          # BRANCH, JAL, CALL (auipc+jalr), PCREL (auipc+addi), ABS64
    symbol: str
    addend: int = 0
    rd: int = 0        # for CALL and PCREL: the register of the pair
```

| 種類 | 命令 | 範囲 |
|---|---|---|
| `BRANCH` | `beq` など（B 形式） | ±4 KiB |
| `JAL` | `jal`, `j`（J 形式） | ±1 MiB |
| `CALL` | `call` の `auipc` + `jalr` | ±2 GiB |
| `PCREL` | `la` の `auipc` + `addi` | ±2 GiB |
| `ABS64` | `.dword sym`（64 ビットの絶対アドレス） | — |

コンパイラが出す命令で関数の外へ飛ぶのは `call` だけです。実行時検査のエラーへの飛び先
（`__rt_error201` など）も `j` でなく `call` にしてあるので（[7 章 §6](07-select.md)）、プログラムの
本文が 1 MiB を超えても届きます。`JAL` の ±1 MiB が問題になるのは、1 つの関数の中の `j` だけです。

同じファイルの中の参照まで再配置にするのは、**規則が 1 つで済む**からです。「同じ節の中なら
アセンブラが埋め、そうでなければリンカが埋める」とすると、埋める場所が 2 つになり、範囲の検査も
2 か所に要ります。全てをリンカに回せば、分岐が届くかどうかの検査はリンカの 1 か所だけです
（届かなければ `LinkError: ... is out of reach`。`tests/test_asm.py` の `test_errors` は 1100 個の
`nop` を飛び越える `beqz` でこれを確かめています）。

`rt.s` をアセンブルすると再配置は 142 個で、内訳は `BRANCH` 67、`JAL` 29、`CALL` 27、`PCREL` 19 でした。

---

## 5. リンカ — `linker.py`

### 配置

```python
BASE = 0x10000
PAGE = 0x1000
```

```
ファイル            アドレス
0x0000  ELF ヘッダ (64)         0x10000 ┐
0x0040  プログラムヘッダ ×2 (112)        │ RX セグメント
0x00b0  .text                  0x100b0 │
        .rodata                        ┘
        （ページの残り）
        .data                  次のページの、同じページ内オフセット ┐ RW セグメント
        .bss（ファイルには場所を取らない）                         ┘
        .symtab, .strtab, .shstrtab, 節ヘッダ
```

- `.text` はヘッダの直後、`(64 + 2×56 + 15) & ~15 = 0xb0` から始まり、アドレスは `0x100b0` です。
- `.text` と `.rodata` で読み出し・実行の RX セグメントを作ります。
- `.data` と `.bss` は書き込める RW セグメントで、**次のページ**から始めます。ページ内のオフセットは
  前の位置のままにします（`cur = 次のページ + cur % PAGE`）。セグメントごとにページの保護が違うので、
  2 つのセグメントが同じページを共有してはいけないからです。
- 同じ名前の節は、オブジェクトの順に並べ、各オブジェクトが求めた境界に揃えます。`.text` 以外は
  最低 8 バイト境界です。

この実装では**ファイルのオフセットが常に「アドレス − `BASE`」**です。だから `.data` の前に、
ページの残りの分だけファイルに 0 が入ります（下の `readelf` では `.rodata` の終わり `0xb9a` から
`.data` の `0x1ba0` まで）。GNU ld はファイルの中では詰めて置き、オフセットとアドレスをページの
大きさを法として合わせるだけにします。`gcd` の実行ファイルは Sable が 9704 バイト、GNU が 6120 バイト
でした。

### 記号

ラベルは、`.globl` で輸出しない限りそのオブジェクトの中だけのものです。参照はまず自分の
オブジェクトで探し、なければ全オブジェクトの輸出された記号から探します。2 つのオブジェクトが同じ名前を
輸出したり、どこにもなかったりすれば `LinkError` です。ランタイムは呼ばれる手続きを全て `.globl` に
しています（`rt.s` に 35 行）。

### 再配置の計算

全ての参照は PC 相対です。`off = 記号のアドレス − 命令のアドレス` を計算し、命令の即値の欄だけを
書き換えます（他の欄はマスクで残します）。この計算は関数 `patch` にまとめてあり、動的リンク（[15章](15-dynlink.md)）も
同じものを使います。

```python
if r.kind == "BRANCH":
    word = (word & 0x01FFF07F) | isa.b_type(0, 0, 0, 0, off)
elif r.kind == "JAL":
    word = (word & 0xFFF) | isa.j_type(0, 0, off)
elif r.kind in ("CALL", "PCREL"):
    hi, lo = isa.hi_lo(off)
    w1 = (word & 0xFFF) | (hi << 12)
    w2 = (w2 & 0xFFFFF) | ((lo & 0xFFF) << 20)
```

`auipc` の組は、`auipc rd, hi` が `rd = pc + (hi << 12)` を作り、次の `addi`（または `jalr`）が
符号付き 12 ビットの `lo` を足します。`lo` は −2048..2047 なので、`off` の下 12 ビットが 0x800 以上の
ときは `lo` が負になり、その分 `hi` を 1 増やさなければなりません。それが `+ 0x800` の丸めです。

```python
def hi_lo(off: int) -> tuple[int, int]:
    """Split a 32-bit PC-relative offset for ``auipc`` + a 12-bit signed part."""
    check(off, 32, True, "PC-relative offset")
    hi = ((off + 0x800) >> 12) & 0xFFFFF
    return hi, sext(off, 12)
```

`gcd` の実行ファイルの `__rt_init` にある `la t0, __rt_heap_ptr` で確かめます（Sable のリンカの出力を
`objdump -d` したもの）。

```
   10264:	00002297          	auipc	t0,0x2
   10268:	93c28293          	addi	t0,t0,-1732 # 11ba0 <__rt_heap_ptr>
```

- 命令は `0x10264`、記号 `__rt_heap_ptr` は `.bss` の先頭 `0x11ba0`。`off = 0x11ba0 − 0x10264 = 0x193c`。
- 下 12 ビットは `0x93c` で、0x800 以上です。`lo = 0x93c − 0x1000 = −0x6c4 = −1732`。
- `hi = (0x193c + 0x800) >> 12 = 0x213c >> 12 = 2`。
- 実行すると `t0 = 0x10264 + 0x2000 = 0x12264`、`0x12264 − 1732 = 0x11ba0`。合っています。

丸めずに `hi = 0x193c >> 12 = 1` とすると、`0x11264 − 1732 = 0x10ba0` になり、4 KiB ずれます。

分岐の例は `P.Gcd` の末尾の `j .LP.Gcd.B2`（`B2` は関数の先頭と同じ番地）です。

```
   101b4:	fe5ff06f          	j	10198 <P.Gcd>
```

`off = 0x10198 − 0x101b4 = −28`。21 ビットの 2 の補数で `0x1fffe4`、J 形式に並べ替えると
imm[20] = 1、imm[10:1] = `0x3f2`、imm[11] = 1、imm[19:12] = `0xff` で、`rd = 0`、opcode `0x6f` と
合わせて `0xfe5ff06f` になります。

`ABS64` だけは PC 相対でなく、記号のアドレスそのものを 8 バイトで書きます。

---

## 6. ELF の書き出し

`write_elf` は、ELF ヘッダ、2 つのプログラムヘッダ、ロードされる像（ヘッダから `.data` の終わりまで）、
記号表と文字列表、8 つの節ヘッダを書きます。動的セクションもインタプリタ（`PT_INTERP`）もない、
静的な実行ファイルです。カーネル（あるいは qemu）は 2 つの `LOAD` セグメントを写像して、`_start` へ
飛ぶだけです。
（`PT_INTERP` と `.dynamic` を持つ動的な実行ファイルは [15章 §3](15-dynlink.md) にあります。）`gcd` の実行ファイルを `readelf -h -l -S` で見ます。

```
ELF Header:
  Magic:   7f 45 4c 46 02 01 01 00 00 00 00 00 00 00 00 00 
  Class:                             ELF64
  Data:                              2's complement, little endian
  Version:                           1 (current)
  OS/ABI:                            UNIX - System V
  ABI Version:                       0
  Type:                              EXEC (Executable file)
  Machine:                           RISC-V
  Version:                           0x1
  Entry point address:               0x10240
  Start of program headers:          64 (bytes into file)
  Start of section headers:          9192 (bytes into file)
  Flags:                             0x0
  Size of this header:               64 (bytes)
  Size of program headers:           56 (bytes)
  Number of program headers:         2
  Size of section headers:           64 (bytes)
  Number of section headers:         8
  Section header string table index: 7
Section Headers:
  [Nr] Name              Type             Address           Offset
       Size              EntSize          Flags  Link  Info  Align
  [ 0]                   NULL             0000000000000000  00000000
       0000000000000000  0000000000000000           0     0     0
  [ 1] .text             PROGBITS         00000000000100b0  000000b0
       0000000000000acc  0000000000000000  AX       0     0     4
  [ 2] .rodata           PROGBITS         0000000000010b80  00000b80
       000000000000001a  0000000000000000   A       0     0     8
  [ 3] .data             PROGBITS         0000000000011ba0  00001ba0
       0000000000000000  0000000000000000  WA       0     0     8
  [ 4] .bss              NOBITS           0000000000011ba0  00001ba0
       0000000000002028  0000000000000000  WA       0     0     8
  [ 5] .symtab           SYMTAB           0000000000000000  00001ba0
       0000000000000558  0000000000000018           6     1     8
  [ 6] .strtab           STRTAB           0000000000000000  000020f8
       00000000000002b8  0000000000000000           0     0     1
  [ 7] .shstrtab         STRTAB           0000000000000000  000023b0
       0000000000000034  0000000000000000           0     0     1
...
Program Headers:
  Type           Offset             VirtAddr           PhysAddr
                 FileSiz            MemSiz              Flags  Align
  LOAD           0x0000000000000000 0x0000000000010000 0x0000000000010000
                 0x0000000000000b9a 0x0000000000000b9a  R E    0x1000
  LOAD           0x0000000000001ba0 0x0000000000011ba0 0x0000000000011ba0
                 0x0000000000000000 0x0000000000002028  RW     0x1000
 Section to Segment mapping:
  Segment Sections...
   00     .text .rodata 
   01     .data .bss 
```

- 1 つ目の `LOAD` はファイルの先頭から `.rodata` の終わりまで（ELF ヘッダとプログラムヘッダも含む）を
  `0x10000` に、読み出し・実行可で写します。
- 2 つ目は `.data` と `.bss` です。`gcd` は `.data` が空なのでファイル上の大きさ（FileSiz）が 0、
  メモリ上の大きさ（MemSiz）が `.bss` の `0x2028` で、カーネルがその分を 0 で埋めます。
  ランタイムの入出力バッファ（4096 バイト × 2）と 5 つの変数がそれです。
- 節ヘッダと記号表はロードされません。`objdump -d` や `nm` が使うためだけにあります。記号表には
  `.L` で始まるもの以外の全てのラベルを入れます。別々のオブジェクトの同名の局所記号は `名前.i` に
  改名します。記号は全て `STB_GLOBAL` の結合で書いていて（`info = 1 << 4`）、型は付けていません。

---

## 7. テスト — `tests/test_asm.py`

### `li` のモデル

`li_sequence` の正しさは、展開に使う 4 つの命令（`lui`, `addi`, `addiw`, `slli`）だけを解釈する小さな
モデル `run_li` で確かめます。境界の値（0, ±1, 2047, −2048, 2048, −2049, `0x7fffffff`, `−0x80000000`,
`0x80000000`, `1 << 63`, `(1 << 63) − 1`）と、乱数の 64 ビット値 200 個、±2³³ の範囲の値 200 個を、
20 個の種で試し、モデルが作った値が元の値と等しいことを見ます。GNU as があるかどうかに関係なく
動くテストです。

### GNU as / ld とのバイト比較

`test_same_bytes_as_gnu` は、全ての例題について、同じアセンブリを GNU（`as -march=rv64im -mno-relax`、
`ld --no-relax`）と Sable でアセンブル・リンクし、`.text` をバイト単位で比べます。
**`la` の `auipc` + `addi` の 8 バイトだけは比べません。** 違ってよい理由は配置です。

- `.text` の中の参照（分岐、`jal`、`call`）は `.text` の中の距離だけで決まるので、`.text` がどこに
  置かれても同じバイトになります。
- `la` はデータの節を指すので、`.text` からデータまでの距離で決まります。その距離は 2 つのリンカで
  違います。GNU ld は `.riscv.attributes` のための 3 つ目のプログラムヘッダ（`PT_RISCV_ATTRIBUTES`）を
  置くので `.text` が `0x100e8` から始まり（Sable は `0x100b0`）、`.rodata` を 1 バイト境界で
  `.text` の直後に置きます（Sable は 8 バイト境界）。

`ackermann.pas` で両方の節の配置を並べると、こうなりました（`readelf -S -W`）。

```
Sable:  .text 0x100b0 (0xa3c)  .rodata 0x10af0  .bss 0x11b10
GNU:    .text 0x100e8 (0xa3c)  .rodata 0x10b24  .bss 0x11b40
```

`.text` の大きさ `0xa3c` は 8 の倍数でないので、Sable は `.rodata` を 8 バイト境界の `0x10af0` へ
4 バイト後ろにずらします。その後の `.bss` の 8 バイト境界への切り上げも合わせて、`.text` の先頭から
`.bss` までの距離は Sable が `0x1a60`、GNU が `0x1a58` で、8 バイト違います。`la t0, __rt_heap_ptr` は
Sable では `addi t0, t0, -1732`、GNU では `addi t0, t0, -1740` でした。どちらも正しい番地を指しています。
`.text` の大きさが 8 の倍数の例（`hanoi` の `0xae8` など）では距離が一致し、`la` も含めて `.text` 全体が一致しました。

最後に `test_runs_with_own_toolchain` が、`words.pas` を `link_own` で作って qemu で動かし、期待出力と
比べます。全体で 50 個のテストが通りました（`pytest tests/test_asm.py`）。

---

## 8. まとめ

- 命令は 6 形式で、違いは即値のビットの置き場所だけ。B と J は符号ビットを 31 番に固定するために
  並べ替えてある。
- アセンブラは 2 パス。パス 1 で大きさを決め（大きさが変わるのは `li` だけ）、パス 2 で符号化する。
  数字のラベルは `.L{n}.{k}` に改名する。
- 記号への参照は全て再配置で、範囲の検査はリンカの 1 か所。`auipc` の組は `+ 0x800` で丸めて分ける。
- リンカは `0x10000` に RX セグメント（`.text` はファイルの `0xb0`）、次のページに RW セグメントを置き、
  静的な ELF64 を書く。
- GNU との違いは配置だけで、`.text` は `la` の組を除いてバイト単位で一致する（例外は誰も書かない
  `li zero, v` の一部だけ）。

---

[← 12. 速さ](12-speed.md) ／ [目次](index.md) ／ [14. ユニット →](14-units.md)
