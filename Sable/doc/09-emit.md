# 9. 出力とランタイム — `emit.py`, `runtime/rt.s`

割り付けが終わると、命令列には物理レジスタしか残っていません（[8章](08-regalloc.md)）。残っているのは、
フレームの形を決め、プロローグとエピローグを付け、`{off}` の穴を埋め、データを並べて、
手書きのランタイムを後ろにつなぐことです。それが `emit.py` で、140 行しかありません。

| ファイル | 中身 |
|---|---|
| `sable/emit.py` | フレーム、プロローグとエピローグ、`{off}` の置換、データの節 |
| `sable/quadinterp.py` の `frame_layout` | 枠のオフセット。インタプリタと共有 |
| `sable/runtime/rt.s` | RISC-V で手書きしたランタイム（入出力、文字列、集合、ヒープ、実行時エラー） |
| `sable/runtime/crt0.s` | 入口の `_start`（`__rt_init` と `sable_main` を呼ぶ） |
| `sable/runtime.py` | 同じランタイムを Python で書いたもの（インタプリタ用） |
| `sable/compiler.py` の `link_own`, `link`, `run_exe` | Sable 自身のアセンブラとリンカ（`sable/asm/`）、または GNU の `as` と `ld --no-relax`、そして qemu |

---

## 1. フレーム

### 形

フレームポインタ `s0`（fp）は、**入口での sp** を指します。全ての枠は fp からの負のオフセットで
表します。

```
        高位
      │ 10 個目の引数 │  fp + 8   （呼び出し元のフレームの底）
      │ 9 個目の引数  │  fp
fp →  ├──────────────┤  ← 呼び出し元の sp
      │ ra           │  fp −  8
      │ 呼び出し元の fp│  fp − 16
      │ 枠 1         │  fp − 24 ..
      │ 枠 2         │
      │ …            │  逃げる変数、静的リンク、スピル
      │ 外向きの引数 │  sp + 8 ..   呼ぶ手続きの 9 個目から
sp →  └──────────────┘  （16 バイト境界）
        低位
```

枠のオフセットは `quadinterp.frame_layout` が決めます。

```python
def frame_layout(f: Q.Function) -> tuple[dict[int, int], int]:
    off = 16
    offsets: dict[int, int] = {}
    for sid, s in f.slots.items():
        off += s.size
        off = (off + s.align - 1) // s.align * s.align
        offsets[sid] = -off
    return offsets, (off + outgoing_size(f) + 15) // 16 * 16
```

`ra` と古い fp の 16 バイトから下へ、枠を宣言順に積み、それぞれの境界に揃えます。その下、sp の
真上に**外向きの引数の領域**を置きます。9 個以上の引数で呼ぶとき、9 個目からを `sp`, `sp+8`, … に
書く場所で、大きさ `outgoing_size(f)` はその手続きの最も引数の多い呼び出しに合わせた
`8 × (引数の数 − 8)` バイトです（そういう呼び出しがなければ 0）。呼ばれた側の fp は呼び出し元の sp
なので、その引数を `fp`, `fp+8`, … で読みます（[7章 §5](07-select.md)）。全体の大きさは
16 の倍数に切り上げます（RISC-V の呼び出し規約は sp を 16 バイト境界に保つことを求めます）。

枠になるのは、アドレスを取られる（逃げる）局所変数と配列、入れ子の手続きのための静的リンクの
保存場所、そして割り付けが作ったスピルの枠です。

### 1 つの関数をインタプリタと共有する理由

この関数は `quadinterp.py` にあり、`emit.py` はそれを import しています。[Quad IR の
インタプリタ](03-quad.md)も同じ `frame_layout` で枠のアドレスを決めます。インタプリタと実機で、
局所変数が fp からどれだけ下にあるかが一致します。2 か所に同じ規則を書くと、いつか片方だけが
変わります。

### なぜ fp 相対か

