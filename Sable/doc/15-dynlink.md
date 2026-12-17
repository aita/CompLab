# 15. 動的リンク — `asm/dynamic.py`, `runtime/ldsable.s`

[13章](13-asm.md)のリンカは、全てのオブジェクトを 1 つの実行ファイルにまとめる**静的リンク**だけでした。
この章では、ランタイムと各ユニットを**共有ライブラリ**（`.so`）にして、プログラムを起動するときに
読み込む**動的リンク**を作ります。読み込むのは glibc の `ld.so` ではなく、RISC-V のアセンブリで
手書きした 900 行ほどの自前のローダ `ld-sable.so` です。仕様は[付録 B §2](B-units-dynlink.md#2-動的リンク)
にあり、この章はその実装の説明です。

動的リンクは **RISC-V だけ**です。[13章 §8](13-asm.md) で AArch64 と x86-64 も Sable 自身でアセンブル・
静的リンクできるようになりましたが、ローダ `ld-sable.so` と PLT のスタブ（§4）は RISC-V の命令で書いて
あり、`la` の書き換え（`auipc` + `addi` → `auipc` + `ld`）も RISC-V の命令の形に頼っています。ほかの機械で
動的リンクするには、ローダとスタブを書き直し、その機械の GOT・PLT への参照（AArch64 なら `adrp` +
`ldr :got_lo12:`、x86-64 なら `[rip + x@GOTPCREL]`）を再配置に加える必要があります。それまでは
`link(..., dyn=...)` が RISC-V 以外のオブジェクトに `LinkError: dynamic linking is RISC-V only` を返し、
コマンドラインの `--dynamic`（`--shared`）も `--target riscv64` 以外ではエラーです。

| ファイル | 中身 |
|---|---|
| `sable/asm/dynamic.py` | 共有ライブラリ（`ET_DYN`）と動的な実行ファイルを書くリンカ |
| `sable/asm/linker.py` | 静的リンカ。配置（`place`）、記号（`symbols`、`lookup`）、命令の書き換え（`patch`）を共有する |
| `sable/asm/elf.py` | ELF の定数と、静的・動的の両方が書くヘッダと表 |
| `sable/runtime/crt0.s` | 入口 `_start` だけ。実行ファイルの側に残る |
| `sable/runtime/rt.s` | ランタイム。動的リンクでは `libsablert.so` になる |
| `sable/runtime/ldsable.s` | ローダ `ld-sable.so` |
| `sable/compiler.py` | `link_dynamic`、`shared_runtime` |
| `tests/test_dynlink.py` | 全ての例題を静的・動的の両方で動かす、ローダの誤り、作り直し、など |

---

## 1. 使い方

`--dynamic` を付けると、実行ファイルと同じディレクトリに、ユニットごとの `lib<unit>.so`、ランタイムの
`libsablert.so`、ローダの `ld-sable.so` を書きます。2 つのユニットを使う `examples/units/adt.pas` です。

```
$ python3 -m sable adt.pas --exe adt --dynamic --run < adt.in
(a[b]{c}): balanced
((]: not balanced
{[()()]}: balanced
((): not balanced
depths: 1 2 2 1 2 1 2 3 3 1 2
7
Runtime error 201
$ ls -l
-rwxr-xr-x  8904 adt
-rwxr-xr-x 11184 ld-sable.so
-rwxr-xr-x  6744 libintqueue.so
-rwxr-xr-x  6792 libintstack.so
-rwxr-xr-x 11680 libsablert.so
```

出力と終了コード（201、範囲検査の誤り）は静的リンクと同じです。

| オプション | 意味 |
|---|---|
| `--dynamic` | 動的にリンクする |
| `--dynamic-linker PATH` | `PT_INTERP` に書くローダのパス。なければ横に書いた `ld-sable.so` の絶対パス |
| `-rpath DIR` | `DT_RUNPATH` に `$ORIGIN` の後ろに `DIR` を足す（何度でも） |

`Sablert` という名前のユニットは `libsablert.so` になってランタイムとぶつかるので、`--dynamic` では
誤り（`sable: unit Sablert would be libsablert.so, the run-time library: rename the unit`、終了コード 4）です。

アセンブラとリンカを単独で使うこともできます。`.so` を名前に含めると、それにリンクします
（`DT_NEEDED` になる）。

```
$ python3 -m sable.asm --shared rt.s -o libsablert.so
$ python3 -m sable.asm --shared --no-origin ldsable.s -o ld-sable.so
$ python3 -m sable.asm --shared lib.s libsablert.so -o libans.so
$ python3 -m sable.asm --dynamic --dynamic-linker $PWD/ld-sable.so main.s crt0.s libans.so libsablert.so -o main
```

**共有ライブラリは、実行ファイルをリンクし直さずに取り替えられます。** これが動的リンクの要点です。
`tests/test_dynlink.py` の手書きの例で、`libans.so` の `answer` が返す値を 41 足しから 99 足しに変えて
`libans.so` だけを作り直すと、同じ `main`（バイト単位で変わっていない）の出力が変わります。

```
$ qemu-riscv64 ./main          # libans.so: addi a0, a0, 41
42
46
$ python3 -m sable.asm --shared lib2.s libsablert.so -o libans.so    # addi a0, a0, 99
$ qemu-riscv64 ./main
100
104
```

---

## 2. 別のファイルにある記号

静的リンクでは、全ての参照が PC 相対で、リンカが距離を命令に書き込みました（[13章 §5](13-asm.md)）。
動的リンクでも、**同じファイルの中**への参照はそのままです。実行ファイルは `0x10000` に、共有ライブラリは
ローダが選んだ番地に置かれますが、ファイルの中の距離は変わらないからです。

問題は**別のファイル**（共有ライブラリ）にある記号です。その番地は起動するまで分かりません。リンカは
命令に番地を書けないので、**ローダが埋める表**を経由させます。

| 参照（`Reloc`） | 相手が別のファイルのとき | リンカがすること |
|---|---|---|
| `CALL`（`call`）、`JAL`（`j`、`jal`） | ルーチン | 自分の `.plt` の**スタブ**へ飛ばす。スタブは GOT の欄の番地へ飛ぶ |
| `PCREL`（`la`） | 変数・ルーチンの番地 | `auipc`+`addi` を `auipc`+**`ld`** に書き換え、GOT の欄を読ませる |
| `ABS64`（`.dword s`） | どれでも | その場所に `R_RISCV_64` 動的再配置を置く |
| `ABS64`（共有ライブラリの中） | 自分の中 | `R_RISCV_RELATIVE` 動的再配置を置く |
| `BRANCH` | — | 誤り（`branch to symbol in another object: x`） |

**GOT**（global offset table）は 8 バイトの欄の並びで、各欄にローダが相手の記号の番地を書きます。
**PLT**（procedure linkage table）は、GOT の欄から番地を読んで飛ぶだけの 16 バイトの小さな関数の並びです。
コンパイラの出力（`.s`）は変えません。`call IntStack$Push` は、相手が同じ実行ファイルにあれば直接、
共有ライブラリにあれば PLT 経由になり、それを決めるのはリンカです。

GOT は書き込める RW セグメントにあり、命令（RX セグメント）は書き換えません。だから RX のページは
読み込んだまま全てのプロセスで共有でき、書き換えるのは GOT の数十バイトだけで済みます。

`link_dynamic` は 4 つの段で進みます。

1. **分類**（`external_references`）。全ての再配置を見て、相手が別のファイルにあるもの（`lookup` が見つけられないもの）を集めます。
   `CALL`/`JAL` の相手は PLT に、`PCREL` の相手は GOT の番地の欄に、全ては `.dynsym` に入ります。
2. **大きさ**。この時点で `.dynsym`、`.dynstr`、`.hash`、`.rela.dyn`、`.rela.plt`、`.plt`、`.got`、
   `.dynamic` の大きさが全て決まります。リンカが自分で作る節（`synth`）として、オブジェクトの節と一緒に
   `place` で配置します。
3. **再配置**（`relocate`）。同じファイルの中なら静的リンクと同じ `patch`、別のファイルならスタブや GOT の欄へ。
4. **書き出し**。リンカの節の中身を作り（`dynsym_section`・`hash_section`・`plt_section`・`dynamic_section` など）、
   ELF を書きます（`write_dynamic_elf`）。

---

## 3. 実行ファイルの形

`adt` を `readelf -l -d` で見ます（この章のダンプでは、作業したディレクトリを `<dir>` と書きます）。

```
Program Headers:
  Type           Offset   VirtAddr           PhysAddr           FileSiz  MemSiz   Flg Align
  PHDR           0x000040 0x0000000000010040 0x0000000000010040 0x000118 0x000118 R   0x8
  INTERP         0x000158 0x0000000000010158 0x0000000000010158 0x000038 0x000038 R   0x1
      [Requesting program interpreter: <dir>/ld-sable.so]
  LOAD           0x000000 0x0000000000010000 0x0000000000010000 0x000b21 0x000b21 R E 0x1000
  LOAD           0x001b28 0x0000000000011b28 0x0000000000011b28 0x0001a8 0x000330 RW  0x1000
  DYNAMIC        0x001b28 0x0000000000011b28 0x0000000000011b28 0x000120 0x000120 RW  0x8

 Section to Segment mapping:
  Segment Sections...
   00     
   01     .interp 
   02     .interp .dynsym .dynstr .hash .rela.dyn .rela.plt .plt .text .rodata 
   03     .dynamic .got .bss 
   04     .dynamic 
```

- `PT_PHDR` はプログラムヘッダ自身の場所です。ローダはこれと補助ベクトルの `AT_PHDR` を比べて、
  実行ファイルがずらされていないか（0 なら `ET_EXEC` のとおり）を知ります。
- `PT_INTERP` はローダのパスです。カーネル（qemu）は実行ファイルを置いた後、このファイルも置いて、
  プログラムでなくローダの入口に飛びます。
- 2 つの `PT_LOAD` は静的リンクと同じ RX と RW です。RX にはリンカの作った表と `.plt` が `.text` の前に
  入り、RW には `.dynamic` と `.got` が `.data` の前に入ります。
- `PT_DYNAMIC` はローダが最初に読む `.dynamic` です。

```
Dynamic section at offset 0x1b28 contains 18 entries:
  Tag        Type                         Name/Value
 0x0000000000000001 (NEEDED)             Shared library: [libintstack.so]
 0x0000000000000001 (NEEDED)             Shared library: [libintqueue.so]
 0x0000000000000001 (NEEDED)             Shared library: [libsablert.so]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
 0x0000000000000004 (HASH)               0x10468
 0x0000000000000005 (STRTAB)             0x10340
 0x0000000000000006 (SYMTAB)             0x10190
 0x000000000000000a (STRSZ)              296 (bytes)
 0x000000000000000b (SYMENT)             24 (bytes)
 0x0000000000000007 (RELA)               0x10508
 0x0000000000000008 (RELASZ)             24 (bytes)
 0x0000000000000009 (RELAENT)            24 (bytes)
 0x0000000000000017 (JMPREL)             0x10520
 0x0000000000000002 (PLTRELSZ)           384 (bytes)
 0x0000000000000014 (PLTREL)             RELA
 0x000000000000001e (FLAGS)              BIND_NOW
 0x000000006ffffffb (FLAGS_1)            Flags: NOW
 0x0000000000000000 (NULL)               0x0
```

`DT_NEEDED` は `uses IntStack, IntQueue` の順、最後にランタイムです。`DT_RUNPATH` の `$ORIGIN` は
「このファイルのあるディレクトリ」で、ライブラリを実行ファイルの横に置けば、どこから起動しても
見つかります。`BIND_NOW` は「起動時に全ての欄を埋める」という印です（§4）。

`.rela.dyn` と `.rela.plt` には、ローダが埋める欄が並んでいます（`readelf -r`、一部）。

```
Relocation section '.rela.dyn' at offset 0x508 contains 1 entry:
    Offset             Info             Type               Symbol's Value  Symbol's Name + Addend
0000000000011cc8  0000000400000002 R_RISCV_64             0000000000000000 IntQueue$count + 0

Relocation section '.rela.plt' at offset 0x520 contains 16 entries:
    Offset             Info             Type               Symbol's Value  Symbol's Name + Addend
0000000000011c48  0000000100000005 R_RISCV_JUMP_SLOT      0000000000000000 IntStack$.init + 0
0000000000011c50  0000000200000005 R_RISCV_JUMP_SLOT      0000000000000000 IntQueue$.init + 0
0000000000011c58  0000000300000005 R_RISCV_JUMP_SLOT      0000000000000000 __rt_write_str + 0
...
0000000000011c70  0000000700000005 R_RISCV_JUMP_SLOT      0000000000000000 IntStack$Push + 0
...
0000000000011cc0  0000001100000005 R_RISCV_JUMP_SLOT      0000000000000000 __rt_exit + 0
```

1 つの再配置は 24 バイト（`r_offset`、`r_info`、`r_addend`）で、`r_info` の上 32 ビットが `.dynsym` の
番号、下 32 ビットが種類です。`0x11c48` から 8 バイトずつが関数の欄（16 個）、その次の `0x11cc8` が
変数 `IntQueue.Count` の番地の欄です。実行ファイルの `.dynsym` には、参照する未定義の記号だけが
入ります（実行ファイルは何も公開しません）。

---

## 4. PLT のスタブと、書き換えた `la`

`objdump -d adt` の `.plt` です。

```
00000000000106a0 <.plt>:
   106a0:	00100073          	ebreak
   ...                                     (8 個)

0000000000010710 <IntStack$Push@plt>:
   10710:	00001e17          	auipc	t3,0x1
   10714:	560e3e03          	ld	t3,1376(t3) # 11c70 <IntStack$Push>
   10718:	000e0367          	jalr	t1,t3
   1071c:	00000013          	nop
```

呼ぶ側は普通の `call` で、行き先がスタブになっているだけです。

```
   10880:	00000097          	auipc	ra,0x0
   10884:	e90080e7          	jalr	-368(ra) # 10710 <IntStack$Push@plt>
```

スタブは `t3 = *(0x10710 + 0x1000 + 1376) = *(0x11c70)` を読み、そこへ飛びます。`0x11c70` は
`.rela.plt` の `IntStack$Push` の欄で、ローダが `libintstack.so` の中の `IntStack$Push` の番地を書いて
あります。`jalr t1, t3` は `ra` を変えないので、呼ばれた関数は元の呼び出し元に直接戻ります。
スタブが使うのは `t3` と `t1` で、`t2` には触りません。`t2` は Sable の静的リンク（入れ子の手続きが
外側の枠を指すもの、[7章](07-select.md)）だからです。`t1` と `t3` は呼び出しで壊れてよいレジスタなので、
コンパイラから見て何も変わりません。形は GNU ld の PLT のスタブと同じです。

`.plt` の先頭の 32 バイト（`ebreak` 8 つ）は使いません。GNU ld はここに遅延束縛（初めて呼ばれたときに
記号を探す）のコード PLT0 を置きます。Sable は遅延束縛をしないので要らないのですが、GNU の `objdump` は
「1 つめのスタブは `.plt`＋32 から」と決めて `sym@plt` の名前を付けるので、この 32 バイトがないと
名前が 2 つずつずれます。万一飛んで来ても止まるように `ebreak` にしてあります。

次は `la` です。`adt.s` では

```
    la s1, IntQueue$count
.Lsable_main.B40:
    ld t0, 0(s1)
```

で、`IntQueue$count` は `libintqueue.so` の中の変数です。リンカは `addi` を `ld` に書き換えました。

```
   10854:	00001497          	auipc	s1,0x1
   10858:	4744b483          	ld	s1,1140(s1) # 11cc8 <IntQueue$count>
   1085c:	0004b283          	ld	t0,0(s1)
```

`0x10854 + 0x1000 + 1140 = 0x11cc8` は、`.rela.dyn` の `R_RISCV_64 IntQueue$count` の欄です。
2 つめの命令は、`addi s1, s1, lo`（`0x00048493` の形）の opcode と funct3 だけを `ld`（opcode `0x03`、
funct3 3）に替えたものです（`(w & ~0x707F) | 0x3003`）。`la` の結果は「変数の番地」なので、
GOT の欄から番地を読めば同じ意味になります。その後の `ld t0, 0(s1)` は元のままです。

```python
elif r.kind == RelocKind.PCREL:                     # addi -> ld: load the address
    w2 = int.from_bytes(buf[at + 4:at + 8], "little")
    buf[at + 4:at + 8] = ((w2 & ~0x707F) | 0x3003).to_bytes(4, "little")
    patch(buf, at, r.kind, p, ind.gslot[r.symbol], r.symbol)
```

こうすると、実行ファイルと共有ライブラリが**同じ 1 つの変数**を見ます。共有ライブラリの中の
`IntQueue$Enqueue` は自分の変数を PC 相対で直接読み書きし、実行ファイルは GOT の欄に書かれた同じ番地を
読みます。GNU の世界では、実行ファイルの中に変数の写しを作る「コピー再配置」でこれを解きますが、
`la` を書き換えられるなら要りません。

---

## 5. 共有ライブラリの形

`libintqueue.so` を `readelf -d -r --dyn-syms` で見ます。

```
Dynamic section at offset 0x1388 contains 17 entries:
  Tag        Type                         Name/Value
 0x0000000000000001 (NEEDED)             Shared library: [libsablert.so]
 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN]
 0x000000000000000e (SONAME)             Library soname: [libintqueue.so]
 0x0000000000000004 (HASH)               0x1e8
 ...
Relocation section '.rela.plt' at offset 0x228 contains 1 entry:
    Offset             Info             Type               Symbol's Value  Symbol's Name + Addend
0000000000001498  0000000100000005 R_RISCV_JUMP_SLOT      0000000000000000 __rt_new + 0

Symbol table '.dynsym' contains 6 entries:
   Num:    Value          Size Type    Bind   Vis      Ndx Name
     0: 0000000000000000     0 NOTYPE  LOCAL  DEFAULT  UND 
     1: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND __rt_new
     2: 0000000000000270     0 FUNC    GLOBAL DEFAULT    7 IntQueue$.init
     3: 00000000000002b0     0 FUNC    GLOBAL DEFAULT    7 IntQueue$Enqueue
     4: 0000000000000338     0 FUNC    GLOBAL DEFAULT    7 IntQueue$Dequeue
     5: 00000000000014a0     0 OBJECT  GLOBAL DEFAULT   12 IntQueue$count
```

- 番地は 0 を基準にしています。ローダが置いた場所（**基準**、base）を足したものが本当の番地です。
- `.dynsym` には、使うランタイムの `__rt_new`（未定義、`UND`）と、interface で公開した 4 つが入ります。
  `IntQueue$head` などの非公開の変数は入りません（`.globl` でないので）。
- ユニットの中から自分の `IntQueue$count` を `la` するところは、公開記号でも書き換えず PC 相対のままです。
  共有ライブラリの中の参照は自分自身に解決します（GNU ld の `-Bsymbolic` と同じ）。外から差し替えられず、
  GOT を経由しない分だけ速く、ローダの仕事も減ります。

`R_RISCV_RELATIVE` は、共有ライブラリの中の `.dword` が自分の中を指すときに出ます。ユニットの
コンパイラ出力には `.dword` がないので、手書きの例です（`tests/test_dynlink.py` の `LIB`）。

```
    .data
counter: .dword 1
table:   .dword counter
```

```
Relocation section '.rela.dyn' at offset 0x1b0 contains 1 entry:
    Offset             Info             Type               Symbol's Value  Symbol's Name + Addend
0000000000001300  0000000000000003 R_RISCV_RELATIVE                          12f8
```

`table`（`0x1300`）には `counter` の番地が入るべきですが、ライブラリがどこに置かれるかは分からないので、
ローダが `基準 + 0x12f8` を書きます。リンカは場所にも基準 0 の値 `0x12f8` を書いておきます
（`objdump -s -j .data` で `f8120000 00000000`）。

動的再配置を置けるのは `.data` の中だけです。ローダは RX のページに書かない（書けない）ので、
`.rodata` の `.dword` が動的再配置を要すれば、リンクの誤りにします。

```
LinkError: x: a dynamic relocation at 0x... would be in .rodata, which is not writable (put the .dword in .data)
```

---

## 6. 記号を引く — `DT_HASH`

ローダは `IntQueue$count` の番地を、各オブジェクトの `.dynsym` から探します。全部を順に比べる代わりに、
SysV の**ハッシュ表**（`.hash`、`DT_HASH`）を使います。

```
nbucket, nchain                (32 ビットずつ)
bucket[0 .. nbucket-1]         ハッシュ値 mod nbucket ごとの、最初の記号の番号
chain[0 .. nchain-1]           chain[i] = 同じ bucket の次の記号の番号（0 で終わり）
```

ハッシュ関数は ELF の仕様のもので、Python（`dynamic.elf_hash`）とアセンブリ（`ldsable.s` の
`elf_hash`）の 2 つがあります。

```python
def elf_hash(name: bytes) -> int:
    h = 0
    for c in name:
        h = ((h << 4) + c) & 0xFFFFFFFF
        g = h & 0xF0000000
        if g:
            h ^= g >> 24
        h &= ~g & 0xFFFFFFFF
    return h
```

C では `unsigned int` なので 32 ビットで折り返します。Python の整数は折り返さないので
`& 0xFFFFFFFF` が要ります。アセンブリでは `slli 32` と `srli 32` で上を消します。

`libintqueue.so` では記号が 6 個（0 番を含む）なので `nbucket` は 6 以上の最小の素数 7 です。

| 記号 | `elf_hash` | mod 7 |
|---|---|---|
| 1 `__rt_new` | `0x069a6297` | 3 |
| 2 `IntQueue$.init` | `0x030c5eb4` | 2 |
| 3 `IntQueue$Enqueue` | `0x04e10ea5` | 3 |
| 4 `IntQueue$Dequeue` | `0x02710ea5` | 1 |
| 5 `IntQueue$count` | `0x0232d3e4` | 5 |

リンカは記号 1, 2, … の順に `chain[i] = bucket[h]; bucket[h] = i` と入れるので、ファイルの中の表は
`bucket = (0, 4, 2, 3, 0, 5, 0)`、`chain = (0, 0, 0, 1, 0, 0)` です。`IntQueue$count` を引くと
`bucket[5] = 5` で 1 回で当たります。`IntQueue$Enqueue` は `bucket[3] = 3` で当たり、もし違えば
`chain[3] = 1`（`__rt_new`）へ進みます。未定義の記号（`st_shndx` が 0）も表に入っているので、
引く側が飛ばします。

ハッシュ関数が GNU と同じことは、`tests/test_dynlink.py` の `test_loader_reads_a_library_from_gnu_ld` が
確かめます。同じ `.s` を GNU の `as` と `ld -shared --hash-style=sysv` で共有ライブラリにして、
`ld-sable.so` に読ませます。GNU の作った表を Sable のローダが引けるので、2 つのハッシュ関数は一致して
います。

---

## 7. ローダ `ld-sable.so`

ローダ自身も共有ライブラリで、どこに置かれても動かなければなりません。普通の `ld.so` は、まず
**自分自身を再配置**してから仕事を始めます。`ld-sable.so` は全ての参照を PC 相対（`la`、`call`、分岐）で
書き、`.dword` に記号を書かないので、**再配置が 1 つもありません**。

```
$ readelf -r ld-sable.so
There are no relocations in this file.
```

自分を再配置する段がないので、入口からすぐ本題に入れます。`objdump -d` の入口です。

```
0000000000000150 <_start>:
 150:	00002297          	auipc	t0,0x2
 154:	d6828293          	addi	t0,t0,-664 # 1eb8 <entry_sp>
 158:	0022b023          	sd	sp,0(t0)
```

ローダの状態（読み込んだオブジェクトの表、パスの置き場など、約 37 KiB）は自分の `.bss` に置きます。
`.bss` はカーネル（qemu）が 0 で埋めて用意します。

### 1. スタックと補助ベクトル

カーネルは `sp` の先に `argc`、`argv[]`、`0`、`envp[]`、`0`、そして**補助ベクトル**（`auxv`。種類と値の組の
並びで、種類 0 で終わる）を置きます。ローダが要るのは 4 つです。

| 種類 | 番号 | 値 |
|---|---|---|
| `AT_PHDR` | 3 | 実行ファイルのプログラムヘッダの番地（もうメモリにある） |
| `AT_PHNUM` | 5 | その個数 |
| `AT_ENTRY` | 9 | 実行ファイルの入口（`crt0.s` の `_start`） |
| `AT_EXECFN` | 31 | 実行ファイルのパス（`$ORIGIN` に使う） |

```
_start:
    la t0, entry_sp
    sd sp, 0(t0)                # keep the original sp: the program gets it back
    ld t1, 0(sp)                # argc
    slli t1, t1, 3
    add t1, sp, t1
    addi t1, t1, 16             # skip argc, argv[0..argc-1] and argv's 0: envp
skip_env:
    ld t2, 0(t1)
    addi t1, t1, 8
    bnez t2, skip_env           # t1 = the auxiliary vector
```

### 2. 実行ファイルをオブジェクト 0 にする

プログラムヘッダの `PT_PHDR` から基準（`AT_PHDR − p_vaddr`、`ET_EXEC` なら 0）を、`PT_DYNAMIC` から
`.dynamic` の番地を得ます。`set_object` が `.dynamic` を 1 度なめて、`DT_STRTAB`、`DT_SYMTAB`、`DT_HASH`、
`DT_RUNPATH` の番地を 64 バイトの**記録**に書きます。

```
#     0  base       load bias: run-time address = base + address in the file
#     8  dynamic    run-time address of its .dynamic
#    16  strtab     run-time address of DT_STRTAB
#    24  symtab     run-time address of DT_SYMTAB
#    32  hash       run-time address of DT_HASH
#    40  runpath    run-time address of the DT_RUNPATH string, or 0
#    48  name       the name it was asked for by (a DT_NEEDED string), or the program's path
#    56  path       the path it was opened by (for $ORIGIN)
```

### 3. 幅優先に読み込む

記録の表を先頭から順にたどり、各オブジェクトの `DT_NEEDED` を `need` に渡します。`need` は、同じ名前を
もう読んでいれば何もせず、なければ**要求した側の** `DT_RUNPATH` のディレクトリを順に試します
（`make_path` が `$ORIGIN` を要求した側のディレクトリに置き換えて `<dir>/<name>` を作る）。
`$ORIGIN` は要求した側のパスの最後の `/` より前で、`/` がなければ `.` です。`/h` のように `/` の直下に
あるなら、`$ORIGIN` は空の文字列になり、`$ORIGIN` だけの項目からは `/libsablert.so` ができます。
「何も書いていなければ `.`」と判定していた以前の `make_path` は、これを空の項目と取り違えて
`./libsablert.so` を探していました（起動したディレクトリが `/` でなければ見つかりません）。いまは
`DT_RUNPATH` の項目そのものが空かどうかで決めます。`tests/test_dynlink.py` の `test_make_path` が、
`make_path` を `ldsable.s` から切り出した小さなプログラムでこれを確かめます（実行ファイルを本当に `/` に
置いて試すには chroot が要るので、テストではそうしていません）。
見つかったファイルは表の末尾に足されるので、その `DT_NEEDED` は後で、順に処理されます。`adt` なら
`adt` → `libintstack.so`、`libintqueue.so`、`libsablert.so` → （2 つのユニットの `libsablert.so` は読み込み済み）
です。

ファイルを置くのは `map_object` と `map_segment` です。

1. 先頭の 1024 バイトを `pread64` で読み、ELF ヘッダを確かめます（ELF64、リトルエンディアン、`ET_DYN`、
   `EM_RISCV`）。違えば `not a RISC-V shared object` です。
2. 全ての `PT_LOAD` を覆う大きさを、`PROT_NONE` の匿名の `mmap` で**まとめて予約**します。カーネルが
   選んだ番地から最初の `p_vaddr` を引いたものが基準です。予約しておくのは、各セグメントを別々に
   `mmap` すると、2 つめを置きたい場所に別の何かがあるかもしれないからです。
3. 各 `PT_LOAD` を、予約の上に `MAP_FIXED` でファイルから重ねます。`mmap` はページ単位なので、
   `p_vaddr` を含むページの頭から、`p_offset` も同じだけ下げて写します（リンカは
   `p_offset ≡ p_vaddr (mod 4096)` にしてある）。
4. `p_filesz` から `p_memsz` までが `.bss` です。最後のファイルのページの残りにはファイルの続き（記号表など）
   が見えているので手で 0 にし、その先の丸ごとのページは匿名の `mmap`（0 で埋まっている）にします。

`qemu-riscv64 -strace` で、ローダが出すシステムコールが全部見えます（`adt` の場合）。

```
openat(AT_FDCWD,"<dir>/libintstack.so",O_RDONLY|O_CLOEXEC) = 3
pread64(3,0x00002aaaab2aeed0,1024,0) = 1024
mmap(NULL,8192,PROT_NONE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0) = 0x00002aaaab2b9000
mmap(0x00002aaaab2b9000,952,PROT_EXEC|PROT_READ,MAP_PRIVATE|MAP_FIXED,3,0) = 0x00002aaaab2b9000
mmap(0x00002aaaab2ba000,1232,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_FIXED,3,0x1000) = 0x00002aaaab2ba000
close(3) = 0
openat(AT_FDCWD,"<dir>/libintqueue.so",O_RDONLY|O_CLOEXEC) = 3
pread64(3,0x00002aaaab2aeed0,1024,0) = 1024
mmap(NULL,8192,PROT_NONE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0) = 0x00002aaaab2bb000
mmap(0x00002aaaab2bb000,904,PROT_EXEC|PROT_READ,MAP_PRIVATE|MAP_FIXED,3,0) = 0x00002aaaab2bb000
mmap(0x00002aaaab2bc000,1184,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_FIXED,3,0x1000) = 0x00002aaaab2bc000
close(3) = 0
openat(AT_FDCWD,"<dir>/libsablert.so",O_RDONLY|O_CLOEXEC) = 3
pread64(3,0x00002aaaab2aeed0,1024,0) = 1024
mmap(NULL,20480,PROT_NONE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0) = 0x00002aaaab2bd000
mmap(0x00002aaaab2bd000,4274,PROT_EXEC|PROT_READ,MAP_PRIVATE|MAP_FIXED,3,0) = 0x00002aaaab2bd000
mmap(0x00002aaaab2bf000,440,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_FIXED,3,0x2000) = 0x00002aaaab2bf000
mmap(0x00002aaaab2c0000,4576,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0) = 0x00002aaaab2c0000
close(3) = 0
brk(NULL) = 0x0000000000012000
read(0,0xab2c01e0,4096) = 27
...
```

- ユニットのライブラリは RW セグメントが 1 ページに収まり、`.bss` もそのページの中なので、手で 0 に
  するだけです。
- `libsablert.so` は `.bss` が 8 KiB を超える（入出力のバッファ 2 つ）ので、最後に匿名の `mmap` が 1 つ
  あります。その RW セグメントはファイルの `0x2000` から写していて、`p_offset` と `p_vaddr` の
  ページ内のずれが同じであることが効いています。
- `brk(NULL)` からはもうプログラム（`__rt_init`）です。ブレークは実行ファイルの直後 `0x12000` で、
  共有ライブラリは qemu が選んだ高い番地にあるので、ヒープの伸びる先とぶつかりません。

### 4. 再配置

全てのオブジェクトの `DT_RELA` と `DT_JMPREL` の表を、1 項目ずつ処理します（`relocate`）。

| 種類 | 番号 | 書く値 |
|---|---|---|
| `R_RISCV_RELATIVE` | 3 | 基準 + 加数 |
| `R_RISCV_64` | 2 | 記号の番地 + 加数 |
| `R_RISCV_JUMP_SLOT` | 5 | 記号の番地 + 加数 |

記号の番地は `lookup` が、**表の順に**（実行ファイル、それから読み込んだ順）各オブジェクトの `DT_HASH` を
引いて、最初に**定義している**ものを返します（§6）。どこにもなければ `undefined symbol` です。
遅延束縛はしないので、ここで全ての GOT の欄が埋まります。

### 5. プログラムへ

`sp` を入口のときの値に戻し、`a0 = 0`（ELF の約束で「`atexit` に登録する関数はない」）にして
`AT_ENTRY` に飛びます。プログラムから見ると、カーネルから直接起動されたのと同じスタックです。

```
start_program:
    la t0, at_entry
    ld t0, 0(t0)
    la t1, entry_sp
    ld sp, 0(t1)
    li a0, 0
    li ra, 0
    jalr zero, 0(t0)
```

### 誤り

誤りは標準エラーに `ld-sable: ` で始まる 1 行を `write` 1 回で書き、`exit_group(127)` で終わります
（127 はシェルが「コマンドが見つからない」に使う値で、glibc の `ld.so` も同じ）。

```
$ rm libans.so; qemu-riscv64 ./main; echo $?
ld-sable: cannot open libans.so
127
$ echo hello > libans.so; qemu-riscv64 ./main; echo $?
ld-sable: libans.so: not a RISC-V shared object
127
$ python3 -m sable.asm --shared lib3.s -o libans.so      # answer のない版
$ qemu-riscv64 ./main; echo $?
ld-sable: undefined symbol: answer
127
```

---

## 8. 静的リンクとの関係、ランタイムの分割

動的リンクのためにランタイムを 2 つに分けました（[9章 §5](09-emit.md)）。入口の `_start` は実行ファイルに
なければならない（`AT_ENTRY` は実行ファイルの中を指す）ので `crt0.s` に、残りは `rt.s`（`libsablert.so`）に
置き、ヒープの初期化（`brk(0)`）は `__rt_init` という関数にして `_start` から呼びます。

```
_start:
    call __rt_init              # the heap starts at the break
    call sable_main
    li a0, 0
    j __rt_exit
```

静的リンクでも同じ 2 つのファイルを使います（`link_own` は プログラム、`crt0.s`、`rt.s` の 3 つの
オブジェクトをリンクする）。動的リンクでは同じ `crt0.s` の `call __rt_init` と `j __rt_exit` が
PLT を通るようになるだけです。

`compiler.shared_runtime` は `libsablert.so` と `ld-sable.so` を 1 プロセスに 1 度だけリンクして
取っておきます。テストで全ての例題を動的にリンクしても、ランタイムのリンクは 1 回です。

---

## 9. テスト — `tests/test_dynlink.py`

| テスト | 確かめること |
|---|---|
| `test_example_dynamic_same_as_static` | `examples/*.pas` の全てが、静的と動的で同じ出力・終了コード（期待値とも一致） |
| `test_units_example_dynamic_same_as_static` | `examples/units/` のプログラムが、静的と動的で同じ |
| `test_readelf_reads_every_file_without_warnings` | 実行ファイル、ユニットの `.so`、`libsablert.so`、`ld-sable.so` を `readelf -h -l -S -d -r --dyn-syms -s -W` が警告なしに読む |
| `test_executable_shape` | プログラムヘッダの並びと `.dynamic` の全ての項目 |
| `test_loader_has_no_relocations` | `ld-sable.so` に再配置がない |
| `test_objdump_disassembles_and_names_the_plt_stubs` | GNU `objdump -d` が読み、スタブに正しい `sym@plt` の名前が付く |
| `test_got_plt_abs64_and_relative` | 手書きの例で、PLT、GOT、`R_RISCV_64`（別ファイルの記号への `.dword`）、`R_RISCV_RELATIVE` |
| `test_la_of_another_files_symbol_becomes_a_load` | `la` の 2 つめが `ld t0, lo(t0)` になる |
| `test_rebuilding_the_library_changes_the_behaviour` | `.so` を作り直すと、リンクし直していない実行ファイルの動作が変わる |
| `test_loader_cannot_open` など 3 つ | 誤りの 1 行と終了コード 127 |
| `test_runpath_origin_and_rpath` | `$ORIGIN/..` と、別のディレクトリから相対パスで起動したときの `$ORIGIN` |
| `test_make_path` | ローダの `make_path` だけを `ldsable.s` から切り出して呼び、作るパスを確かめる（`/` の直下の実行ファイルの `$ORIGIN`、空の項目、`:` など） |
| `test_loader_reads_a_library_from_gnu_ld` | GNU ld の作った `.so` をローダが読める |
| `test_link_errors`、`test_elf_hash`、`test_cli` | リンクの誤り、ハッシュ関数、コマンドライン |

---

## 10. まとめ

- 別のファイルにある記号への参照だけを、リンカが表（PLT、GOT）経由に直す。コンパイラの出力は変えない。
- `call` は PLT のスタブ（`auipc t3`、`ld t3`、`jalr t1, t3`、`nop`）へ。`la` は `addi` を `ld` に替えて
  GOT の欄を読む。変数の写しを作るコピー再配置は要らない。
- 共有ライブラリの中の参照は自分に解決する（`-Bsymbolic`）。`.dword` は `R_RISCV_64` か
  `R_RISCV_RELATIVE` になり、書けるのは `.data` の中だけ。
- ローダは再配置を持たない手書きのアセンブリ。補助ベクトルを読み、`DT_NEEDED` を要求した側の
  `DT_RUNPATH` で幅優先に探し、予約してから `MAP_FIXED` で写し、`DT_HASH` で記号を引いて全ての欄を
  埋め、元の `sp` で `AT_ENTRY` へ飛ぶ。
- 全ての例題が静的と動的で同じ出力になり、GNU の `readelf` と `objdump` がそのまま読める。

---

[← 14. ユニット](14-units.md) ／ [目次](index.md) ／ [16. 性質に基づく試験 →](16-props.md)
