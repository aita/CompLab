# 学習の手引き

この本は 26 章と付録 2 つあります。全部を頭から読む必要はありません。この手引きは、コンパイラを
学ぶために Sable を読む人のための地図です。

- どの章を、どの順で読むか（§1）
- `-O0` の最小の道筋。ソースが機械語になるまでに通るファイルと関数、各段の出力を見るコマンド（§2）
- 基本のファイルと、発展のファイルの区別（§3）
- 手を動かす小さな演習（§4）
- OCaml と Lean の移植の読み方（§5）

コマンドは全て `Sable/` で打ちます。`--run` には `qemu-riscv64` が要ります（[README](../README.md)）。
なければ `--interp` で中間表現を Python の上で走らせられます。

---

## 1. 読む順

### 1.1 まず通る道

最初は**最適化をしない道筋**（`-O0`）だけを追います。ここだけで、ソースから動く実行形式までが
ひととおり揃います。

| 順 | 章 | 読む所 | 何が分かるか |
|---|---|---|---|
| 1 | [0. プログラムが機械語になるまで](00-pipeline.md) | 全部 | 全ての段の顔ぶれ。細部は飛ばしてよい |
| 2 | [1. 字句解析と構文解析](01-syntax.md) | §1〜§5 | 文字から構文木まで。LL(1) の再帰下降 |
| 3 | [2. 意味解析](02-semant.md) | §1〜§10 | 有効範囲、型、定数、どの変数がメモリに住むか |
| 4 | [3. Quad IR と下降](03-quad.md) | 全部 | 三番地コードと、その意味を決める解釈実行器 |
| 5 | [7. 命令選択](07-select.md) | §1〜§7 | Quad から RISC-V の命令へ。呼び出し規約 |
| 6 | [8. レジスタ割り付け](08-regalloc.md) | §1〜§11 | 生存解析と反復レジスタ融合。この処理系の中心 |
| 7 | [9. 出力とランタイム](09-emit.md) | 全部 | フレーム、データ、手書きのランタイム |
| 8 | [13. アセンブラとリンカ](13-asm.md) | §1〜§7 | アセンブリから ELF の実行形式まで |

途中でいつでも [10. 可視化](10-viz.md) を開いてください。`--viz` のページで、割り付けなどを 1 手ずつ
再生できます。書ける文の形は [付録 A](A-language.md) にまとめてあります。

### 1.2 その次に

基本の道を通った後は、興味のある所から読めます。どれも基本の道の上に積んだものです。

| 主題 | 章 | 前に読んでおく章 |
|---|---|---|
| SSA と最適化 | [4. SSA](04-ssa.md) → [5. スカラー最適化](05-scalar.md) → [6. ループ最適化](06-loops.md) | 3 |
| 部分冗長性の除去 | [24. 部分冗長性の除去](24-pre.md) | 4〜6 |
| 脱出した変数の昇格 | [19. レジスタ昇格](19-promote.md) | 2 §8、4、5 |
| 後半の最適化 | [8 章](08-regalloc.md) §12〜§13 → [20. ベンチマーク](20-bench.md) → [21. 順位表の後で](21-backopt.md) | 4〜6、8 |
| 実数（Real） | [23. 実数](23-real.md) | 7、8 |
| 組み替えと大域値番号付け | [26. 組み替えと大域値番号付け](26-gvn.md) | 4〜6 |
| 3 つの機械 | [18. 3 つの機械](18-targets.md) | 7〜9、13 |
| ユニットと動的リンク | [14. ユニット](14-units.md) → [15. 動的リンク](15-dynlink.md) → [付録 B](B-units-dynlink.md) | 2、13 |
| Lean の証明 | [11. Lean による検査器](11-lean.md) → [17. Lean だけのコンパイラ](17-sablec.md) | 8 §10 |
| 試験の方法 | [16. 性質に基づく試験](16-props.md) → [22. 前半のファジング](22-fuzz.md) | 3 §11 |
| 速さ | [12. 速さ](12-speed.md) | 8 |
| 移植 | [17 章](17-sablec.md)と [SableOCaml の本](../../SableOCaml/doc/index.md)（§5） | 基本の道 |

