# 3. アセンブラ、リンカ、ドライバ — `lib/asm/` と `bin/`

この章は、SableOCaml の後ろ半分を説明します。バックエンド（[2章](02-ir-back.md)）が出したアセンブリの
文字列を、ELF ファイルにして（qemu で）動かすまでです。RISC-V のほか、AArch64 と x86-64 のアセンブラも
ここにあります（§4.1）。

| ファイル | 中身 |
|---|---|
| `lib/asm/isa.ml` | 6 つの命令形式の符号化、命令の表、`li` の展開、`auipc` の組の分け方 |
| `lib/asm/decode.ml` | 逆向き：32 ビットの語から命令へ。小さな RV64 のモデル（テスト用） |
| `lib/asm/assembler.ml` | 2 パスのアセンブラ。テキストから再配置可能なオブジェクト（`obj`）へ |
| `lib/asm/twopass.ml` | AArch64 と x86-64 のアセンブラ：読み込み、マクロ、ジャンプの緩和、符号化 |
| `lib/asm/a64.ml`, `x64.ml` | AArch64 と x86-64 の命令の符号化（表）。`insn.ml` は両方が返す命令の型と即値 |
| `lib/asm/linker.ml` | 機械の表、配置（`place`）、記号、再配置（`patch`）、静的な ELF の書き出し |
| `lib/asm/dynamic.ml` | 動的リンク：`-shared` の ET_DYN、動的な実行形式、GOT/PLT、`.dynamic`、SysV ハッシュ |
| `lib/asm/elfbuf.ml`, `elfread.ml` | ELF を書くためのバイト列、読むための小さな解析器 |
| `lib/asm/toolchain.ml` | ランタイムのオブジェクト、静的・動的リンクの手順、qemu での実行 |
| `lib/asm/runtime_files.ml` | **生成物**。`runtime/*.s` を OCaml の文字列にしたもの（dune の規則） |
| `bin/sablec.ml` | コンパイラのコマンドライン |
| `bin/sableas.ml` | アセンブラとリンカだけのコマンド（`python3 -m sable.asm` と同じ引数（`--target` も）、同じ誤りの文と終了コード） |
| `lib/asm/pyargparse.ml` | Python 3.13 の `argparse` の写し（`sablec` と `sableas` のコマンド行） |

元にしたのは Python の Sable の `sable/asm/`（`isa.py`, `assembler.py`, `linker.py`, `dynamic.py`）と
`sable/__main__.py`, `sable/compiler.py` です。設計は Sable の
[13章](../../Sable/doc/13-asm.md)と[付録 B](../../Sable/doc/B-units-dynlink.md)のとおりなので、ここでは
**OCaml に移すときに決めたこと**と、**Python と同じ結果にするために気をつけたこと**を中心に書きます
（今はバイト単位で同じです。試験が求めるのは振る舞いの一致です）。

---

## 1. 目標：Python と同じように動くファイル

この部分の正しさの基準は、同じ `.s` から Python と**同じように動く**ファイルを書くことです。
実行形式だけでなく、共有ライブラリ、動的ローダ `ld-sable.so` も含みます。試験はバイト列の一致を
求めませんが、今は Python の実装の「たまたまの選択」も全て写しているので、バイト列まで同じです。写した選択は、たとえば次のようなものです。

- 記号表（`.symtab`）の並び。Python は `dict` の挿入順に記号を集め、番地で**安定に**並べ替えます。
  同じ名前の局所記号が別のオブジェクトにあれば、後のものを `名前.i` に改名します。大域記号が後から
  来たときは、前の位置のまま値だけが上書きされます。OCaml では挿入順を保つ小さな表
  `Linker.Ordered`（`Hashtbl` と、最初に来た順の鍵の並び）を作り、`List.stable_sort` で並べます。
- `.dynsym` の並び。まず未定義の記号を「再配置に初めて現れた順」に、次に（共有ライブラリなら）
  定義した大域記号を `(番地, 名前)` の順に置きます。
