# 13. アセンブラとリンカ — `sable/asm/`

[9章](09-emit.md)までで、Sable はアセンブリの文字列を出します。それを実行ファイルにするのは、
もとは GNU の `as` と `ld` でした。この章の `sable/asm/` は、その 2 つを置き換える Python です
（RISC-V の分の `isa.py`・`assembler.py`・`linker.py` で 1000 行ほど。最初の版は 750 行ほどでした）。コンパイラが出す RV64IM の部分集合だけを扱い、静的にリンクした ELF64 の実行ファイルを
書きます。`--run` と `--exe` は既定でこちらを使います。

[18章](18-targets.md)で AArch64 と x86-64 の後端が加わってからは、その 2 つのアセンブラも
ここにあります（§8）。命令の符号化は機械ごとの表（`a64.py`、`x64.py`）で、2 パスの枠組み
（`twopass.py`）とリンカ（`linker.py`）は共通です。今は 3 つの機械のどれでも、`--exe` と `--run` は
既定で Sable 自身のアセンブラとリンカを使い、`--toolchain gnu` で GNU の `as` と `ld` に切り替えられます。

共有ライブラリと動的リンク（`--dynamic`、`asm/dynamic.py`）は [15章](15-dynlink.md) で扱います。
この章のリンカの配置・記号・命令の書き換えは、そのまま動的リンクでも使います。

| ファイル | 中身 |
|---|---|
| `sable/asm/isa.py` | 6 つの命令形式の符号化、命令の表、`li` の展開 |
| `sable/asm/assembler.py` | 2 パスのアセンブラ。テキストから再配置可能なオブジェクト（`Object`）へ |
| `sable/asm/linker.py` | 配置、記号の解決、再配置、ELF の書き出し |
| `sable/asm/elf.py` | ELF の定数と、静的・動的なファイルの両方が書くヘッダと表（`elf_header`・`section_header`・`symbol` など） |
| `sable/asm/dynamic.py` | 共有ライブラリと動的な実行ファイル（[15章](15-dynlink.md)。RISC-V だけ） |
| `sable/asm/twopass.py` | AArch64 と x86-64 のアセンブラ：読み込み、マクロ、ジャンプの緩和、符号化（§8） |
| `sable/asm/a64.py` | AArch64 の命令の符号化（§8.3） |
| `sable/asm/x64.py` | x86-64 の命令の符号化（§8.2） |
| `sable/asm/__main__.py` | `python3 -m sable.asm [--target T] a.s -o a.out` |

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
既定は `_start`）。`--target aarch64` か `--target x86_64` で、その機械のアセンブリを読みます
（既定は `riscv64`。`--dynamic` と `--shared` は `riscv64` だけです）。

コンパイラからは 2 通りに使えます。

| オプション | 意味 |
|---|---|
| `--exe FILE` | 実行ファイルを書く（Sable のアセンブラとリンカで） |
| `--run` | 実行ファイルを作って qemu で動かす |
| `--toolchain sable` | 既定。`compiler.link_own`（3 つの機械のどれでも） |
| `--toolchain gnu` | GNU の `as` と `ld --no-relax`（`compiler.link`、[9章 §6](09-emit.md)。AArch64 と x86-64 では `Target.link_exe(..., "gnu")`） |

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

**パス 2** は空けておいた場所に命令を符号化して埋めます（`encode_lines` が 1 行ずつ `encode` を呼ぶ。
`encode` は命令の種類ごとに `encode_format`・`encode_float`・`encode_branch`・`encode_other` へ分けます）。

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
記号表と文字列表、8 つの節ヘッダを書きます。ヘッダと表の形そのものは、動的リンク（[15章](15-dynlink.md)）と
共通の `elf.py` にあります。動的セクションもインタプリタ（`PT_INTERP`）もない、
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
比べます。全体で 80 個のテストが通りました（`pytest tests/test_asm.py`）。

---

## 8. AArch64 と x86-64 — `twopass.py`, `a64.py`, `x64.py`

[18章](18-targets.md)の 2 つの後端が出すアセンブリも、Sable 自身でアセンブル・リンクします。
方針は RISC-V と同じです。

