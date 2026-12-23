# 0. プログラムが機械語になるまで

1 本の小さなプログラムが、Sable の全ての段を通り抜けて RISC-V の機械語になるまでを、1 段ずつ追います。
ここで全体の形をつかんでから、1 章以降で段ごとの中身に入ります（[目次](index.md)。どの順で読むかは[学習の手引き](00-guide.md)）。

段の並びは次のとおりです。`-O0` を付けると、中ほどの SSA の部分（5〜8）を丸ごと飛ばします。

| | 段 | ファイル | 詳説 |
|---|---|---|---|
| 1 | 字句解析 | `lexer.py` | [1 章](01-syntax.md) |
| 2 | 構文解析 | `parser.py` | [1 章](01-syntax.md) |
| 3 | 意味解析 | `semant.py`・`types.py` | [2 章](02-semant.md) |
| 4 | 下降（Quad IR へ） | `lower.py`・`quad.py` | [3 章](03-quad.md) |
| 5 | SSA 構築 | `ssa/dom.py`・`ssa/build.py` | [4 章](04-ssa.md) |
| 6 | スカラー最適化 | `opt/sccp.py`・`opt/simple.py`・`opt/adce.py`・`opt/dse.py` | [5 章](05-scalar.md) |
| 7 | ループ最適化 | `loop/forest.py`・`loop/opts.py` | [6 章](06-loops.md) |
| 8 | SSA から出る | `ssa/destruct.py` | [4 章](04-ssa.md) |
| 9 | 命令選択 | `select.py` | [7 章](07-select.md) |
| 10 | レジスタ割り付け | `liveness.py`・`regalloc/` | [8 章](08-regalloc.md) |
| 11 | 出力 | `emit.py`・`runtime/rt.s` | [9 章](09-emit.md) |

`-O` では、5 の SSA 構築の直前に、文字列と集合をその場で更新するパス（`opt/inplace.py`、[21 章 §6](21-backopt.md)）、末尾再帰をループにして小さな手続き（入れ子の手続きも）を呼び出し元に展開するパス（`opt/inline.py`、[21 章 §5・§8](21-backopt.md)）、入れ子の手続きと共有する変数を temp に昇格するパス（`opt/promote.py`、[19 章](19-promote.md)）が、この順に入ります。8 の後には、ループのラッチの写しを融合するパス（`ssa/destruct.py` の `merge_latch_copies`、[21 章 §7](21-backopt.md)）が入ります。6 のスカラー最適化には、和と積の組み替えと、支配木に沿った値番号付けの代わりの楽観的な大域値番号付け（`opt/reassoc.py`・`opt/gvn.py`、[26 章](26-gvn.md)）、メモリの読み出しの値番号付け（`opt/loads.py`）、2 の冪の乗除算のシフトへの書き換えと、0 でないと分かる除数の 0 除算検査の除去（`opt/arith.py`）、部分冗長性の除去（`opt/pre.py`、[24 章](24-pre.md)）も入っています（[21 章 §10〜§12](21-backopt.md)。`-O0` は最適化をしないので、どれも `-O` だけです）。9〜11 にも `-O` だけの工夫（ループの回転、定数の前出し、軽いフレームと shrink-wrapping、x86-64 の定数での除算の逆数の乗算、callee-saved の保存の費用を見る割り付け）があり、[21 章](21-backopt.md)にまとめてあります。

段の順序そのものは `compiler.py` の `compile_module`（中身は `ModuleCompiler` で、手続きごとの `routine` が
`optimise`（`-O` だけ）→ `select_and_allocate` → `peephole_and_schedule`（`-O` だけ）の順に呼びます）に、
`-O` のパスの順序は `pipeline.py` に、段ごとの並び（データ）として書いてあります。

```
MODULE ─（手続きごとに）BEFORE_SSA ─ SSA を作る ─ SSA ─ SSA から出る ─ OUT_OF_SSA
       ─ 命令選択（SELECTION の選んだこと）─ 割り付け ─ AFTER_ALLOCATION ─ 出力
```