- `.rela.dyn` は `R_RISCV_RELATIVE` を先に、それぞれの中は番地の順（GNU ld と同じ）です。
- 使わない PLT0（遅延束縛用の 32 バイト。`ebreak` で埋める）と、`.plt` を指す `STT_SECTION` の
  局所記号。どちらも `objdump` が PLT のスタブに `<名前@plt>` を付けられるようにするためのものです。

## 2. 整数の幅

OCaml の `int` は 63 ビットです。命令の語（32 ビット）、番地、ファイルのオフセットはこれで足ります。
足りないのは `li` の値と `.dword` の数だけなので、そこだけ `Int64` を使います。

### `li` の上半分

`isa.py` の `li_sequence` は、64 ビットの値 `v` から下 12 ビット `lo`（符号付き）を除き、
`hi = sext(v - lo, 64) >> 12` を再帰で作ります。`v` が `2^63` に近く `lo` が負のとき、`v - lo` は
64 ビットで**あふれて**負になります。これは GNU as と同じ計算です（`v` が `2^63` から 2048 以内で
下 12 ビットが `0x800` 以上のとき、例えば `0x7ffffffffffff800` で、GNU も `addiw a0, zero, -1` ;
`slli a0, a0, 63` ; `addi a0, a0, -2048` と書きます。`1 << 63` と `-1 << 63` は同じ値です）。

OCaml では `Int64` の引き算がそのまま 64 ビットで折り返すので、式は Python と同じ形です。
`hi` の末尾の 0 は数えて `slli` の量に回します（`while` と `ref` ではなく末尾再帰で）。

```ocaml
let rec strip_zeros hi s = if logand hi 1L = 0L then strip_zeros (shift_right hi 1) (s + 1) else (hi, s) in
let hi, s = strip_zeros (shift_right (sub v (of_int lo)) 12) 0 in
```

もう 1 つ、GNU as は `li zero, -2147483648` に `lui zero, 0x80000` の後ろに `sext.w zero, zero` を
付けます。`zero` に書く `li` に意味はないので、これもテストから外しました。

### 数の読み方

被演算子の数は Python の `int(s, 0)` と同じに読みます（`0x` の 16 進、符号、先頭が 0 の 10 進数は誤り）。
64 ビットを超える数は 2^64 を法として折り返し（`.dword` と `li` は Python でもそうなる）、即値として
使うときは範囲の検査で誤りになるように、`int` に入らない数は `max_int` にします。

## 3. アセンブラ

`assembler.ml` は `assembler.py` を 1 行ずつ写したものです。違うのは表し方だけです。

- 節は `.text`, `.rodata`, `.data`, `.bss` の 4 つに固定なので、番号（0〜3）で持ちます。
  パス 1 は節ごとの `Buffer` に命令の大きさだけの 0 を足し、パス 2 の前に `Bytes` にして
  符号化した語を書き込みます。
- 正規表現は使いません。ラベル（`[A-Za-z_.$][\w.$]*` か数字の並びの後に `:`）、数、`off(reg)` は
  手で書いた小さな関数で読みます。正規表現のライブラリに依存しないためです。
- 数字のラベル `1:` は `.L1.k` に改名し、`1f` / `1b` をパス 1 の終わりに置き換えます。
- 命令と指令は文字列のまま照合せず、パス 1 で閉じた variant に分類します。命令は `mnemonic`
  （`Op "add"` のような `Isa` の表の命令、`Br_swapped ("bgt", "blt")` のような分岐の擬似命令、
  `Li`, `Call_` などの擬似命令、`Unknown`）で、綴りは `mnemonic_name` 1 つが返します（パス 2 の誤りの文
  `bgt t0, t1: ...` に使います）。指令は `directive`（`.dword` と `.quad` は同じ `Int 8` のように、
  同じ意味の綴りを 1 つにまとめます）。パス 1 の状態は可変の欄を持つ 1 つのレコード `state` です。
