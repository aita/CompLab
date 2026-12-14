# 付録 B. ユニット（ソースの分割）と動的リンクの仕様

Sable（Python）と SableOCaml（OCaml）は、どちらもこの付録のとおりに実装します。2 つの実装が
**同じファイルを読み書きできる**ことも目標にします。片方が作った `.so` を、もう片方が作った実行形式から
読み込めます。名前の付け方、ELF の形、ローダの探し方は、ここに書いたものが全てです。

---

## 1. ユニット

### 1.1 構文

Turbo Pascal のユニットに合わせます。

```pascal
unit Stack;                       { ファイル名は stack.pas（ユニット名を小文字にしたもの） }

interface
uses Common;                      { 任意。interface の直後に 1 つだけ }

const Max = 100;
type  Item = Integer;
var   Depth: Integer;             { 公開する変数 }
procedure Push(x: Item);
function  Pop: Item;

implementation

var store: array[1..Max] of Item; { 非公開 }

procedure Push(x: Item);          { 見出しは interface と字句まで同じ引数・結果型で繰り返す }
begin
  Depth := Depth + 1; store[Depth] := x
end;

function Pop: Item;
begin
  Pop := store[Depth]; Depth := Depth - 1
end;

begin                             { 任意：初期化部 }
  Depth := 0
end.
```

```pascal
program Main;
uses Stack;                       { program 見出しの直後に 1 つだけ }
begin
  Push(3); WriteLn(Pop, ' ', Stack.Depth)
end.
```

文法の追加（付録 A の文法に対して）：

```
compUnit    = program | unit .
program     = "program" ident ";" [ usesClause ] block "." .
unit        = "unit" ident ";"
              "interface" [ usesClause ] { constDecl | typeDecl | varDecl | heading ";" }
              "implementation" { decl }
              ( "begin" stmtSeq "end" | "end" ) "." .
usesClause  = "uses" ident { "," ident } ";" .
heading     = ( "procedure" ident [ params ] | "function" ident [ params ] ":" typeRef ) .
```

`unit`、`interface`、`implementation`、`uses` は予約語になります。

### 1.2 名前の解決

- `uses A, B` は、A と B の **interface** の名前を、その順に、組み込みの名前の内側・自分の宣言の外側の
  有効範囲として見せます。後に書いたユニットの名前が先のものを隠します（TP と同じ）。
- `A.x` のように**ユニット名で修飾**しても書けます。ユニット名は、その有効範囲で他の名前に隠されて
  いなければ修飾子として読みます（`designator` の先頭の名前がユニット名なら、`.ident` までを 1 つの
  名前として扱う）。型の位置でも `A.T`、`^A.T` と書けます。`A.x` で見えるのは A の interface が
  自分で宣言した名前だけです。見つからなければ `'A.x' is not declared`。
- ユニット名は、それを `uses` する側の有効範囲にだけあります。ユニット U の中で自分の名前で修飾する
  こと（`U.x`）はできません。ユニット名だけを値として使えば `unit 'A' used as a value`。
- 同じユニットを `uses` に 2 度書けば `'A' is already declared in this scope`。
- ユニットの interface から見えるのは、そのユニットの interface の宣言と、interface の `uses` で
  見えるものだけです。implementation の宣言は外から見えません。`uses` は推移しません（B が A を
  使っていても、B を使う側に A の名前は見えません）。
- interface の手続き・関数は、implementation に本体がなければ誤りです
  （`'Push' is declared in the interface but not implemented`）。本体の見出しは interface の見出しと、
  引数の名前・渡し方・型の名前・結果の型まで同じでなければなりません
  （`'Push' does not match its heading in the interface`）。
- 型の同一性は名前によるので、ユニット `A` の型 `T` は、どのユニットから見ても同じ 1 つの型です
  （1 回のコンパイルの中で、同じユニットの interface は 1 回だけ読む）。
- 循環する `uses`（A が B を、B が A を使う。間接も含む）は誤りです
  （`circular unit reference: A -> B -> A`）。

### 1.3 ユニットの探し方

