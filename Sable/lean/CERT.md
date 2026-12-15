# 証明書の形式（Python → Lean）

## 変更履歴

Lean 側の実装（`SableProof/`）に合わせて、次のとおり精密化した。既存の形はそのまま通る（後方互換）が、
以下の点は Python 側で守ること。

- **全体**：`version` は 1 でなければ拒否する。`sable-check` は関数ごと・検査ごとに 1 行
  `<name> <check> ok` か `<name> <check> FAIL: <理由>` を出す（`<check>` は `dom` `ssa` `pcopy` `regalloc`。
  `pcopies` は関数ごとにまとめて 1 行で、失敗したものは `#添字` で示す）。全て通れば終了コード 0、それ以外は 1。
- **regalloc**
  - `label` 命令の `defs` `uses` `jumps` は読まない（ラベルは何もせず次へ落ちる）。`move` の `jumps` も読まない
    （move は常に次へ落ちる）。`jumps` を見るのは `oper` だけ。
  - `move` は `defs` と `uses` がちょうど 1 つずつでなければ構文の段で拒否する。
  - `jumps` に書いたラベルは全て `label` 命令で定義されていなければならない（未定義なら拒否）。同名のラベルが
    複数あれば最初のものを使う。
  - `live_out` の長さは `instrs` と同じでなければならない。
  - `color` に 0..31 の temp を載せるなら、自分自身へ写すものでなければならない（載せなくてよい）。
    32 以上で `instrs` に現れる temp は全て `color` に載っていなければならない。
  - `allocatable` の要素は 1..31（x0 は不可）。
  - `target`（`"riscv64"`・`"aarch64"`・`"x86_64"`。省略すると `"riscv64"`）を読む。知らない名前なら拒否する。
  - **命令のメタデータ**（asm の文字列と `defs`・`uses`・`jumps`・種類の対応）を対象の機械ごとに検査する。
    下の「regalloc」の節の (5)〜(10)。
  - `oper` は省略可能な `slot`（自然数）を持つ。フレームのスロットで、asm の `{off}` の値を決める。Python と sablec は
    関数ごとに `instrs` が最初に名指す順に 0, 1, … と番号を付け直して書く。検査器は
    asm の後ろに ` @slot N` を付けた文字列として読む（`Sable.slotAsm`）。スロットの違う命令は違う命令になる。
  - 省略可能な `remat`（`-O` の再実体化）、`removed`、`input` を読む。下の「remat」の節の (11)〜(18)。
  - 実行の意味（定理の前提）：一般命令の意味は「アセンブリ文字列・メモリ・使用値の列」の任意の決定的な関数で、
    新しいメモリ・定義値の列・`jumps` の添字を返す。`jumps` が `[]` か、添字が範囲外なら停止する。
    最後の命令から落ちた場合も停止する。
- **ssa**
  - 検査 (4) を「φ の前任 ⊆ CFG の前任、かつ φ の引数の前任に重複がない」に弱めた。即値の引数を載せないので、
    前任の集合が CFG の前任の集合と等しいとは限らないため。
  - ブロック ID の重複は拒否。`phis` と `body` は省略可（空）。`term.uses` と `term.succ` も省略可（空）。
  - (2)(3) の「支配者」は `idom` の木で判定する：(2) は `idom(b)` から上に辿った鎖のうち `b` 以外のブロック、
    (3) は `p` 自身とその鎖。CFG は各ブロックの `term.succ` から作り、`idom` と合わせて dom と同じ検査を通す。
- **pcopies**：`parallel` の dst が互いに異なることも検査する。
- **文法（証明書ではないが、LL(1) の定理に関わる）**：設計書の文法には 3 つめの LL(1) 衝突
  （`typedConst` の先頭で `(` を見たとき：`expr` も `"(" typedConst ...` も `(` で始まる）がある。Lean では
  `typedConst = expr`、`factor = ... | "(" expr { "," expr } ")"` と直した文法で「衝突はちょうど 2 セル」を示した。
  Python の構文解析器もこの形に合わせること（集成体 `(1, 2, 3)` は括弧の式の並びとして読み、意味解析が型で解釈する）。