sp 相対にすればフレームポインタ 1 本が浮きます。そうしないのは 2 つの理由からです。

- **オフセットがフレームの大きさに依存しない。** sp を基準にすると、枠のオフセットはフレーム全体の
  大きさで決まります。fp を基準にすると依存しません。スピルの枠が増えてフレームが大きくなっても、既存の枠のオフセットは
  変わりません。
- **静的リンクが fp そのもの。** 入れ子の手続きは、外側の手続きの fp を静的リンクとして受け取り
  （[7章 §5](07-select.md)）、`addi %60, %32, {off}` のように外側の枠に届きます。外側の枠のオフセットは
  外側の `frame_layout` で決まっていて、内側からも同じ値で参照できます。

---

## 2. プロローグとエピローグ

`emit_function` は、関数のラベルの直後にプロローグを、`ret` の代わりにエピローグを出します。

```python
out += ["    addi sp, sp, -16", "    sd ra, 8(sp)", "    sd s0, 0(sp)", "    addi s0, sp, 16"]
if size > 16:
    if fits12(16 - size):
        out.append(f"    addi sp, sp, {16 - size}")
    else:
        out += [f"    li t6, {size - 16}", "    sub sp, sp, t6"]
```

```python
if i.asm == "ret":
    if framed:
        out += ["    ld ra, -8(s0)", "    mv t6, s0", "    ld s0, -16(s0)", "    mv sp, t6"]
    out.append("    ret")
```

まず 16 バイト下げて `ra` と古い `s0` を保存し、`s0` を入口の sp にし、残りの枠の分だけ sp を下げます。
エピローグは逆順ですが、`s0` を戻すと元の fp が分からなくなるので、`t6` に退避してから `s0` を読み、
最後に `sp` を元の fp に戻します。`t6` は出力段の作業用に予約したレジスタで、割り付けは使いません
（[7章 §1](07-select.md)）。

`-O` では、フレームが 2 KiB より小さければ、`sp` を 1 回だけ動かして `ra` と `s0` を `sp` 相対に置く
軽い形にします（`emit_function` の `light`）。

```
    addi sp, sp, -32                ld ra, 24(sp)
    sd ra, 24(sp)                   ld s0, 16(sp)
    sd s0, 16(sp)                   addi sp, sp, 32
    addi s0, sp, 32                 ret
```

エピローグは `s0` を経由しないので `t6` も要りません。入口で早く返る経路だけフレームなしで走らせる
shrink-wrapping と合わせて、[21 章 §3](21-backopt.md) で説明します。軽いフレームは `-O` の変換なので、
`-O0` は上の形のままです（Lean の `sablec` も、`-O0` では上の形を、`-O` では軽いフレームを使います。
[17 章 §9](17-sablec.md)）。

callee-saved の `s1`..`s11` の保存はここには出てきません。それは割り付けが、スピルの `sd` と `ld` と
して既に命令列に入れています（[8章 §6](08-regalloc.md)）。

### フレームを作らない関数

`needs_frame` は、枠がなく、`call` もなく、`s0` に触れない関数ではフレームを作りません。そういう
関数は `ra` を壊さず、fp も要らないからです。`examples/gcd.pas` の `P.Gcd` と `P.Sq` がそうです。

```
P.Sq:
.LP.Sq.B0:
    mul a0, a0, a0
.LP.Sq.B1:
    ret
```

呼び出しのある `sable_main` は枠がなくてもプロローグを持ちます（`call` が `ra` を上書きするため）。
次は `-O0` の出力です（`-O` では `Gcd` の呼び出しが `sable_main` に展開されて消えますが、ランタイムの呼び出しが
残るのでプロローグは同じです）。

```
sable_main:
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s0, 0(sp)
    addi s0, sp, 16
.Lsable_main.B0:
    li a0, 1071
    li a1, 462
    call P.Gcd
    ...
```

---

## 3. `{off}` の置換と t6