`uses Stack` は `stack.pas` を、(1) 使う側のソースと同じディレクトリ、(2) `-I DIR` で与えた順の
ディレクトリ、の順に探します。見つからなければ `unit 'Stack' not found`。ファイルの中の `unit` の名前が
違えば `stack.pas declares unit 'Foo', not 'Stack'`、ユニットでなくプログラムなら
`stack.pas is a program, not unit 'Stack'`。この 3 つと循環の誤りの位置は、`uses` 節のその名前
（それを書いたファイルの中）です。

### 1.4 分割コンパイル

ユニットごとに**別のアセンブリ（.s）**を作ります。使う側をコンパイルするときは、使われるユニットの
ソースの interface 部だけを構文解析・意味解析します（.tpu のような中間ファイルは作らない。interface の
意味解析だけで、使う側に必要な情報——型、定数の値、変数とルーチンのラベル、引数の型と渡し方——が
全て決まります）。

```
sable -c stack.pas -o stack.s     # ユニット 1 つだけ
sable main.pas --exe main         # main と、使う全てのユニットをコンパイルして静的リンク
sable main.pas --exe main --dynamic   # ユニットごとの共有ライブラリにして動的リンク（§2）
```

`-c` はプログラムにも使えます（プログラムのモジュールだけを、ランタイムなしで出す）。入力が
ユニットなら、`-c` がなくても `-c` と同じに、そのユニットの `.s` だけを書きます。ユニットを `--run`・
`--exe`・`--interp` に渡すのは誤りです。

### 1.5 ラベルと公開

ユニット `U`（`unit` の見出しに宣言したとおりの綴り）の中のラベルは全て `U$` で始めます。主プログラムの
ラベルは今のまま（`P.`、`G.`、`C.`、`S.`、`sable_main`）です。`$` は Pascal の識別子に現れないので
衝突しません。

| もの | 主プログラム | ユニット `U` |
|---|---|---|
| 最上位のルーチン `R` | `P.R` | `U$R` |
| 入れ子のルーチン `R` の中の `Q` | `P.R.Q` | `U$R.Q` |
| 大域変数 `x` | `G.x` | `U$x` |
| 型付き定数 `k`（最上位 / `R` の中 / `R` の中の `Q` の中） | `C.k` / `C.R.k` / `C.R.Q.k` | `U$.C.k` / `U$.C.R.k` / `U$.C.R.Q.k` |
| 文字列定数 | `S.n` | `U$S.n` |
| 初期化 | — | `U$.init` |
| 初期化済みの印（1 バイト） | — | `U$.inited` |

- ルーチンの名前は**宣言の綴りどおり**（interface にあるものは interface の見出しの綴り）、変数と
  型付き定数の名前は**小文字**です（主プログラムの `G.x`、`C.k` と同じ）。例：ユニット `Stack` の手続き
  `Push` は `Stack$Push`、変数 `Depth` は `Stack$depth`。
- `U$.` で始まる名前は、コンパイラが作る名前のためにとっておきます（`U$.init`、`U$.inited`、
  `U$.C.`）。ルーチンと変数のラベルは `$` の直後が識別子なので、`.` では始まらず、これらとぶつかりません
  （変数 `init` は `U$init` で、`U$.init` とは別）。
- 型付き定数は `U$.C.` の後に、持ち主のルーチンの道筋と `.`（最上位なら何もなし）、名前が続きます。
  主プログラムの `C.` の形と同じです。最上位の `k` は `U$.C.k`、ルーチン `R` の中の `k` は `U$.C.R.k`
  です。最上位のルーチン `C` の中の入れ子のルーチン `k`（`U$C.k`）とは重なりません。
- `.globl` で公開するのは、interface のルーチン・interface の変数（interface の型付き定数を含む）・
  `U$.init` だけです。それ以外（implementation の宣言、文字列、`U$.inited`）はオブジェクトに局所で、
  別のオブジェクトに同じ名前があっても衝突しません。
- ユニットの大域変数は常にメモリ（`.data`/`.bss`）に置きます（他のオブジェクトから番地で読まれる
  かもしれないので、レジスタには載せません）。