`MODULE` はその場の更新・tidy・末尾再帰・Sin と Cos の対・展開、`BEFORE_SSA` は昇格、`SSA` はスカラー最適化
（不動点まで）・ループ最適化・スカラー最適化・番地の畳み込み・不要コード除去、`OUT_OF_SSA` はラッチの写しの融合と
shrink-wrapping、`SELECTION` は jal・ループの回転・定数の前出し・軽いフレーム、`AFTER_ALLOCATION` は覗き穴の最適化と
命令のスケジューリングです。パスとは何か、並びの書き方、パスの足し方は [5 章 §6.1](05-scalar.md) にあります。
`python3 -m sable --list-passes` が全てのパスを走る順に並べ、`--skip licm,sched` のように名前を挙げたパスを外せます。

---

## 題材

0 から 9 までの平方を配列に入れ、それを足し合わせます（`examples/tour.pas`）。

```pascal
program Tour;
{$R+}
const N = 10;
var a: array[0..N - 1] of Integer;
    i, s: Integer;
begin
  for i := 0 to N - 1 do a[i] := i * i;
  s := 0;
  for i := 0 to N - 1 do s := s + a[i];
  WriteLn('sum = ', s)
end.
```

```
$ python3 -m sable examples/tour.pas --run
sum = 285
```

小さいですが、この処理系の主な機構がひととおり入るように選びました。

- `{$R+}` があるので、`a[i]` の添字に**範囲検査**が付きます。ループの最適化がそれを消せることを示すのが、この例の山場です。
- `N - 1` は**定数式**で、意味解析が 9 に畳みます。
- `i` と `s` は一時変数（temp）に住み、SSA とレジスタ割り付けの対象になります。配列 `a` はメモリに住みます。
- `WriteLn` はランタイムの呼び出しになり、呼び出しをまたいで生きる値がレジスタ割り付けに効いてきます。

以下のダンプは全て、このファイルに対して実際にコマンドを走らせた出力です。`--dump` を付けても
アセンブリ（既定では `examples/tour.s`）は書き出されます。

---

## 1. 字句解析

`lexer.py` が文字の列を字句（トークン）の列にします。識別子と予約語は大文字小文字を区別しないので、
ここで小文字に揃えます（`N` は `n` になり、元の綴りはメッセージ用に残ります）。`{$R+}` は注釈では
なく、**指令**という字句になります。

```
$ python3 -c "from sable.lexer import lex
for t in lex(open('examples/tour.pas').read())[:12]: print(t.pos, t.kind.name, repr(t.value))"
1:1 KEYWORD 'program'
1:9 IDENT 'tour'
1:13 SYM ';'
2:1 DIRECTIVE 'R+'
3:1 KEYWORD 'const'
3:7 IDENT 'n'
3:9 SYM '='
3:11 INT 10
3:13 SYM ';'
4:1 KEYWORD 'var'
4:5 IDENT 'a'
4:6 SYM ':'
```

## 2. 構文解析

`parser.py` は LL(1) の再帰下降で、文法の規則 1 つに関数が 1 つ対応します。指令の字句は構文解析器が
読み飛ばしながら `{$R+}` の状態を覚え、添字式 `Index` と代入 `Assign` の節点に「ここでは範囲検査が
有効だった」という印（`rcheck=True`）を付けます。1 つめの `for` 文はこういう木になります。

```
For(var=Name(id='i'), lo=IntLit(value=0),
    hi=Binary(op='-', left=Name(id='n', text='N'), right=IntLit(value=1)), down=False,
    body=Assign(target=Index(base=Name(id='a'), index=Name(id='i'), rcheck=True),
                value=Binary(op='*', left=Name(id='i'), right=Name(id='i')), rcheck=True))
```

（`print(parse(src).block.body.stmts[0])` の出力から、位置 `pos=...` を省いたものです。）

構文解析は、名前が変数か型か手続きかを決めません。それは次の段の仕事です。

## 3. 意味解析

`semant.py` が名前を引き、型を付け、定数を畳み、**どの変数がメモリに住まなければならないか**
（脱出解析）を決めます。結果は構文木には書き込まず、節点をキーにした表 `Info` に入ります。

```
a  array[0..9] of Integer  escapes
i  Integer                 temp
s  Integer                 temp
```

