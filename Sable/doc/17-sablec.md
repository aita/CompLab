# 17. Lean だけのコンパイラ — sablec

[11 章](11-lean.md)の検査器は、Python のコンパイラが書いた証明書を**外から**確かめるものでした。
この章で扱う `sablec` は、そこからもう一歩進めたものです。**コンパイラそのもの**を Lean で書き直し、
Python を使わずに `.pas` から RISC-V のアセンブリまでを作ります。

```
cd lean
lake build sablec
.lake/build/bin/sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]
```

段の構成は、Python 版の `-O0 --regalloc irc`（SSA と最適化を飛ばす道筋）と同じです。出力も
**バイト単位で同じ**です。全 31 例題を K = 25 と K = 9 でコンパイルし、62 組すべてで `cmp` が一致します
（§5）。そのうえで、レジスタ割付の結果は関数ごとに、11 章で証明した検査器 `Sable.checkRegalloc` に
通してから書き出します。つまり `sablec` が出すコードには、**毎回**定理 `regalloc_sound` が当てはまります
（§3）。

| ファイル | 中身 | 対応する Python |
|---|---|---|
| `SableCMain.lean` | `sablec` の本体（引数の解釈と、前半・後半の呼び出し） | `__main__.py` |
| `SableC/Quad.lean` | 前半と後半の境界の型（Quad IR） | `quad.py` |
| `SableC/Source.lean` `Lexer.lean` `Ast.lean` `Parser.lean` | 字句解析・構文木・LL(1) の再帰下降 | `source.py` `lexer.py` `ast.py` `parser.py` |
| `SableC/Types.lean` `Semant.lean` | 型、意味解析、逃避解析 | `types.py` `semant.py` |
| `SableC/Lower.lean` | 下降（AST → Quad IR） | `lower.py` |
| `SableC/Front.lean` | 前半の入口 `SableC.Front.compile` | `driver.front` |
| `SableC/QuadJson.lean` `QuadRead.lean` | Quad IR の JSON の読み書き（[`lean/QUAD.md`](../lean/QUAD.md)） | `quadjson.py` |
| `SableC/Cfg.lean` | 到達不能ブロックの除去、ジャンプの短絡、配置 | `cfg.py` |
| `SableC/Assem.lean` `Select.lean` | 命令の形と命令選択 | `assem.py` `select.py` |
| `SableC/Liveness.lean` `Regalloc.lean` | 生存解析と反復レジスタ融合、証明書づくり | `liveness.py` `regalloc.py` |
| `SableC/Emit.lean` `Runtime.lean` | フレーム・データ・ランタイムの出力 | `emit.py` `runtime/crt0.s` `rt.s` |
| `SableC/Back.lean` | 後半の入口 `SableC.Back.compile` | `compiler.compile_module` |

依存は 11 章と同じく、Lean 4.15.0 に同梱のもの（`Lean.Data.Json`、`Std.Data.HashMap` など）だけです。
`sorry` はありません。停止性の証明が面倒なところ（再帰下降の構文解析、AST を下る意味解析と下降の
相互再帰、型の表をたどる関数）は `partial def` にしています。どこを `partial` に残したかは §7 に
まとめました。

---

## 1. 全体の形

`SableCMain.lean` の中心は、前半と後半をつなぐ数行です。

```lean
match SableC.Front.compile text with                       -- ソース → Quad IR
| .error ds => for d in ds do IO.eprintln s!"{src}:{d}"    -- ファイル名:行:桁: メッセージ
| .ok m =>
  if let some q := a.quad then
    IO.FS.writeFile q (SableC.QuadJson.render m)           -- --emit-quad
  match SableC.Back.compile m a.k with                     -- Quad IR → .s
  | .error e => IO.eprintln s!"sablec: {e}"                -- BackError の文
  | .ok asm => IO.FS.writeFile (a.out.getD (defaultOut src)) asm
```

```
SableC.Front.compile : String → Except FrontError SableC.Module     -- FrontError = List Diag
    構文解析 ─ 意味解析 ─ 下降
SableC.Back.compile  : SableC.Module → (k : Nat := 25) → Except BackError String
    tidy ─ 命令選択 ─ IRC ─ checkRegalloc ─ emit
```