- ユニットの最上位ルーチンは、主プログラムの最上位ルーチンと同じく静的リンクを取りません。

### 1.6 初期化の順序

`U$.init` は初期化部がなくても必ず作り、こう動きます（コンパイラが Quad で生成する）：

```
if U$.inited <> 0 then return;  U$.inited := 1;
U が uses する各ユニット V について、書いた順に V$.init を呼ぶ;
U の初期化部（なければ何もしない）
```

`sable_main` は、主プログラムが `uses` する各ユニットの `V$.init` を書いた順に呼んでから本体を始めます。
こうすると、全体を知らなくても、各ユニットは自分が使うものを先に初期化でき、ダイヤモンド型の依存でも
1 回しか走りません（TP と同じ「深さ優先、使う側より先」の順になる）。

---

## 2. 動的リンク

`--dynamic` を付けると、ランタイムと各ユニットが共有ライブラリになり、実行形式は起動時に自前の動的
ローダ `ld-sable.so` で読み込まれます。glibc は使いません。

### 2.1 ファイル

| ファイル | 中身 |
|---|---|
| `crt0.s` | `_start` だけ。`__rt_init` を呼び、`sable_main` を呼び、`__rt_exit(0)` に飛ぶ |
| `rt.s` | ランタイムの本体。ヒープの初期化は `__rt_init`（`brk(0)` で始点を決める）に移す |
| `libsablert.so` | `rt.s` から作る共有ライブラリ |
| `lib<unit>.so` | ユニット 1 つ（`<unit>` はユニット名を小文字にしたもの）。例：`libstack.so` |
| `ld-sable.so` | 動的ローダ（§2.5）。手書きのアセンブリ `ldsable.s` から作る |

静的リンクも同じ分け方で、`crt0.s`＋プログラム＋ユニット＋`rt.s` を 1 つの実行形式にします
（今の「`rt.s` の先頭に `_start`」が `crt0.s` に分かれ、`brk(0)` の 7 命令が `__rt_init` に移って
`call __rt_init` になるだけで、他の命令は変わりません）。GNU の `as` には `crt0.s` と `rt.s` をこの順に
連結して渡します。

### 2.2 実行形式（`ET_EXEC`）

- 番地は今の静的リンクと同じく `0x10000` から。プログラムヘッダは順に
  `PT_PHDR`、`PT_INTERP`、`PT_LOAD`（RX：ヘッダ、`.interp`、`.dynsym`、`.dynstr`、`.hash`、`.rela.dyn`、
  `.rela.plt`、`.plt`、`.text`、`.rodata`）、`PT_LOAD`（RW、次のページから：`.dynamic`、`.got`、`.data`、
  `.bss`）、`PT_DYNAMIC`。
- `PT_INTERP` はローダの絶対パス。リンカ（`python3 -m sable.asm --dynamic`）の既定は
  `/usr/lib/sable/ld-sable.so`、`--dynamic-linker PATH` で変えます。コンパイラの `--dynamic` は、
  `--dynamic-linker` がなければ `ld-sable.so` を実行形式と同じディレクトリに書き、その絶対パスを
  `PT_INTERP` にします（何もインストールせずに `--run` で動かすため。テストもこの形）。
- `DT_NEEDED`：使う各ユニットの `lib<unit>.so`（`uses` に書いた順）、最後に `libsablert.so`。
- `DT_RUNPATH`：`:` 区切りのディレクトリの並び。`$ORIGIN` は、その `DT_RUNPATH` を持つファイルの
  あるディレクトリに置き換えます（実行形式なら実行形式のディレクトリで、`AT_EXECFN` の最後の `/` より前。
  `/` がなければ `.`。相対パスはカレントディレクトリから）。空の要素は `.` です。
  既定は `$ORIGIN`（共有ライブラリは実行形式と同じディレクトリに置く）。`-rpath DIR` で後ろに足せます。
  共有ライブラリにも同じ `DT_RUNPATH` を付けます（自分の `DT_NEEDED` を探すのに使われる）。