（`check(parse(src)).main.locals` の各変数の `type` と `escapes` です。）配列は集成体なので必ず
メモリに住みます。主プログラムの変数なので、置き場所はフレームではなく静的領域（`.bss` の `G.a`）
です。`i` と `s` はスカラーで、どの手続きからも参照されず、番地も取られないので、temp に住みます。

`N - 1` には `Info.consts` に 9 が入ります。だから次の段には、引き算は出てきません。

## 4. 下降 — Quad IR

`lower.py` が、検査済みの構文木を **Quad IR**（三番地コードを基本ブロックの制御フローグラフに
並べたもの）にします。`%32` 以降が temp で、0〜31 は物理レジスタ用に空けてあります。

```
$ python3 -m sable examples/tour.pas --dump=quad
==== quad ====
function sable_main()
B0:
    %32 = 0
    %33 = 0
    %32 = 0
    if %32 > 9 goto B5 else B2
B1:
    ret
B2:
    %34 = %32 * %32
    %35 = addr G.a
    check201 %32 <=u 9
    %36 = %32 shl 3
    %37 = %35 + %36
    store8 [%37 + 0] = %34
    jump B3
B3:
    if %32 == 9 goto B5 else B4
B4:
    %38 = %32 + 1
    %32 = %38
    jump B2
B5:
    %33 = 0
    %32 = 0
    if %32 > 9 goto B9 else B6
B6:
    %39 = addr G.a
    check201 %32 <=u 9
    %40 = %32 shl 3
    %41 = %39 + %40
    %42 = load8 [%41 + 0]
    %43 = %33 + %42
    %33 = %43
    jump B7
B7:
    if %32 == 9 goto B9 else B8
B8:
    %44 = %32 + 1
    %32 = %44
    jump B6
B9:
    %45 = addr S.0
    call __rt_write_str(%45, 0)
    call __rt_write_int(%33, 0)
    call __rt_writeln()
    jump B1
```

読みどころを 3 つ挙げます。

- 先頭の `%32 = 0`、`%33 = 0` は、**局所変数をゼロで初期化する**という Sable の規則によるものです
  （`i` が `%32`、`s` が `%33`）。
- `check201 %32 <=u 9` が範囲検査です。`0 ≤ i ≤ 9` を、符号なし比較 1 回（`i <=u 9`）で調べます。
  失敗すれば実行時エラー 201 です。検査は分岐ではなく**独立した 1 命令**なので、最適化が「失敗し
  得ない」と示せたら、1 命令を消すだけで済みます。
- `for` は「入る前に 1 回だけ `i > hi` を調べ、本体の後で `i = hi` なら抜ける」形になります（B3、B7）。
  `i` が上限を越えて溢れることがありません。

## 5. SSA 構築

`ssa/dom.py` が支配木と支配辺境を求め、`ssa/build.py` が φ を置いて名前を付け替えます。どの temp も
定義はちょうど 1 か所になります。

```
$ python3 -m sable examples/tour.pas --dump=ssa
==== ssa ====
function sable_main()
B0:
    %46 = 0
    %47 = 0
    %48 = 0
    if %48 > 9 goto B5 else B2
B1:
    ret
B2:
    %49 = φ(B0: %48, B4: %55)
    %50 = %49 * %49
    %51 = addr G.a
    check201 %49 <=u 9
    %52 = %49 shl 3
    %53 = %51 + %52
    store8 [%53 + 0] = %50
    jump B3
B3:
    if %49 == 9 goto B5 else B4
B4:
    %54 = %49 + 1
    %55 = %54
    jump B2
B5:
    %56 = 0
    %57 = 0
    if %57 > 9 goto B9 else B6
B6:
    %58 = φ(B5: %57, B8: %67)
    %59 = φ(B5: %56, B8: %65)
    %60 = addr G.a
    check201 %58 <=u 9
    %61 = %58 shl 3
    %62 = %60 + %61
    %63 = load8 [%62 + 0]
    %64 = %59 + %63
    %65 = %64
    jump B7
B7:
    if %58 == 9 goto B9 else B8
B8:
    %66 = %58 + 1
    %67 = %66
    jump B6
B9:
    %68 = φ(B5: %56, B7: %65)
    %69 = addr S.0
    call __rt_write_str(%69, 0)
    call __rt_write_int(%68, 0)
    call __rt_writeln()
    jump B1
```