- 誤りは `Asm_error (行, 文)` で、文は Python の `AsmError` と同じです。行の中の誤りは内部の例外
  `Bad_line 文` で、行番号の分かる所で `Asm_error` にします。被演算子は
  Python と同じく**左から順に**評価します（OCaml は関数の引数を右から評価するので、`reg 0` などを
  `let` で先に束縛します。`addi t0 a0 5` は Python と同じ `not a register: t0 a0 5`）。ただし
  `ld`/`sd`/`jalr` は `off(reg)` を先に、`off(reg)` の中ではレジスタを先に読みます（以前の OCaml の
  順を保っています）。被演算子が足りなければ
  Python の `IndexError` と同じ `list index out of range`（`operand` が直接この文を出します）、`int` に入らない数は範囲の誤りの文で
  Python の値どおりに書きます（`Isa.big_shown`）。行の区切りは Python の `splitlines` と同じ
  （`\r`, `\v`, `\f`, U+2028 なども行の終わり）です。
- `.p2align`/`.align` は 0〜16、`.balign` は 65536 までの 2 の冪、`.zero` は 0 以上で `.bss` では 1 TiB、
  他の節では 256 MiB まで（Python の 13 章と同じ上限と文。以前は Python が `OverflowError`/`MemoryError`
  で、OCaml が `Division_by_zero` やメモリ不足で落ちていました）。

## 4. 静的リンカ

`linker.ml` の `place` は、節の並びと、リンカ自身が作る節の `(大きさ, 境界)` を受け取り、
節を順に置きます。節は名前の文字列ではなく閉じた variant `Linker.Section.t`（`Text`, `Dynsym`, ...。
名前は `Section.name` だけが知っています）で、並びの要素は `Place of Section.t` か `New_page`
（「ここから次のページ（同じページ内オフセット）」の印）です。番地と大きさは `Section.t` を鍵にした
`Map` に入り、`layout` は抽象型です（`addr_of`, `size_of`, `out`, `part` で読みます）。
静的リンクの並びは `[Place Text; Place Rodata; New_page; Place Data; Place Bss]` で、`.text` はファイルの `0xb0`
（番地 `0x100b0`）から始まります。動的リンクも同じ `place` を使い、並びと合成した節を変えるだけです。

`symbols` は輸出された記号と記号表を作り、`lookup` は「自分のオブジェクトのラベル、なければ
他のオブジェクトの輸出」を引き、`patch` は 1 つの参照の即値の欄だけを書き換えます。範囲を外れれば
`Link_error "... is out of reach from 0x...: ..."` です。

### 4.1 AArch64 と x86-64

Python の `twopass.py`、`a64.py`、`x64.py`（Sable [13章 §8](../../Sable/doc/13-asm.md)）を写したのが
`twopass.ml`、`a64.ml`、`x64.ml` です。命令の形の表は同じ順に並べてあり（最初に合った形を使う）、
x86-64 のジャンプの緩和も同じく GNU as（gas の `relax_segment`）の手順です。全て短い形から始め、
項目を前から順に、それまでの伸び（stretch）を足しながら見て、届かないジャンプを長くするパスを、
何も伸びなくなるまで繰り返します。境界揃えの詰め物も同じ規則（データの直後は `90` から、88 バイト
以上は飛び越すジャンプから）で、`.bss` は大きさを数えるだけで、その大きさの領域は取りません。`Twopass.assemble` は節ごとに項目（ラベル、データ、`.zero`、境界揃え、命令）を
並べ、記号表には Python と同じく節の順（`.text`、`.rodata`、`.data`、`.bss`）、その中は項目の順に
記号を入れます。誤りの文も Python のものです。

整数の幅には気をつけました。x86-64 の `movabs` と AArch64 の `mov`/ビットマスクの即値は 64 ビット
全体を使い、Python の `int` は 2⁶⁴ を超える数も読みます。`Insn.imm` は数を符号と `Int64` の大きさ
（と、64 ビットに収まらないかどうか）で持ち、`between`、`in64` で「何ビットに収まるか」を
Python の比較と同じに判定します。ビットマスクの判定は `Int64` で行います。