- 実行形式の `.dynsym` に載せるのは、参照する未定義の記号だけです（実行形式は何も公開しない）。
- 実行形式自身は位置独立でなくてよく、自分の中への参照は今と同じく PC 相対で解決済みです。

### 2.3 共有ライブラリ（`ET_DYN`）

- 番地 0 を基準にリンクし、ローダが任意のページ境界に置きます。セグメントの並びは実行形式と同じで
  `PT_INTERP` と `PT_PHDR` がないだけです。
- `.dynsym` に載せるのは `.globl` の記号（定義したもの）と、未定義の参照先です。
- 共有ライブラリは未定義の記号を残してよく（リンク時に誤りにしない）、ローダが探します。実行形式は、
  リンクに渡した共有ライブラリのどれかが定義していない記号を参照すれば誤り（`undefined symbol x`）です。
- 共有ライブラリの中の、自分の中で定義した記号への参照は、公開記号でも**リンク時に自分自身に**
  解決します（`-Bsymbolic` と同じ。外から差し替えられない）。

### 2.4 リンカの変換と動的再配置

コンパイラの出力（.s）は動的リンクでも**変えません**。リンカが、他のファイルにある記号への参照を
次のように直します。

| 参照の種類（付録の `Reloc`） | 相手が別のファイル | 結果 |
|---|---|---|
| `CALL`（`auipc ra`+`jalr`）、`JAL` | ルーチン | 自分の `.plt` のスタブへ。スタブは GOT の欄から飛ぶ |
| `PCREL`（`auipc rd`+`addi rd, rd, lo`） | 変数・ルーチンの番地 | `auipc rd`+**`ld rd, lo(rd)`** に書き換え、GOT の欄を読む |
| `ABS64`（`.dword sym`） | どれでも | `R_RISCV_64` 動的再配置 |
| `ABS64` | 自分の中（共有ライブラリのとき） | `R_RISCV_RELATIVE` 動的再配置 |
| `BRANCH` | — | 誤り（`branch to symbol in another object: x`） |

`PCREL` の 2 つめの命令が `addi` でないもの（`ld rd, %lo(x)(rd)` のように直接読み書きするもの）が
別ファイルの記号を指していたら誤りです。Sable のコンパイラは `la` しか出さないので起きません。

動的再配置を置けるのは `.data` の中だけです（§2.5 の 5 のとおり、ローダは RX の部分に書かない）。
`.rodata` や `.text` の `.dword` が動的再配置を要する（共有ライブラリの中の `.dword`、または別ファイルの
記号を指す `.dword`）ならリンクの誤りです。コンパイラは `.dword` に記号を書かないので起きません。

PLT のスタブ（16 バイト、GNU と同じ形。`t2` は静的リンクに使うので触らない）：

```
auipc t3, %pcrel_hi(GOT の欄)
ld    t3, %pcrel_lo(GOT の欄)(t3)
jalr  t1, t3, 0
nop
```

`.plt` の先頭 32 バイトは使いません（GNU ld が遅延束縛の PLT0 を置く場所で、`ebreak` を 8 つ置く）。
GNU の `objdump` は 1 つめのスタブが `.plt`＋32 にあるものとして `sym@plt` の名前を付けるので、
この 32 バイトがないと名前が 2 つずれます。スタブが 1 つもなければ `.plt` は空（0 バイト）です。

GOT の欄は 8 バイトで、関数の欄は `.rela.plt` の `R_RISCV_JUMP_SLOT`、番地の欄は `.rela.dyn` の
`R_RISCV_64`（相手の記号、加数 0）で埋めます。`.got` には予約の欄がなく、先に PLT のスタブの順に関数の
欄、次に番地の欄を並べます。初めの中身は 0 です。**遅延束縛はしません**（`DT_FLAGS` に `DF_BIND_NOW`、
`DT_FLAGS_1` に `DF_1_NOW`）。