`python -m sable prog.pas --cert out.json` が書き、`lake exe sable-check out.json` が読む。
Python 側は信用しない。Lean の検査器は、この JSON が言うことを自分で確かめる。

すべて JSON。temp は整数で、0..31 は物理レジスタ x0..x31（`zero ra sp gp tp t0 t1 t2 s0 s1 a0..a7 s2..s11 t3..t6`）、
32 以上が仮想レジスタ。ブロック ID も整数。

```json
{
  "version": 1,
  "functions": [
    {
      "name": "Gcd",
      "dom":      { ... },          // 省略可（-O0 では出ない）
      "ssa":      { ... },          // 省略可
      "pcopies":  [ ... ],          // 省略可
      "regalloc": { ... }           // 常にある
    }
  ]
}
```

## dom — 支配木

```json
{ "entry": 0,
  "succ": [[0, [1]], [1, [2, 3]], [2, [1]], [3, []]],
  "idom": [[1, 0], [2, 1], [3, 1]] }
```

`succ` は CFG の全ブロックとその後継（入口から到達できるブロックだけが載る）。`idom` は入口以外の全ブロックの直近支配者。
検査：根が `entry`、各ブロックから `idom` を辿ると `entry` に着く（循環しない）、全ての辺 `(u, v)`（`v ≠ entry`）について
`idom(v)` が `u` の祖先か `u` 自身。定理：受理されれば、木の祖先は（CFG の意味で）支配者である。

## ssa — 厳格 SSA

```json
{ "entry": 0,
  "params": [32, 33],
  "blocks": [
    { "id": 1,
      "phis": [ { "dst": 40, "args": [[0, 32], [2, 41]] } ],   // [前任, temp]。即値の引数は載せない
      "body": [ { "defs": [41], "uses": [40, 33] } ],
      "term": { "uses": [41], "succ": [2, 3] } } ],
  "idom": [[1, 0], ...] }
```

検査：(1) 各 temp の定義はちょうど 1 つ（`params` は入口の定義）、(2) 本体と終端の各使用は、同じブロックのより前の定義か、
厳格な支配者ブロックの定義か、パラメータ、(3) φ の `[p, t]` は `p` の出口で `t` が定義済み（`p` の中の定義か、`p` の支配者の定義か、パラメータ）、
(4) φ の前任の集合は CFG の前任の集合と一致。`idom` は dom と同じ形で、dom の検査も通す。

## pcopies — 並列コピーとその逐次化

```json
[ { "parallel": [[40, 41], [41, 42]],      // [dst, src]、dst は互いに異なる
    "fresh": 99,                            // 逐次化で使ってよい作業用 temp
    "seq": [[40, 41], [41, 42]] } ]         // Python が出した逐次の mv
```

検査：`seq` を記号的に実行した結果が、`parallel` の同時代入と（`fresh` 以外の全 temp で）一致する。

## regalloc — 生存解析と彩色

```json
{ "allocatable": [5, 6, 7, 28, 29, 30, 10, 11, ..., 9, 18, ..., 27],
  "instrs": [
    { "kind": "label", "label": ".L2" },
    { "kind": "oper",  "asm": "beqz `s0, .L4", "defs": [], "uses": [60], "jumps": [".L4", ".L3"] },
    { "kind": "oper",  "asm": "rem `d0, `s0, `s1", "defs": [61], "uses": [58, 60], "jumps": null },
    { "kind": "move",  "asm": "mv `d0, `s0", "defs": [58], "uses": [60], "jumps": null },
    { "kind": "oper",  "asm": "j .L2", "defs": [], "uses": [], "jumps": [".L2"] },
    { "kind": "oper",  "asm": "ret", "defs": [], "uses": [10, 9, 18], "jumps": [] } ],
  "live_out": [[...], ...],                // instrs と同じ長さ
  "color": [[58, 10], [60, 11], [61, 5]],  // 仮想 temp → 物理レジスタ
  "result": [ ... ] }                      // 割付後の命令列（同じ形、temp は物理レジスタ、恒等 mv は除去済み）
