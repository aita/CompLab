# 17. Lean だけのコンパイラ — sablec

[11 章](11-lean.md)の検査器は、Python のコンパイラが書いた証明書を**外から**確かめるものでした。
この章で扱う `sablec` は、そこからもう一歩進めたものです。**コンパイラそのもの**を Lean で書き直し、
Python を使わずに `.pas` から RISC-V のアセンブリまでを作ります。

```
cd lean
lake build sablec
.lake/build/bin/sablec prog.pas [-o prog.s] [-c] [-I DIR] [--k N] [--emit-quad out.json]
                         [-O | -O0] [--dump quad,ssa,opt,dessa,asm,alloc,peep,sched] [--skip PASS,...]
                         [--list-passes]
                         [--stats] [--cert cert.json] [--verify] [--viz page.html]
```

`--stats`・`--cert`・`--verify`・`--viz` も、Python と同じ形のものを書きます（§10）。

既定は Python と同じく `-O` で、Python の `-O` と同じ SSA と最適化の道筋を通ります（§9）。
`-O0` の段の構成は、Python 版の `-O0 --regalloc irc`（SSA と最適化を飛ばす道筋）と同じです。

**基準は Python です。** `sablec` に求めるのは、Python と**同じように動く**プログラム（同じ出力、同じ終了
コード、同じ実行時エラー）を書くこと、同じ診断を出すこと、そして自分の証明書が検査器に通ることです。
Python と同じ命令の列を、バイト単位で同じに書くことは求めません（§5）。今は全例題（71 本）を K = 25 と
K = 9 でコンパイルして、`-O0` でも `-O` でも、`.s` が Python のものと 1 つも違いませんが、それは試験の
条件ではなく、試験（`lean/tests/*.sh` と `tests/test_sablec.py`）は違うファイルの数を参考として知らせる
だけです。そのうえで、レジスタ割り付けの結果は関数ごとに、11 章で証明した検査器 `Sable.checkRegalloc` に
通してから書き出します。つまり `sablec` が出すコードには、**毎回**定理 `regalloc_sound` が当てはまります
（§3）。

| ファイル | 中身 | 対応する Python |
|---|---|---|
| `SableCMain.lean` | `sablec` の本体（引数の解釈と、前半・後半の呼び出し、ユニットごとの `.s`） | `__main__.py` |
| `SableC/Quad.lean` | 前半と後半の境界の型（Quad IR） | `quad.py` |
| `SableC/Source.lean` `Lexer.lean` `Ast.lean` `Parser.lean` | 字句解析・構文木・LL(1) の再帰下降 | `source.py` `lexer.py` `ast.py` `parser.py` |
| `SableC/Types.lean` `Semant.lean` | 型、意味解析、逃避解析 | `types.py` `semant.py` |
| `SableC/Lower.lean` | 下降（AST → Quad IR） | `lower.py` |
| `SableC/Front.lean` | 前半の入口 `SableC.Front.frontFile`（ユニットを探して読む。§8）、`merge` | `driver.py` |
| `SableC/QuadJson.lean` `QuadRead.lean` | Quad IR の JSON の読み書き（[`lean/QUAD.md`](../lean/QUAD.md)） | `quadjson.py` |
| `SableC/Cfg.lean` | 到達不能ブロックの除去、ジャンプの短絡、配置 | `cfg.py` |
| `SableC/Assem.lean` `Select.lean` | 命令の形と命令選択 | `assem.py` `select.py` |
| `SableC/Liveness.lean` `Regalloc.lean` | 生存解析と反復レジスタ融合、証明書づくり | `liveness.py` `regalloc/` |
| `SableC/Emit.lean` `Runtime.lean` | フレーム・データ・ランタイムの出力 | `emit.py` `runtime/crt0.s` `rt.s` |
| `SableC/Back.lean` | 後半の入口 `SableC.Back.compile` | `compiler.compile_module` |
| `SableC/Opt/*.lean` | -O の道筋（SSA、スカラーとループの最適化、昇格、展開、後半の -O。§9） | `ssa/` `opt/` `loop/` `pipeline.py` `cfg.py` |
| `SableC/Opt/Report.lean` `SableC/PyJson.lean` | 証明書と `--viz` の記録を JSON の値に、それを Python の `json.dumps` と同じ文字列に（§10） | `trace.py` `regalloc.certificate` `viz/page.py` |
| `SableProof/Check.lean` | `sable-check` の検査（`--verify` がその場で使う。§10） | `compiler.checker` で呼ぶ `sable-check` |

依存は 11 章と同じく、Lean 4.15.0 に同梱のもの（`Lean.Data.Json`、`Std.Data.HashMap` など）だけです。
`sorry` はありません。停止性の証明が面倒なところ（再帰下降の構文解析、AST を下る意味解析と下降の
相互再帰、型の表をたどる関数）は `partial def` にしています。どこを `partial` に残したかは §7 に
まとめました。

---

## 1. 全体の形

`SableCMain.lean` の中心は、前半と後半をつなぐ数行です。

```lean
let parts ← match ← SableC.Front.frontFile src text a.search.toList (full := !a.compileOnly) with
  | .ok ps => pure ps                                       -- ソース → モジュールごとの Quad IR
  | .error e => for l in e.lines do IO.eprintln l; return 1 -- ファイル名:行:桁: メッセージ
...
for p in parts do                                           -- Quad IR → .s（モジュールごと）
  match compileModule a.opt cfg p.module (runtime := !alone && !p.isUnit) with
  | .error e => IO.eprintln s!"sablec: {e}"; return 1       -- 後半の誤りの文
  | .ok out => outs := outs.push out                        -- .s と段ごとのダンプ
```

ユニットを使わないプログラムでは `parts` はプログラムの 1 つだけで、`.s` もランタイムをつないだ
1 つです。`compileModule` は、`-O`（既定）なら `SableC.Opt.compile`（§9）を、`-O0` なら
`SableC.Opt.compileO0` を呼びます。`compileO0` は関数ごとに `SableC.Back.compileFunction` を呼ぶもので、
`.s` は後半だけの `sablec-back` が使う `SableC.Back.compile` と同じです。§2〜§7 は、主にこの `-O0` の
道筋の話です。

```
SableC.Front.frontFile : String → String → List String → Bool → IO (Except Located (List Part))
    構文解析 ─（uses のユニットのファイルを探して読む。§8）─ 意味解析 ─ 下降   -- Located = ファイル + List Diag
SableC.Opt.compile   : SableC.Module → Config → Except String Output          -- -O（§9）
    その場の更新・展開・昇格 ─ SSA ─ 最適化 ─（検査器）─ SSA から出る ─ 命令選択 ─ IRC ─ checkRegalloc ─ emit
SableC.Back.compile  : SableC.Module → (k : Nat := 25) → (runtime : Bool := true) → Except BackError String
    tidy ─ 命令選択 ─ IRC ─ checkRegalloc ─（届かなければ長い分岐で選び直し）─ emit       -- -O0
```

2 つの半分は、別々のエージェントが並行して書きました。境界の型 `SableC.Quad` と、その JSON の形
（`lean/QUAD.md`）を先に決めておいたので、それぞれを Python の残り半分と組み合わせて試せます。

- 前半だけ：`sablec-front prog.pas out.json` → Python の後半 `python3 -m sable out.json --run`
- 後半だけ：`python3 -m sable prog.pas --emit-quad out.json` → `sablec-back out.json out.s`

実際に動かすとこうなります（`examples/gcd.pas`、`-O0`）。