`.dynamic` に置く項目：`DT_NEEDED`…、`DT_RUNPATH`、`DT_HASH`、`DT_STRTAB`、`DT_SYMTAB`、`DT_STRSZ`、
`DT_SYMENT`（24）、`DT_RELA`、`DT_RELASZ`、`DT_RELAENT`（24）、`DT_JMPREL`、`DT_PLTRELSZ`、
`DT_PLTREL`（`DT_RELA`）、`DT_FLAGS`、`DT_FLAGS_1`、`DT_NULL`。共有ライブラリにはさらに
`DT_SONAME`（ファイル名）。ハッシュ表は SysV の `DT_HASH`（`nbucket` は記号数以上の最小の素数）。
`readelf -d -r --dyn-syms` が読めて、GNU の `objdump -d` が逆アセンブルできる形にします。

### 2.5 ローダ `ld-sable.so`

手書きの RISC-V アセンブリで、自分自身は位置独立かつ**再配置を持たない**（全て PC 相対）ので、
自分を再配置する段はありません。カーネル（qemu）が実行形式を置き、ローダを置き、ローダの入口に
飛んだところから：

1. スタックから `argc`、`argv`、`envp`、補助ベクトルを読み、`AT_PHDR`、`AT_PHNUM`、`AT_ENTRY`、
   `AT_EXECFN` を得る。
2. 実行形式の `PT_DYNAMIC` から動的セクションを読む。読み込んだもののリストの先頭に実行形式を置く
   （基準 0）。
3. リストを先頭から順に（幅優先）たどり、各 `DT_NEEDED` を、まだ読んでいなければ、その**要求した側の**
   `DT_RUNPATH` のディレクトリで順に探して `openat` し、ELF ヘッダとプログラムヘッダを読み、
   全 `PT_LOAD` を覆う大きさを `mmap`（`PROT_NONE`、匿名）で確保してから、各 `PT_LOAD` を
   `MAP_FIXED` でファイルから割り当て、`.bss` の部分を 0 にし、リストの末尾に足す。
4. 全てのオブジェクトの `DT_RELA` と `DT_JMPREL` を処理する：
   - `R_RISCV_RELATIVE`：`*(base+off) = base + addend`
   - `R_RISCV_64`、`R_RISCV_JUMP_SLOT`：`*(base+off) = S + addend`
   - 記号 `S` は、リストの順に各オブジェクトの `DT_HASH` を引いて最初に**定義**しているものの番地
     （基準＋値）。
5. 書き込み不要になった部分の保護は変えません（RX は最初から RX、RW は RW のまま）。
6. スタックポインタを入口のときの値に戻し、`AT_ENTRY` に飛ぶ。

誤りは標準エラーに `ld-sable: ` で始まる 1 行を書き、終了コード 127 で終わります：
`ld-sable: cannot open libstack.so`、`ld-sable: undefined symbol: Stack$Push`、
`ld-sable: libstack.so: not a RISC-V shared object`（ELF64・リトルエンディアン・`ET_DYN`・`EM_RISCV`・
`e_phentsize` 56 でない、最初の 1024 バイトにプログラムヘッダが収まらない、`PT_LOAD` や `PT_DYNAMIC` が
ない）。ほかに `ld-sable: libstack.so: cannot map`、`ld-sable: libstack.so: unsupported relocation type`、
`ld-sable: too many shared objects`（64 個まで）、`ld-sable: path too long for libstack.so`
（パスは 511 バイトまで）があります。

`ld-sable.so` 自身は `ET_DYN` で、`DT_NEEDED` も `DT_RUNPATH` もなく（`--no-origin`）、`DT_SONAME` は
`ld-sable.so`、入口は `.globl _start` です。入口に飛ぶとき `a0` は 0（`atexit` に登録する関数なし）。
重複の判定は、`DT_NEEDED` の文字列どうしを比べます。

### 2.6 試験で確かめること

- 全ての例題が、静的リンクと動的リンク（`libsablert.so` を使う）で同じ出力・同じ終了コードになる。
- ユニットを使う例題（`examples/units/`）が、1 つのファイルに展開した版、静的リンク、動的リンクで
  同じ出力になる。
- 共有ライブラリを作り直しても（中身を変えても、interface が同じなら）、実行形式をリンクし直さずに
  新しい動作になる。