命令選択と割り付けは、枠のアドレスを ``addi `d0, `s0, {off}`` や ``ld `d0, {off}(`s0)`` という
穴の空いた雛形で書き、枠の番号を `Oper.slot` に持たせました（[7章 §4](07-select.md)）。
`emit_module` は全ての関数の `frame_layout` を先に集め、`emit_function` が穴を埋めます。

- オフセットが 12 ビットに入れば、そのまま数字を入れます。
- 入らなければ、`t6` にオフセットを作ってから足します。`addi` なら
  `li t6, off; add rd, rs, t6`、ロード・ストアなら `li t6, off; add t6, base, t6; ld rd, 0(t6)` です。

大きな局所配列を持つ手続きの例です（4800 バイトの `array[0..599] of Integer` を持つ `Big`、
[7章 §4](07-select.md)と同じプログラム）。

```
P.Big:
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s0, 0(sp)
    addi s0, sp, 16
    li t6, 4816
    sub sp, sp, t6
    li t6, -4832
    add t6, s0, t6
    sd s1, 0(t6)
    li t6, -4824
    add t6, s0, t6
    sd s2, 0(t6)
.LP.Big.B0:
    li t6, -4816
    add s2, s0, t6
    ...
```

フレームは 4832 バイトで、プロローグの `sp` の調整、`s1` と `s2` の保存（スピルの枠）、配列の
アドレスの計算が、どれも `t6` を経由しています。`t6` が割り付けの外にあるから、ここで自由に
使えるのです。割り付けの前にオフセットを決めて `li` を命令列に入れる方法もありますが、それには
スピルの枠の数を先に知る必要があり、順序が逆になります。

---

## 4. データの節

`emit_module` は、Quad のモジュールが持つデータ（`m.data`）を 3 つの節に分けます。

| 節 | 中身 | ラベル |
|---|---|---|
| `.section .rodata` | 文字列の定数（ShortString：先頭 1 バイトが長さ） | `S.0`, `S.1`, … |
| `.data` | 型付き定数（初期値を持ち、書き換えてよい） | `C.名前` |
| `.bss` | 逃げる大域変数（0 で初期化） | `G.名前` |

型付き定数を `.rodata` でなく `.data` に置くのは、Turbo Pascal の型付き定数が初期値付きの変数で、
代入できるからです。初期値はどれもバイト列で、`.byte` で 16 個ずつ並べます。

```pascal
const Primes: array[1..4] of Integer = (2, 3, 5, 7);
      Greeting: string[10] = 'hi';
```

```
    .data
    .p2align 3
C.primes:
    .byte 2, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0
    .byte 5, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 0, 0, 0, 0
    .p2align 3
C.greeting:
    .byte 2, 104, 105, 0, 0, 0, 0, 0, 0, 0, 0
```

`'hi'` は長さ 2 と 2 文字、残り 8 バイトは `string[10]` の余白です。文字列の定数は `.rodata` です
（`examples/words.pas` から）。

```
    .section .rodata
    .p2align 0
S.2:
    .byte 8, 32, 119, 111, 114, 100, 115, 44, 32
```

`.bss` に入るのは、手続きから参照されるなど**逃げる**大域変数だけです。主プログラムの中だけで
使われる大域変数は temp になり（[3章](03-quad.md)）、メモリを持ちません。上の例の `total` と `i` は
`.bss` に現れません。大域の配列 `g: array[0..999] of Integer` なら次のとおりです。

```
    .bss
    .p2align 3
G.g:
    .zero 8000
```

---

## 5. ランタイム — `rt.s`

ランタイムは 694 行の手書きのアセンブリで、`emit_module` が出力の末尾にそのまま連結します
（`runtime_source`）。使うシステムコールは `read`（63）、`write`（64）、`exit`（93）、`brk`（214）の
4 つだけで、libc に依存しません。