```
$ sablec gcd.pas -O0 --emit-quad gcd.json
$ python3 -m sable gcd.pas -O0 -o gcd.py.s --emit-quad gcd.py.json
$ cmp gcd.s gcd.py.s && echo identical      # 今は同じ（求めてはいない。§5）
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
usage: sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--k K] [--dump DUMP]
              [--emit-quad JSON] [--skip PASSES] [--list-passes] [source]
sablec: error: --k must be between 9 and 25: a0..a7 are needed for every call
$ sablec gcd.pas -O -O0
usage: sablec [-h] ...
sablec: error: argument -O0: not allowed with argument -O
```

コマンド行は Python の argparse と同じに読みます（`SableC/ArgParse.lean`、SableOCaml の
`pyargparse.ml` と同じ写し）：長いオプションの一意な頭（`--du` は `--dump`）、`--k=9`、`-cO`、
`--k` の値は Python の `int()`（`+9`、`1_0`）、`-O` と `-O0` は互いに排他。誤りは使い方と
`sablec: error: …` で終了コード 2、`cannot read` のファイル名は pathlib の綴りです。
Python だけのオプション（`--target aarch64`、`--run` など）は誤りとして断ります。`-o` を省いたときの出力の名前も Python（`Path.with_suffix(".s")`）と同じで、
ファイル名の最後の拡張子を `.s` に替えます（`a.pas` → `a.s`、`E.PAS` → `E.s`、`a.txt` → `a.s`、
拡張子がなければ足す）。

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

後半は `cfg.py`・`select.py`・`liveness.py`・`regalloc/`・`emit.py` を、ほぼ 1 関数ずつ写したもの
です。アルゴリズムは 7〜9 章のとおりです。違うのは `Back.lean` の次の部分です。

```lean
def compileFunction (f0 : Function) (k : Nat) (nextSlot : Nat) := do
  let f ← Cfg.tidy f0
  let colours ← Assem.colours k
  let callee := Assem.CALLEE.filter colours.contains
  let attempt (f : Function) (long : Bool) (nextSlot : Nat) := do
    let (instrs, nt) ← Select.select f callee long
    let r ← Regalloc.allocate f.name instrs k nt nextSlot
    let result := Regalloc.applyColour r.code r.colour
    let cert := Regalloc.certificate r.code r.colour colours result
    if !Sable.checkRegalloc cert then
      throw (.rejected f.name ((Sable.regallocChecks cert).filter (!·.2) |>.map (·.1)))
    ...
    return (f', result, r.nextSlot)
  let (f', result, ns) ← attempt f false nextSlot
  if outOfReach f' result then attempt { f with nextTemp := f'.nextTemp } true ns
  else return (f', result, ns)
```

最後の 3 行は、[18 章 §7](18-targets.md) の「長い分岐は割り付けの後で決める」です。割り付けた
命令列にまだ短い条件分岐が残っていて、出力段が書く命令数の上限（`maxSize`、Python の `max_size`）が
1024 を超えれば、全ての条件分岐を長い形にして選び直し、元のスロットから割り付け直します。
選び直した方も同じ検査器を通ります。

`certificate` は、Python が JSON に書く証明書と同じものを、検査器の型 `Sable.RegallocCert` で直接
作ります。中身は、割り付け前の命令列、生存集合、色、割り付け後の命令列 `result` です。それを 11 章の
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
`sablec` では、**検査を通ったものだけが出力になる**ので、出したコードの割り付けには毎回この定理が
当てはまります。

なお、検査器の `Sable.Instr` にはスロットの番号（`{off}` の置き換え先）がありません。そこで後半は、
自前の `Assem.Instr`（スロットつき）の列から検査器の命令列を `toMach` で作り、それを検査にかけて
います。検査器は、`result` の文字列・`defs`・`uses`・`jumps` が割り付け前の色付けと一致することを確かめ
ます。スロット番号は割り付け前の命令から写しただけのもので、検査の対象ではありません。11 章 §9 に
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
多くある関数で、割り付け（当時の `regalloc.py`。今の `regalloc/`）が収束しなかったのです。原因は 2 つ重なっていました。

1. `loop_depth` が「前のラベルへの飛越し」を**すべて**ループと数えていた。配置では、then 部が合流
   ブロックの**後ろ**に置かれることがあり、そこからの `j` も後ろ向きです。そのため、ループの外の
   命令の深さが数百になっていました。
2. スピルで作った temp（二度とスピルしない）の優先度を `INF = 2^60` で表していた。深さが 18 を
   超えると、`10.0 ** depth` のコストがそれを上回ります。その結果、割り付け器は自分の作った temp を
   スピルし続け、Python はメモリを使い果たして殺されました。深さが 308 を超えると、
   `10.0 ** depth` そのものが `OverflowError` になります。

Python 側は、自然ループ（`h` が `k` を支配するときだけループと数え、本体を逆にたどる）、
`10.0 ** min(depth, 300)`、優先度の組 `(スピル禁止か, cost/degree)` の辞書順比較、の 3 点で直しました。
Lean 版の `loopDepth` と `selectSpill` も同じ形にしてあります。直した後は、問題の関数（2400 命令と
4600 命令）でも、両者とも収束します。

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

## 5. Python と同じ振る舞い

基準は Python です。`sablec` の試験が求めるのは次の 3 つです。

- **同じ振る舞い**。同じプログラムをコンパイルして動かすと、標準出力と終了コード（実行時エラーの番号も）が
  Python のもの（例題では `examples/X.out` と `X.code`）と同じ。
- **同じ診断**。誤りのあるプログラムでは、誤りの文、その順序、ファイル名、終了コードが同じ。書く `.s` の
  ファイルの名前も同じ。
- **証明書が通る**。`sablec` 自身が書いた証明書を、11 章の検査器 `sable-check` が受理する（§10）。

Python と**バイト単位で同じ** `.s` を書くことは求めません。移植は、Lean らしい書き方を選んでよく、
その結果、命令の選び方や番号の付け方が Python と違ってもかまいません。試験は、Python の `.s`・ダンプ・
報告と違うファイルの数を「情報だけ」として数えて知らせます。

```
$ sh lean/tests/sablec.sh
...
142 passed, 0 failed (0 differ from Python's .s: information only)
```

今は、全例題（71 本）を K = 25 と K = 9 で `-O0` でコンパイルした 142 組すべてで、`.s` が Python と
同じです（`-O` も同じです。§9.3）。そうなっているのは、最初の版を、Python と `cmp` で比べながら
アルゴリズムの細部まで写して作ったからです。たとえば次のような点です。

- Simplify は最小番号のノード、Coalesce は最小番号の move、SelectSpill は優先度が最小で、同点なら最小番号。
  集合の反復順に左右されない選び方は Python 側で決めてあったので、Lean は同じ規則に従うだけで済みます。
- ブロックの配置は、Python の `dict` の挿入順（= JSON の `blocks` の順）で反復した結果に合わせます。
- 分岐の落下先のラベル名 `.LP.Gcd.B3.f17` の番号（その時点の命令数）や、スピルのスロットの番号
  （1000000 から）まで同じです。
- `select` は、命令が 900 を超えると長い分岐の形でやり直します（`1f` を使う形）。2 回目の temp の
  番号は 1 回目の続きからです（Python の `f.new_temp` が関数の数を進めるのと同じ）。
- 割り付けた後で分岐が届かなければ、長い分岐で選び直します（§3）。スピルのスロットと temp の番号は、
  Python と同じく 1 回目の続きから取ります。例題では `inplace.pas` の K = 9 がこれに当たります
  （選択の直後は 900 命令に満たないのに、スピルで 1024 命令を超える）。この選び直しを写す前の
  `sablec` は、大きな関数で、Sable 自身のリンカが `branch offset -4128 does not fit in 13 bits` で
  断る `.s` を出しました。これは振る舞いの誤りなので、今の試験でも落ちます。