リンカは `Linker.machine`（`em`、番地、ページ、`.text` の最小の境界、`.text` の詰め物、各オブジェクトの
`.text` の最小の境界 `insn_align`）の表で機械の違いを吸収します。オブジェクトは `machine` を持ち（RISC-V のアセンブラは `"riscv64"`）、違う機械を
混ぜると `objects for different machines`、RISC-V 以外を動的リンクしようとすると
`dynamic linking is RISC-V only (ld-sable.so is RISC-V code)` です。再配置の種類 `Assembler.kind` に
`Pc8 | Pc32 | Jump26 | Condbr19 | Adr_page | Add_lo12` を加え、`patch` が `X64.patch`、`A64.patch` に
回します。

## 5. 動的リンク

`dynamic.ml` は付録 B §2 と Python の `dynamic.py` のとおりです。処理は 4 段です。

1. **どの参照が他のファイルへ行くか。** 番地 0 で仮に配置して `lookup` で引き、見つからない記号を
   集めます。`CALL`/`JAL` は PLT へ、`PCREL` は GOT へ、`BRANCH` は誤りです。`PCREL` の 2 語目が
   `addi` でなければ（`la` 以外の参照なら）誤りにします。実行形式では、未定義の記号は `DT_NEEDED`
   のどれかが定義していなければなりません（`read_shared` が `.so` の `.dynsym` から読みます）。
2. **大きさを決める。** `.dynsym`、`.dynstr`、`.hash`（`nbucket` は記号数以上の最小の素数）、
   `.rela.dyn`、`.rela.plt`、`.plt`、`.dynamic`、`.got` の大きさがここで決まるので、
   本当の配置ができます。実行形式は `0x10000`、共有ライブラリは 0 が基準で、プログラムヘッダは
   実行形式が 5 つ（`PT_PHDR`, `PT_INTERP`, 2 つの `PT_LOAD`, `PT_DYNAMIC`）、共有ライブラリが 3 つです。
3. **再配置。** 同じファイルの中は静的リンクと同じに埋め、共有ライブラリの中の `ABS64` には
   `R_RISCV_RELATIVE` を足します。他のファイルへの `CALL` はスタブへ、`PCREL` は `addi` を
   `ld` に書き換えて GOT の欄を指させ（`(w2 land lnot 0x707F) lor 0x3003`：opcode を LOAD、funct3 を 3 に）、
   `ABS64` には `R_RISCV_64` を出します。動的再配置は書き込める `.data` の中にしか置けません。
4. **リンカ自身の節を書く。** PLT のスタブは 16 バイトで、GNU と同じ形です。

```
auipc t3, %pcrel_hi(GOT の欄)
ld    t3, %pcrel_lo(GOT の欄)(t3)
jalr  t1, t3, 0
nop
```

遅延束縛はしないので、`DT_FLAGS = DF_BIND_NOW`, `DT_FLAGS_1 = DF_1_NOW` です。ローダは手書きの
`runtime/ldsable.s`（Sable のものをそのまま写したもの）で、SableOCaml 自身はローダを書きません。

### ランタイムを埋め込む

`runtime/` には `crt0.s`（`_start`）、`rt.s`（ランタイム、`libsablert.so` になる）、`ldsable.s`
（`ld-sable.so` になる）があります。これらはコンパイラ自身のコードではなく**目的のコード**なので、
Sable の `sable/runtime/` から写して置いています。`lib/asm/dune` の規則が、この 3 つのファイルを
OCaml の引用文字列 `{sable_runtime|...|sable_runtime}` に包んで `runtime_files.ml` を作ります。
だから `sablec` は 1 つの実行ファイルで完結し、実行時にファイルを探しません。

`Toolchain` は Python の `compiler.py` と同じ手順を持ちます。