---

## 2. `-O0` の最小の道筋

`-O0` では SSA も最適化も通りません。段は次のとおりです。

```
ソース ─ 字句解析 ─ 構文解析 ─ 意味解析 ─ 下降 ─► Quad IR
      ─ tidy ─ 命令選択 ─ 生存解析 ─ レジスタ割り付け（IRC）─ 出力 ─► アセンブリ
      ─ アセンブラ ─ リンカ ─► 実行形式
```

例には `examples/gcd.pas` を使います。最大公約数 `Gcd` と、2 乗の和 `SumSq` だけの短いプログラムです。

| 段 | ファイル | 入口 | 見るコマンド | 章 |
|---|---|---|---|---|
| コマンド行 | `sable/__main__.py` | `main` | `python3 -m sable --help` | 0 |
| 段をつなぐ | `sable/driver.py`、`sable/compiler.py` | `front_file`、`ModuleCompiler.routine` | — | 0、14 |
| 字句解析 | `sable/lexer.py` | `lex` | 下の §2.1 | 1 |
| 構文解析 | `sable/parser.py` | `parse`（`Parser` の 1 規則 1 メソッド） | 下の §2.1 | 1 |
| 意味解析 | `sable/semant.py`、`sable/types.py`、`sable/constfold.py` | `check`（`Checker.program`） | 誤りのあるプログラムをコンパイルする（§2.2） | 2 |
| 下降 | `sable/lower.py`、`sable/quad.py` | `lower`、`FnLower.run` | `--dump quad`、`--emit-quad gcd.json` | 3 |
| 解釈実行 | `sable/quadinterp.py` | `run` | `--interp` | 3 §11 |
| 形を整える | `sable/cfg.py` | `tidy`、`layout` | `--dump quad`（tidy の後の形） | 3 §12、7 §7 |
| 命令選択 | `sable/select.py`、`sable/assem.py` | `select`（`Selector.run`） | `--dump asm` | 7 |
| 生存解析 | `sable/liveness.py` | `liveness` | `--viz gcd.html` の生存のタブ | 8 §1 |
| 割り付け | `sable/regalloc/__init__.py`、`sable/regalloc/irc.py`、`sable/regalloc/spill.py` | `allocate`、`IRC.run`、`rewrite` | `--dump alloc`、`--stats`、`--viz gcd.html` | 8 |
| 割り付けない割り付け | `sable/naive.py` | `allocate` | `--regalloc naive --dump alloc` | 8 §7 |
| 出力 | `sable/emit.py`、`sable/runtime/rt.s` | `emit_module`、`emit_function` | `-o gcd.s`（既定は `examples/gcd.s`） | 9 |
| アセンブラ | `sable/asm/assembler.py`、`sable/asm/isa.py` | `assemble` | `python3 -m sable.asm examples/gcd.s -o gcd` | 13 |
| リンカ | `sable/asm/linker.py`、`sable/asm/elf.py` | `link` | `--exe gcd`、`--run` | 13 |
| 検査 | `regalloc/certificate.py` と `lean/` | `certificate` | `--verify` | 8 §10、11 |

`-O0` を付けないと、既定の `-O` で SSA と最適化も通ります。基本の道を追う間は、いつも `-O0` を付けてください。

### 2.1 字句と構文木

字句解析と構文解析には専用のオプションがありません。Python から直接呼びます。

```
$ python3 -c "
from sable.lexer import lex
for t in lex(open('examples/gcd.pas').read())[:3]: print(t.kind, t.pos, repr(t.text))"
K.KEYWORD 1:1 'program'
K.IDENT 1:9 'GcdDemo'
K.SYM 1:16 ';'
$ python3 -c "
from sable.parser import parse
p = parse(open('examples/gcd.pas').read())
print(type(p).__name__, [d.name.text for d in p.block.decls])"
Program ['Gcd', 'Sq', 'SumSq']
```

### 2.2 意味解析

意味解析の結果は、構文木の横に置いた表 `Info` です（2 章 §1）。手続きごとの引数と局所変数は
こう見られます。