- 扱うのは**エミッタとランタイムが実際に書く命令だけ**です。全ての例題を `-O`/`-O0`、
  K の最大と最小（`--k 9`）、naive 割り付けでコンパイルし、出てきた命令の形を数え上げて表にしました。
  表にない命令や、範囲外の即値（64 ビットに入らない値も）はエラーです。GNU as が拒む入力は、
  分かっている限り Sable も拒みます（下の「GNU と違う所」）。
- 記号への参照は**全て再配置**にして、リンカが埋めます（§4 と同じ理由）。
- 目標は **GNU as と同じバイト**です。同じ意味の符号化が何通りもある x86-64 でも、GNU as が選ぶものを選びます。
  確かめたのは §8.5 のテストが比べる範囲（エミッタとランタイムが書く全ての命令、表の全ての形の乱数の
  命令、ジャンプと境界揃えと `.zero` の乱数の組み合わせ）で、その外の入力まで同じだとは言えません。

**GNU と違う所**（分かっているもの。どれもエミッタとランタイムは書きません）。

- x86-64 で、大きさを書かないメモリ・オペランドは、同じ幅のレジスタ・オペランドが大きさを決める時
  （`mov [rax], rbx`）と、命令に大きさが 1 つしかない時（`jmp [rax]`、`sete [rax]`、SSE2 の命令）だけ
  受け付けます。`inc [rax]`、`mov [rax], 0`、`shl [rax], cl`、`movzx eax, [rax]`、`cvtsi2sd xmm0, [rax]`
  は GNU as と同じくエラー（「ambiguous operand size」）です。
- 即値の範囲も GNU as に合わせています。`shl`/`shr`/`sar` の回数は 0〜255（`shl rax, -1` はエラー）、
  `rol`/`ror` は −128〜255、`ret n` は −32768〜65535 です。範囲外は「immediate … out of range」です。
- GNU as が 8 ビットや 32 ビットの即値を黙って（または警告だけで）切り詰める所（`mov al, 256`、
  `mov al, -129`、`add eax, 0x100000000`）は、Sable はエラーにします。
- 逆に、GNU as が受け付けるのに Sable が拒むものは「部分集合」の方針どおりです（`[rax+rsp]`、
  `push [mem]`、タブだけで区切ったオペランドなど）。

### 8.1 2 つのパスと、ジャンプの緩和

RISC-V のアセンブラ（§3）は命令を読んだ時点で大きさが決まります（変わるのは `li` だけで、それも
オペランドの数で決まる）。AArch64 も全ての命令が 4 バイトなので同じです。x86-64 は違います。
ラベルへの `jmp` と `jcc` は、届くなら 2 バイト（`EB rel8`、`7x rel8`）、届かなければ 5 バイト
（`E9 rel32`）か 6 バイト（`0F 8x rel32`）で、どちらになるかはラベルまでの距離で決まり、距離は
間の命令の大きさで決まります。そこで `twopass.py` は 3 段にします（1 段目が `Reader`、2 段目と 3 段目が
節ごとの `encode_section`）。

1. **読む。** 1 行ずつ、その節の**項目**の列にします。ラベル、データ、`.zero`、境界揃え、命令です。
   命令はオペランドを読み、表から形を選んでおきます。`.macro`/`.endm`（AArch64 の `rt.s` の `la`）は
   ここで展開します（`\param` を置き換えた本体を入力の先頭に戻す。展開は 10000 回まで）。数字のラベルは
   RISC-V と同じく `.L{n}.{k}` に改名します。