2 つの半分は、別々のエージェントが並行して書きました。境界の型 `SableC.Quad` と、その JSON の形
（`lean/QUAD.md`）を先に決めておいたので、それぞれを Python の残り半分と組み合わせて試せます。

- 前半だけ：`sablec-front prog.pas out.json` → Python の後半 `python3 -m sable out.json --run`
- 後半だけ：`python3 -m sable prog.pas --emit-quad out.json` → `sablec-back out.json out.s`

実際に動かすとこうなります（`examples/gcd.pas`）。

```
$ sablec gcd.pas --emit-quad gcd.json
$ python3 -m sable gcd.pas -O0 -o gcd.py.s
$ cmp gcd.s gcd.py.s && echo identical
identical
$ python3 -m sable.asm gcd.s -o gcd && qemu-riscv64 gcd
21 1 9
385 338350
```

`gcd.s` のうち `Gcd` の部分です。5 章以降の最適化を通っていないので、`b <> 0` の検査が 2 回あり、
0 除算の検査も残っています。

```
P.Gcd:
.LP.Gcd.B0:
    li t0, 0
    li t0, 0
.LP.Gcd.B2:
    bne a1, zero, .LP.Gcd.B3
.LP.Gcd.B4:
    mv t0, a0
.LP.Gcd.B1:
    mv a0, t0
    ret
.LP.Gcd.B3:
    bne a1, zero, 1f
    call __rt_error200
1:
    rem t0, a0, a1
    mv a0, a1
    mv a1, t0
    j .LP.Gcd.B2
```

前半が書く Quad の JSON は、キーの順序と空白が Python と違います。ただし、JSON の値としては等しくなります。

```
$ python3 -c "import json; print(json.load(open('gcd.json')) == json.load(open('gcd.py.json')))"
True
```

誤りの報告も Python と同じ形です。

```
$ sablec bad.pas
bad.pas:4:3: cannot assign Char to Integer
bad.pas:5:3: 'b' is not declared
bad.pas:5:3: cannot assign to this expression
$ echo $?
1
$ sablec gcd.pas --k 8
sablec: --k must be between 9 and 25: a0..a7 are needed for every call
```

---

## 2. 前半 — 同一性と横の表をどう写したか

Python の前半は、オブジェクトの**同一性**に頼っています。Lean には同一性がないので、前半を移すとき
いちばん手間がかかったのはここです。Python でこの性質に頼っているところは 3 つあります。

**型は同一性で比べる。** Turbo Pascal は名前等価なので、別々に宣言した `array[1..3] of Integer`
どうしは、見た目が同じでも別の型です。`types.py` では `t1 is t2` で比べています。また、`^Node` のような
前方参照のポインタ型は、作った後で行き先を書き換えます。

Lean 版（`Types.lean`）では、型をすべて 1 つの表 `TyTab := Array TyD` に置き、その添字
`Ty := Nat` で指します。**添字が等しいこと**が同一性です。表の先頭には `Integer`、`Boolean`、`Char`
などを固定の添字で置いています。前方参照は、行き先が `none` の `.pointer` をいったん表に入れ、宣言部の
終わりで表の中身を書き換えて解決します（`Semant.lean` の `pending`）。

```lean
inductive TyD where
  | int | bool | char
  | enum (name : String) (members : Array String)
  | array (index elem : Ty) (name : String)
  | pointer (target : Option Ty) (name : String)            -- none は前方参照が未解決
  ...
abbrev TyTab := Array TyD
def INTEGER : Ty := 0
def BOOLEAN : Ty := 1
```

**意味解析の結果は、節をキーにした横の表に入れる。** `semant.py` は AST を変えません。そのかわり、
`dict[Expr, Type]` のような表に「この式の型」「この名前が指す記号」を入れます。`ast.py` の節は
`eq=False` なので、キーは節の**同一性**です。

Lean の帰納型の値には同一性がありません。そこで構文解析器が、式（と一部の文）に**通し番号**を振ります
（`Parser.lean` の `fresh`）。

```lean
inductive Expr where
  | intLit (n : Nat) (pos : Pos) (value : Int)        -- n が通し番号
  | name (n : Nat) (pos : Pos) (nm : Name)
  ...
```