| 関数 | すること |
|---|---|
| `link_own program` | プログラム、`crt0.s`、`rt.s` の 3 つのオブジェクトを静的にリンク |
| `link_units programs` | プログラムと各ユニット（別々のオブジェクト）、`crt0.s`、`rt.s` を静的にリンク |
| `shared_runtime name` | `libsablert.so` か `ld-sable.so`（プロセスの中で 1 回だけ作る） |
| `link_dynamic` | 実行形式の隣に `libsablert.so`、各 `lib<unit>.so`、`ld-sable.so` と実行形式を書く |
| `run_exe` | qemu で動かし、標準出力と終了コードを返す |
| `gnu_link_riscv`, `link_target` | GNU as と ld（一時ファイルは 1 つなら `prog.s`、ユニットがあれば `m<k>.s`：Python と同じ名前が実行形式の FILE 記号に残る） |

子プロセスは Python の `subprocess` と同じに扱います（シェルを通さず `Unix.create_process`）。
`run_exe` と `run_target` は子の標準エラーを捨て、60 秒で止めます（`Toolchain.Timeout`：
`sablec` はそこまでの出力の後に `sable: the program did not finish in 60 s`、終了コード 124）。
シグナルで死んだ子の終了コードは Python の `returncode` と同じく負（SIGSEGV なら -11、`sablec` の
終了コードは 245）です。GNU as/ld が失敗すると `CalledProcessError` と同じ文
（`Command '[...]' returned non-zero exit status 1.`）、見つからなければ
`[Errno 2] No such file or directory: '...'` で、どちらも終了コード 4 です。
ファイルの書き込みの失敗は `Os_error`（Python の `FileNotFoundError` などと同じ `[Errno n] ...` の文）です。

ランタイムのオブジェクトはアセンブルを 1 回だけにして取っておきます。リンカはオブジェクトを
書き換えない（各節を新しいバッファに写してから再配置する）ので、何度使っても構いません。

## 6. ドライバ `sablec`

`bin/sablec.ml` は `python3 -m sable` と同じ引数を受け付けます。

| 引数 | 意味 |
|---|---|
| `prog.pas`（または `.json` の Quad） | ソース |
| `-o out.s` | アセンブリの出力先（既定はソースの隣の `.s`） |
| `-O` / `-O0` | SSA の最適化あり（既定）／なし。同時には指定できない |
| `--target riscv64\|aarch64\|x86_64` | 出力する機械（既定は `riscv64`） |
| `--regalloc irc\|naive`, `--k N` | レジスタ割り付け。`N` は 9..25（riscv64）、9..27（aarch64）、9..14（x86_64）（外れると Python と同じ文で終了コード 2） |
| `--dump quad,ssa,opt,dessa,asm,alloc,peep,sched`, `--stats` | 各段の出力、各パスの統計（標準エラー） |
| `--interp` | Quad の解釈系で実行（ユニットは 1 つのモジュールにまとめてから） |
| `--exe FILE`, `--run` | 実行形式を書く／書いて qemu で動かす |
| `-c`, `-I DIR` | 1 ファイルだけをコンパイル、ユニットを探すディレクトリ |
| `--dynamic`, `--dynamic-linker PATH`, `-rpath DIR` | 動的リンク、`PT_INTERP`、`DT_RUNPATH` の追加 |
| `--toolchain gnu`, `--emit-quad JSON` | GNU as/ld でリンク、Quad を JSON で書く |
| `--skip PASSES`, `--list-passes` | 名前を挙げた `-O` のパスを外す、`-O` のパスを走る順に並べる（[02 章 §2.3](02-ir-back.md)） |

ユニットを使うプログラムは、使う全てのユニットと一緒にコンパイルし、ユニットごとの `.s` を
プログラムの `.s` の隣に書きます。`--exe` は静的リンク、`--dynamic` はユニットごとの共有ライブラリに
します。`-c` はファイル 1 つだけを、ランタイム抜きの `.s` にします。

ユニットの公開する記号（interface のルーチンと変数、`U$.init`）は `.globl` になります。
バックエンドの `Emit.emit_module` が `m.exports` を見て、Python の `emit_module` と同じ場所（ルーチンは
`.p2align 2` の前、変数は `.p2align` の後）に `.globl` の行を書きます。