2. **配置する。** 同じ節の中のラベルへのジャンプは、まず全て**短い形**にします。そこから GNU as
   （gas の `relax_segment`）と同じ手順で、届かないジャンプを長くしていきます。1 回のパスは項目を
   前から順に見て、それまでに伸びた量（*stretch*。境界揃えは縮むこともある）を足しながら新しい番地を
   決めます。ジャンプは、自分の 1 バイトのオペコードの後ろからラベルまでの距離が −127..128 なら短いまま、
   外れたら長くします。このとき、ラベルが前にあれば今のパスの新しい番地を、後ろにあれば前のパスの番地を
   使い、stretch が負のとき、または間に境界揃えがないときだけ stretch を足します（間の境界揃えが
   伸びを吸い込むかもしれないから）。それでラベルがジャンプより前に来てしまうなら、このパスでは
   決めずに大きさを据え置きます。何も伸びなくなるまでパスを繰り返し、ジャンプは長くなるだけなので
   必ず止まります。

   止まった所は全ての短いジャンプが届く配置ですが、**いちばん小さい配置とは限りません**。境界揃えを
   挟むと、前のジャンプが伸びたせいで後ろのジャンプが長くなり、その後で境界揃えが縮んで、短くても
   届いたことになる場合があります。そこを GNU as と同じにするために、GNU as と同じ手順を使っています
   （`test_x86_relaxation_across_alignments_as_gnu` は、GNU as より大きくなる例と小さくなる例を、
   GNU as + ld のバイトと比べます）。以前は「全ての届かないジャンプを一度に伸ばす」繰り返しで、
   境界揃えがなければ同じ結果ですが、あると GNU as と違う所で止まりました。
   別の節や別のファイルの記号へのジャンプ（`jmp __rt_error201` など）は、最初から長い形です。
3. **符号化する。** 決まった形で各命令をバイトにします。短いジャンプでも、すぐ次の行への分岐でも、
   記号は再配置（`PC8`）としてリンカに残します。アセンブラは大きさを決めるためだけに距離を見ます。

一度長くしたジャンプは、後で距離が縮んでも長いまま残します（GNU as もそうです）。`tests/test_asm_targets.py` の
`test_x86_jumps_relax_at_the_edge_of_rel8` は、前向き 127/128 バイト、後ろ向き 126/127 バイト（2 バイトの命令自身を含むので
−128 の境目が 1 つずれる）と、2 つのジャンプが連鎖して長くなる場合を GNU as と比べています。
性質テスト（§8.5）は、ジャンプ・`.zero`・`.p2align` を乱数で混ぜたプログラムを GNU as + ld と比べます。

機械ごとに違うのは、オペランドの区切り方、命令の表、コードの詰め物、データ指令の幅、`.align` の意味
（AArch64 では 2 の冪、x86-64 ではバイト数）、注釈の記号（AArch64 は `//` と行頭の `#`、x86-64 は `#`）
だけで、これを `ISA` という 1 つの値にまとめています。

### 8.2 x86-64 — `x64.py`

x86-64 の命令は 1〜15 バイトの可変長で、次の並びです。

```
[REX] opcode (1〜2) [ModRM [SIB] [disp8 | disp32]] [imm8 | imm32 | imm64]
```

- **REX**（`0x40`〜`0x4F`）。下位 4 ビットが W（64 ビットの演算）、R（ModRM.reg の 4 ビット目）、
  X（SIB.index の 4 ビット目）、B（ModRM.rm、SIB.base、オペコードの中のレジスタの 4 ビット目）です。
  レジスタが 16 個あるのに欄が 3 ビットなので、r8〜r15 を指すには REX が要ります。どのビットも立たない
  REX（`0x40`）も意味があり、バイトレジスタの 4〜7 番を `ah ch dh bh` でなく `spl bpl sil dil` にします
  （`sete sil` = `40 0f 94 c6`）。
- **ModRM** は `mod`（2 ビット）・`reg`（3）・`rm`（3）。`mod = 11` なら `rm` はレジスタ、
  `00`/`01`/`10` ならメモリで、変位なし／8 ビット／32 ビットの変位が続きます。オペランドが 1 つの
  命令では `reg` はオペコードの続き（`/digit`）です。
- **SIB** は `rm = 100` のときに続き、scale・index・base を持ちます。例外が 2 つあります。
  `rsp` と `r12` を基底にするには必ず SIB が要り（`mov rax, [rsp+16]` = `48 8b 44 24 10`）、
  `rbp` と `r13` は `mod = 00` が使えない（`mod = 00, rm = 101` は `[rip + disp32]` の意味）ので、
  変位 0 でも 8 ビットの 0 を付けます（`mov r12, [r13]` = `4d 8b 65 00`）。