呼び出し規約はコンパイルしたコードと同じです（ランタイムの関数は 8 個より多くの引数を取りません）。
引数は `a0`..、結果は `a0`、`t0`..`t6` と `a0`..`a7` は
壊してよく、`s0`..`s11` は保存します。コンパイラ側の `call` が caller-saved 全部を定義する命令である
（[7章 §5](07-select.md)）ことと、ちょうど対応しています。ランタイムの中で `s1` などを使う関数
（`__rt_write_int` など）は、自分で保存して戻します。

### 起動 — `_start`（`crt0.s`）と `__rt_init`

入口の `_start` は別のファイル `crt0.s` にあり、ヒープの初期化はランタイムの `__rt_init` にあります。
動的リンク（[15章](15-dynlink.md)）ではランタイムが共有ライブラリ `libsablert.so` になり、
入口だけは実行ファイルに残さなければならないからです。静的リンクでも同じ 2 つのファイルを使います。

```
_start:                         # crt0.s
    call __rt_init              # the heap starts at the break
    call sable_main
    li a0, 0
    j __rt_exit

__rt_init:                      # rt.s
    li a0, 0
    li a7, 214                  # brk(0): where the heap starts
    ecall
    la t0, __rt_heap_ptr
    sd a0, 0(t0)
    la t0, __rt_heap_end
    sd a0, 0(t0)
    ret
```

`brk(0)` で現在のブレーク（ヒープの始まり）を聞き、`sable_main` を呼び、終了コード 0 で
`__rt_exit` へ行きます。`__rt_exit` は出力のバッファを書き出してから `exit` を呼びます。
GNU の `as` に渡す 1 つのファイル（`Output.asm`）には、`runtime_source()` が `crt0.s` と `rt.s` を
この順に連結したものが付きます。

### 出力はバッファする

`__rt_putc` は 4096 バイトの `__rt_outbuf` に溜め、いっぱいになったら `__rt_flush` で `write` します。
1 文字ごとにシステムコールを出すと、qemu の上では特に遅いからです。書き出すのは、バッファが
いっぱいのとき、終了するとき（`__rt_exit`）、そして**入力を待つ前**（`__rt_peekc`）です。最後のものは、
プロンプトを出してから入力を読むプログラムで、プロンプトが出ないまま止まるのを防ぎます。

その上に、`Write` の各形があります。`__rt_write_int`（`__rt_digits` で後ろから 10 進数を作る）、
`__rt_write_str`、`__rt_write_char`、`__rt_write_bool`（`TRUE`/`FALSE`）で、どれも第 2 引数の
幅に合わせて `__rt_pad` が空白を詰めます。

```
__rt_pad:                       # a0 = length of the text, a1 = field width
    ...
    sub s1, a1, a0
    bge a0, a1, 2f              # no room: compare, as width - length may overflow
1:  li a0, 32
    call __rt_putc
    addi s1, s1, -1
    bgtz s1, 1b
2:  ...
```

詰める数は「幅 − 長さ」ですが、空白が要るかどうかは引き算の結果でなく、長さと幅を**比べて**
決めます。`WriteLn(5:w)` の `w` が −2⁶³ のような大きな負の数だと、引き算が桁あふれして大きな正の数に
なり、空白を出し続けてしまうからです（以前はそうなっていました。試験は `tests/test_targets.py` の `test_write_width_far_below_the_length`）。
長さ < 幅なら長さは 0 以上なので、引き算はあふれません。

`Str(i:w, s)` の `__rt_int_str` も、第 4 引数に幅を取ります（幅のない `Str(i, s)` では 0）。
`__rt_digits` で数字を作り、「幅 − 長さ」の空白（同じく比べてから引く）と数字を、合わせて最大長までだけ
書きます。`Str(12:10, s)` は `Write(12:10)` と同じ `'        12'` で、`string[5]` なら空白 5 個に
切り詰めます。以前は幅を渡しておらず、`'12'` になっていました（[16 章](16-props.md)のバグ 13）。