ループのヘッダ（B2、B6）に、`i` と `s` の φ が立ちました。B9 の φ は「ループを 1 回も回らずに来たら
`s` の初期値、回ってきたら最後の和」という合流です。最初の `%46 = 0`（`i` のゼロ初期化）は誰も
読まないので、もう死んでいます。

## 6. スカラー最適化

`pipeline.py` の `SCALAR` は、SCCP・コピー伝播・和と積の組み替え・値番号付け・読み出しの値番号付け・定数の乗除算・
0 除算検査の除去・部分冗長性の除去・不要コード除去・積極的な不要コード除去・死んだ store の除去を、何も変わらなく
なるまで繰り返します（組み替えと値番号付けは [26 章](26-gvn.md)、読み出しの値番号付けからの 3 つは
[21 章 §10〜§12](21-backopt.md)、部分冗長性の除去は [24 章](24-pre.md)、最後の 2 つは
[5 章 §8・§9](05-scalar.md)。組み替えと、読み出しの値番号付けからの 3 つと、部分冗長性の除去と、最後の 2 つは、
この例では何も変えません）。それだけを走らせた直後の形がこれです（`--dump` には途中の形を出す段がないので、
テストと同じく関数を直接呼んで出力しました）。

```
function sable_main()
B0:
    jump B2
B1:
    ret
B2:
    %49 = φ(B0: 0, B4: %54)
    %50 = %49 * %49
    %51 = addr G.a
    check201 %49 <=u 9
    %52 = %49 shl 3
    %53 = %51 + %52
    store8 [%53 + 0] = %50
    jump B3
B3:
    if %49 == 9 goto B5 else B4
B4:
    %54 = %49 + 1
    jump B2
B5:
    jump B6
B6:
    %58 = φ(B5: 0, B8: %66)
    %59 = φ(B5: 0, B8: %64)
    check201 %58 <=u 9
    %61 = %58 shl 3
    %62 = %51 + %61
    %63 = load8 [%62 + 0]
    %64 = %59 + %63
    jump B7
B7:
    if %58 == 9 goto B9 else B8
B8:
    %66 = %58 + 1
    jump B6
B9:
    %69 = addr S.0
    call __rt_write_str(%69, 0)
    call __rt_write_int(%64, 0)
    call __rt_writeln()
    jump B1
```

- **SCCP** が `0 > 9` を偽と決め、B0 と B5 の分岐をジャンプにしました。B5 → B9 の辺が実行されない
  ので、B9 の φ は引数が 1 つになり、コピー伝播で `%64` そのものになりました。
- その結果 B2 が B6 を支配するようになり、**値番号付け**が 2 つめの `addr G.a`（`%60`）を 1 つめの
  `%51` で置き換えました。
- 死んだゼロ初期化とコピーは、不要コード除去が消しました。

範囲検査はまだ 2 つとも残っています。`i` の値の範囲は、ループの形を見ないと分からないからです。

## 7. ループ最適化

`loop/forest.py` が自然ループを見つけてそれぞれに**前ヘッダ**（ループに入る直前に 1 回だけ通る
ブロック）を作り、`loop/opts.py` が不変式の移動・範囲検査の除去・強さの低減と、番地を帰納変数にする変換を行います。その後もう一度
スカラー最適化を回したのが `--dump=opt` です。

```
$ python3 -m sable examples/tour.pas --dump=opt --stats
==== opt ====
function sable_main()
B0:
    jump B10
B1:
    ret
B2:
    %49 = φ(B4: %54, B10: 0)
    %74 = φ(B10: %51, B4: %75)
    %50 = %49 * %49
    store8 [%74 + 0] = %50
    jump B3
B3:
    if %49 == 9 goto B5 else B4
B4:
    %54 = %49 + 1
    %75 = %74 + 8
    jump B2
B5:
    jump B11
B6:
    %59 = φ(B8: %64, B11: 0)
    %76 = φ(B11: %51, B8: %77)
    %63 = load8 [%76 + 0]
    %64 = %59 + %63
    jump B7
B7:
    if %76 == %79 goto B9 else B8
B8:
    %77 = %76 + 8
    jump B6
B9:
    %69 = addr S.0
    call __rt_write_str(%69, 0)
    call __rt_write_int(%64, 0)
    call __rt_writeln()
    jump B1
B10:
    %51 = addr G.a
    jump B2
B11:
    %79 = %51 + 72
    jump B6

sable_main inplace=0 tail=0 inlined=0 loops=2 licm=1 checks=2 strength=2 pointers=2 lftr=1 quads=(30, 17) merged=4 rounds=2 spilled=1 coalesced=22
```