- **即値**は最後です。値が 8 ビットに符号拡張で収まれば短い形（`0x83`、`0x6B`）、そうでなければ
  32 ビット（符号拡張されて 64 ビットになる）、64 ビットの即値は `movabs`（`B8+r`）だけです。
  `rax`/`eax`/`al` には ModRM のない短い形（`add rax, 1000` = `48 05 e8 03 00 00`、`rcx` なら
  `48 81 c1 e8 03 00 00`）があり、GNU as はこちらを選びます。

| アセンブリ | バイト | 使ったもの |
|---|---|---|
| `add rax, 8` | `48 83 c0 08` | REX.W、`83 /0 ib`、ModRM `11 000 000` |
| `mov qword ptr [rbp - 8], rax` | `48 89 45 f8` | `mod = 01`（disp8 = −8） |
| `mov rax, qword ptr [rsp + 16]` | `48 8b 44 24 10` | `rm = 100` → SIB `00 100 100` |
| `lea rdi, [rip + msg]` | `48 8d 3d 00 00 00 00` | `mod = 00, rm = 101`、disp32 は `PC32` |
| `mov rax, -1` | `48 c7 c0 ff ff ff ff` | 32 ビットに収まる：`C7 /0 id` |
| `mov eax, 4294967295` | `b8 ff ff ff ff` | 32 ビットに書くと上位は 0 になる |
| `mov rax, 4294967296` | `48 b8 00 00 00 00 01 00 00 00` | 収まらない：`movabs` |
| `shl rax, 1` | `48 d1 e0` | 1 ビットのシフトは `D1`（即値なし） |
| `jmp L`（近い） | `eb 00` | `PC8`、addend −1 |
| `jmp L`（遠い）、`call f` | `e9 00 00 00 00`、`e8 00 00 00 00` | `PC32`、addend −4 |

符号化は**表**です。`FORMS[mnemonic]` は、その命令のオペランドの形の並びで、**GNU as が好む順**に
並べてあります。オペランドに合う最初の形を使います。表の全ての形について、GNU as と同じバイトに
なることを性質テストで確かめています（表にない書き方の入力については上の「GNU と違う所」）。
バイトレジスタへの即値の `mov` は、以前 `C6 /0 ib` の形しかなく（`mov al, 5` = `c6 c0 05`）、
GNU as の `B0+r ib`（`b0 05`）と違っていたので、その形を前に足しました。

```python
FORMS["mov"] = [
    F("rm64,r64", "MR", "89", True), F("r64,rm64", "RM", "8b", True),
    ...
    F("r32,u32", "O", "b8", imm=4), F("rm64,i32", "M", "c7", True, 0, 4), F("r64,i64", "O", "b8", True, imm=8),
    ...
]
```

`"rm64,i32"` のような形は `matches` が調べます（`i8`/`i32` は 64 ビットの値として符号付きで収まる、
`d8` は 32 ビットの値を符号拡張した 8 ビット、`u32` は符号の有無を問わず 32 ビットに収まる、など）。
`d8` が要るのは、`add eax, 4294967168`（32 ビットでは −128）を GNU as が `83 c0 80` にするからで、
これは性質テスト（§8.5）が見つけました。

**再配置。** x86-64 の参照は全て PC 相対です。`PC32` は「記号 + addend − 欄の位置」を 32 ビットで
書き、addend は**欄から命令の終わりまでのバイト数の符号を変えたもの**です。CPU は次の命令の番地を
基準にするからです。`lea rdi, [rip + msg]` では欄が命令の最後なので −4、`[rip + x]` の後ろに即値が
続く命令（`mov qword ptr [rip + x], 5`）では −(4 + 即値の大きさ) です。`[rip + x + 8]` のように変位が
付けば、それも addend に足します（欄そのものは 0 のまま。32 ビットに入らない変位はアセンブラの
エラー）。`PC8` は短いジャンプの 8 ビットの欄で、addend は −1 です。