バイト単位の一致を求めなくなったので、これからは Lean の側だけを書きやすく直すこともできます。
最初の例が `-O` の集合です（§9.1）。

試験は 7 本あります（数は例題が 71 本のときのもの）。

| スクリプト | 何をつなぐか | 結果 |
|---|---|---|
| `bash lean/tests/front.sh` | Lean の前半 → Python の後半（`-O0` と `-O`）。`examples/units` のプログラムは全てのモジュールを 1 つにまとめた Quad で。誤りのあるプログラムでは、診断の文字列が Python と同じであること（ユニットの予約語、見つからない `uses`、修飾名 `U.T` も） | 228 passed |
| `sh lean/tests/back.sh` | Python の前半（`--emit-quad`）→ Lean の後半 → GNU as/ld → qemu。K = 25 と 9。ランタイムの一致も | 143 passed |
| `sh lean/tests/sablec.sh` | `sablec -O0` だけ → Sable のアセンブラ・リンカ（13 章）→ qemu。K = 25 と 9。Python の `.s` との違いは数えるだけ | 142 passed |
| `bash lean/tests/units.sh` | ユニット（§8）。以下の全てを `-O0` と `-O` で：`examples/units` の 6 本を K = 25 と 9 で、書いた `.s` の名前が Python と同じ、静的にリンクして qemu で `.out` と `.code` のとおり。各ファイルの `-c`。`lean/tests/units/` の 36 の場合の各ファイルを、`-c` ありとなしで：終了コード、誤りの文とその順序とファイル名、書いた `.s` の名前が同じ。`.s` と `--emit-quad` の中身の違いは数えるだけ | 480 passed |
| `bash lean/tests/sablec_opt.sh` | `-O` の振る舞い。全例題を K = 25 と 9 で、全ての段のダンプを書かせながらコンパイルして走らせる（§9.3） | 143 passed |
| `bash lean/tests/sablec_report.sh` | `--stats`・`--verify`・`--cert`・`--viz`（§10）。全例題とユニットのプログラムを `-O`/`-O0` × K = 25/9、`examples/units` の各ファイルの `-c`、`gen(140)` の K = 9。終了コード、書いた `.s` の名前、`certificate accepted`、sablec の証明書を `sable-check` にも。写した sablec の `--viz` と、退けられる証明書の終了コードも | 345 passed |
| `pytest tests/test_sablec.py` | 上と同じもの（ユニットと `-O` の段も。§10 の報告と、証明書を Lean と Python の検査器にかけることも）を pytest から。誤りの報告の形と、コマンド行の読み方も | 870 passed |

`back.sh`・`sablec.sh`・`sablec_opt.sh` は、各例題の標準出力を `examples/X.out` と比べ、終了コードを
`X.code`（なければ 0）と比べます。`sablec.sh` は、あわせて Python の `-O0` の `.s` と違うものの数を
知らせます。上の出力の `0 differ` がそれです。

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

**割り付けそのものは Python より速い**です。n = 2000 で、Python は全体で 1.5 秒かかりますが、Lean の
割り付けは 0.6 秒です。前は**検査器**が遅く、時間のほとんどがそこにかかっていました。11 章の検査器の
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
| `Kw`（`Lexer.lean`） | `begin`、`if_`、`while_`、`unit` など 41 個 | `Kw.spelling` | `.keyword` の字句の文字列 |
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
Lean が確かめるので、前にあった「unknown builtin」の枝は要らなくなりました。この利点を消さないように、
構成子の上の `match` には `| _ =>` を書きません（`Builtin` の場合分け、定数の畳み込み `fold`、
`BinOp.toRel?`・`toArith?`）。構成子を 1 つ足せば、扱っていない `match` で必ず止まります。

これらの型は `deriving DecidableEq` だけを導出します（`BEq` は導出しない）。`==` は `DecidableEq` から
作られる `instBEqOfDecidableEq` になり、`LawfulBEq` が成り立ちます。綴りから構成子を引く表
`Kw.all`・`Punct.all`・`Builtin.all`・`Op.all` は手で書いた並びなので、それぞれに

```lean
theorem mem_all (k : Kw) : k ∈ all := by cases k <;> decide
```

を添えました。構成子を足して並びに入れ忘れると（予約語が識別子になる、組み込みが消える）、ビルドが
止まります。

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

- 字句解析の `partial def` は全部。空白・数字・識別子を読む `readWhile` と注釈の読み飛ばしは、残りの
  文字数で抑えた `for` にしました。注釈の後で `next` を呼び直していた再帰は、`repeat` の中で空白と
  注釈を飛ばす形にしました。ただし、これで字句解析の停止が証明されたわけではありません。`next`
  （空白と注釈を飛ばす）、`string`（`'...'` と `#nn` の並び）、`tokens`（字句を集める）の `repeat` は、
  構文解析の `skipDirectives` などと同じく `Loop.forIn` で、その中身は `partial` なループです。
  どの周回も 1 文字以上読み進むので止まりますが、それは型には書いていません。
- `isDesignator`、`constRoot`、`addressTaken`（式を下る構造的な再帰）。
- `typeExpr`、`checkInit`、`encodeInit`（`List.attach` で要素が元の節より小さいことを持ち回す
  整礎再帰。`typeExpr` だけは `decreasing_by` に `simp_wf`・`omega`・`List.sizeOf_lt_of_mem` の
  数行を書きました）。
- 型の表で部分範囲の親をたどる `baseOf`。たどる鎖は表の大きさより短い（表に循環はない）ので、
  表の大きさを燃料にした全域の関数にしました。
- `SableCMain.lean` の `parseArgs`（コマンド行の引数のリストの構造的な再帰）、`identList` などの、もともと再帰していないもの。

`partial` に残したのは次のものです。再帰下降の構文解析（`expr` から `factor` を通って `expr` に
戻る相互再帰。字句の位置が進むことで止まりますが、それを型に書くと全ての関数に証明が要ります）、
意味解析と下降の式・文の相互再帰（引数の `List` を `for` で回しながら `expr` を呼ぶので、構造的な
再帰にならない）、型の表をたどる `sizeOf`・`alignOf`・`showTy`（配列の要素やポインタの行き先は
表の添字なので、構造に沿った再帰ではない）。`partial def` の数は 67 から 52 になりました（その後、
ユニット（§8）の `Front.load`・`interface`・`loadUses` と、構文解析と意味解析に 1 つずつ増え、今は 57 個です）。