`--stats` の行（標準エラーに出ます）の `loops=2 licm=1 checks=2 strength=2 pointers=2 lftr=1` が、この段のしたことです
（`inplace=0 tail=0 inlined=0` は SSA の前のパスの数で、この例には呼び出す手続きがありません）。

- **不変式の移動**（`licm=1`）：`addr G.a` が 1 つめのループの前ヘッダ B10 に出ました。
- **範囲検査の除去**（`checks=2`）：`i` は 0 から始まって 1 ずつ増え、`i = 9` で抜けるので、ループの
  中では常に 0..9 にあります。`check201 i <=u 9` は失敗し得ないので、2 つとも消えました。
- **強さの低減**（`strength=2`）：`i shl 3`（= 8i）が、0 から始まって毎回 8 ずつ増える新しい帰納変数に
  置き換わりました。掛け算（ここではシフト）が足し算になります。
- **番地を帰納変数に**（`pointers=2`、[21 章 §4](21-backopt.md)）：その 8i に `G.a` を足した番地
  そのものが、`G.a` から始まって 8 ずつ増える帰納変数 `%74`・`%76` になりました。8i は番地にしか
  使われていなかったので消えます。
- **終わりの判定の置き換え**（`lftr=1`）：2 つめのループでは `i` が判定にしか使われていないので、
  `i = 9` を「番地が `G.a + 72` に着いた」（`%76 == %79`）に置き換え、`i` とその増分が消えました。
  1 つめのループの `i` は `i * i` に使われるので残ります。

`quads=(30, 17)` は、SSA にした直後と最適化の後の命令数（φ を含む）です。

## 8. SSA から出る

`ssa/destruct.py` が φ を、前任ブロックの末尾の**並列コピー**に直し、それを普通のコピーの列にします。
臨界辺（分岐する辺のうち、合流するブロックへ入るもの）は先にブロックを挟んで分けてあります。

```
$ python3 -m sable examples/tour.pas --dump=dessa
==== dessa ====
function sable_main()
B0:
    jump B10
B1:
    ret
B2:
    %50 = %49 * %49
    store8 [%74 + 0] = %50
    jump B3
B3:
    if %49 == 9 goto B11 else B4
B4:
    %49 = %49 + 1
    %74 = %74 + 8
    jump B2
B6:
    %63 = load8 [%76 + 0]
    %59 = %59 + %63
    jump B7
B7:
    if %76 == %79 goto B9 else B8
B8:
    %76 = %76 + 8
    jump B6
B9:
    %69 = addr S.0
    call __rt_write_str(%69, 0)
    call __rt_write_int(%59, 0)
    call __rt_writeln()
    jump B1
B10:
    %51 = addr G.a
    %49 = 0
    %74 = %51
    jump B2
B11:
    %79 = %51 + 72
    %59 = 0
    %76 = %51
    jump B6
```

ここでは並列コピーに循環がないので、そのまま並べるだけで済んでいます。循環があると作業用の temp を
1 つ使って切ります（`examples/swap.pas` がその例です）。

並べた後、`-O` はループのラッチ（ヘッダへ戻るブロック）の末尾のコピー `d := v` のうち、`v` の定義が 1 つで
`d` と `v` が干渉しないものを、`v` を `d` と呼び直して消します（`--stats` の `merged=4`。[21 章 §7](21-backopt.md)）。
B4 の `%54 = %49 + 1; %49 = %54` が `%49 = %49 + 1` に、和の `%64` が `%59` になりました。

## 9. 命令選択

`select.py` が Quad を RISC-V の命令に 1 対 1 に近い形で置き換えます。オペランドはまだ temp です。
入口で callee-saved レジスタ `s1`〜`s11` を temp に写し、出口で書き戻すコードがここで入ります。
これを残すか消すかは、次のレジスタ割り付けが決めます。