```

- 後継：`jumps` が `null` なら次の命令。リストならそのラベルの命令（条件分岐は [飛び先, 落下先] の両方を持つ。`[]` は後継なし）。
  ラベルは `kind: "label"` の命令で定義される。後継は検査器が自分で作る。
- `move` は `defs` と `uses` がちょうど 1 つずつ。
- 物理レジスタ（`physical` 未満、既定は 32）の temp の色は自分自身。それ以上の temp の色は `allocatable` の要素。
- 実数を使う関数（doc/23-real.md §5）では、さらに 2 つの欄がある（どちらも省略可）：
  `"physical": 64`（32..63 は浮動小数点のレジスタ：riscv64 の f0..f31、aarch64 の d0..d31、x86_64 の xmm0..xmm15）と、
  `"classes": [[整数の色...], [浮動小数点の色...]]`（並べると `allocatable`）。干渉の検査 (2) はクラスを区別しない
  （2 つのクラスの色は交わらないので、クラスをまたぐ 2 つの temp はいつも色が違う）。
- 検査：(1) `live_out` が後不動点：`live_in(i) = uses(i) ∪ (live_out(i) − defs(i))` とおいて、全ての後継 `j` について
  `live_in(j) ⊆ live_out(i)`。(2) 干渉：全ての `i`、`d ∈ defs(i)`、`x ∈ live_out(i)`、`x ≠ d`、かつ「`i` が move で `x` がその src」でないとき、
  `color(d) ≠ color(x)`。(3) 全ての temp に色がある。(4) `result` は、`instrs` の各 temp を色で置き換え、src と dst の色が同じ move を除いたものと等しい。
- メタデータの検査（`target` の表は `SableProof/Coloring.lean` の `archOf`。Python の `sable/target/*.py` と同じ番号）：
  (5) `move` の asm は対象の機械のレジスタ間 move そのもの（riscv64 は ``mv `d0, `s0``、aarch64 と x86_64 は ``mov `d0, `s0``）
  で両端の色が 0..31、または浮動小数点のレジスタの move（riscv64 は ``fmv.d `d0, `s0``、aarch64 は ``fmov `d0, `s0``、
  x86_64 は ``movapd `d0, `s0``）で両端の色が 32..63。
  (6) asm のどこかの行が呼出し（riscv64 は `call `・`jal `・`jalr `、aarch64 は `bl `・`blr `、x86_64 は `call `）で始まる
  `oper` は（戻らない実行時エラーの手続き `__rt_error…` を呼ぶ行は除く）、caller-saved かつ `allocatable` のレジスタを全て `defs` に持つ（riscv64：t0..t5, a0..a7。aarch64：x0..x15, x18。
  x86_64：rax, rcx, rdx, rsi, rdi, r8..r11。浮動小数点：riscv64 は ft0..ft11, fa0..fa7、aarch64 は d0..d7, d16..d31、
  x86_64 は xmm0..xmm15）。
  (7) asm の `` `dK `` は `K < defs` の長さ、`` `sK `` は `K < uses` の長さ（それ以外の `` ` `` は不可）。
  (8) どの命令も temp 0（riscv64 の x0）を定義しない。
  (9) asm に現れる `.L` で始まるラベル（名前の途中の `.L` は除く）は全て、その命令の `jumps` にある（`jumps` が `null` なら不可）。
  (10) 入口の `live_in(0)` は物理レジスタ（`physical` 未満）だけ。
  (10') `physical` は 32 か 64。`classes` は空か、`[整数の色, 浮動小数点の色]` で、前者は 0..31、後者は 32 以上、並べると `allocatable`。
- 定理：受理されれば、割付後のプログラムは元のプログラムを模倣する（move 以外の命令の列と、その使用値の列が一致する）。
  入口では `live_in(0)` の temp について、元の環境と割付後の環境が色を通して一致していることを仮定する。
  (10) によりこれは「割付の前後で物理レジスタの中身が同じ」と言い換えられる（`regalloc_sound_regs`）。
- 信用すること：asm の文字列が実際に何をするか（宣言した `defs` 以外を壊さないこと、`jumps` 以外へ飛ばないこと）は
  検査しない。(5)〜(9) は、Python の命令選択が作る形と食い違う証明書（呼出しの `defs` を削る、条件分岐の飛び先を
  `jumps` から消す、普通の命令を `move` と偽る、など）を拒否するためのもので、呼出しの認識は行頭の命令名、ラベルの
  認識は `.L` の字面による。呼ばれた手続きが callee-saved レジスタと sp を保存すること、(6) の表が ABI どおりで
  あることも信用している。
  命令の意味（move 以外）は使用値とメモリだけに依存する、という抽象的な命令意味論の上で示す。

### remat、removed、input — 再実体化（`remat`・`removed` は -O で作り直した temp があるときだけ。`input` は IRC の証明書にいつも）

```json
"remat": [ { "temp": 33,
             "def": { "kind": "oper", "asm": "li `d0, 5", "defs": [33], "uses": [], "jumps": null },
             "copies": [40] },
           { "temp": 34,
             "def": { "kind": "oper", "asm": "addi `d0, `s0, {off}", "defs": [34], "uses": [8],
                      "jumps": null, "slot": 0 },
             "copies": [41] } ]
```

作り直した temp ごとに、その temp、元の命令（`instrs` と同じ形）、`instrs` に残っているコピーの temp（昇順。
後の回で消えて空のこともある）。temp の番号の順。`"removed": [33, 34]` は定義を消した `input` の temp（昇順）、
`"input": [...]` は割付けに渡された命令列（`instrs` と同じ形。スロットの番号は `instrs`、続けて `input` が最初に
名指す順）。検査（`SableProof/Remat.lean`、`rematChecks`）：
(11) `def` は `jumps` が `null` の `oper` で、`defs` は 1 つ、`uses` は `[]` か `[fp]`（riscv64 は 8、aarch64 は 30、
x86_64 は 6）、asm（スロットつき）は `rematArchOf` の形のどれか（`[]` なら定数・記号の番地、`[fp]` なら
フレームの番地。実数の定数は、riscv64 では ``li t6, 数`` と ``fmv.d.x `d0, t6``（t6 は割り付けない）、
aarch64 と x86_64 では読み出し専用のリテラルプール `__sable_real_…` からの読み出しと ``xorpd `d0, `d0``。
Python の写しは `tests/certcheck.py` の `REMAT`）。
(12) コピーの temp を定義する `instrs` の命令は全て、`def` と `defs` だけが違う（`[コピー]`）`oper`。
(13) コピーの temp を使う命令はちょうど 1 つで、全ての定義より後ろ。最初の定義の次からその命令までにラベルがない。
`temp` は `instrs` のどこにも現れない。
(14) `def` の `uses` の temp を定義する命令が `instrs` にない。
(15) `temp` の鎖（`rematChain`：`temp` と、鎖の temp を `input` で定義する move の元を繰り返し足したもの）の temp を
`input` で定義する命令は、鎖の中からの move か、`def` と `defs` だけが違う `oper` だけ。`temp` の定義と、鎖のどれかを
`def` で定義する命令が `input` にある。鎖の temp は全て仮想 temp（32 以上）。`def` の `uses` を `input` も定義しない。コピーは `input` の temp でない。
(16) `removed` の temp はどれかの鎖の temp で、`instrs` に現れない。
(17) `instrs` は `input` から次だけでできる（`alignGo`）：定義が `removed` の temp 1 つだけの命令を除く。コピーを定義する
命令と、スピルのコード（機械のスピルの load/store の形そのままで、`input` が名指さないスロット、土台は fp、読み書きするのは
新しい仮想 temp 1 つ）を入れる。残す命令は同じ（asm・スロット・`jumps`）で、
`defs` は同じか、スピルの命令に現れる新しい temp（`input` になくコピーでない）、`uses` はそれか、元の temp を鎖に持つコピー。
(18) `input` がなければ `remat` と `removed` は空で、命令は仮想 temp を名指さない（素朴な割り付けの出力）。
定理（`remat_sound`、`remat_sound_result`）：受理されれば、`instrs`（と `result`）を実行したとき、一般命令が
コピーから読む値は、元の命令を入口の環境で実行した値。(11) の形の命令の値がメモリによらないこと（`RematPure`）を仮定する
（リテラルプールからの読み出しは、プールが `.rodata` にあってどの命令も書かないことでこれを満たす）。
`remat_origin`：`input` を実行したとき、鎖の temp から読む値は、元の命令の値か、鎖の temp（仮想 temp）の入口の値。
`remat_aligned`：`instrs` は `input` と (17) の関係（`Aligned`）にある。