この変位は、はじめ欄に書くだけで addend に足していなかったので、リンカが欄を上書きすると消えて
いました（`[rip + x + 8]` が `[rip + x]` になる）。エミッタもランタイムも `[rip + 記号]` しか書かないので
表に出ませんでしたが、性質テストの生成器に変位付きの `[rip + ...]` を加えて確かめ、
`test_x86_rip_relative_displacement` を足しました。

**詰め物。** 境界揃えの隙間は、GNU as 2.42 と同じに埋めます（`x64.pad`）。

- ふつうは長い `nop`（`0f 1f 44 00 00` など、11 バイトまで）を並べます。
- 隙間の直前（ラベルと境界揃えは飛ばして）が命令でなくデータ（`.byte 1`、`.zero`、`.ascii`。
  `.zero 0` や `.ascii ""` でも）なら、まず 1 バイトの `90` を置き、残りを同じ規則で埋めます
  （`.zero 5` の後の 3 バイトは `90 66 90`）。
- 88 バイト以上の隙間は、先頭に隙間を飛び越すジャンプ（127 バイトまで飛べれば `eb`、それより遠ければ
  `e9`）を置き、残りを `nop` で埋めます。

この規則は GNU as の出力から実験で決めたもので、`test_x86_alignment_pads_with_gnus_nops` と
`test_x86_alignment_after_data_and_far` が GNU as のバイトを直接書いて比べています。オブジェクトの間の
隙間を GNU ld は 10 バイトまでの `nop` で埋めるので、リンカは `x64.link_fill` でそれに合わせます。

### 8.3 AArch64 — `a64.py`

AArch64 の命令は全て 32 ビットで、レジスタの欄の位置も決まっています（Rd/Rt は 4:0、Rn は 9:5、
Rm は 20:16、Ra/Rt2 は 14:10）。31 番は、命令と欄によって `xzr` だったり `sp` だったりします
（ロード・ストアの基底と、即値の `add`/`sub` の Rd と Rn では `sp`）。だから構文解析では `xzr` と
`sp` を別の番号（31 と 32）で区別し、符号化するときに、その欄で `sp` が許されるかを確かめてから
31 にします。

32 ビットに命令とレジスタを詰めると、即値に残るビットはわずかです。即値の種類ごとに規則が違います。

| 命令 | 即値 | 範囲 |
|---|---|---|
| `add`/`sub` | 12 ビット、0 か 12 ビットの左シフト付き | 0..4095、4096 の倍数で 0..0xFFF000 |
| `and`/`orr`/`eor` | **ビットマスク**（下） | 64 ビットのうち 5334 通り |
| `movz`/`movn`/`movk` | 16 ビット、0/16/32/48 ビットのシフト | — |
| `ldr`/`str` | 12 ビット符号なし、アクセスの大きさ倍 | 8 バイトなら 0..32760 |
| `ldur`、前置・後置インデックス | 9 ビット符号付き、倍率なし | −256..255 |
| `ldp`/`stp` | 7 ビット符号付き、8 倍 | −512..504 |
| `b`、`bl` | 26 ビットの語オフセット | ±128 MiB |
| `b.cond`、`cbz`、`cbnz` | 19 ビットの語オフセット | ±1 MiB |
| `adrp` | 21 ビットの**ページ**差 | ±4 GiB |

**ビットマスク即値。** 論理演算の即値は、「2, 4, 8, 16, 32, 64 ビットの**要素**の中の、1 の連なりを
回転したもの」を 64 ビットまで繰り返した値です。`(N, immr, imms)` の 13 ビットで、要素の大きさと
1 の個数を `N:imms` に、回転を `immr` に入れます。`bitmask` は、値が繰り返している最小の要素を探し、
その中の 1 の個数から連なりを作り、何ビット回転すれば要素と一致するかを試します。

```
0xff                 要素 64、1 が 8 個、回転 0   → N=1 immr=0 imms=000111
0x5555555555555555   要素 2 （01）、1 が 1 個    → N=0 immr=0 imms=111100
0xff00ff00ff00ff00   要素 16、1 が 8 個、回転 8  → N=0 immr=8 imms=100111
5 (101)              1 が連続しない              → None（エラー）
```