```
$ python3 -c "
from sable.parser import parse
from sable.semant import check
info = check(parse(open('examples/gcd.pas').read()))
for r in info.routines: print(r.label, [v.name for v in r.params], [v.name for v in r.locals])"
sable_main [] []
P.Gcd ['a', 'b'] ['t']
P.Sq ['x'] []
P.SumSq ['n'] ['i', 's']
```

誤りは 1 つずつではなく、まとめて報告します（2 章 §10）。

```
$ cat bad.pas
program Bad;
var x: Integer;
begin
  x := 'abc';
  WriteLn(y)
end.
$ python3 -m sable bad.pas
bad.pas:4:3: cannot assign string[3] to Integer
bad.pas:5:11: 'y' is not declared
```

### 2.3 Quad IR と解釈実行器

```
$ python3 -m sable examples/gcd.pas -O0 --dump quad
...
function P.Gcd(%32, %33)
B0:
    %34 = 0
    %35 = 0
    jump B2
B1:
    ret %35
B2:
    if %33 != 0 goto B3 else B4
B3:
    check200 %33 != 0
    %36 = %32 rem %33
    %34 = %36
    %32 = %33
    %33 = %34
    jump B2
B4:
    %35 = %32
    jump B1
...
$ python3 -m sable examples/gcd.pas -O0 --interp
21 1 9
385 338350
```

`check200` は 0 で割る検査です（3 章 §2）。`--emit-quad gcd.json` は同じ Quad IR を JSON で書きます。
Lean の後半（17 章）に渡すときの形です。

### 2.4 命令選択と割り付け

```
$ python3 -m sable examples/gcd.pas -O0 --dump asm
...
P.Gcd:
    mv %37, s1
    ...
    mv %32, a0
    mv %33, a1
.LP.Gcd.B0:
    li %34, 0
    li %35, 0
.LP.Gcd.B2:
    bne %33, zero, .LP.Gcd.B3
...
```

`--dump asm` は命令選択の直後で、オペランドはまだ temp（`%37` など）です。手続きの入口で
callee-saved のレジスタ `s1`〜`s11` を temp に写しているのは、保存するかどうかを割り付けに任せるためです
（7 章 §5、8 章 §6）。`--dump alloc` は割り付けの後で、temp に色（レジスタ）が付いています。
`mv s1, s1` のように両端が同じになった move は、出力のときに消えます。

```
$ python3 -m sable examples/gcd.pas -O0 --stats
sable_main rounds=1 spilled=0 coalesced=32
P.Gcd rounds=1 spilled=0 coalesced=25
P.Sq rounds=1 spilled=0 coalesced=24
P.SumSq rounds=2 spilled=3 coalesced=22
```

`rounds` は割り付けを何回やり直したか、`spilled` はメモリに追い出した temp の数、`coalesced` は消えた
move の数です。`P.SumSq` では `n`・`i`・`s` が `Sq` の呼び出しをまたいで生きるので、`s1`〜`s3` に
入ります。その 3 つのレジスタの元の値を写した temp がフレームに追い出され、保存と復元になったのが
`spilled=3` です（8 章 §6）。

割り付けの 1 手ずつは、ページで見るのが一番です。

```
$ python3 -m sable examples/gcd.pas -O0 --viz gcd.html
```

`gcd.html` をブラウザで開きます。読み方は 10 章 §4 にあります。

### 2.5 アセンブリから実行まで

```
$ python3 -m sable examples/gcd.pas -O0                # examples/gcd.s を書く
$ python3 -m sable.asm examples/gcd.s -o gcd           # Sable のアセンブラとリンカ
$ qemu-riscv64 gcd
21 1 9
385 338350
$ python3 -m sable examples/gcd.pas -O0 --run          # 上の 3 つをまとめて
21 1 9
385 338350
$ python3 -m sable examples/gcd.pas -O0 --verify       # 割り付けの証明書を Lean の検査器へ
sable_main regalloc ok
P.Gcd regalloc ok
P.Sq regalloc ok
P.SumSq regalloc ok
certificate accepted
```