- `readelf -h -l -d -r --dyn-syms` が警告なしに読める。
- ローダの誤り（ライブラリがない、記号がない）が、決まった 1 行と終了コード 127 になる。

### 2.7 細部の取り決め（2 つの実装が合わせるところ）

バイト単位で同じファイルを作る必要はありませんが、互いのファイルを読めるように、次のことは揃えます。

- **ファイルの中の位置**。実行形式は `0x10000`、共有ライブラリは 0 を基準にし、ファイルのオフセットは
  「番地 − 基準」です（RW セグメントの前はページの残りを 0 で埋める）。RW セグメントは次のページの、
  同じページ内オフセットから始めます。ローダはこれに頼らず、`p_offset ≡ p_vaddr (mod 4096)` だけを
  仮定します（GNU ld の作った `.so` も読める）。
- **節の境界**。`.interp` 1、`.dynsym` 8、`.dynstr` 1、`.hash` 8、`.rela.dyn` 8、`.rela.plt` 8、
  `.plt` 16、`.text` 4（とオブジェクトの求めるもの）、`.rodata`・`.dynamic`・`.got`・`.data`・`.bss` 8。
  `.text` はプログラムヘッダの直後から（`.interp` などがあればその後）。
- **`.dynsym`**。0 番は空。次に未定義の記号を最初に参照した順に、その後に（共有ライブラリなら）定義した
  `.globl` の記号を番地の順に。結合は `STB_GLOBAL`、可視性は `STV_DEFAULT`、大きさは 0、型は `.text` の
  記号が `STT_FUNC`、他の節の記号が `STT_OBJECT`、未定義は `STT_NOTYPE`。`st_shndx` は節ヘッダの番号
  （未定義は 0）。
- **`.hash`**。`nchain` は `.dynsym` の項目数（0 番を含む）、`nbucket` は `nchain` 以上の最小の素数
  （ただし 2 以上）。記号 1, 2, … の順に `chain[i] = bucket[h]; bucket[h] = i`（`h` は SysV の
  ハッシュ関数を `nbucket` で割った余り。32 ビットで計算する）。未定義の記号も表に入れ、引く側が
  `st_shndx = 0` を飛ばします。
- **`.rela.dyn`**。`R_RISCV_RELATIVE` を先に、次に `R_RISCV_64`、それぞれ番地の順。`R_RISCV_RELATIVE` の
  記号は 0 番。再配置の場所にも、リンク時に分かっている値（`RELATIVE` なら基準 0 の番地）を書いておきます。
- **`.dynamic`**。§2.4 の順に、`DT_NEEDED`…、`DT_RUNPATH`（あれば）、`DT_SONAME`（共有ライブラリ）、
  `DT_HASH`、`DT_STRTAB`、`DT_SYMTAB`、`DT_STRSZ`、`DT_SYMENT`、`DT_RELA`、`DT_RELASZ`、`DT_RELAENT`、
  `DT_JMPREL`、`DT_PLTRELSZ`、`DT_PLTREL`、`DT_FLAGS`、`DT_FLAGS_1`、`DT_NULL`。`.rela.dyn` や
  `.rela.plt` が空でも `DT_RELA`/`DT_JMPREL` は置きます（大きさ 0）。
- **節ヘッダ**。`.interp`（実行形式のみ）、`.dynsym`、`.dynstr`、`.hash`、`.rela.dyn`、`.rela.plt`、
  `.plt`、`.text`、`.rodata`、`.dynamic`、`.got`、`.data`、`.bss`、`.symtab`、`.strtab`、`.shstrtab` の順で、
  空の節も置きます。`.rela.plt` は `sh_info` が `.got` の番号（`SHF_INFO_LINK`）。`.symtab` には、`.plt` が
  空でなければ最初に `.plt` の節記号（`STT_SECTION`、局所）を置き、`objdump` が先頭を `<.plt>` と呼ぶように
  します。
- **ELF ヘッダ**。`e_flags` は 0。共有ライブラリの `e_entry` は、入口の記号（既定 `_start`）を定義して
  いればその番地、なければ 0。

---

[← 付録 A. 言語リファレンス](A-language.md) ／ [目次](index.md)