`while` は 26 から 11 になりました。区切りのついた並び（`a, b, c` や `s1; s2`）は `sepBy1` に
まとめ、`emit` のバイト列の 16 個ずつの区切りは `for k in [0:init.size:16]` にしました。残る
`while` は、生存解析の不動点の反復、整列した配列の併合、IRC の作業リスト、深さ優先探索のスタック、
命令の書式の `` `d0 `` を探す走査、区切り記号が続く間だけ読む構文解析（`sepBy1` の中など）の
ように、`while` で書くのがいちばん素直なものです。その後、コマンド行の `ArgParse.lean` に 2 つ増えて 13 個です。
§9 の `Opt/` には、Python の `while` を写した `while` が別に 39 個あります（止まり方は §9.5。積極的な不要コード除去と死んだ store の除去で 5 つ、GVN で 1 つ、部分冗長性の除去で 5 つ増えました）。

ほかに、モジュールの中だけで使う補助の定義は `private` にし、公開する定義には `/-- -/` の説明を
付けました。

**確かめ方。** 直す前の `sablec`・`sablec-front`・`sablec-back`・`sable-check` を取っておき、
直した後のものと、同じ入力で出力をすべて比べました。入力は、例題（ユニットも）、`lean/tests/front`、
`bench/programs`、`tests/front.sh` の誤りのあるプログラム 48 本、例題の字句を 1 つ消す・入れ替える・
足す・途中で切るの 600 本、組み込み手続きの使い方を誤ったもの 18 本（そのうち 1 本は、89 個の誤りを 1 つのプログラムにまとめたもの）、
`bench/big.py` の n = 200 です。それぞれについて K = 25 と 9 の `.s`、`--emit-quad` の JSON、標準
エラー、終了コードを比べ、約 8400 個のファイルがすべてバイト単位で同じでした。速さも変わりません
（n = 2000 で K = 25 が 1.14 s → 1.12 s、K = 9 が 0.53 s → 0.52 s。5 回の平均）。

---

## 8. ユニット

[14 章](14-units.md)のユニットも、Python と同じにコンパイルします。ユニットを使うプログラムは、
使う全てのユニット（間接に使うものも）と一緒にコンパイルし、ユニットごとの `.s`（ユニット名の
小文字 + `.s`、ランタイムなし）をプログラムの `.s` の隣に書きます。プログラムの `.s` だけが
ランタイムを持ちます。書く `.s` の名前と置き場所は Python と同じで、静的にリンクすると同じように動きます
（今は `-O0` でも `-O` でも中身も Python と同じですが、それは求めていません。§5）。

```
$ sablec examples/units/adt.pas -o out/adt.s
$ ls out
adt.s  intqueue.s  intstack.s
$ python3 -m sable.asm out/adt.s out/intstack.s out/intqueue.s -o adt
$ qemu-riscv64 ./adt < examples/units/adt.in; echo "exit=$?"
...
7
Runtime error 201
exit=201
```

`sablec` 自身はリンクしません（§11）。上のように Sable のアセンブラとリンカ（[13 章](13-asm.md)）で
つなぎます。`-c` は 1 つのファイルだけ（ユニットでもプログラムでも）を、ランタイムなしの 1 つの
`.s` にします。そのとき、使うユニットは `implementation` の手前までしか読みません。`-c` なしで
ユニットを渡すと、使うユニットの implementation まで調べたうえで、そのユニットの `.s` だけを書きます。
ユニットは、`uses` を書いたファイルのディレクトリ、次に `-I DIR` の順に探します。`--emit-quad` は、
全てのモジュールを Python の `merge` と同じく 1 つにまとめて書きます（スロットの番号をずらす）。
`sablec-front` も同じものを書くので、`lean/tests/front.sh` はそれを Python の後半で走らせます。

### 8.1 前半 — `Front.frontFile`

Python の `driver.Units` を、名前のついたモナドにしました。

```lean
private abbrev UnitsM := StateT Units (ExceptT Located IO)   -- ファイルを読み、誤りはファイルつき

structure Located where     -- Python の CompileError と、その path
  path : String
  diags : FrontError