### 入力

`__rt_peekc` と `__rt_getc` が 4096 バイトの `__rt_inbuf` を `read` で満たしながら 1 バイトずつ返します。
`__rt_read_int` は空白を読み飛ばし、符号と数字を読みます。数字が 1 つもなければ実行時エラー 106
（Invalid numeric format）です。64 ビットに入らない数も 106 です。数字ごとに、掛ける前に「今の値が
上限 ÷ 10 以下」を、足した後に「上限以下」を符号なしで比べます。上限は 2⁶³ − 1、`-` の後なら 2⁶³
なので、ちょうど `-9223372036854775808` は読めます。以前は黙って回り、`18446744073709551617` が 1 に
なっていました（[16 章](16-props.md)のバグ 19）。`__rt_read_str`、`__rt_read_char`、`__rt_readln` もあります。

### 文字列と集合

文字列は ShortString（先頭 1 バイトが長さ、最大 255）で、`__rt_str_assign`（最大長で切る）、
`__rt_str_concat`、`__rt_str_cmp`、`__rt_str_copy`、`__rt_str_pos`、`__rt_upcase` があります。

集合は 256 ビット、32 バイトのビット列です。`__rt_set_in`、`__rt_set_range`、`__rt_set_union`、
`__rt_set_inter`、`__rt_set_diff`、`__rt_set_eq`、`__rt_set_le` があります。

### New — `brk` でヒープを伸ばす

```
__rt_new:                       # a0 = size; returns fresh zeroed memory (brk memory is zero)
    addi a0, a0, 7
    andi a0, a0, -8
    ...
    bleu t2, t4, 3f
    li t5, 65536                # grow the break past the end, by 64 KiB more
    add a0, t2, t5
    mv t6, a0
    li a7, 214
    ecall                       # the kernel keeps every register but a0
    bltu a0, t6, 2f
    ...
2:  j __rt_error203
```

大きさを 8 に切り上げ、`__rt_heap_ptr` を進めるだけの割り当てです（`Dispose` はありません）。
ヒープの終わりを超えたら `brk` で 64 KiB 余分に伸ばし、伸ばせなければ実行時エラー 203
（Heap overflow error）です。`brk` で得たメモリはカーネルが 0 で埋めているので、ゼロ初期化は要りません。

### 実行時エラー

```
__rt_error200:
    li a0, 200
    j __rt_fail
...
__rt_fail:                      # print "Runtime error N" and exit with N
    mv s1, a0
    la a0, __rt_msg_error
    li a1, 0
    call __rt_write_str
    ...
```

エラー番号は Turbo Pascal に合わせてあります。

| 番号 | 意味（`runtime.py` の `RUNTIME_ERRORS`） | 出どころ |
|---|---|---|
| 106 | Invalid numeric format | `__rt_read_int` |
| 200 | Division by zero | `Check`（`div`, `mod` の前） |
| 201 | Range check error | `Check`（`{$R+}` の添字・部分範囲） |
| 203 | Heap overflow error | `__rt_new` |
| 204 | Invalid pointer operation | `Check`（`nil` の参照） |

[7章 §6](07-select.md)の検査が `call __rt_error201` で飛んでくる先がここです（戻らないので `ra` は使いません）。"Runtime error N" と
改行を出し、N を終了コードにして終わります。

```
$ python3 -m sable examples/divzero.pas --run
start
Runtime error 200
$ echo $?
200
```

### Python の同じランタイム

`runtime.py` は同じライブラリを Python で書いたもので、[Quad IR のインタプリタ](03-quad.md)が
使います。`tests/test_examples.py` は、全ての例をインタプリタ（各段の後）と qemu 上の機械語
（`-O`, `-O0`, `--k 9`, naive の 4 構成）の両方で動かし、どちらも同じ期待出力（`examples/*.out`）と
終了コードに一致することを確かめます。2 つの実装を同じ答えに突き合わせるので、どちらか一方だけに
入った誤りが見つかります。