意味解析の結果 `Info` は、この番号をキーにした `HashMap` の集まりです（`types`、`refs`、`consts`、
`calls`、`setCtx`、`forVars`）。同じ形の式が 2 か所にあっても番号が違うので、Python の同一性と
同じように区別できます。

**記号は後から書き換わる。** 逃避解析は、変数を宣言した後で「実は内側の手続きから使われている」と
分かると、その記号の `escapes` を立てます。Python ではオブジェクトの属性を書き換えるだけです。
Lean 版では変数と手続きの記号も表（`vars : Array VarSym`、`rts : Array RoutineSym`）に置き、
添字 `VId`・`RId` で指します。書き換えるのは表の中身です。

もう 1 つ、**順序**も同一性と同じくらい効きます。Python の `dict` は挿入順を保つので、スロットの並び
（フレームでのオフセット）や文字列定数の並びは、作った順で決まります。`Lower.lean` は、`HashMap`
で引けるようにしたうえで、作った順を別の配列（`slotOwner` など）に持っています。そのため出力の
並びが Python と同じになります。誤りの一覧も、集めてから行・桁の順に並べます（`sortDiags`）。

---

## 3. 後半 — 検査器を関門にする

後半は `cfg.py`・`select.py`・`liveness.py`・`regalloc.py`・`emit.py` を、ほぼ 1 関数ずつ写したもの
です。アルゴリズムは 7〜9 章のとおりです。違うのは `Back.lean` の次の部分です。

```lean
def compileFunction (f0 : Function) (k : Nat) (nextSlot : Nat) := do
  let f ← Cfg.tidy f0
  let colours ← Assem.colours k
  let (instrs, nt) ← Select.select f (Assem.CALLEE.filter colours.contains)
  let r ← Regalloc.allocate f.name instrs k nt nextSlot
  let result := Regalloc.applyColour r.code r.colour
  let cert := Regalloc.certificate r.code r.colour colours result
  if !Sable.checkRegalloc cert then
    throw (.rejected f.name ((Sable.regallocChecks cert).filter (!·.2) |>.map (·.1)))
  ...
  return (f, result, r.nextSlot)
```

`certificate` は、Python が JSON に書く証明書と同じものを、検査器の型 `Sable.RegallocCert` で直接
作ります。中身は、割付前の命令列、生存集合、色、割付後の命令列 `result` です。それを 11 章の
`checkRegalloc` に渡し、`false` ならその関数の名前と、通らなかった検査の名前を付けて止まります
（`BackError.rejected`。表示は `P.Q: register allocation rejected by the checker: ...`）。JSON を通さないので、11 章 §8 に
書いた「JSON の読み込みは証明していない」という穴も、ここにはありません。

肝心なのは、**emit が受け取るのは `result` そのもの**だということです。

```lean
theorem regalloc_sound (cert : RegallocCert) (hc : checkRegalloc cert = true) (sem : Sem V M) ... :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m
```

定理が述べているのは `cert.result` です。`sablec` がアセンブリにするのも、検査器が受理した
`result` の配列そのものです。Python では、証明書を書き出すことと `.s` を書くことが別々でした
（11 章 §9 の「Lean が検査した命令列から .s を書き出す」は、まだありません）。それに対して
`sablec` では、**検査を通ったものだけが出力になる**ので、出したコードの割付には毎回この定理が
当てはまります。

なお、検査器の `Sable.Instr` にはスロットの番号（`{off}` の置き換え先）がありません。そこで後半は、
自前の `Assem.Instr`（スロットつき）の列から検査器の命令列を `toMach` で作り、それを検査にかけて
います。検査器は、`result` の文字列・`defs`・`uses`・`jumps` が割付前の色付けと一致することを確かめ
ます。スロット番号は割付前の命令から写しただけのもので、検査の対象ではありません。11 章 §9 に
書いたとおり、スピル、フレーム、プロローグとエピローグも、定理の外です。

### 3.1 ST モナドとスタック

IRC は、配列と集合を何千回も書き換えるアルゴリズムです。Lean の配列は、参照が 1 つしかなければ
その場で書き換えられます。しかし、構造体の欄から取り出した配列を書き換えると、構造体と取り出した
値の 2 か所から参照されているので、**丸ごとコピー**になります。そこで状態は `ST σ` の参照
（`ST.Ref σ (Array Nat)` など）に持ち、`ref.modify` で書き換えます。`modify` は中身をいったん
取り出してから書き換えるので、参照が 1 つのまま、その場で書き換えられます。