`--viz`, `--cert`, `--verify`, `--serve` は OCaml 版にはありません（前の 3 つは Python 版と Lean の `sablec` に、
`--serve` は Python 版だけにあります。可視化と Lean の証明書は Sable の側の機能です。OCaml の `sablec.exe` は
使い方の誤りとして終了コード 2 で止めます。`--port N` は Python でも
`--serve` なしでは何もしないので、受け付けて無視します）。

**コマンド行は argparse と同じ**（`lib/asm/pyargparse.ml`。`sableas` も使います）。Python 3.13 の
`argparse` の手順をそのまま書き写しているので、受け付ける形と誤りの文（`sablec: error: ...`、
終了コード 2）が同じです：長いオプションの曖昧でない先頭部分（`--reg`, `--stat`, `-r`）、
値の付け方（`-ofoo.s`, `-o=x.s`, `--k=9`, `-rpath=DIR`）、1 文字のオプションの連結（`-cO` は `-c -O`、
`-cO0` は `-0` が余り）、`--` の後は全て位置引数、`-1` のような負の数は値、
`ambiguous option: --dyn could match --dynamic, --dynamic-linker`（Python にしかないオプションも
数に入れて）、`-O` と `-O0` の排他、`--k` の値は Python の `int()`（前後の空白、`_` の区切り、
Unicode の数字）。空の文字列の `-o ''`、`--exe ''`、`--emit-quad ''` は Python と同じく指定なしです。
`usage:` の行だけは違います（オプションの一覧が違うため）。

**パスは pathlib と同じ**：メッセージに出るソースの名前は `PurePosixPath` の正規形（`.//a.pas` は
`a.pas`）、拡張子は Python 3.13 の規則（`foo.` と `.hidden` には拡張子がなく、`foo..s`、`.hidden.s` を書く）。

ユニットをソースにしたとき（`-c` なしでも）は、そのユニットだけをコンパイルします（使うユニットの
`.s` は書かず、`--dump`、`--stats`、`--emit-quad` にも入れません）。

**Python が捕まえない例外**（書けない `-o`、ディレクトリへの `--exe` など）は、Python では
トレースバックと終了コード 1 です。`sablec` はトレースバックの最後の行（`PermissionError: [Errno 13]
Permission denied: 'x.s'` など）だけを書いて終了コード 1 にします。

`--dynamic` で `Sablert` という名前のユニットは `libsablert.so`（ランタイム）とぶつかるので、
Python も OCaml も `sable: unit Sablert would be libsablert.so, the run-time library: rename the unit`
（終了コード 4）にします。

## 7. テスト

| テスト | 何を確かめるか |
|---|---|
| `test/asm/test_asm.ml` | QCheck の性質（下） |
| `test/asm/test_dynrun.ml` | ランダムな共有ライブラリ群を qemu で動かす。ローダの誤り |
| `test/asm/test_asm_targets.ml` | AArch64 と x86-64：ランタイムと乱数の命令列（ラベル・`.zero`・`.p2align` を挟む）を GNU as/ld と比べる、ジャンプの緩和の境目、レビューで見つかった入力（境界揃えを挟む緩和、詰め物、奇数の大きさのオブジェクト、1 TiB の `.bss`、拒むべき AArch64 の命令）、リンカが断るもの |
| `test/e2e/test_e2e.ml` | 全ての例題を `sablec` で全ての構成でコンパイルし、qemu で動かす |
| `test/e2e/test_interop.ml` | Python の作った `.so` と OCaml の作った実行形式を混ぜて動かす |
| `test/identity/compare.sh` | Python と振る舞いを比べる。バイト列の違いは数えるだけ（開発用。dune のテストではない） |
| `test/identity/driver.sh` | ドライバ、`--interp`、`--run`、誤りの文と終了コード、`sableas` の振る舞いの比較（`compare.sh` の最後に動く） |

### 性質テスト（QCheck）