```
$ python3 -m sable examples/tour.pas --dump=asm
==== asm ====
sable_main:
    mv %84, s1
    mv %85, s2
    ...（s3〜s10 も同様）
    mv %94, s11
.Lsable_main.B0:
.Lsable_main.B10:
    la %51, G.a
    li %49, 0
    mv %74, %51
    li %95, 9
    j .Lsable_main.B2
.Lsable_main.B4:
    addi %49, %49, 1
    addi %74, %74, 8
.Lsable_main.B2:
    mul %50, %49, %49
    sd %50, 0(%74)
.Lsable_main.B3:
    bne %49, %95, .Lsable_main.B4
（中略）
.Lsable_main.B9:
    la %69, S.0
    mv a0, %69
    li a1, 0
    call __rt_write_str
    mv a0, %59
    li a1, 0
    call __rt_write_int
    call __rt_writeln
.Lsable_main.B1:
    mv s1, %84
    ...
    mv s11, %94
    ret
```

比較の `if %49 == 9` は、RISC-V に即値と比べる分岐がないので `li` と `bne` になりますが、`9` はループの
中で変わらないので、`li %95, 9` はループの前（前ヘッダ B10 の末尾）に 1 回だけ置かれます。ブロックの
並びも `-O` では変えてあります。増分の B4 を本体 B2 の前に置き、入口からは 1 回だけ `j` で本体へ跳び、
ループの終わりの判定 B3 が条件を逆にした `bne` で B4 へ戻ります（ループの回転）。こうすると毎周の
無条件ジャンプがなくなります（どちらも [21 章](21-backopt.md)）。`call` の引数は `a0`、`a1` に置きます。

## 10. レジスタ割り付け

`regalloc/`（入口は `regalloc.allocate`、1 回分の本体は `regalloc/irc.py` の `IRC`）は反復レジスタ融合（George と Appel）です。`--dump=alloc` は、各 temp に色（物理
レジスタ）を塗った命令列です。

```
$ python3 -m sable examples/tour.pas --dump=alloc
==== alloc ====
sable_main:
    mv s1, s1
    sd s1, {off}(s0)
    mv s2, s2
    ...
.Lsable_main.B10:
    la t0, G.a
    li t4, 0
    mv t1, t0
    li t2, 9
    j .Lsable_main.B2
.Lsable_main.B4:
    addi t4, t4, 1
    addi t1, t1, 8
.Lsable_main.B2:
    mul t3, t4, t4
    sd t3, 0(t1)
（中略）
.Lsable_main.B6:
    ld t2, 0(t0)
    add s1, s1, t2
（中略）
.Lsable_main.B9:
    la a0, S.0
    mv a0, a0
    li a1, 0
    call __rt_write_str
    mv a0, s1
    li a1, 0
    call __rt_write_int
    call __rt_writeln
.Lsable_main.B1:
    ld s1, {off}(s0)
    mv s1, s1
    ...
    ret
```

`--stats` の `rounds=2 spilled=1 coalesced=22` を読み解くと、こうなります。

- 和 `%59` は `__rt_write_str` の呼び出しをまたいで生きるので、呼び出しで壊れる `t`・`a` レジスタには
  置けません。callee-saved の `s1` に塗られました。
- すると、入口で `s1` の元の値を写した `%84` と `%59` が干渉します。`%84` は関数全体で生きているのに
  ほとんど使われないので、**スピル**されました（`spilled=1`）。それが入口の `sd s1, {off}(s0)` と出口の
  `ld s1, {off}(s0)`、つまり callee-saved レジスタの退避と復元です。スピルで命令を書き換えたので、
  割り付けは 2 周しています（`rounds=2`）。
- 他の `mv` は、両端が同じ色になるよう融合されました（`coalesced=22`）。`mv s2, s2` のような恒等の
  move は、次の出力の段で消えます。`{off}` はフレームの大きさが決まってから埋まる番地です。

## 11. 出力とランタイム

`emit.py` がプロローグとエピローグを付け、スタックの番地を確定し、恒等の `mv` を落とし、データを
書き出し、最後に手書きのランタイム `runtime/rt.s` をそのまま連結します。