全てが 0 と全てが 1 は表せません。`tests/test_asm_targets.py` は、5334 通りの全てが符号化でき、
符号化が全て異なること（`test_every_bitmask_immediate`）、代表の値では復号すると元に戻ること、
乱数の 64 ビット値で命令選択の「論理演算の即値か」の判定と一致すること（`test_bitmask_agrees_with_the_selector`）を
確かめています。

**別名。** GNU as が受け付ける別名は、GNU as と同じ命令にします。`mov x0, #imm` は `movz` →
`movn` → ビットマスクの `orr x0, xzr, #imm` の順に試し（`mov x0, #65536` = `movz x0, #1, lsl #16`、
`mov x0, #-2` = `movn x0, #1`）、どれでもなければエラーです（`movz` と `movk` の組はエミッタが
自分で書きます）。`cmp` は `subs xzr`、`cset` は条件を反転した `csinc`、`lsl` は即値なら `ubfm`、
レジスタなら `lslv`、倍率に合わない `ldr x0, [x29, #12]` は `ldur` です。`sp` を使う `add` は
シフト付きレジスタ形が使えないので、拡張レジスタ形（`uxtx`）にします。

**アドレスの組。** データの番地は、`adrp` + `add :lo12:` の組で作ります。

```
adrp x0, msg              // x0 = msg のページ（下 12 ビットを 0 にした番地）
add  x0, x0, :lo12:msg    // + msg の下 12 ビット
```

`adrp` の即値は「記号のページ − この命令のページ」で、21 ビットを `immlo`（2 ビット、29:30）と
`immhi`（19 ビット、5:23）に分けて入れます（再配置 `ADR_PAGE`）。`add` の 12 ビットは記号の番地の
下 12 ビットそのもので、命令の番地に依りません（`ADD_LO12`）。RISC-V の `auipc` + `addi`（§4）と
違って、下位が符号付きでないので `+ 0x800` の丸めは要りません。

**分岐の範囲。** `b` と `bl` の ±128 MiB はまず問題になりませんが、`b.cond` と `cbz` の ±1 MiB は
1 つの関数が大きければ届かないことがあります。届かなければリンカが `LinkError: ... is out of reach`
を出します（`test_aarch64_branch_ranges`）。RISC-V の `BRANCH` と同じく、緩和はしません。エミッタは関数の外へ
`b.cond` で飛ばないので（18章）、実際のプログラムでは起きません。

**詰め物。** 境界揃えの隙間は、語（4 バイト）の境目までを 0 で、その先を `nop` で埋めます
（`ret; .byte 1; .p2align 4` の後は `01 00 00 00` と `nop` 2 つ。GNU as と同じ）。

**GNU as と揃えた細部。** `ldrb w0, [x1, x2, lsl #0]` のように `lsl #0` を明示すると、GNU as は
S ビットを立てる（`38627820`。書かなければ `38626820`）ので、Sable もそうします。`br`/`blr` は
レジスタが必須（省略できるのは `ret` だけ）、`:lo12:` は `add`（シフトなし）だけ、`cset`/`csetm` に
`al`/`nv` は不可、`ldur`/`stur` は `[base, #imm]` だけで、どれも GNU as と同じくエラーにします。

### 8.4 リンカ — 機械の表

リンカの配置・記号・再配置（§5）は 3 つの機械で共通で、違いは `Machine` の表だけです。

| | `em` | 番地 | ページ | `.text` の境界 | 詰め物 |
|---|---|---|---|---|---|
| riscv64 | 243 | `0x10000` | `0x1000` | 4 | 語の境目まで 0、その先 `nop`（`addi x0, x0, 0`） |
| aarch64 | 183 | `0x400000` | `0x10000` | 4 | 語の境目まで 0、その先 `nop` |
| x86_64 | 62 | `0x400000` | `0x1000` | 16 | 10 バイトまでの長い `nop` |