- **`li_sequence` は値を作る。** 境界の値、乱数の 64 ビット値、`a << s` の形の値について、
  `Decode.run_words` が語の列を小さな RV64 のモデルで実行し、レジスタの値が元の値と等しいことを
  見ます（5000 個）。アセンブラの `li` が `li_sequence` と同じ語を書くことも確かめます。
- **符号化と復号は逆。** あらゆる形式の乱数の命令について `decode (encode i) = Some i`（20000 個）と、
  命令の文字列をアセンブルすると `encode i` になること。
- **GNU as と同じ `.text`。** ランダムなプログラム（ブロックごとのラベル、分岐、`j`, `jal`, `call`,
  `tail`, `lla`, 擬似命令、`li`）を GNU `as -march=rv64im -mno-relax` と `ld --no-relax`、
  SableOCaml でそれぞれアセンブル・リンクし、`.text` をバイト単位で比べます（100 個、1 つが数百命令）。
  GNU の binutils がなければ飛ばします。
- **静的リンカの不変条件。** 1〜5 個のオブジェクトからなるランダムなプログラム（オブジェクトをまたぐ
  `call`、`la` で `.data`/`.rodata`/`.bss` を指す、`.dword` で番地を持つ、ランダムな `.p2align`）を
  リンクし、ELF を読み直して次を確かめます：各 `PT_LOAD` のオフセットと番地がページを法として等しい、
  RX と RW が同じページを共有しない、全ての節が自分の権限のセグメントの中にある、全ての参照
  （分岐、`jal`、`auipc` の組、`.dword`）が目的の記号の番地を指す、`.rodata` の記号の所に
  その中身がある、入口が `_start`。
- **動的リンカの不変条件。** ランダムな共有ライブラリの列について、`JUMP_SLOT` が全て `.got` の中で
  未定義の記号を指す、`.rela.dyn` が `RELATIVE`（記号なし）か `R_RISCV_64`（記号あり）だけ、
  `.hash` で全ての動的記号が引ける、定義した大域記号が全て `.dynsym` にある。
- **ローダは全ての `JUMP_SLOT` を解決する**（`test_dynrun.ml`）。1〜6 個の共有ライブラリが、前の
  ライブラリの関数を PLT 経由で呼び、変数を GOT 経由で読み、関数の番地を `.data` に持って
  （`R_RISCV_64`）間接に呼び、自分の番地も持つ（`R_RISCV_RELATIVE`）ランダムなプログラムを作ります。
  実行形式は直接呼ぶライブラリだけを `DT_NEEDED` に書くので、残りはライブラリ自身の `DT_NEEDED` を
  ローダが幅優先にたどって読みます。同じ計算を OCaml のモデルでもして、実行形式は答えが一致したときだけ
  終了コード 0 で終わります。

### 端から端まで

`test_e2e` は例題（`examples/*.pas` と `examples/units/` のプログラム）ごとに、次の 7 つの構成で
コンパイルして動かし、`.out` と `.code` に一致することを見ます。

| 構成 | 引数 |
|---|---|
| O | `-O`（K=25） |
| O0 | `-O0` |
| K9 | `--k 9` |
| naive | `-O0 --regalloc naive` |
| interp | `--interp` |
| dyn-O | `-O --dynamic` |
| dyn-K9 | `--k 9 --dynamic` |

`examples/units/flat/` の、同じプログラムを 1 つのファイルに書いた版も（`-O`、`--interp`、`-O --dynamic` で）
ユニット版と同じ出力になることを確かめます。さらに付録 B §2.6 の 2 つを確かめます。共有ライブラリを作り直すと（interface が同じなら）実行形式を
リンクし直さずに新しい動作になること、`readelf -h -l -S -d -r --dyn-syms -s` が全てのファイルを警告なしに
読めること。ジョブは `fork` で CPU の数だけ並べて動かします。
AArch64 と x86-64 の 5 つの構成（`--target` 付きの `-O`、`-O0`、`--k 9`、`-O0` と `-O` の naive）も
同じジョブとして動かします（[4 章](04-targets.md)）。