`--verify` には Lean の検査器 `sable-check` が要ります（11 章）。

---

## 3. 基本のファイルと発展のファイル

各ファイルの先頭の説明（docstring）に、何がどの章の話か、入口の関数がどれかが書いてあります。
`-O` のときだけ使う部分は「advanced: -O only」と書いてあります。

**基本（`-O0` で通る）**

- 前半：`lexer.py`、`parser.py`、`ast.py`、`source.py`、`semant.py`、`types.py`、`constfold.py`、`lower.py`、`quad.py`、`quadinterp.py`、`runtime.py`
- 段をつなぐもの：`__main__.py`、`driver.py`、`compiler.py`
- 後半：`cfg.py` の前半（`tidy`、`layout` まで）、`select.py`、`assem.py`、`liveness.py`、`regalloc/__init__.py`、`regalloc/irc.py`（最後の節を除く）、`regalloc/spill.py`、`regalloc/loopdepth.py`、`regalloc/certificate.py`、`naive.py`、`emit.py`、`runtime/rt.s`、`runtime/crt0.s`
- アセンブラとリンカ：`asm/assembler.py`、`asm/isa.py`、`asm/linker.py`、`asm/elf.py`
- 見る道具：`trace.py`、`viz/`

**発展**

- SSA：`ssa/dom.py`、`ssa/build.py`、`ssa/destruct.py`（4 章）
- 最適化の順序：`pipeline.py`（段ごとのパスの並び。パスとは何か、`--skip` と `--list-passes` は `passes.py`。5 章 §6.1）。教科書どおりのスカラー最適化は `opt/sccp.py` と `opt/simple.py`、`opt/adce.py`（積極的な不要コード除去）と `opt/dse.py`（死んだ store の除去）（5 章）、`opt/reassoc.py` と `opt/gvn.py`（26 章）。ループは `loop/`（6 章）
- 教科書の外の最適化（`-O` だけ）：`opt/promote.py`（19 章）、`opt/inline.py`、`opt/inplace.py`、`opt/loads.py`、`opt/arith.py`（21 章）、`opt/sincos.py`（23 章）、`cfg.py` の後半（shrink-wrapping とループの回転、21 章）
- 割り付けの `-O` の部分：`regalloc/remat.py`、`regalloc/irc.py` の最後の節（8 章 §12）、`regalloc/callsplit.py`（8 章 §13）
- 割り付けの後：`peephole.py`、`sched.py`（21 章 §17、§18）
- 実数：`fclass.py`、`runtime/sysreal.pas`（23 章）
- 他の機械：`target/`（18 章）、`asm/twopass.py`、`asm/a64.py`、`asm/x64.py`（13 章 §8）
- 動的リンク：`asm/dynamic.py`、`runtime/ldsable.s`（15 章）

---

## 4. 演習

どれも小さな変更で、結果をコマンド 1 つで確かめられます。手を入れる前に `git` で枝を切っておくと、
元に戻すのが楽です。

### 4.1 組み込み関数 `Sign` を足す

`Sign(x)` は、`x` が正なら 1、0 なら 0、負なら −1 を返す関数とします。触るのは 2 つのファイルです。

1. **意味解析**（`sable/semant.py`、2 章）。組み込みの名前の表 `BUILTINS` に `sign` を足します。
   `Checker.builtin_function` が `abs`・`sqr`・`odd` を `integer_function` に回している所に `sign` を加え、
   `integer_function` で型を `Integer` にします。引数が定数なら、ここで畳み込みます（2 章 §9）。
   `(v > 0) - (v < 0)` で値が出ます。
2. **下降**（`sable/lower.py`、3 章）。`FnLower.builtin` が同じ 3 つを `integer_builtin` に回している所に
   `sign` を加え、`integer_builtin` で比較 2 つと引き算 1 つの Quad を作ります。比較の結果は 0 か 1 です
   （`Op.GT`、`Op.LT`、`Op.SUB`）。

命令選択より後ろは触りません。比較と引き算は、もう命令に下ろせるからです。