ところが、これで大きな関数（1 万 8 千命令）を割り付けると、落ちました。

```
Stack overflow detected. Aborting.
```

スタックをたどると、同じ 3 つのフレームが何千回も繰り返していました。

```
#7735 Std.Range.forIn'.loop._at.SableC.Regalloc.G.build._spec_7._rarg._lambda_4
#7736 Std.Range.forIn'.loop._at.SableC.Regalloc.G.build._spec_7._rarg._lambda_4._boxed
#7737 Std.Range.forIn'.loop._at.SableC.Regalloc.G.build._spec_7._rarg
#7738 SableC.Regalloc.G.build._rarg
```

`ST` の中の `for` ループの本体に、`let mut` と `if let ... then` があると、do 記法はその後ろを
**継続のクロージャ**（`_lambda_4`）にします。次の周回の呼び出しがそのクロージャの中に入るので、
末尾呼び出しにならず、周回ごとにスタックが伸びます。小さな実験で確かめると、こうなりました。

- 本体を**別の関数に分け**、ループは `for k in [0:n] do buildInstr g ...` の 1 行だけにする：100 万周でも平気。
- `let rec go k := do ...; go (k + 1)` と自分で再帰する：100 万周で落ちる。
- `repeat if !(← step g) then break`：平気。

そこで、長く回るループ（Build の命令ごと、MakeWorklist、AssignColors、主ループ、emit の命令ごと）は
どれも、本体を 1 つの関数にし、ループ自身は呼び出し 1 つだけにしました。`Regalloc.lean` の
`buildInstr` の注釈に、この理由を書いてあります。

### 3.2 Python の不具合を 1 つ見つけた

後半を大きな関数で試しているうちに、Python 側の不具合が見つかりました。ループの中に if-else が
多くある関数で、`regalloc.py` が収束しなかったのです。原因は 2 つ重なっていました。

1. `loop_depth` が「前のラベルへの飛越し」を**すべて**ループと数えていた。配置では、then 部が合流
   ブロックの**後ろ**に置かれることがあり、そこからの `j` も後ろ向きです。そのため、ループの外の
   命令の深さが数百になっていました。
2. スピルで作った temp（二度とスピルしない）の優先度を `INF = 2^60` で表していた。深さが 18 を
   超えると、`10.0 ** depth` のコストがそれを上回ります。その結果、割付器は自分の作った temp を
   スピルし続け、Python はメモリを使い果たして殺されました。深さが 308 を超えると、
   `10.0 ** depth` そのものが `OverflowError` になります。

Python 側は、自然ループ（`h` が `k` を支配するときだけループと数え、本体を逆にたどる）、
`10.0 ** min(depth, 300)`、優先度の組 `(スピル禁止か, cost/degree)` の辞書順比較、の 3 点で直しました。
Lean 版の `loopDepth` と `selectSpill` も同じ形にしてあります。直した後は、問題の関数（2400 命令と
4600 命令）でも、両者の出力は一致します。

---

## 4. ランタイム