`.text` の境界は結合した `.text` の先頭のものです。それとは別に、RISC-V と AArch64 では**各オブジェクトの**
`.text` も 4 バイトの境目から置きます（`Machine.insn_align`）。前のオブジェクトの `.text` が
`.byte 1` だけでも、次のオブジェクトの命令は語の境目に来ます。GNU as は AArch64 の `.text` の境界を
4 にするので、GNU ld もそう置きます（以前は境界を揃えず、入口が `0x4000b1` になって `SIGILL` でした）。

番地とページの大きさは GNU ld の既定に合わせました（AArch64 は 64 KiB ページのカーネルでも動くよう
`0x10000` で揃えます）。オブジェクトは自分の機械を覚えていて（`Object.machine`）、違う機械の
オブジェクトを一緒にリンクしようとすると `LinkError: objects for different machines` です。

| 再配置 | 機械 | 埋める欄 | 範囲 |
|---|---|---|---|
| `PC8` | x86_64 | 8 ビット、記号 + addend − 欄 | −128..127 |
| `PC32` | x86_64 | 32 ビット、記号 + addend − 欄 | ±2 GiB |
| `JUMP26` | aarch64 | 26 ビット、(記号 − 命令) / 4 | ±128 MiB |
| `CONDBR19` | aarch64 | 19 ビット（5:23）、(記号 − 命令) / 4 | ±1 MiB |
| `ADR_PAGE` | aarch64 | 21 ビット、ページ差 | ±4 GiB |
| `ADD_LO12` | aarch64 | 12 ビット（10:21）、記号の下 12 ビット | — |
| `ABS64` | 全て | 64 ビットの絶対番地 | — |

ランタイムをアセンブルすると、AArch64 の `rt.s` は `CONDBR19` 67、`JUMP26` 56、`ADR_PAGE` 19、
`ADD_LO12` 19、x86-64 の `rt.s` は `PC8` 94、`PC32` 53 の再配置になりました。

**動的リンクは RISC-V だけです。** [15章](15-dynlink.md)の動的リンク（`--dynamic`、`--shared`）は
`ld-sable.so` という RISC-V のコードで書いたローダに頼っていて、PLT の小片も RISC-V の命令です。
AArch64 と x86-64 でこれをやるには、ローダとランタイムの共有ライブラリを書き直し、PLT・GOT の
再配置を機械ごとに加える必要があり、リンカの共通部分を一般化するだけでは済みません。そのため
`link(..., dyn=...)` は他の機械のオブジェクトに `LinkError: dynamic linking is RISC-V only` を返し、
`python3 -m sable --dynamic` と `python3 -m sable.asm --dynamic/--shared` も `--target riscv64` 以外では
エラーにします。

**浮動小数点の命令。** 今の表には整数の命令しかありません。浮動小数点（AArch64 の d レジスタ、
x86-64 の SSE2 の xmm レジスタ）を加えるときは、レジスタの表と `FORMS`（`addsd` などは
`F2 0F 58 /r` のような接頭辞付きのオペコードで、ModRM の扱いは整数と同じ）、`a64.encode` の表に
行を足すだけで、2 パスの枠組みとリンカは変わりません。リテラル・プールが要れば、`.rodata` のデータと
`PC32`／`ADR_PAGE` + `ldr :lo12:` の参照で表せます（`ldr` の `:lo12:` には倍率付きの再配置を 1 つ足す）。

### 8.5 GNU との比較 — `tests/test_asm_targets.py`, `tests/test_props_asm_targets.py`