```

`Units` は、読み終えたユニット（小文字の名前 → 添字）、読んだ順の列（どのユニットも、それが使う
ユニットより後）、interface を読んでいる途中のユニットの列（循環の検出）、そして**全てのモジュールで
分け合う表** `shared : Info` を持ちます。`load`・`interface`・`loadUses` は、ファイルをまたいで
互いを呼ぶ再帰なので `partial` です（止まるのは、読んだユニットを 2 度読まず、途中のものは循環の
誤りにするから）。

Python では、ユニットを読むのは意味解析の中です（`Checker.use_units` が `load` を呼ぶ）。Lean の
意味解析は `StateM` の純粋な関数なので、ファイルを読めません。そこで順序を入れ替え、`Front` が先に
`uses` の各ユニットを読み、読み終えたもの（名前 → `UnitSym` の添字）を検査器に渡します。
`use_units` は検査器がいちばん初めにすることで、ユニットを読むのはそこだけなので、入れ替えても
起きることは同じです。`uses A, A` の 2 度目は読まず、検査器が `'A' is already declared in this scope`
を集めます。読むときの誤り（見つからない、循環、別の名前を宣言している、…）はそこで止まり、
それまでに集めた誤りは捨てます。これも Python（例外で抜ける）と同じです。

Python のユニットは、意味解析の表（節がキーの辞書）と記号のオブジェクトを全てのモジュールで
分け合います（`Info.share`）。Lean では記号も型も `Info` の配列の添字なので、1 つの `Info` を
コンパイル全体に通し、モジュールごとのもの（手続きの並び、`main`、大域変数、`unit`、`inits`、
`exports`）だけを付け替えます。

```lean
def Info.fresh (I : Info) : Info := { I with routines := #[], main := 0, globals := #[], unit := "", ... }
def Info.withOwn (shared own : Info) : Info := { shared with routines := own.routines, main := own.main, ... }
```

節の番号は全てのファイルで通しにします（`parseCompUnit text ifaceOnly firstId` が次の番号も返す）。
ユニットの interface を調べ終えた検査器の状態 `CState` は取っておき、implementation はその続きから、
そのときの `shared` を付けて調べます（Python は `Checker` のオブジェクトを取っておく）。下降は全ての
モジュールを調べ終えてから、`shared.withOwn own` で 1 つずつします。

`uses` の層には、Python の `UnitSym` と同じく、ユニットの名前（`Sym.unit u`）と interface が宣言した
名前を入れます。修飾名 `U.x` は、Python と同じく構文木を書き換えずに表で読み替えます。読み替えた
名前の節には `Field` と同じ番号を使うので、型・定数・呼出しの表は Python が `Field` に写していた分も
含めて 1 つで済み、下降は `Info.unalias` を通すだけです。

```lean
private def unalias (e : Expr) : CheckM Expr := do
  let .field n _ (.name _ bp bn) f ft := e | return e
  if let some nm := (← get).info.alias[n]? then return .name n nm.pos nm
  let some (.unit u) ← lookup bn.id | return e        -- U がほかの名前に隠されていれば、ただの欄
  let nm : Name := ⟨bp, f, s!"{bn.text}.{ft}"⟩         -- 'U.x' is not declared のための綴り
  modInfo fun I => { I with alias := I.alias.insert n nm, qual := I.qual.insert n u }
  return .name n bp nm
```

`isDesignator`・`constRoot`・`addressTaken` は、`Field` の場合に「修飾名なら名前として扱う」を
足しただけで、構造的な再帰のままです（§7）。ほかは Python のとおりです。ユニットの最上位の変数は
いつもメモリに置く、interface の見出しは本体と字句まで比べる（`'P' does not match its heading in
the interface`）、本体のないものは `'F' is declared in the interface but not implemented`、ラベルは
`U$R`・`U$x`・`U$.C.k`・`U$S.n`、初期化は `U$.init` と 1 バイトの `U$.inited`（`Lower.initUnits`）、
`Module.exports` のラベルに `.globl`。

### 8.2 誤り

誤りは、それが書かれたファイルの名前で出ます（Python の `CompileError.path`）。ファイル名は
Python の `pathlib` の綴りにします（`./a//b.pas` は `a/b.pas`）。

```
$ sablec lean/tests/units/circular/main.pas
lean/tests/units/circular/c.pas:3:6: circular unit reference: A -> B -> C -> A
$ sablec lean/tests/units/qualify/main.pas
lean/tests/units/qualify/main.pas:6:3: 'U.Nope' is not declared
lean/tests/units/qualify/main.pas:6:4: cannot assign to this expression
lean/tests/units/qualify/main.pas:6:16: type 'U.T' used as a value
...
lean/tests/units/qualify/main.pas:6:49: cannot assign to 'U'
lean/tests/units/qualify/main.pas:6:65: unit 'U' used as a value
```

`unit 'U' not found`、`u.pas declares unit 'Foo', not 'U'`、`foo.pas is a program, not unit 'Foo'`、
`cannot read u.pas: not a UTF-8 text file`、ユニットのファイルの字句・構文の誤り、interface と
implementation の誤りも、文・順序・ファイル名が Python と同じです。`lean/tests/units/` の 36 の場合
（SableOCaml の `test/front/units` の 31 に 5 つ足したもの）の各ファイルを、`-c` ありとなしで
コンパイルし、終了コード、標準エラー、書いた `.s` の名前を Python と比べます（`lean/tests/units.sh` と
`tests/test_sablec.py`）。

### 8.3 写していないもの

- **リンク**。`sablec` はアセンブリを書くだけで、`--run`・`--exe`・`--interp` はありません（§11）。
  Python の `link_units`・`link_many` の代わりは、上の `python3 -m sable.asm` か GNU as/ld です。
- **動的リンク**（`--dynamic`、付録 B §2、[15 章](15-dynlink.md)）。ユニット名 `Sablert` を断る
  （`unit Sablert would be libsablert.so, the run-time library: rename the unit`）のは Python の
  `link_dynamic` の検査なので、これも `sablec` にはありません。静的なコンパイルでは、Python も
  `Sablert` という名前のユニットをそのままコンパイルし、`sablert.s` を書きます。`sablec` も同じです。

---

## 9. -O — SSA と最適化

`sablec -O` は、Python の `compiler.compile_module` の -O の道筋を、パスの順も含めてそのまま写したものです。
入口は `Opt/Pipeline.lean` の `compile` で、手続きごとの `compileFunction` は、Python の `ModuleCompiler` と同じく
3 つの段に分けてあります：`middleEnd`（昇格から SSA を出るまで、shrink-wrapping も）→ `selectAndAllocate`
（命令選択と割り付け、届かないときや shrink-wrap を戻すときの選び直し）→ `afterAllocation`（覗き穴の最適化と
命令のスケジューリング、最後の色の確かめ）。

```
modulePasses（その場の更新 ─ tidy ─ 末尾再帰 ─ Sin と Cos の対 ─ 展開）─ selection（jal、回転、
  定数の前出し、軽いフレーム）─ 昇格の事実（モジュール全体）
  ─（関数ごとに）tidy ─ beforeSsa（昇格）─ SSA ─ ssaPasses（スカラー ─ ループ ─ スカラー ─ addrfold ─ dce）
  ─（検査器：支配木、厳格な SSA）─ SSA から出る（検査器：並列コピーごと）─ tidy
  ─ outOfSsa（ラッチの写しの融合 ─ shrink-wrapping（peel_entry））─ 命令選択（selection の選んだこと）
  ─ IRC（callee-saved の費用、再実体化と偏りのある彩色、検査器）─ afterAllocationPasses（覗き穴
  ─ スケジューリング）─ emit
```

パスは Python と同じ形で書いてあります（[5 章 §6.1](05-scalar.md)）。`Opt/Passes.lean` の `Pass α` は
名前・段・説明・数の名前（`Info`）と、文脈を受け取って新しい文脈と報告を返す `run : α → α × Report` です。
並びは `Step α`（`pass`、`fixpoint rounds ps`、`nest info enter leave ps`）のリストで、`run` が `skip` に
挙げたパスを飛ばし、数を `Sink` に集め、パスごとに `after` を呼びます（`OptM` の中で走らせれば、`after` が
ダンプを書けます）。`Opt/Pipeline.lean` の並び（`modulePasses`・`beforeSsa`・`ssaPasses`・`outOfSsa`・
`selection`・`afterAllocationPasses`）は Python の `pipeline.py` の並びと同じ順で、パスの名前も説明も
同じです（`sablec --list-passes` の表は Python と同じ）。スカラーは `sccp, copyprop, reassoc, gvn, loadvn,
divconst, divchecks, pre, copyprop, dce, adce, dse, deadslots` を、何も変わらなくなるまで（10 回まで）繰り返します。ループは LICM、
帰納変数による範囲検査の除去、強さの低減、帰納変数のポインタと LFTR です。環境変数 `SABLE_CHECK_PASSES`
があれば、SSA の上のパスの後ごとに、関数がまだ厳格な SSA かを検査器で確かめます。

| ファイル | 中身 | 対応する Python |
|---|---|---|
| `Opt/OrderedSet.lean` | 要素を足した順に反復する集合（配列と `Std.HashSet`） | （Python の `set`） |
| `Opt/Fn.lean` | -O の関数（`order` と表でブロックを持ち、dict の挿入順を写す。φ）、表示、tidy、危険辺の分割 | `quad.py` `cfg.py` |
| `Opt/Dom.lean` | 支配木と支配辺境（`immediateDominators` → `treeChildren` → `dominanceFrontiers` → `numberTree`）、証明書 | `ssa/dom.py` |
| `Opt/Ssa.lean` | SSA の構築（Cytron）と、そこから出ること（並列コピーの逐次化と証明書） | `ssa/build.py` `ssa/destruct.py` |
| `Opt/Scalar.lean` | SCCP、copyprop、DVNT、DCE、addrfold | `opt/sccp.py` `opt/simple.py` |
| `Opt/Adce.lean` `Opt/Dse.lean` | 積極的な不要コード除去（後支配木は `Dom` の `immediateDominators` と `dominanceFrontiers` を逆にした CFG に。仮の出口は使っていないブロックの番号）、死んだ store の除去（バイトの集合は自然数のビット） | `opt/adce.py` `opt/dse.py` |
| `Opt/Reassoc.lean` `Opt/Gvn.lean` | 和と積の組み替え、楽観的な大域値番号付け（26 章。`-O` では DVNT の代わり） | `opt/reassoc.py` `opt/gvn.py` |
| `Opt/Loads.lean` `Opt/Arith.lean` | 読み出しの値番号付け（H）、定数の乗除算（I）、0 除算検査の除去（J） | `opt/loads.py` `opt/arith.py` |
| `Opt/Pre.lean` | 部分冗長性の除去（遅延コード移動、24 章） | `opt/pre.py` |
| `Opt/Loops.lean` | ループの森、LICM、範囲検査の除去、強さの低減、ポインタと LFTR | `loop/` |
| `Opt/Promote.lean` `Opt/Inplace.lean` `Opt/Inline.lean` | 昇格（19 章）、その場の更新（F）、末尾再帰と展開 | `opt/promote.py` `opt/inplace.py` `opt/inline.py` |
| `Opt/Backend.lean` | ラッチの写しの融合、peel_entry と shrink_wrap、定数の前出し、回転した配置、jal で届く手続き | `ssa/destruct.py` `cfg.py` `compiler.py` |
| `Opt/Post.lean` | 割り付けの後の覗き穴の最適化と命令のスケジューリング（21 章 §17、§18。RISC-V の規則だけ） | `peephole.py` `sched.py` |
| `Opt/Passes.lean` | パスとは何か（`Pass`・`Step`）、並びの走らせ方（`run`、`--skip`、`--stats` の数） | `passes.py` |
| `Opt/Pipeline.lean` | パスの並び、道筋（`compile`・`compileFunction`）、`--dump`、検査器の関門、選び直し | `compiler.py` `pipeline.py` |

後半の -O の分は、既存のファイルに引数を足しました。`Select.select` は `Tuning`（ブロックの順、
then へ飛ぶ分岐、定数を作る前ヘッダとその数、jal で呼ぶ手続き、フレームを作るブロック）を、
`Regalloc.allocate`（回ごとに `colourClasses` で整数と実数のクラスを塗り、スピルがあれば `rewrite` して
やり直す。`maxRounds` 回まで）は `tuned`（callee-saved の保存とスピルの比較、どの周回も自分を呼ぶ
ループは深くしない、定数と番地の再実体化、move の相手の色に寄せる彩色。[8 章 §12](08-regalloc.md)）を、`Emit.emitModule` は `light`（2 KiB 未満のフレームを sp 相対で）を
受け取ります。-O0 ではどれも渡さないので、-O0 の出力は変わりません。

### 9.1 Python に合わせて写したもの

`-O` も、最初の版は Python と段ごとに `cmp` で比べながら写しました（§9.3）。そのために合わせたものが
次の点です。今の試験はバイト単位の一致を求めないので（§5）、これらは「同じ振る舞いにするのに要る
もの」と「同じバイト列にするためだけのもの」が混ざっています。後者の 1 つ目、集合の反復順は、もう
写すのをやめました。

- **集合の反復順**。Python の `set` を反復する所（支配辺境、φ を置く順、ループのブロック）は、
  その順が出力（φ の並び、temp の番号）に出ます。以前は `ProbeSet.lean` が CPython の `set` の表を
  そのまま再現し（開番地法、探査、`perturb`、大きさの変え方まで）、同じ順を返していました。今は
  `OrderedSet`（足した順に反復する、短い集合）を使います。どの順でも意味は同じで、出力は実行ごとにも
  Lean の版ごとにも変わりません。例題では、今もダンプと `.s` が Python と同じです。
  dict の挿入順は、ブロックの `order` と φ の引数の配列で持ちます。
- **オブジェクトの同一性**。Python が `is` や `id()` で区別する quad は、位置（φ・本体・終端と添字）か
  番号で区別します。反復中に本体へ挿入する所は、生きた本体を添字で回す形にしました。
- **temp とブロックの番号**。新しい temp を作る順（`f.new_temp` を呼ぶ順）まで Python に合わせます。
  展開では、名前の付け替えを状態のモナドに入れ、Python と同じ順に遅れて番号を取ります。
- **選び直し**。shrink-wrap した手続きのフレームなしの部分がスピルでフレームを使うと、
  shrink_wrap（と peel_entry）の前の形に戻して選び直します（`dessa` のダンプもその形に差し替える）。
  temp の番号は戻した形の続きから、スピルのスロットの番号は続きから取ります。分岐が届かないときの
  長い形での選び直しは -O0 と同じです。
- **再実体化の費用の足し算の順**（[8 章 §12](08-regalloc.md)）。消える定義の重みを、Python の `saved` は
  move の鎖をたどって w₁ + (w₂ + (… + w·大きさ)) と右から足します（再帰の定義と同じ順を、長い鎖でも
  スタックを使わないループで）。`Regalloc.rematCosts` も鎖をたどって項を集め、`foldr` で同じ順に足します
  （浮動小数点なので、順が違えば値が変わりえます）。作り直せるかの判定
  （`isRemat`）は RISC-V の `li`・`la`・fp からの `addi` だけを見ます（sablec は RISC-V だけなので）。
  `biased` は Python の集合 `move_list` を昇順に回すので、重複のない配列を整列して回ります。
  偏りのある彩色で実スピルが出たときに最初の色の規則で塗り直す所（`assignColors`・`paint`）は、塗る前の
  `colored`・`color`・`onStack`・`spilled`・`events` を取っておいて戻し、費用の和を `foldl` で比べます。

### 9.2 検査器の関門

-O でも、出力の前に証明済みの検査器を通します。SSA を作った直後に、φ を置くのに使った支配木
（`Sable.checkDom`）とできたばかりの SSA（`Sable.checkSSAF`、11 章の速い版）を確かめ、`opt` の段の
後でもう一度、作り直した支配木と最適化した SSA を確かめます。SSA から出るときに作る並列コピーは
1 つずつ `Sable.checkPCopy` に通します。割り付けは -O0 と同じく `Sable.checkRegalloc` です。どれかが
受理しなければ `sablec` はそこで止まります（終了コード 1）。

ただし `--verify`（§10）を付けたときは、証明書に書く検査（`opt` の後の支配木と SSA、並列コピー、割り付け。
-O0 は割り付けだけ）ではそこで止まらず、Python 版と同じく全てのファイルを書いてから証明書を検査し、
`certificate REJECTED` と終了コード 3 で終えます（Python 版は途中で検査しないので、拒否は `--verify` でしか
分かりません）。証明書に入らない検査（できたばかりの SSA とその支配木、下の `Opt.reachingCheck`）は
`--verify` があってもそこで止まります。Python 版にはこの検査がないので、そこで止まるのは sablec だけです。
試験は、色を全て 1 つのレジスタにする試験用の環境変数 `SABLEC_DEBUG_BAD_COLOUR` で、`--verify` なしなら
終了コード 1、ありなら全てを書いて 3 になることを確かめます（`lean/tests/sablec_report.sh`）。

これらの検査器が示すのは**形の正しさ**です：支配木は支配木であり、SSA は厳格（定義は 1 つ、使用は
定義に支配される）であり、並列コピーの逐次化は並列コピーと同じ値を写し、割り付けは干渉を守る。
出力がソースと同じ意味であることは示しません。たとえば φ を 1 つも置かない SSA も厳格になりえます。
そこで SSA を作った直後に、もう 1 つ、証明のない実行時の確かめ `Opt.reachingCheck` を通します。
名前を付け替える前の関数で、各使用（本体と終端のオペランド、位置で対応させる）に届く元の定義の
集合（到達定義のデータフロー）と、SSA でその使用が読む名前が表す元の定義の集合（本体の定義はその
位置、φ は引数が表すものの和）が等しいかを比べます。前任とデータフローだけで決まり、支配木にも
支配辺境にもよらないので、φ の不足、名前の付け替えの誤り、支配木の誤りによる φ の置き違いを、
意味が変わる所で捕まえます。SSA の構築を壊して全例題を -O でコンパイルすると（φ を置かない、
定義の 7 つに 1 つを付け替えない、名前のスタックを戻さない、支配木の計算で 3 つに 1 つのブロックの
交わりを飛ばす）、どれも、止まるか、出力が変わらないかで、違う出力を受理した例はありませんでした
（この確かめを足す前は、φ を置かない場合で 52 本中 41 本が違う出力のまま通りました）。

それでも残る限界：最適化のパス（スカラー、ループ、その場の更新、展開、昇格）、`mergeLatchCopies`、
`shrinkWrap`、命令選択が意味を保つことは確かめていません。SSA から出る並列コピーの証明書は、
コードが使うのと同じ `par` から作ります。`uses`・`defs`（`Opt/Fn.lean`）はパスと証明書の両方が
使うので、そこにある誤りは両方に同じく現れます。

### 9.3 段ごとの確かめ方

作るときは、段ごとに写して確かめました。`--skip` に挙げたパスは、`sablec` でも Python
（`python3 -m sable --skip`）でも飛ばします。こうすると、写し終えたパスまでの段のダンプ（`--dump`）を
`cmp` で比べられます（`lean/tests/sablec_opt.sh` は、パスを 1 つずつ外したダンプと `--stats` の違いを数えます）。

今の試験は、振る舞いを確かめます。

| 試験 | 何を確かめるか |
|---|---|
| `bash lean/tests/sablec_opt.sh` | 全例題を K = 25 と 9 で、`--dump quad,ssa,opt,dessa,asm,alloc,peep,sched` を書かせながら `-O` でコンパイルし、Sable のアセンブラ・リンカで実行形式にして qemu で走らせ、`examples/X.out` と `X.code` のとおりか。あわせて `bench/big.py` の `gen(140)` を K = 9 で（割り付けた後で分岐が届かず、長い分岐で選び直す道。こちらは Python の `-O` の実行と比べる）。段ごとのダンプと `.s` が `python3 -m sable -O` と違うものの数も知らせる（情報だけ） |
| `pytest tests/test_sablec.py -k opt` | 同じものを pytest から（全例題 × K = 25, 9 と `gen(140)`）。ダンプは、出す段の並びが Python と同じことだけを見る |

今は、全例題の 143 組で、段ごとのダンプと `.s` が Python と 1 つも違いません（`0 differ`）。
作ったときには、試験の外でも、次の全てで 6 段のダンプと `.s` が一致しました：全例題（当時 52 本）を K = 25 と 9、
hypothesis で作ったランダムなプログラム 150 本（K = 25 と 9）、`bench/programs` の 10 本、
`lean/tests/front` の 5 本、12 章の大きな手続き（n = 800、2000）、`examples/units` の全ファイル
（`-c` ありとなし、K = 25 と 9）。

### 9.4 速さ

12 章の大きな手続き（n = 2000、K = 25）を、コマンドとして測りました（3 回のうち最も速いもの）。
§6 の表や 20 章 §7 とは別の回の測定です。他の仕事が載った機械なので、回ごとに 2 割ほどぶれます。
比べるなら同じ行の 2 つを比べてください。

| | Lean（`sablec`） | Python |
|---|---|---|
| -O0 | 0.95 s | 1.6 s |
| -O | 3.4 s | 6.8 s |

### 9.5 繰り返しの止まり方

`Opt/` の繰り返しは次の 4 通りで、黙って途中で止まるものはありません（`Opt/Fuel.lean`）。

1. 集まり（ブロック、命令、関数）を 1 度ずつ回る `for x in xs`。
2. Python も同じ回数で打ち切る `for _ in [0:N]`：スカラーの 10 周（`Pipeline.scalarPasses` の `fixpoint 10`）、ラッチの
   コピーの融合の 64 回（`Backend.mergeRounds`）、展開の `ROUNDS`、割り付けの回の `Regalloc.maxRounds`
   （これだけは届けば誤り）。打ち切りも Python と同じ出力の一部です。
3. Python の `while` を写した `while`・`repeat`：作業リスト、不動点、書き換えるたびに数が減る繰り返し
   （in-place の作業リスト、展開の本体の走査も）。止まることは Python と同じ論法によるので、それぞれの
   前に一言書きました。止まらないとすれば誤りで、そのとき `sablec` は止まりません（出力が変わることはない）。
4. 止まることの証拠から上限を決めた繰り返し（支配木を上る、表を探る、写しの連鎖をたどる、選び直し）：
   上限はブロック・定義・表の大きさです。上限に届くのは内部の誤りなので、`sablec` はそこで止まります：
   `sablec: internal error: Dom.preorder: the loop did not end within its bound` のような文を標準エラーに
   書き、終了コード 1 で終わり、`.s` は書きません（選び直しも `sablec: internal error: …` で同じく止まる）。
   Python ならそこで AssertionError か KeyError で止まるか、止まらないところです。終了コード 1 は、Python が
   捕まえない例外でトレースバックを書いて終わるときと同じです。

`fuelOut` は純粋な関数の奥から呼ばれます（`Scalar.copyprop` の `find` のように、値を返し、あちこちから
呼ばれるものも）。そこから `Except` で誤りを返すと、ほとんど全てのパスの型が変わるので、Lean の
実行時の panic を使います。`fuelOut` は panic で文を書き、`sablec` は `main` の始めに `exitOnPanic`
（実行時の `lean_set_exit_on_panic`）を呼んでおくので、panic は文を書いた後に終了コード 1 でプロセスを
終えます。`.s` は全てのモジュールをコンパイルした後で書くので、書かれません。`a[i]!` の範囲外のような
ほかの内部の誤りも、同じく止まります（`PANIC at …` の文で）。Lean の実行時は文の後にバックトレースも
書きます（環境変数 `LEAN_BACKTRACE=0` で消える）。`fuelOut` には `@[never_extract]` が要ります。
`fuelOut "Dom.preorder"` は閉じた項なので、印がなければコンパイラが初期化のときに 1 度だけ評価する
定数にしてしまい、panic は（初期化の間は文を書かないので）黙って起き、上限に届いても既定の値が返る
だけでした。

試験用に、環境変数 `SABLEC_DEBUG_FUEL_OUT` があれば、`sablec -O` は最初の関数の頭で `fuelOut` を呼びます
（デバッグのためのもので、使い方には書きません。コマンド行を Python と同じに保つため、オプションにはしない）。
`tests/test_sablec.py` の `test_sablec_fuel_out` が、文・終了コード 1・`.s` のないことを確かめます。

以前は in-place の作業リストと展開の走査が 100000 回の燃料で、CPython の集合の写し（§9.1）の探査が
燃料の尽きたとき 0 番を返しました。どれも、上限を超えれば Python と違う出力を黙って書くところでした。

### 9.6 写していないもの

- x86-64 の逆数による割り算（`magic`）。RISC-V だけの `sablec` には要りません。

---

## 10. 報告 — `--stats`・`--cert`・`--verify`・`--viz`

コンパイラが何をしたかを書く 4 つのオプションも写しました。どれも Python 版と同じ形のもの（同じ行、同じ
JSON の形、同じページ）を書きます。中身は `sablec` 自身がしたことです。試験が求めるのは、終了コード、
`certificate accepted`、証明書とページが書かれること、そして `sablec` の証明書を検査器が受理することで、
Python のものとのバイト列の違いは数えるだけです（§10.2）。今は、`--stats` の行と証明書と `.s` は例題の
全てで Python と同じで、違うのは `--viz` のページの色の表の順だけです（§10.1）。

```
$ sablec examples/gcd.pas --stats --cert gcd.json --verify --viz gcd.html
sable_main inplace=0 tail=0 inlined=5 loops=5 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(91, 29) merged=4 rounds=1 spilled=0 coalesced=27
P.Gcd inplace=0 tail=0 inlined=0 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(10, 3) merged=0 rounds=1 spilled=0 coalesced=27
...
sable_main dom ok
sable_main ssa ok
sable_main pcopy ok
sable_main regalloc ok
...
certificate accepted
```

| オプション | 書くもの | Lean の側 |
|---|---|---|
| `--stats` | 関数ごとに 1 行、標準エラーへ。`-O` はその場の更新（`inplace`）・末尾再帰・展開・ループの各パスの数、`quads=(SSA 直後, 最適化後)`、ラッチの写しの融合、割り付けの回数・スピル・融合した move。`-O0` は割り付けの 3 つだけ | 各パスが数も返す（`inplaceModule`・`inlineModule`・`loops`・`mergeLatchCopies`）。`Opt.FnReport.stats` |
| `--cert JSON` | 検査器の読む証明書（[11 章](11-lean.md)）。`-O` は関数ごとに `dom`・`ssa`・`pcopies`・`regalloc`、`-O0` は `regalloc` だけ。`regalloc` には `"target": "riscv64"`、スロットのある命令には `slot`、`-O` で作り直した temp があれば `remat` と `removed`、IRC なら割付けに渡された命令列 `input`（[8 章 §12](08-regalloc.md)） | sablec が関門で検査したのと同じ証明書の値（`Sable.DomCert` など）を `Opt.Report` が JSON に。`regalloc` だけは、スロットを書くために割り付けの結果（`Regalloc.Result` の命令列と `remat`）から直接書く |
| `--verify` | 証明書を検査して、検査器の行と `certificate accepted`（拒否なら `certificate REJECTED` で終了コード 3）を標準エラーへ | `sable-check` の検査を `SableProof/Check.lean` の `Sable.Check.run` に移し、`sable-check` と sablec の両方がそれを呼ぶ。sablec は別のプロセスを起こさず、書いた証明書の文字列をその場で検査する。証明書に書く関門（§9.2）では止まらず、拒否はここで出す |
| `--viz HTML` | アルゴリズムを再生するページ（[10 章](10-viz.md)） | `Regalloc` が出来事（`Event`）と Build 直後のグラフ（`Snapshot`）を記録し、`Opt.Report` が `trace.py` と同じ形に |

### 10.1 Python に合わせて写したもの

- **JSON の文字列**。Lean の `Lean.Json` の書き方は区切りや数の書き方が違うので、`SableC/PyJson.lean` に
  Python の `json.dumps` の書き方を写しました。区切りは `", "` と `": "`、文字列のエスケープは `ensure_ascii`
  の有無の両方（証明書は Python の既定どおり ASCII だけ、ページは `ensure_ascii=False`）。
- **浮動小数点数**。干渉グラフのコスト（10 のループの深さ乗の和）は Python の `repr(float)`、
  `potential-spill` の出来事の注記は `f"{x:.3g}"` で書きます。どちらも浮動小数点数のビットから正確な
  有理数を作り、その上で 10 進に丸めます（偶数への丸め。`repr` は読み戻せる最短の桁数を探す）。
  仮数がちょうど 2^52 の値（2 の冪など）では、下の隣りとの間が上の半分なので、最も近い p 桁が読み戻せなくても
  1 つ上の p 桁が読み戻せることがあり、Python はその短い方を書きます（2^-24 は `5.960464477539063e-08`）。
  `floatRepr` もそれを試します。2 の冪の全て（2^-1074〜2^1023）と非正規化数を含む 5600 個ほどの値で Python と
  同じ文字列になることを確かめ、`PyJson.lean` の末尾の `#guard` が `lake build` のたびにいくつかを確かめます。
- **dict の順**。JSON のオブジェクトのキーは Python の辞書の挿入順です。証明書のキーは Python と同じ順に
  書きます。割り付けの記録（`--viz`）の `colour` は、Python では `irc.color` の順で、それは「色を選んだ順、
  次に融合された temp を `set` の反復の順に」です。`sablec` は後者を、融合した順に並べます（`Opt/Report.lean`
  の `colourOrder`。§9.1 と同じく、CPython の集合の順は写しません）。そのため `--viz` のページは、色の表の
  キーの順だけが Python と違うことがあります（表の中身は同じで、ページの表示は変わりません）。
- **再実体化の記録**。`Regalloc.rewrite` は、作り直すたびに「temp・元の命令・コピーの temp」を返し、
  `allocate` が回をまたいで集めます。`rematOf` が Python の `remat_json` と同じく、temp の番号の順に、
  最後の命令列でまだ定義されているコピーだけを昇順に残します（後の回で、コピーの唯一の使用だった move を
  作り直すとコピーも消えるため。コピーが 1 つも残らない temp も書きます）。`rewrite` は消した定義の temp
  （`removed`）も返し、`Result` は割付けに渡された命令列（`input`）も持ちます。関門（§9.2）の
  `Regalloc.certificate` も同じ `remat`・`removed`・`input` を持ち、
  スロットは `Assem.Instr.toMach` が `Sable.slotAsm` で asm の後ろに付けます（`Cert.lean` が JSON の
  `slot` を読むのと同じ形）。スロットの番号は Python の `slot_numbers` と同じく関数ごとに付け直します（`Regalloc.slotNumbers`）。
  スロットそのものの ID は、Python ではユニットのモジュールをまたいで続き、sablec ではモジュールごとに
  始まるので、そのまま書くと `-O0 --k 9` のユニットの証明書が食い違いました。
- **段の値を取る時**。証明書の `dom` は、最適化の直後に作った値です。後で SSA から出た関数で作り直すと、
  後継が変わって違うものになります（最初の比較で見つかった食い違い）。記録の `quad`・`ssa`・`opt` も
  その段の直後の文字列です。選び直し（§3、§9）があれば、`select`・`regalloc`・証明書の `regalloc`・
  `--stats` の割り付けの数は、Python と同じく最後の選択のものです。
- **`--viz` の型紙**。ページの本体は Python 版の `sable/viz/viewer.html` 1 つだけです。sablec はそれを
  ビルドのときに `include_str` で実行ファイルに埋め込むので、sablec をどこへ写しても動きます（実行時に
  ファイルを探していた前の版は、写した sablec では型紙が読めず、証明書も書かずに終了コード 1 で終えていました）。
  Lake（Lean 4.15）は `include_str` で読んだファイルの変化を追わないので、`viewer.html` を直したら
  `SableCMain.lean` を touch して作り直します。古い型紙が残っていないことは、`lean/tests/sablec_report.sh` が、
  別の場所へ写した sablec の書くページが今の `viewer.html` の型紙を埋めたものであることを見て確かめます。`@@TITLE@@` には `html.escape` した
  ファイル名、`@@DATA@@` には `</` を `<\/` にした JSON を、Python と同じ順で入れます。

### 10.2 確かめ方

`lean/tests/sablec_report.sh` が、全例題とユニットのプログラムを `-O`・`-O0` × K = 25・9 で、`examples/units`
の各ファイルを `-c` で、`bench/big.py` の `gen(140)` を K = 9（割り付けの後の選び直し）で、
`--stats --verify --cert --viz` を付けて両方のコンパイラにかけ、終了コードと書いた `.s` の名前が同じこと、
標準出力が空で `--verify` が `certificate accepted` で終わること、証明書とページが書かれることを確かめます。
そのうえで sablec の証明書を `sable-check` にかけます。標準エラー・証明書・ページ・`.s` が Python のものと
違うものは数えて知らせます（今は 345 のうち 308 で、どれも上の `--viz` の色の表の順です）。
そのほかに、別の場所へ写した sablec の `--viz`（埋め込んだ型紙）と、検査器が退ける証明書での終了コード
（`--verify` なしで 1、ありで 3。§9.2）を 1 つずつ確かめます。
`tests/test_sablec.py` の `test_sablec_reports` が例題について同じことを、`test_sablec_cert_python_checks`
が sablec の証明書を Lean の `sable-check` と Python の写し（`tests/certcheck.py` の `check_regalloc`）の
両方にかけること、`test_sablec_viz_title` がファイル名の HTML のエスケープ・`</`・ASCII でない文字・
空の `--cert ''` を確かめます。

### 10.3 写していないもの

- **`--serve`**。ローカルな HTTP サーバで、編集したプログラムをコンパイルして Quad IR のインタプリタで
  走らせます（10 章 §5）。Lean 4.15.0 に同梱のものには HTTP サーバもソケットもなく、sablec には
  インタプリタ（`--interp`）もないので、写していません。sablec は Python と同じコマンド行を読み、
  `--serve` は `--serve is Python Sable's only (python3 -m sable)` で断ります（終了コード 2）。
- **`--trace`**。Python 版にもないオプションです（`--viz` が記録を取ります）。sablec も Python と同じく
  `unrecognized arguments` で断ります。

---

## 11. まだしないこと

- **実行形式を作ること**（`--run`、`--exe`、`--interp`、`--toolchain`）と**動的リンク**（§8.3）。
- **ナイーブな割り付け器**（`--regalloc naive`）と `--serve`（§10.3）。
- **ほかの機械**（`--target`）。割り付けの後の長い分岐の選び直し（[18 章 §7](18-targets.md)）は、
  RISC-V の分だけ写しました（§3、§5）。
- **スピルとフレームの証明**。§3 のとおり、定理が当てはまるのはスピル後の命令列の割り付けまでです。
  スピルの書き換え、`{off}` の置き換え、プロローグとエピローグは、Python 版と同じく信用しています。

---

[← 16. 性質に基づく試験](16-props.md) ／ [目次](index.md) ／ [18. 3 つの機械 →](18-targets.md)