確かめ方：`WriteLn(Sign(-5), ' ', Sign(0), ' ', Sign(7))` と、変数を引数にした呼び出しを書いた
小さなプログラムを、`examples/` の**外**に置きます。そして `--interp`、`-O0 --run`、`-O --run` の
3 つで `-1 0 1` が出ることを見ます。定数の引数では、`--dump quad` に計算が残らないことも見てください。
最後に `python3 -m pytest -q tests/test_front_errors.py tests/test_examples.py` で、何も壊していない
ことを確かめます。

`examples/` に置かない理由：`tests/test_sablec.py` や `lean/tests/` の試験は、全ての例題を Lean と
OCaml の移植でもコンパイルします。移植はまだ `Sign` を知らないので、そこで落ちます（§5）。

### 4.2 覗き穴の規則を読み、外し、足す

覗き穴の最適化（`sable/peephole.py`、21 章 §17）は `-O` のときだけ、割り付けの後で走ります。規則は
クラス `Rules` のメソッドで、2 命令の窓で試す規則の順序は `Rules.pairs` が返す並びです。

まず、規則が 1 つ効いている所を見ます。

```
$ python3 -m sable examples/peephole.pas --stats 2>&1 | head -1
sable_main inplace=0 tail=0 inlined=1 ... peephole=1 scheduled=13
$ python3 -m sable examples/peephole.pas --dump alloc | grep -A1 'addi t0, s6, 8'
    addi t0, s6, 8
    addi t0, t0, -8
```

`--dump peep` では、この 2 つが `fold`（定数の足し算 2 つを 1 つに）で `mv t0, s6` になっています。
`pairs` の並びから `self.fold` を外すと、`peephole=0` になり、`--dump peep` に 2 つの `addi` が
残ります。

次に、自分の規則を足します。たとえば RISC-V で同じレジスタへの `slli` が 2 つ続いたら、1 つの `slli` に
まとめる規則です。`fold` と `addend` を手本にして書き、`pairs` に加えます。確かめるのは次の試験です。

- `python3 -m pytest -q tests/test_examples.py`：全ての例題を、機械語で走らせて `.out` と比べます
- `python3 -m pytest -q tests/test_targets.py`：3 つの機械で同じことをします
- `python3 -m pytest -q tests/test_props_programs.py`：でたらめなプログラムで差分試験をします（16 章）

覗き穴の後のコードは証明書に入りません（21 章 §19）。だから規則の誤りは `--verify` では見つからず、
これらの試験だけが頼りです。

### 4.3 K を変えて、スピルを見る

`--k` は、割り付けが使ってよいレジスタの数です（RISC-V では 9〜25）。`examples/manyargs.pas` の
`Sum9` は 9 つの引数を全部使います。

```
$ python3 -m sable examples/manyargs.pas -O0 --k 25 --stats 2>&1 | grep Sum9
P.Sum9 rounds=1 spilled=0 coalesced=31
$ python3 -m sable examples/manyargs.pas -O0 --k 9 --stats 2>&1 | grep Sum9
P.Sum9 rounds=3 spilled=2 coalesced=8
```

K = 9 では 2 つの temp がメモリに追い出され、割り付けを 3 回やり直しています。`--dump alloc` で
`Sum9` の所を見ると、`sd a0, {off}(s0)` のようなスピルの書き込みと、それを読み戻す `ld` が増えて
います（`{off}` は出力のときに決まるフレームの位置です。9 章 §3）。

```
$ python3 -m sable examples/manyargs.pas -O0 --k 9 --dump alloc | awk '/^P.Sum9:/,/^$/' | grep '(s0)'
```

`--viz` のページでは、どの temp をなぜ選んだか（費用 ÷ 次数、8 章 §5）を 1 手ずつ見られます。
`--regalloc naive` と比べると、割り付けが何を節約しているかも分かります（8 章 §9）。割り付けを
変えたら、`python3 -m pytest -q tests/test_props_regalloc.py` で、どの K でも正しく止まることを確かめます。

---

## 5. OCaml と Lean の移植

Sable には、Python のほかに 2 つの実装があります。