### Python との比較

`test/identity/compare.sh` は、全ての例題と 4 つの構成（`-O`, `-O0`, `--k 9`, naive）について、
Python と SableOCaml で静的な実行形式と動的な実行形式（隣に全ての `.so` を書く）を作って qemu で動かし、
4 つとも期待どおりの標準出力と終了コード（`.out` と `.code`）になることを見ます。アセンブラだけ
（`sableas` と `python3 -m sable.asm`）で Python の `.s` から作った実行形式も動かします。
移植は Python と別の命令を選んでもよいので、`.s`・実行形式・`.so`（`--shared` の `rt.s` と `ldsable.s` も）の
バイト列は情報として比べるだけで、違うファイルの数を最後に表示し、失敗にはしません
（今は 3 つの機械を合わせた 5489 個のファイルが全てバイト単位で同じです。実行して比べたのは 3414 回です）。
最後に `test/identity/driver.sh` が、ドライバーの振る舞い（エラーメッセージ・終了コード・`--interp`・`--run`）を
512 通りの呼び出しで比べ、これも全て一致しています。書き出したファイルと、`--dump` の出力、成功したときの
`--stats` は、同じ理由で数えるだけです。
AArch64 と x86-64 の比較は [4 章](04-targets.md) にあります。

`test/identity/driver.sh`（`compare.sh` が最後に呼びます。`IDENTITY_NO_DRIVER=1` で飛ばせます）は、
同じディレクトリの写しで両方を（同じパスで順に）動かし、標準出力、標準エラー、終了コードを比べます
（トレースバックと argparse の usage は最後の行だけ。書かれたファイルとダンプ・統計は数えるだけですが、
`--emit-quad` の Quad JSON は前半の出力でアセンブリではないので、JSON の値として同じでなければ失敗です）。比べるのは、
ユニットをソースにしたとき（`--dump`、`--stats`、`--emit-quad` 付き）、`-c`、全ての例題の
`--emit-quad` の JSON（値として）と `--interp`（出力と終了コード。`test/identity/cases/` の深い再帰、
スタックあふれ、燃料切れ、入力の尽きた `Read`）、Quad JSON を読み直しての `--interp` と `--dump`、
RISC-V の `--dump` と `--stats`（4 つの構成）、`--toolchain gnu` の実行形式、3 つの機械での `--run`
（終了コード、SIGSEGV の 245、入力、ユニット、`--dynamic`）、`Sablert` という名のユニット、約 90 の
誤った・変わったコマンド行とファイル（argparse の形、存在しない・書けないファイル、
4300 桁を越える整数リテラル）、`sableas` に与える壊れたアセンブリ（足りないオペランド、
64 ビットを越える数、`.align`・`.zero` の不正な値、UTF-8 でないファイル）とコマンド行です。
値が要点の場合（手で書いた Quad JSON の即値やオフセット、`hugeoffset.pas` と `remat.pas` の AArch64・x86-64、
ファズのリグレッション）は `--run`（Quad JSON は `--interp` も）を並べ、値が違えば失敗するようにしています。
`sableas` が受け付ける再現例（x7〜x11、a6・a7、a8、aok、xok）は、`_start` を `body` と呼び替え、
それを呼んで、戻ったときのレジスタ（rax〜rdi、x0〜x3）を書き出し rax・x0 を終了コードにする枠と
一緒に両方のアセンブラでリンクして、実行して比べます（`asmrun`）。
全部で 512 件です。`IDENTITY_SLOW=1` で `--run` の 60 秒の打ち切りも比べます。

`test_interop` は、Python が作った `libsablert.so` と `ld-sable.so`（ユニットがあれば `lib<unit>.so` も）を
OCaml が作った実行形式の隣に置いて動かし、その逆もします。

---

[← 2. Quad IR と中間・後半部](02-ir-back.md) ／ [目次](index.md) ／ [4. 3 つの機械 →](04-targets.md)