---

## 6. アセンブル、リンク、実行

`--run` は実行ファイルを作ってから `compiler.run_exe` で動かします。既定では Sable 自身の
アセンブラとリンカ（`sable/asm/`）を使います。その中身は [13章](13-asm.md)で説明します。
`--toolchain gnu` を付けると GNU の `as` と `ld` を使い（`compiler.link`）、この節はその場合の話です。

```python
subprocess.run([as_, "-o", str(o), str(s)], check=True)
# --no-relax: the runtime never sets gp, so the linker must not use it
subprocess.run([ld, "--no-relax", "-o", str(exe), str(o)], check=True)
```

### なぜ `--no-relax` か

RISC-V の GNU ld は、既定で**リンカ緩和**（relaxation）をします。その 1 つが、`la t0, sym`
（`auipc` + `addi` の 2 命令）を、シンボルが `gp` の ±2 KiB にあれば `addi t0, gp, off` の 1 命令に
縮めるものです。既定のリンカスクリプトは `__global_pointer$` を定義していて、リンカはそれを `gp` の
値と仮定します。

ところが、`gp` を `__global_pointer$` にするのは本来 C のスタートアップ（crt0）の仕事で、Sable の
`_start`（`crt0.s`）はそれをしません。`gp` は 0 のままです。緩和を許すと、ランタイムの `la` が `gp` 相対に
書き換わり、0 番地付近を読み書きして落ちます。実際に `examples/gcd.pas` を `--no-relax` なしで
リンクすると次のようになります。

```
$ riscv64-linux-gnu-ld -o g.relax g.o && qemu-riscv64 ./g.relax
Segmentation fault
$ riscv64-linux-gnu-objdump -d g.relax | grep gp
   10250:	80e18293          	addi	t0,gp,-2034 # 11af0 <__rt_heap_end>
   102cc:	81618293          	addi	t0,gp,-2026 # 11af8 <__rt_outpos>
   ...
```

`--no-relax` を付ければ、`la` は 2 命令のまま残り、`gp` を一切使いません。

```
$ riscv64-linux-gnu-ld --no-relax -o g.norelax g.o && qemu-riscv64 ./g.norelax
21 1 9
385 338350
```

`_start` で `gp` を設定する方法もありますが、1 命令の節約のために、コンパイラが一切触らない
レジスタの約束を 1 つ増やすことになります。

### qemu で動かす

`run_exe` は `qemu-riscv64`（ユーザーモードのエミュレータ）で実行ファイルを動かします。Linux の
システムコールはホストのものに翻訳されるので、`read`・`write`・`exit`・`brk` がそのまま動きます。
RISC-V の実機の上で、qemu がなければ直接実行します。ツールは環境変数 `SABLE_CROSS`（既定
`riscv64-linux-gnu-`）と `SABLE_QEMU` で替えられます。

```
$ python3 -m sable examples/gcd.pas --run
21 1 9
385 338350
```

---

## 7. まとめ

- フレームは fp（`s0`）相対で、`ra` が fp−8、古い fp が fp−16、枠はその下。大きさは 16 の倍数。
  オフセットはインタプリタと共有の `frame_layout` で決める。
- 呼び出しも枠もない関数はフレームを作らない。callee-saved の保存は割り付けが済ませている。
- 枠のオフセットは出力の段で初めて決まるので、`{off}` の穴を埋める。12 ビットを超えたら予約した `t6` を使う。
- 文字列定数は `.rodata`、型付き定数は `.data`、逃げる大域変数は `.bss`。
- ランタイムは libc なしの手書きアセンブリで、システムコールは 4 つ。`gp` を設定しないので、
  リンクは `--no-relax`。

---

[← 8. レジスタ割り付け](08-regalloc.md) ／ [目次](index.md) ／ [10. 可視化 →](10-viz.md)