```
sable_main:
    addi sp, sp, -32
    sd ra, 24(sp)
    sd s0, 16(sp)
    addi s0, sp, 32
    sd s1, -24(s0)
.Lsable_main.B0:
.Lsable_main.B10:
    la t0, G.a
    li t4, 0
    mv t1, t0
    li t2, 9
    j .Lsable_main.B2
.Lsable_main.B4:
    addi t4, t4, 1
    addi t1, t1, 8
.Lsable_main.B2:
    mul t3, t4, t4
    sd t3, 0(t1)
.Lsable_main.B3:
    bne t4, t2, .Lsable_main.B4
.Lsable_main.B11:
    addi t1, t0, 72
    li s1, 0
    j .Lsable_main.B6
.Lsable_main.B8:
    addi t0, t0, 8
.Lsable_main.B6:
    ld t2, 0(t0)
    add s1, s1, t2
.Lsable_main.B7:
    bne t0, t1, .Lsable_main.B8
.Lsable_main.B9:
    la a0, S.0
    li a1, 0
    call __rt_write_str
    mv a0, s1
    li a1, 0
    call __rt_write_int
    call __rt_writeln
.Lsable_main.B1:
    ld s1, -24(s0)
    ld ra, 24(sp)
    ld s0, 16(sp)
    addi sp, sp, 32
    ret
    .section .rodata
    .p2align 0
S.0:
    .byte 6, 115, 117, 109, 32, 61, 32
    .bss
    .p2align 3
G.a:
    .zero 80
```

（`examples/tour.s` のうち `sable_main` とそのデータの部分です。この後に `_start` から始まる
ランタイムが続きます。）

文字列 `'sum = '` は先頭に長さ 6 を持つ ShortString の形で `.rodata` に、配列 `a` は 80 バイトの `.bss`
に置かれます。`_start` がヒープの位置を `brk` で調べてから `sable_main` を呼び、戻ってきたら終了コード
0 で `exit` します。

1 つめのループは 1 周あたり `mul, sd, bne, addi, addi` の 5 命令、2 つめは `ld, add, bne, addi` の
4 命令です。`-O0` で同じものをコンパイルすると、`la`（配列の番地）、範囲検査の `li, bleu`、`slli`（8 倍）と
ループのヘッダへ戻る `j` が毎周残り、`sable_main` 全体で数えると 53 命令が 34 命令になっています。
フレームは `-O` では `sp` を 1 回だけ動かし、`ra`・`s0` を `sp` 相対に置く軽い形です（[21 章 §3](21-backopt.md)）。

---

## 12. 走らせる、確かめる、眺める

**走らせる。** `--run` はアセンブルとリンクをして `qemu-riscv64` で走らせます。`--interp` は Quad IR を
Python の解釈実行器（`quadinterp.py`）で走らせます。解釈実行器は Quad IR の意味の基準で、テスト
（`tests/test_examples.py`）は全ての例題を、全てのパスの後で解釈実行して同じ出力になることを
確かめています。解釈実行が 5000 万ステップで終わらなければ、そこまでの出力の後に
`sable: --interp: stopped after 50000000 steps` と書いて終了コード 124 で、`nil` の参照外しのような
誤った番地やスタックのあふれなら `sable: --interp: 理由` と書いて 245 で終わります（機械語が SIGSEGV で
終わったときの `--run` と同じ）。`--run` は 60 秒で打ち切ります（`sable: the program did not finish in 60 s`、124）。

```
$ python3 -m sable examples/tour.pas --interp
sum = 285
```

**確かめる。** `--verify` は、支配木・SSA・並列コピーの逐次化・レジスタ割り付けの証明書を書き出し、
Lean の検査器に渡します（[11 章](11-lean.md)）。

```
$ python3 -m sable examples/tour.pas --verify
sable_main dom ok
sable_main ssa ok
sable_main pcopy ok
sable_main regalloc ok
certificate accepted
```

**眺める。** `--viz tour.html` は、支配木の計算、SSA、最適化、そしてレジスタ割り付けの
simplify・coalesce・freeze・spill・select を 1 手ずつ再生できる 1 枚のページを書き出します
（[10 章](10-viz.md)）。上の `%84` がスピルされる場面も、そこで見られます。

---

[← 学習の手引き](00-guide.md) ／ [目次](index.md) ／ [1. 字句解析と構文解析 →](01-syntax.md)