- **SableOCaml**（`../SableOCaml`）：OCaml で書いた独立の実装。[本](../../SableOCaml/doc/index.md)があります。
- **sablec**（`lean/SableC/`）：Lean だけで書いたコンパイラ（[17 章](17-sablec.md)）。割り付けの結果を、毎回
  証明済みの検査器に通します。

**基準は Python です。** 2 つの移植に求めるのは、同じソースから**同じように動く**プログラム（同じ出力、
同じ終了コード、同じ実行時エラー）を書くことと、同じ診断を出すことです。Lean の移植はさらに、
自分の証明書が検査器に通ることも求めます。命令の列までバイト単位で同じにすることは求めません。
試験はバイト列の違いを数えて知らせるだけです（17 章 §5）。

どちらも Python のファイルと関数の名前をなるべくそのまま写しているので、並べて読めます。

| 段 | Python | OCaml | Lean |
|---|---|---|---|
| 字句解析 | `lexer.py` の `lex` | `lib/front/lexer.ml` の `lex` | `SableC/Lexer.lean` の `lex` |
| 構文解析 | `parser.py` の `parse` | `lib/front/parser.ml` の `parse` | `SableC/Parser.lean` の `parse` |
| 意味解析 | `semant.py` の `check` | `lib/front/semant.ml` の `check` | `SableC/Semant.lean` の `check` |
| 下降 | `lower.py` の `lower` | `lib/front/lower.ml` の `lower` | `SableC/Lower.lean` の `lower` |
| -O のパスの並び | `pipeline.py`（パスは `passes.py`） | `lib/back/pipeline.ml`（`passes.ml`） | `SableC/Opt/Pipeline.lean`（`Opt/Passes.lean`） |
| 命令選択 | `select.py` の `select` | `lib/back/select.ml` の `select` | `SableC/Select.lean` の `select` |
| 生存解析 | `liveness.py` の `liveness` | `lib/back/liveness.ml` の `liveness` | `SableC/Liveness.lean` の `liveness` |
| 割り付け | `regalloc/` の `allocate` | `lib/back/regalloc.ml` の `allocate` | `SableC/Regalloc.lean` の `allocate` |
| 出力 | `emit.py` の `emit_module` | `lib/back/emit.ml` の `emit_module` | `SableC/Emit.lean` の `emitModule` |
| アセンブラ | `asm/assembler.py` の `assemble` | `lib/asm/assembler.ml` の `assemble` | （なし。Python か OCaml のものを使う） |

読み方のこつは 2 つです。

1. **まず Python を読み、次に同じ名前の関数を移植で探す。** アルゴリズムの説明は Sable の本にしか
   ありません。移植の本（17 章と SableOCaml の本）は、写すときに決めたことと、同じ振る舞いにする工夫を
   書いています。Python の `set` や `dict` を反復する順序をどう写したか（Lean の `OrderedSet`、OCaml の `Ordered_table`）
   などは、そちらにあります。
2. **ダンプを並べる。** 3 つの実装は同じ `--dump` の段を持っています。

```
$ python3 -m sable examples/gcd.pas -O0 --dump quad -o py.s > py.quad
$ ../SableOCaml/_build/default/bin/sablec.exe examples/gcd.pas -O0 --dump quad -o ml.s > ml.quad
$ lean/.lake/build/bin/sablec examples/gcd.pas -O0 --dump quad -o ln.s > ln.quad
$ cmp py.quad ml.quad && cmp py.quad ln.quad && echo same
same
```

今は `-O0` の `quad`・`asm`・`alloc` も 3 つで同じです。違いが出たら、それは誤りとは限りません。
動かして出力が同じなら、移植の選び方が違うだけです。

作り方は、OCaml が `cd ../SableOCaml && dune build`、Lean が `cd lean && lake build sablec sable-check` です。
Lean の `sablec` には `--run` がありません。書いた `.s` を `python3 -m sable.asm` でアセンブルして
`qemu-riscv64` で走らせます（17 章 §1）。

---

[目次](index.md) ／ [0. プログラムが機械語になるまで →](00-pipeline.md)