`emit.py` は、プログラムの後ろにランタイム（`runtime/crt0.s` と `rt.s` をこの順につないだもの）を
そのまま付けます。Lean 版では、それを文字列リテラルとして `SableC/Runtime.lean` に埋め込みました。
この文字列は手で書かず、`lean/tests/gen-runtime.sh` で生成します。Lean の文字列の継続行
（行末の `\`）は、次の行の先頭の空白を読み飛ばします。そのため、字下げの最初の 1 文字だけを
`\x20` と書いています。

```
"\
# Sable start-up code: the entry point of every executable, static or dynamic.\n\
...
\x20   .text\n\
\x20   .globl _start\n\
_start:\n\
```

`tests/back.sh` は最初に、次の 2 つを確かめます。`gen-runtime.sh` の出力が `Runtime.lean` と同じで
あること。`sablec-back --runtime` が出す文字列が `crt0.s + rt.s` とバイト単位で同じであること。
`rt.s` を直したのに `Runtime.lean` を作り直し忘れると、ここで落ちます。

---

## 5. Python とバイト単位で同じ

`sablec` の出力は、Python の `python3 -m sable prog.pas -O0 --k K` の出力と、ファイルとして同じです。

```
$ for k in 25 9; do for p in examples/*.pas; do ...
    sablec $p -o l.s --k $k; python3 -m sable $p -O0 --k $k -o p.s; cmp -s l.s p.s || echo DIFF
  done; done
62 compared, 0 differ
```

同じになるのは、アルゴリズムの細部まで写したからです。たとえば次のような点です。

- Simplify は最小番号のノード、Coalesce は最小番号の move、SelectSpill は優先度が最小で、同点なら最小番号。
  集合の反復順に左右されない選び方は Python 側で決めてあったので、Lean は同じ規則に従うだけで済みます。
- ブロックの配置は、Python の `dict` の挿入順（= JSON の `blocks` の順）で反復した結果に合わせます。
- 分岐の落下先のラベル名 `.LP.Gcd.B3.f17` の番号（その時点の命令数）や、スピルのスロットの番号
  （1000000 から）まで同じです。
- `select` は、命令が 900 を超えると長い分岐の形でやり直します（`1f` を使う形）。

試験は 4 本あります。

| スクリプト | 何をつなぐか | 結果 |
|---|---|---|
| `bash lean/tests/front.sh` | Lean の前半 → Python の後半（`-O0` と `-O`）。誤りのあるプログラムでは、診断の文字列が Python と同じであること | 92 passed |
| `sh lean/tests/back.sh` | Python の前半（`--emit-quad`）→ Lean の後半 → GNU as/ld → qemu。K = 25 と 9。ランタイムの一致も | 63 passed |
| `sh lean/tests/sablec.sh` | `sablec` だけ → Sable のアセンブラ・リンカ（13 章）→ qemu。K = 25 と 9 | 62 passed |
| `pytest tests/test_sablec.py` | 上と同じものを pytest から。誤りの報告の形も | 63 passed |

`back.sh` と `sablec.sh` は、各例題の標準出力を `examples/X.out` と比べ、終了コードを `X.code`
（なければ 0）と比べます。Python の出力とは比べていません。Python とのバイト単位の比較は、上の
`cmp` のループで行っています。

---

## 6. 速さ

例題では、どちらも一瞬です。

| | Lean（`sablec`） | Python（`-O0`） |
|---|---|---|
| 1 例題をコマンドで（起動込み） | 30〜45 ms | 約 100 ms |
| 全例題をコマンドで（19 例題だった時点） | 0.73 s | 1.90 s |
| 全例題をプロセス内で（起動なし。19 例題だった時点） | — | 0.14 s |

Lean の 30 ms は、ほぼ起動の時間です（`sablec-back --runtime` で文字列を 1 つ出すだけでも 30 ms
かかります）。

大きな手続きでは事情が変わります。[12 章](12-speed.md)の `bench/big.py` が作る手続き（変数 60 個が
ほぼずっと生きている）での結果です。

| n | 命令数（選択後） | K | Lean 合計（検査器を速くする前） | Lean 合計 | Python（`-O0`） |
|---|---|---|---|---|---|
| 200 | 2766 | 25 | 0.57 s | 0.15 s | 0.19 s |
| 800 | 9354 | 25 | 5.9 s | 0.43 s | 0.51 s |
| 2000 | 22530 | 25 | 33.9 s | 1.3 s | 1.52 s |
| 2000 | 22508 | 9 | 10.1 s | 0.6 s | 1.01 s |

（`sablec` をコマンドとして測った時間です。後ろの 3 列は、他の仕事が載った機械で測ったので 2 割ほど
ぶれます。）

**割付そのものは Python より速い**です。n = 2000 で、Python は全体で 1.5 秒かかりますが、Lean の
割付は 0.6 秒です。前は**検査器**が遅く、時間のほとんどがそこにかかっていました。11 章の検査器の
仕様は、証明を書きやすいように命令列も生存集合も `List` で持っています。`p[i]?`・`lo.getD i`・
`labelPos` はどれも先頭からたどるので、検査全体は命令数の 2 乗でした（n = 2000 で検査だけで 37 s）。

今は、同じ答えを返す速い実装（`Array`・`Std.HashMap`・`Std.HashSet`）を書いて仕様と等しいことを
証明し、`@[csimp]` でコンパイラに置き換えさせています（[11 章](11-lean.md) §8.1、
[12 章](12-speed.md) 4 節）。`SableC/Back.lean` は今までどおり `Sable.checkRegalloc` を呼び、
定理 `regalloc_sound` もそのまま当てはまります。出力する `.s` は前と 1 バイトも変わりません。

---

## 7. Lean らしい書き方に直す

最初の版は、Python を 1 関数ずつ写すことを優先したので、Python の形がそのまま残っていました。
字句の種類・演算子・引数の渡し方・組み込み手続きを文字列で持ち、`if name == "inc" ...` と
文字列を比べて場合分けしていました。`partial def` が 67 個、`while` が 26 個ありました。
出力を 1 バイトも変えずに、これを Lean らしい形に直しました。

**文字列の印を帰納型にする。** 次のものを帰納型にし、表示する綴りは 1 つの関数にまとめました。
メッセージに出る綴りは、その関数だけが作ります。

| 型 | 構成子 | 綴りの関数 | 前は |
|---|---|---|---|
| `Kw`（`Lexer.lean`） | `begin`、`if_`、`while_` など 38 個 | `Kw.spelling` | `.keyword` の字句の文字列 |
| `Punct`（`Lexer.lean`） | `assign`、`dotdot`、`lparen` など 22 個 | `Punct.spelling` | `.sym` の字句の文字列 |
| `TokKind`（`Lexer.lean`） | `ident name`、`int v`、`kw k`、`sym s`、`directive body` … | — | 種類 `K` と値 `TokVal` の 2 つの欄 |
| `A.UnOp`・`A.BinOp`（`Ast.lean`） | `neg`、`not`、`add`、`in_`、`shl` … | `spelling` | `op : String` |
| `A.ParamMode`（`Ast.lean`） | `val`、`var`、`const` | — | `"val"` `"var"` `"const"` |
| `VarKind`（`Semant.lean`） | `local_`、`param`、`result`、`typedConst` | — | `"local"` など |
| `Builtin`（`Semant.lean`） | `write`、`inc`、`break_` など 27 個 | `Builtin.name` | 名前の文字列 |
| `CallTarget.cast`（`Semant.lean`） | 型変換 `Char(65)` | — | 組み込みの名前 `"cast"` |
| `TyKind`（`Types.lean`） | `int`、`enum`、`pointer` … | — | 番号 `tag : Nat` |
| `Regalloc.MoveState` | `idle`、`work`、`active` … | — | `UInt8` の定数 |

Lean の予約語と重なる構成子は、AST の `if_`・`while_` と同じく末尾に `_` を付けます。
意味解析の組み込み手続きは、`if name == "read" || name == "readln" then ...` の連なりから、
`match b with | .read | .readln => ...` になりました。`match` は全ての構成子を尽くしているかを
Lean が確かめるので、前にあった「unknown builtin」の枝は要らなくなりました。

**誤りを型にする。** 前半の誤りは `Diag`（位置とメッセージの構造体）で、前半全体は
`Except FrontError Module`（`FrontError := List Diag`）を返します。`toString` が `行:桁: メッセージ`
を作り、`sablec` はその前にファイル名を付けます。後半の誤りは帰納型 `BackError` です。

```lean
inductive BackError where
  | kTooSmall
  | missingBlock (fn : String) (b : BlockId)
  | rejected (fn : String) (why : List String)
  | noConvergence (fn : String)
  ...
instance : ToString BackError where
  toString
    | .missingBlock fn b => s!"{fn}: missing block {b}"
    | .rejected fn why => s!"{fn}: register allocation rejected by the checker: {", ".intercalate why}"
    ...
```

**モナドに名前を付ける。** 各段の状態は、名前のついたモナドに持ちます。

| モナド | 定義 | 誤り |
|---|---|---|
| `LexM` | `StateT LexState (Except Diag)` | 最初の誤りで止まる |
| `ParseM` | `StateT PState (Except Diag)` | 最初の誤りで止まる |
| `CheckM` | `StateM CState` | 投げずに `errors` に集め、最後に位置順に並べる |
| `LowerM` | `StateT LState (Except Diag)` | 内部の誤りだけ |
| `SelectM` | `StateT St (Except BackError)` | — |

IRC は前と同じく `ST σ` の参照に状態を持ちます（§3.1）。

**再帰とループ。** 次のものは `partial` をやめました。

- 字句解析は全部。空白・数字・識別子を読む `readWhile` と注釈の読み飛ばしは、残りの文字数で抑えた
  `for` にしました。注釈の後で `next` を呼び直していた再帰は、`repeat` の中で空白と注釈を飛ばす形に
  しました。
- `isDesignator`、`constRoot`、`addressTaken`（式を下る構造的な再帰）。
- `typeExpr`、`checkInit`、`encodeInit`（`List.attach` で要素が元の節より小さいことを持ち回す
  整礎再帰。`typeExpr` だけは `decreasing_by` に 2 行を書きました）。
- `parseArgs`（引数のリストの構造的な再帰）、`identList` などの、もともと再帰していないもの。

`partial` に残したのは次のものです。再帰下降の構文解析（`expr` から `factor` を通って `expr` に
戻る相互再帰。字句の位置が進むことで止まりますが、それを型に書くと全ての関数に証明が要ります）、
意味解析と下降の式・文の相互再帰（引数の `List` を `for` で回しながら `expr` を呼ぶので、構造的な
再帰にならない）、型の表をたどる `baseOf`・`sizeOf`・`alignOf`・`showTy`（型は表の添字なので、
構造に沿った再帰ではない）。数は 67 から 53 になりました。

`while` は 26 から 11 になりました。区切りのついた並び（`a, b, c` や `s1; s2`）は `sepBy1` に
まとめ、`emit` のバイト列の 16 個ずつの区切りは `for k in [0:init.size:16]` にしました。残る
`while` は、生存解析の不動点の反復、整列した配列の併合、IRC の作業リスト、深さ優先探索のスタック、
命令の書式の `` `d0 `` を探す走査、区切り記号が続く間だけ読む構文解析（`sepBy1` の中など）の
ように、`while` で書くのがいちばん素直なものです。

ほかに、モジュールの中だけで使う補助の定義は `private` にし、公開する定義には `/-- -/` の説明を
付けました。

**確かめ方。** 直す前の `sablec`・`sablec-front`・`sablec-back`・`sable-check` を取っておき、
直した後のものと、同じ入力で出力をすべて比べました。入力は、例題（ユニットも）、`lean/tests/front`、
`bench/programs`、`tests/front.sh` の誤りのあるプログラム 48 本、例題の字句を 1 つ消す・入れ替える・
足す・途中で切るの 600 本、組み込み手続きの使い方を誤ったもの 18 本（1 本に 89 個の誤り）、
`bench/big.py` の n = 200 です。それぞれについて K = 25 と 9 の `.s`、`--emit-quad` の JSON、標準
エラー、終了コードを比べ、約 8400 個のファイルがすべてバイト単位で同じでした。速さも変わりません
（n = 2000 で K = 25 が 1.14 s → 1.12 s、K = 9 が 0.53 s → 0.52 s。5 回の平均）。

---

## 8. まだしないこと

- **SSA と最適化**（4〜6 章）。`sablec` は `-O0` の道筋だけです。Lean 版の SSA 構築などは
  ありません。
- **ユニットと動的リンク**（付録 B）。Python 側のユニットの仕組み（`Module.exports`、`.globl` の付け方、
  ユニットごとの出力）は写していません。Lean の `SableC.Module` には `exports` の欄がありません。
  `sablec` が書くのは、ランタイムをつないだ 1 つの `.s` だけです。
- **ナイーブな割付器**（`--regalloc naive`）、`--dump`、`--viz`、`--cert`。
- **割り付けの後の長い分岐の選び直し**（[18 章 §7](18-targets.md)）と、**ほかの機械**（`--target`）。`sablec` は選択時の「900 命令」の規則だけを持ちます。例題の `-O0`・IRC では選び直しが起きないので、出力は Python と一致します。
- **スピルとフレームの証明**。§3 のとおり、定理が当てはまるのはスピル後の命令列の割付までです。
  スピルの書き換え、`{off}` の置き換え、プロローグとエピローグは、Python 版と同じく信用しています。

---

[← 16. 性質に基づく試験](16-props.md) ／ [目次](index.md) ／ [18. 3 つの機械 →](18-targets.md)