| テスト | 何を比べるか |
|---|---|
| `test_same_encoding_as_gnu` | 全ての例題 × 6 構成（`-O`/`-O0` × K 最大/`--k 9`/naive）× 2 機械で、オブジェクトの `.text` を GNU as のものとバイト単位で比べる（再配置の欄は双方 0 にする）。ユニットを使わない例題はリンクした `.text` も比べる |
| `test_objdump_reads_the_same_instructions` | `queens.pas`、`words.pas`、`units/adt.pas` を GNU の `objdump -d` で逆アセンブルし、命令の列が同じこと |
| `test_every_bitmask_immediate` ほか 2 つ | ビットマスク即値（§8.3） |
| `test_x86_jumps_relax_at_the_edge_of_rel8` | x86-64 のジャンプの緩和の境目と連鎖（§8.1） |
| `test_x86_encodings`、`test_aarch64_encodings` | 表の各行の代表を、GNU as が書くバイトと比べる |
| `test_x86_errors`、`test_aarch64_errors`、`test_aarch64_branch_ranges` | 表にない命令、範囲外の即値、届かない分岐 |
| `test_macros`、`test_link_checks_the_machine`、`test_elf_header` | マクロ、機械の検査、ELF ヘッダの `e_machine` |
| `test_x86_alignment_pads_with_gnus_nops`、`test_x86_alignment_after_data_and_far`、`test_aarch64_pads_as_gnu` | 詰め物（GNU as 2.42 のバイトを直接書いたもの） |
| `test_x86_relaxation_across_alignments_as_gnu` | 境界揃えを挟むジャンプの緩和（§8.1）。GNU as + ld の `.text` の SHA-256 と比べる |
| `test_aarch64_objects_start_on_a_word`、`test_x86_tab_then_space_after_the_mnemonic`、`test_huge_bss_is_only_counted` | 奇数の大きさのオブジェクトの次、タブと空白、1 TiB の `.bss` |
| `test_x86_instructions_as_gnu`、`test_aarch64_instructions_as_gnu` | 性質テスト。表の全ての形の命令を乱数で作り（全ての基底・索引・変位の大きさ、各大きさの境目の即値、乱数の距離のジャンプ、`adrp`/`add` の組）、間にラベル・`.zero`・`.p2align` を挟んで、Sable と GNU as + ld（`-Ttext` で `.text` を同じ番地に置く）の `.text` をバイト単位で比べる |
| `test_programs_same_with_both_toolchains` | 乱数のプログラム（16章）を各機械向けにコンパイルし、Sable（3 つのオブジェクト）と GNU（1 つのファイル）でリンクして動かし、インタプリタと同じ出力・終了コードになること |

全ての例題（73 個）を 6 構成でコンパイルした 438 個のファイルで、オブジェクトの `.text` は
両方の機械で GNU as と全て一致し、リンクした 330 個の `.text` も全て一致しました。それらを
`python3 -m sable --exe` で作って動かすと（AArch64 は `qemu-aarch64`、x86-64 はそのまま）、
両方の機械で 366 個全てが期待出力と同じでした。

GNU ld と違うのは、RISC-V と同じく配置だけです（`.data` を次のページに置く、ファイルのオフセットを
「番地 − 基準」にする）。`.text` の番地を揃えれば、データを指す `[rip + x]` と `adrp` の欄も一致します。

---

## 9. まとめ

- 命令は 6 形式で、違いは即値のビットの置き場所だけ。B と J は符号ビットを 31 番に固定するために
  並べ替えてある。
- アセンブラは 2 パス。パス 1 で大きさを決め（大きさが変わるのは `li` だけ）、パス 2 で符号化する。
  数字のラベルは `.L{n}.{k}` に改名する。
- 記号への参照は全て再配置で、範囲の検査はリンカの 1 か所。`auipc` の組は `+ 0x800` で丸めて分ける。
- リンカは `0x10000` に RX セグメント（`.text` はファイルの `0xb0`）、次のページに RW セグメントを置き、
  静的な ELF64 を書く。
- GNU との違いは配置だけで、`.text` は `la` の組を除いてバイト単位で一致する（例外は誰も書かない
  `li zero, v` の一部だけ）。
- AArch64 と x86-64 も Sable 自身でアセンブル・リンクする。符号化は GNU as が好む順の表、x86-64 の
  ジャンプは短い形から始めて届かないものだけを長くする（止まるまで繰り返す）。AArch64 は 4 バイト
  固定で、ビットマスク即値と `adrp` + `:lo12:` の組がある。リンカの違いは機械の表（`em`、番地、
  ページ、`.text` の境界、詰め物）だけ。動的リンクは RISC-V だけ。

---

[← 12. 速さ](12-speed.md) ／ [目次](index.md) ／ [14. ユニット →](14-units.md)
