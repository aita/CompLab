# 11. Lean による検査器

Python で書いたコンパイラの中身を、Lean で証明することはできません。そこで Sable では、Python を
**信用しない**ことにしています。Python は各段の結果を**証明書**（JSON）として書き出し、Lean で書いた
**検査器**がその証明書の言うことを自分で確かめます。検査器には「受理したなら意味が保たれる」という
定理を Lean で証明してあり、実行するのはその定理が述べているのと同じ関数です。

この章では、`lean/` にある検査器が何を確かめ、何を証明し、何を信用し、何を証明していないかを
順に説明します。証明書の形そのものは [`lean/CERT.md`](../lean/CERT.md) にあります。

| ファイル | 中身 |
|---|---|
| `SableProof/Mach.lean` | 抽象的な命令意味論（割付の前後で共通） |
| `SableProof/Liveness.lean` | 後継の計算と、生存集合の後不動点の検査 |
| `SableProof/Remat.lean` | 再実体化（`-O`）の検査：作り直せる形の表、コピーと元の命令の対応、`input` との照合（鎖・`Aligned`）、到達できる状態（`Reach`）とコピーと鎖の値の定理 |
| `SableProof/Coloring.lean` | 干渉・彩色・割付後の命令列・命令のメタデータの検査と、模倣の定理、再実体化の定理。末尾に速い実装 |
| `SableProof/Dom.lean` | 支配木の検査と、「木の祖先は支配者」の定理 |
| `SableProof/Fast.lean` | 速い実装の部品（HashMap・HashSet）と、支配木の検査の速い実装 |
| `SableProof/SSA.lean` | 厳格 SSA の検査（支配は Dom を再利用） |
| `SableProof/SSAFast.lean` | 厳格 SSA の検査の速い実装 |
| `SableProof/PCopy.lean` | 並列コピーの逐次化の検査器と、Lean 自身の逐次化アルゴリズム |
| `SableProof/LL1.lean` | 文法の LL(1) 表の衝突が 2 セルだけであること |
| `SableProof/Cert.lean` | JSON から検査器の型への読み込み（証明しない） |
| `SableProof/Check.lean` | 証明書の全ての関数に全ての検査をかけ、結果の行を作る（`sable-check` と `sablec --verify` が使う） |
| `Main.lean` | `sable-check` の本体（ファイルを読んで `Sable.Check.run` を呼ぶ） |

依存は Lean 4.15.0 に同梱のものだけです（`import Lean.Data.Json` を含む）。Mathlib も Batteries も
使っていません。検査器の仕様（定理が述べる関数）では集合はすべて `List` で、必要な補題は自分で
書いています。実行する速い実装だけが、Lean に同梱の `Std.HashMap`・`Std.HashSet` を使います（§8.1）。`sorry` も、自前の `axiom` も、
`native_decide` もありません。定理が使う公理は Lean の標準の 3 つ（`propext`、`Quot.sound`、
`Classical.choice`）だけで、これは `#print axioms` で確かめられます。
検査器の型と関数（`RegallocCert`・`checkRegalloc`・`DomCert`・`checkDom` とその速い実装など）には
`/-- -/` の説明を付けてあります。Lean だけのコンパイラ `sablec`（[17 章](17-sablec.md)）の側を
Lean らしい形に直したとき（17 章 §7）も、こちらは説明を足しただけで、定理の文と、それぞれが使う
公理（`#print axioms` の出力）は 1 つも変わっていません。

---

## 1. 使い方

```
cd lean
lake build                          # 証明の検査と、sable-check のビルド
lake exe sable-check out.json       # 証明書を検査する
sh tests/run.sh                     # 手書きの証明書で、受理と拒否を確かめる
```

`python3 -m sable prog.pas --verify` は証明書を書いて `sable-check` にかけます。Lean だけのコンパイラ
`sablec` は `--cert` で同じ証明書（バイト単位で同じ）を書き、`--verify` では同じ検査（`Sable.Check.run`）を
その場で行います（[17 章](17-sablec.md) §10）。

`sable-check` は関数ごと・検査ごとに 1 行を出します。

```
Gcd dom ok
Gcd ssa ok
Gcd pcopy ok
Gcd regalloc ok
```

失敗すると理由が付きます。理由は、落ちた検査の名前です（割付については、診断用に最初に落ちた命令の
位置も付けます。この位置は判定には使いません）。

```
Gcd regalloc FAIL: interference violated [interference first fails at instr 6]
```

全て通れば終了コード 0、1 つでも落ちれば 1 です。`dom` `ssa` `pcopies` は証明書になければ飛ばし、
`regalloc` は必ず検査します。

`tests/` には `gcd_ok.json`（全ての段が正しい Gcd）と、そこから 1 か所だけ壊した `bad_*.json` が
あります。干渉を破る色、後不動点でない生存集合、色を塗り違えた `result`、色のない仮想 temp、
未定義のラベル、祖先でない idom、支配されない使用、二重定義、前任でない φ の引数、間違った逐次化、
の 10 通りで、どれも期待どおりの理由で拒否されます。さらに `call_ok.json`（呼出しのある関数）から
1 か所だけ偽った 3 つ（呼出しの `defs` を `a0` だけに削って、呼出しをまたいで生きる temp を t1 に
塗ったもの、条件分岐の `jumps` から飛び先を消したもの、`addi` を `move` と偽って合併したもの）が、
§3 のメタデータの検査で拒否されます。

---

## 2. 抽象機械 Mach

割付の定理を述べるには、割付の前後の命令列に共通の意味が要ります。ここで RISC-V の命令を
1 つずつモデルにすると、それだけで大仕事になります。そこで**命令の中身は抽象化**します。

```lean
inductive Instr where
  | label (l : String)
  | oper (asm : String) (defs uses : List Temp) (jumps : Option (List String))
  | move (asm : String) (dst src : Temp)

abbrev Sem (V M : Type) := String → M → List V → M × List V × Nat
```

状態は pc・環境（temp → 値）・抽象的なメモリ `M` の 3 つです。

- `label` は何もせず次へ進みます。
- `move` は src の値を dst に写して次へ進みます。
- `oper` の意味は、**アセンブリ文字列・メモリ・使用値の列だけで決まる任意の決定的な関数** `sem` です。
  `sem asm mem args = (mem', vals, k)` は新しいメモリ、定義値の列、後継の選択を返します。
  定義値は `defs` の順に環境へ書きます。`jumps` が `null` なら次の命令へ、リストならその `k` 番目の
  ラベルへ飛び、`k` が範囲外なら（`ret` の `[]` も含めて）停止します。

アセンブリ文字列は ``rem `d0, `s0, `s1`` のような雛形で、レジスタの名前を含みません。だから割付の前後で
同じ文字列になり、同じ `sem` で解釈できます。レジスタが変わっても「同じ使用値なら同じ結果」というのが、
この抽象化の要です。

実行は燃料付きの関数 `run` で、**燃料は実行する `oper` の個数**です。ラベルと move は燃料を使わずに
進めます（後退する分岐は必ず `oper` なので、ラベルと move だけで回り続けることはありません。`skip` は
pc が増える方向にしか進まないので停止します）。こうしておくと、割付で move が消えても、同じ燃料で
同じ数の出来事が出ます。出力は観測列です。

```lean
inductive Event (V M : Type) where
  | op (asm : String) (args : List V)   -- move 以外の命令の実行と、その使用値
  | halt (m : M)                        -- 停止と、そのときのメモリ
```

関数の戻り値は `ret` の使用値（`a0`）として観測列に入ります。

---

## 3. 生存解析と割付

### 何を確かめるか

`checkRegalloc` は次の 8 つと、§3 の終わりの「命令のメタデータ」の検査の論理積です（`regallocChecks`）。

1. `live_out` の長さが `instrs` と同じ。
2. `jumps` のラベルが全て定義されている。
3. **後不動点**：`live_in(i) = uses(i) ∪ (live_out(i) − defs(i))` とおいて、全ての後継 `j` について
   `live_in(j) ⊆ live_out(i)`。後継は証明書からではなく、検査器が命令列から自分で作ります（`succs`）。
4. **干渉**：全ての `i`、`d ∈ defs(i)`、`x ∈ live_out(i)` で、`x ≠ d` かつ「`i` が move で `x` が
   その src」でなければ `color(d) ≠ color(x)`。
5. 32 以上で `instrs` に現れる temp は全て色を持つ。
6. 色は `allocatable` の要素（0..31 の temp は自分自身）。
7. `allocatable` は 1..31（x0 を含まない）。
8. **`result` は、`instrs` に色を代入し、src と dst の色が同じ move を除いたものと等しい**。Lean が
   自分で `allocate` を計算して比べます。

生存集合は**後不動点であればよく**、最小である必要はありません。Python の生存解析が多めに見積もっても
正しさは崩れず、色が塗りにくくなるだけです。

**命令のメタデータ。**意味論（§2）は、一般命令の効果が宣言した `defs` にだけ及び、後継が `jumps` の
とおりであることを前提にしています。この対応を偽った証明書は、上の 8 つを全て通ってしまいます
（たとえば呼出しの `defs` を `a0` だけに削れば、呼出しをまたいで生きる temp を caller-saved の
レジスタに塗っても干渉の検査は通ります）。そこで、証明書の `target`（`riscv64`・`aarch64`・`x86_64`）
ごとの表（`archOf`）を使って、次も確かめます（`metaChecks`）。

9. `move` の asm は、その機械のレジスタ間 move（riscv64 は ``mv `d0, `s0``、ほかは ``mov `d0, `s0``）
   そのもので、両端の色が整数のレジスタ（0..31）か、浮動小数点のレジスタの move（``fmv.d``・``fmov``・
   ``movapd``）で両端の色が浮動小数点のレジスタ（32..63）。普通の命令を move と偽って合併させることも、
   クラスをまたぐ move を作ることもできません。
10. asm のどこかの行が呼出しの命令名（riscv64 は `call`・`jal`・`jalr`、aarch64 は `bl`・`blr`、
    x86_64 は `call`）で始まる命令は、caller-saved かつ `allocatable` のレジスタを全て `defs` に持つ。
    ただし戻らない実行時エラーの手続き（`__rt_error…`）を呼ぶ行は除きます（戻らないことは信用しています）。
11. asm の `` `dK `` は `K < defs` の長さ、`` `sK `` は `K < uses` の長さ。
12. どの命令も temp 0 を定義しない。
13. asm に字面で現れる `.L` のラベルは全て、その命令の `jumps` にある。
14. 入口の `live_in(0)` は物理レジスタ（`physical` 未満）だけ。
14'. `physical` は 32 か 64、`classes` は空か「整数のレジスタの色（0..31）」と「浮動小数点のレジスタの色
    （32 以上）」の 2 つで、並べると `allocatable`。
14''. `result` の一般命令で、asm の置き場所に入ったレジスタがその位置のクラスのもの（クラスは行の命令名と
    レジスタの位置から、機械ごとの表 `operandClasses` で引く。番地の中は整数）。move は 9 と同じ。

どれも 1 命令ずつ見るだけの検査で、証明は変わりません（定理には余分な前提として入るだけです）。

**レジスタのクラス。**実数を使う関数（[23 章 §5](23-real.md)）では、temp 32..63 が浮動小数点のレジスタで、
証明書の `physical` が 64 です。`colorOf` は「`physical` 未満は自分自身」なので、32 を `physical` に置き換えた
だけで、生存解析・干渉・模倣の証明はそのまま通りました。干渉の検査はクラスを見ません。2 つのクラスの色は
交わらないので、クラスの違う 2 つの temp はいつも色が違い、「同じクラスの中でだけ干渉を見る」割付の
結果も、全ての組で干渉を見る検査を通るからです。クラスごとの K（`classes`）と、move がクラスをまたがない
こと、一般命令の置き場所のクラスは、上の 9、14'、14'' のメタデータの検査です。意味論にはレジスタの名前空間が
1 つしかないので、`regalloc_sound` だけではクラスの誤りを除けません。定理 `regalloc_classes` が 14'' の意味
（受理されれば `result` の全ての命令でレジスタのクラスが正しい）で、`regalloc_sound_classes` が 2 つを
まとめたものです。

**再実体化。**`-O` の割付は、定数・記号の番地・フレームの番地を持つ temp をスピルするとき、定義を消して
使う命令の直前で同じ命令をやり直します（[8 章 §12](08-regalloc.md)）。`instrs` は書き換えた後の命令列
なので、上の検査はコピーが元と同じ値を作ることを見ません。証明書の `remat`（作り直した temp ごとに、
元の命令 `def` と、`instrs` に残るコピーの temp `copies`）、`removed`（定義を消した temp）、`input`
（割付けに渡された命令列。IRC の証明書にはいつもある）を、`Remat.lean` の `rematChecks` で
次のように確かめます。

15. 元の命令は `jumps` のない `oper` で、定義は 1 つ、使用は無しか fp だけ、asm は機械ごとの作り直せる形
    の表（`rematArchOf`：fp の番号と、何も読まない形・fp だけを読む形の並び。形は文字列の断片と
    「整数」「記号」「プールのラベル」の穴でできたデータ）のどれかに合う。実数の定数をリテラルプール
    （`.rodata`）から読む形のほかは、メモリを読みません。その形の番地はプールのラベル（`__sable_real_` と
    16 桁の 16 進数）に限り、AArch64 の `adrp` と `:lo12:` は同じラベルです（大域変数は読めません）。
16. コピーの temp を定義する命令は全て、元の命令と定義先だけが違う `oper`。スロット（`{off}` の値を決める）
    も asm の一部として比べます（`Cert.lean` は `slot` を asm の後ろに ` @slot N` として読みます）。
17. コピーの temp を使う命令はちょうど 1 つで、どの定義よりも後ろにあり、最初の定義の次からその命令までに
    ラベルがない（よそから飛び込めない）。作り直した temp そのものは `instrs` に現れない。
18. 元の命令の使用（fp）を定義する命令が `instrs` にない。
19. 作り直した temp の鎖（`rematChain`：その temp と、鎖の temp を `input` で定義する move の元）の temp を
    `input` で定義する命令は、鎖の中からの move か元の命令（定義先だけ違う）だけで、作り直した temp の
    定義と元の命令の定義が `input` にあり、鎖の temp は全て仮想 temp（32 以上）。元の命令の使用を `input` も定義せず、コピーは `input` の temp でない。
20. `removed` の temp はどれかの鎖の temp で、`instrs` に現れない。
21. `instrs` は `input` から、定義が `removed` の temp だけの命令を除き、コピーとスピルのコード（機械のスピルの
    load/store の形そのままで、`input` が名指さないスロット、土台は fp、読み書きするのは新しい仮想 temp
    1 つ）を入れ、残す命令の定義をスピルの新しい temp に、使用をそれか、使用の temp を
    鎖に持つコピーに付け替えただけ（`alignGo`。書き落とした項やコピーはここで拒否されます）。
    `input` がなければ（素朴な割付け）、`remat` と `removed` は空で、命令は仮想 temp を名指せません
    （IRC の証明書は常に `input` を持ちます）。

### 定理

```lean
theorem regalloc_sound {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M) (fuel : Nat) (e e' : Temp → V) (m : M)
    (hentry : ∀ x ∈ liveIn cert.instrs cert.liveOut 0, e' (colorOf cert.physical cert.color x) = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m
```

検査器が受理したなら、**どんな命令の意味 `sem` についても、どんな燃料についても**、割付後の命令列は
元の命令列と同じ観測列を出します。前提は入口だけで、`live_in(0)` の temp について、割付後の環境の
「色の値」が元の値に等しいことです。入口で生きているのは引数レジスタや callee-saved など物理レジスタ
だけなので、実際には「同じ値で呼ばれる」という意味になります。

検査 14 から、入口で生きている temp の色は自分自身なので、前提は「割付の前後で物理レジスタの
中身が同じ」と言い換えられます。

```lean
theorem regalloc_sound_regs ... (hentry : ∀ x, x < cert.physical → e' x = e x) :
    run sem cert.result fuel 0 e' m = run sem cert.instrs fuel 0 e m
```

あわせて、割付後に物理レジスタしか残らないことも示してあります。

```lean
theorem regalloc_physical (cert : RegallocCert) (hc : checkRegalloc cert = true) :
    ∀ y ∈ cert.result, ∀ t ∈ y.defs ++ y.uses,
      ∃ u ∈ allTemps cert.instrs, t = colorOf cert.physical cert.color u ∧ t < cert.physical ∧
        (cert.physical ≤ u → t ∈ cert.allocatable ∧ 0 < t)
```

再実体化については、`run` が通る状態を帰納的に定めた `Reach`（ラベル・move・一般命令の 1 歩。
`run_reach` で `run` の出す出来事は全て `Reach` の状態から出ることを示します）の上で、次を示しました。

```lean
theorem remat_sound {V M : Type} [Inhabited V] (cert : RegallocCert)
    (hc : checkRegalloc cert = true) (sem : Sem V M)
    (hpure : ∀ ra, rematArchOf cert.target = some ra → RematPure sem ra)
    (fuel : Nat) (e0 : Temp → V) (m0 : M) {a : String} {args : List V}
    (hev : Event.op a args ∈ run sem cert.instrs fuel 0 e0 m0) :
    ∃ (ds us : List Temp) (js : Option (List String)),
      (∃ q : Nat, cert.instrs[q]? = some (Instr.oper a ds us js)) ∧ args.length = us.length ∧
      ∀ r ∈ cert.remat, ∀ c ∈ r.copies, ∀ k : Nat, us[k]? = some c →
        ∀ m, args[k]? = some (rematValue sem r.orig e0 m)
```

`instrs` を入口の環境 `e0` から実行したとき、出てくる一般命令の出来事のうちコピーの temp を読む引数は、
元の命令を `e0` で（どのメモリででも）実行した値です。前提 `RematPure` は「表の形の asm の値はメモリに
よらない」で、表が正しいことを信用している部分です。証明の中心は 1 つのコピーについての不変条件
（`copy_inv`）：「元の命令の使用は入口の値のまま（検査 18）、最初の定義の後から使用までは、コピーの値が
元の命令の値」。コピーの定義は元と同じ命令なので同じ値を書き（検査 16、`RematPure`）、ほかの命令は
コピーを書かず、区間の中にはラベルがないので飛び込めず（検査 17）、位置 0 は区間に入りません。
`regalloc_sound_regs` で `result` の出来事の列は `instrs` と同じなので、割付後のプログラムについても
同じことが言えます（`remat_sound_result`）。

`input` については次の 2 つです。

```lean
theorem remat_origin ... {q : Prog} (hq : cert.input = some q) (fuel : Nat) (e0 : Temp → V) (m0 : M)
    {a : String} {args : List V} (hev : Event.op a args ∈ run sem q fuel 0 e0 m0) :
    ∃ (ds us : List Temp) (js : Option (List String)), (∃ i : Nat, q[i]? = some (Instr.oper a ds us js)) ∧
      args.length = us.length ∧
      ∀ r ∈ cert.remat, r.temp ∈ rematChain q r.temp ∧
        ∀ x ∈ rematChain q r.temp, ∀ k : Nat, us[k]? = some x → ∀ m,
          args[k]? = some (rematValue sem r.orig e0 m) ∨
            ∃ z ∈ rematChain q r.temp, 32 ≤ z ∧ args[k]? = some (e0 z)

theorem remat_aligned (cert : RegallocCert) (hc : checkRegalloc cert = true) {q : Prog}
    (hq : cert.input = some q) : ∃ ra, rematArchOf cert.target = some ra ∧
      Aligned (mkEnv ra q cert.instrs cert.remat cert.removed) q cert.instrs
```

`input` を同じ入口から実行したとき、鎖の temp を読む値は元の命令の値（コピーの運ぶ値と同じ）か、まだ
定義していない鎖の temp（仮想 temp、`32 ≤ z`）の入口の値です（不変条件 `origin_inv`：鎖の temp を書くのは鎖の中からの move か
元の命令だけ、検査 19）。`Aligned` は「入れる・除く・付け替えて残す」の 3 つの規則で作る関係で、
`alignGo` が受理すればこの関係にあります（`alignGo_sound`）。

### 証明の形

不変条件は次の 1 行です。

```lean
def Agree (p : Prog) (lo : List (List Temp)) (c : Temp → Temp) (i : Nat) (e e' : Temp → V) : Prop :=
  ∀ x ∈ liveIn p lo i, e' (c x) = e x
```

「位置 `i` で生きている全ての `x` について、割付後の環境の `color(x)` の値は、元の環境の `x` の値に
等しい」。これが 1 命令ごとに保たれることを示します。

- **一般命令**：使用は `live_in` に入っているので、使用値の列は両方で等しく、`sem` の結果も等しくなります。
  後継 `j` で生きている `x` は後不動点の検査から `live_out(i)` に入ります。`x` がこの命令の定義なら
  同じ値が書かれます。ここで、同じ色を持つ別の定義 `d` が先に書いてしまうことはありません。`x` は
  `live_out` にあるので、干渉の検査が `color(d) ≠ color(x)` を保証するからです（`assign_color`）。
  `x` が定義でなければ `live_in(i)` に入っていたので、値は変わりません。
- **move `d ← s`**：`x = d` なら、両方とも `s` の値が入ります。`x ≠ d` で `color(x) = color(d)` なら、
  干渉の検査から `x` は src でなければならず、やはり値は等しくなります。
- **消えた恒等 move**（`color(d) = color(s)`）：割付後の側は何もしません。それでも `color(d)` には
  もともと `s` の値が入っているので、不変条件は保たれます。

消えた move のせいで、命令の位置は前後でずれます。そこで位置の対応を
`pos i = （instrs の先頭 i 個に色を塗って残ったものの個数）` と定義し、次を示します。

- `p[i]` が残るなら、`result[pos i]` はその色付きの命令（`getElem?_pos_some`）。
- 消える move では `pos (i+1) = pos i`、残る命令では `pos (i+1) = pos i + 1`（`pos_succ`）。
- ラベルは消えないので、`labelPos result l = (labelPos instrs l).map pos`（`labelPos_allocate`）。

ラベルと move を進める `skip` について模倣を示し（`skip_sim`、`p.length - pc` についての帰納法）、
それを燃料についての帰納法で `run` に持ち上げます（`run_sim`）。

### 抽象化が隠していること

この定理は「`sem` が使用値とメモリだけで決まる」ことを前提にしています。これは次のことを仮定として
置いているのと同じです。

- **呼出し**：`call` の効果は、その `oper` が宣言した `defs`（caller-saved レジスタ）だけに及ぶ。
  つまり**呼ばれた側は callee-saved と sp を保存し、宣言した集合しか壊さない**。宣言した集合が
  caller-saved を全て含むことは検査 10 で確かめますが、`archOf` の表が ABI どおりであることと、
  呼ばれた側が約束を守ることは信用しています。
- **x0**：実機では x0 への書込みは捨てられ、読むと常に 0 ですが、モデルでは普通の temp です。
  x0 を色に使わないこと（検査 7）と、命令選択が x0 を定義に置かないことで食い違いを避けています。
- **メモリ**：スタックの枠は抽象的なメモリの中にあり、割付はそれに触れません。スピル書換えは
  別の検査器の仕事で、まだありません（`-O` の再実体化は検査 15〜21 で確かめ、スピルのコードは
  検査 21 でスピルの load/store の形と新しいスロット・新しい temp であることだけを見て、store した
  スロットから load していることは見ません）。
- **再実体化の入力**：`input` が割付けに渡された命令列であることは信用しています。`remat_aligned` は
  命令の対応を言うだけで、`input` と `instrs` が同じ値を計算することを 1 つの定理として示しては
  いません。

---

## 4. 支配木

`checkDom` は 3 つを確かめます。入口に `idom` がないこと、各ブロックから `idom` を辿ると入口に着く
こと、そして全ての辺 `(u, v)`（`v ≠ entry`）について `idom(v)` が `u` の祖先か `u` 自身であることです。
祖先の判定は、`idom` を燃料の分だけ辿った列 `chain` に入っているかどうかで行います。

```lean
theorem dom_sound {d : DomCert} (hc : checkDom d = true) {a v : Nat} (ha : Anc d a v) :
    Dominates d a v
```

`Anc d a v` は木の上で `a` が `v` の祖先（自分自身を含む）であること、`Dominates d a v` は
「入口から `v` への CFG の全ての道 `l` が `a` を通る」ことです。

```lean
inductive Path (d : DomCert) : List Nat → Nat → Prop where
  | start : Path d [d.entry] d.entry
  | edge {l : List Nat} {u v : Nat} : Path d l u → v ∈ d.succOf u → Path d (v :: l) v

def Dominates (d : DomCert) (a v : Nat) : Prop := ∀ l, Path d l v → a ∈ l
```

証明は道の長さの帰納法です。道が辺 `u → v` で終わり、`a` が `v` の真の祖先なら、`a` は `idom(v)` の
祖先で、辺の検査から `idom(v)` は `u` の祖先です。祖先の推移性で `a` は `u` の祖先になり、帰納法の仮定で
`u` までの道に `a` が現れます。

示していないのは**直近性**です（`idom(v)` が `v` の支配者のうち最も近いこと）。下流が使うのは
「祖先は支配者」という健全性だけなので、これで足ります。木が浅すぎても（たとえば全て入口の子でも）
受理されますが、それは支配の情報が弱くなるだけで、誤りにはなりません。

---

## 5. 厳格 SSA

`checkSSA` は、ブロック ID の重複がないこと、`term.succ` から作った CFG と `idom` が支配木の検査を
通ること、そして次を確かめます。

1. 全ての定義（パラメータ、φ、本体）を並べた列に重複がない。
2. 本体と終端の各使用は、パラメータか、同じブロックのより前の定義（φ を含む）か、`idom(b)` から上の
   鎖にある `b` 以外のブロックの定義。
3. φ の引数 `[p, t]` の `p` は CFG の前任で、`t` はパラメータか、`p` 自身かその鎖にあるブロックの定義。
4. φ の引数の前任に重複がない。

定理は検査から支配の言葉に翻訳したものです。

```lean
theorem ssa_single_def {c : SSACert} (h : checkSSA c = true) : (allDefs c).Nodup

theorem ssa_use_dominated {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {i : Nat} {u : Temp} (hu : u ∈ usesAt b i) :
    u ∈ c.params ∨ u ∈ defsBefore b i ∨
      ∃ b' ∈ c.blocks, u ∈ blockDefs b' ∧ b'.id ≠ b.id ∧ Dominates c.toDom b'.id b.id

theorem ssa_phi_dominated {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {φ : Phi} (hφ : φ ∈ b.phis) {p : Nat} {t : Temp} (ha : (p, t) ∈ φ.args) :
    b.id ∈ c.toDom.succOf p ∧
      (t ∈ c.params ∨ ∃ b' ∈ c.blocks, t ∈ blockDefs b' ∧ Dominates c.toDom b'.id p)

theorem ssa_phi_preds_nodup {c : SSACert} (h : checkSSA c = true) {b : SBlock} (hb : b ∈ c.blocks)
    {φ : Phi} (hφ : φ ∈ b.phis) : (φ.args.map (·.1)).Nodup
```

`usesAt b i` は本体の `i` 番目の命令の使用で、`i = body.length` が終端です。`defsBefore b i` は φ と
本体の先頭 `i` 個の定義です。`ssa_single_def` と合わせると、「各 temp の定義はちょうど 1 つで、
その定義はあらゆる使用を（CFG の意味で）支配する」になります。支配の部分は `dom_sound` から出ます。

CERT.md の当初の検査 (4) は「φ の前任の集合が CFG の前任の集合と一致」でしたが、即値の引数を
証明書に載せないので一致は成り立ちません。そこで「前任の部分集合で、重複がない」に弱めました。

SSA の**意味**（SSA 構築が Quad の意味を保つこと）は示していません。ここで示したのは形の性質だけです。

---

## 6. 並列コピー

### (a) 検査器

SSA の解体では、φ が前任の末尾の並列コピー `[(dst, src)]` になります。並列コピーは全ての src を同時に
読むので、そのまま mv を並べると、先に書いた値を後で読んでしまいます。Python はこれを逐次の mv の列に
直し（循環を切るために作業用の `fresh` を 1 つ使ってよい）、Lean はそれを**記号実行**で確かめます。
恒等の環境 `id : Temp → Temp` から逐次の mv を実行すると、各 temp が最初のどの temp の値を持つかが
分かります（`symExec`）。これが並列代入の結果 `parSem parallel id` と、`fresh` 以外の全ての temp で
一致すればよいのです。

```lean
theorem pcopy_sound {V : Type} {c : PCopyCert} (h : checkPCopy c = true) (e : Temp → V)
    (t : Temp) (ht : t ≠ c.fresh) : seqSem c.seq e t = parSem c.parallel e t
```

鍵は `seqSem seq (e ∘ σ) = e ∘ seqSem seq σ` という補題で、具体的な値での実行が記号実行に値を
代入したものに等しいことを言います。

### (b) Lean 自身の逐次化（水準 A）

検査器とは別に、Lean で逐次化のアルゴリズムを書いて、その正しさを証明しました。

- dst がどの src でもない move があれば、それを出して取り除く。
- なければ（残りは全て循環）、先頭の move の dst `d` を `fresh` に退避し、残りの src の `d` を `fresh` に替える。

```lean
theorem sequentialize_correct {V : Type} (fresh : Temp) (P : List Move)
    (hn : (P.map (·.1)).Nodup) (hf : fresh ∉ P.map (·.1)) (e : Temp → V) (t : Temp)
    (ht : t ≠ fresh) : seqSem (sequentialize fresh P) e t = parSem P e t
```

証明の不変条件は「残りの並列コピーを、ここまでの逐次実行の後の環境で行えば、元の並列コピーと同じ
結果になる」です。循環を切る段で `fresh` を上書きしてよいのは、そのとき `fresh` がどの src でもない
からで、これは鳩の巣論法で示します。全ての dst が src で、`fresh` も src なら、互いに異なる `n + 1` 個の
値が高々 `n` 個の src に収まることになり、矛盾します（`stuck_fresh_not_src`）。停止は
`2 × |P| + (fresh が src でなければ 1)` が減ることで示し、燃料 `2|P| + 1` で足ります。

Python の逐次化は Lean のこれとは別の実装です。両者は差分テストでつなぐ想定で、Python の出力は
いずれにせよ (a) で検査されます。

---

## 7. 文法の LL(1) 性

設計書の文法を、字句を終端記号とする文脈自由文法として `LL1.lean` に書きました。EBNF の `{ }`、`[ ]`、
`( | )` は、`ElsePart`、`OptRange`、`CaseArms` のように名前のある非終端記号に展開しています。
実数（[23 章](23-real.md)）で増えた乗算の仲間の `/` と、`Write` の引数の `x:幅:桁`（`OptDecimals`）も
入れてあり、衝突は増えていません。
nullable・FIRST・FOLLOW は燃料付きの構造再帰による反復で計算し、LL(1) 表で 2 つ以上の規則が
置かれるセルを列挙します。終端記号の集合は `Nat` のビット列にし、表全体を 1 つの `Nat` に詰めて
あります。カーネルが `Nat` の演算を GMP で行うので、`decide +kernel`（カーネルだけで評価する
`decide`。`native_decide` ではありません）で 10 秒ほどで決着します。

**書いたとおりの文法には、衝突が 3 つありました。**

```lean
theorem original_conflicts :
    conflicts original =
      [(nIdx .SimpleType, tIdx .lparen), (nIdx .ElsePart, tIdx .kElse),
       (nIdx .TypedConst, tIdx .lparen)]
```

3 つめは `typedConst = expr | "(" typedConst { "," typedConst } ")"` です。`expr` も
`factor = "(" expr ")"` を通って `(` で始まるので、型付き定数の先頭で `(` を見ても、括弧の式か
集成体かが決まりません。最小の直し方として、集成体を式の側に吸収しました。

```
typedConst = expr .
factor     = ... | "(" expr { "," expr } ")" | ... .
```

`(1, 2, 3)` は括弧の式の並びとして読み、それが配列の定数か普通の括弧かは意味解析が期待する型で
決めます（並びが式の位置に現れたら意味解析の誤りです）。直した文法では、衝突はちょうど 2 セルです。

```lean
theorem sable_conflicts :
    conflicts sable = [(nIdx .SimpleType, tIdx .lparen), (nIdx .ElsePart, tIdx .kElse)]
```

①（`ElsePart` で `else`：else は最も内側の if に付く）と、②（`SimpleType` で `(`：型の先頭の `(` は
常に列挙型）です。計算した表が本当に不動点に達していること（燃料が足りていたこと）も示してあります
（`sable_fixpoints`）。

---

## 8. 信頼の基盤

検査器を通ったからといって、次のものが正しいことまでは保証されません。これらは**信用しています**。

- **Lean のカーネル**。定理の検査はここに依存します。
- **Lean のコンパイラとランタイム**。`sable-check` は検査器を native コードにコンパイルして実行します。
  定理が述べているのは Lean の関数 `checkRegalloc` などで、実行するのもその関数ですが、コンパイルの
  正しさは証明されていません。`checkRegalloc` と `checkDom` は、コンパイラが `@[csimp]` の定理に
  従って速い実装に置き換えます（§8.1）。置き換えの等式そのものは証明済みです。速い実装が使う
  `Std.HashMap`・`Std.HashSet` は、Lean に同梱の補題（`getElem?_insert`、`contains_insert` など）で
  性質を使っていますが、そのコンパイル後のコードは他と同じく信用しています。
- **JSON の構文解析**。`Lean.Json.parse` と、そこから検査器の型へ読み込む `Cert.lean` は証明して
  いません。読み込みの誤りは、検査する対象を取り違えることになります。
- **意味論の定義と定理の言明そのもの**。`Mach.lean` の `run`、`Path`、`parSem` などが実機と
  プログラマの意図を正しく表しているかは、読んで確かめるしかありません。
- **抽象的な命令意味論の仮定**。一般命令の効果は、アセンブリ文字列・メモリ・使用値だけで決まり、
  宣言した `defs` にしか及ばない。特に、**呼ばれた手続きは callee-saved レジスタと sp を保存し、
  宣言した集合しか壊さない**。x0 は普通の temp として扱っています。
- **asm の文字列と `defs`・`uses`・`jumps`・種類の対応**。検査 9〜13（§3）は、Python の命令選択が
  作る形と食い違うもの（呼出しの `defs` を削る、飛び先を `jumps` から消す、普通の命令を move と偽る、
  範囲外の `` `dK ``・`` `sK ``、x0 の定義）を拒否します。ただし、呼出しは行頭の命令名で、ラベルは
  `.L` の字面で見分けているだけで、asm の文字列が実際に何をするかは解釈していません。たとえば
  `defs` に書いていないレジスタを壊す命令（呼出し以外）や、`.L` で始まらない名前への分岐は
  見逃します。また `archOf` の表（move の書き方、呼出しの命令名、caller-saved の集合）が Python の
  `sable/target/*.py` と ABI に合っていることも信用しています。
- **作り直せる形の表**（`rematArchOf`）。表の形の命令の値がメモリによらないこと（`RematPure`）は
  定理の前提で、表が Python の `remat_ops`・`frame_ops` と命令選択の形、そして実機に合っていることは
  信用しています。実数の定数をリテラルプールから読む形（AArch64 の `adrp x16` と `ldr`、x86-64 の
  `movsd`）はメモリを読むので（番地は検査がプールのラベルに限ります）、`RematPure` は「プールのある
  `.rodata` はどの命令も書かない」ことと、
  RISC-V の `li t6` と AArch64 の `x16` が割り付けられない作業用レジスタであることに頼っています。x86-64 の `xor` がフラグを書くことは値の話ではないので、この定理の外です。
- `decide +kernel` はカーネルの評価に頼るだけで、`native_decide` は使っていません（`Lean.ofReduceBool`
  は入りません）。

### 8.1 速い実装

仕様の検査器は、証明しやすいように命令列も生存集合も色の表も `List` で持ち、`p[i]?`・`lo.getD i`・
`labelPos`・`lookupD`・`findVal` で先頭からたどります。命令 1 つごとにこれを何度も呼ぶので、検査全体は
命令数の 2 乗になり、大きな手続きでは数十秒かかっていました（[12 章](12-speed.md)の 4 節）。

そこで、実行するのは同じ答えを返す速い実装にしてあります。

| 仕様 | 速い実装 | 仕様との関係 |
|---|---|---|
| `regallocChecks`・`checkRegalloc`（`Coloring.lean`） | `regallocChecksF`・`checkRegallocF` | 等しい（`regallocChecksF_eq`）。`@[csimp]` で置き換え。再実体化の検査 `rematChecks` は両方に同じ式で入る |
| `domChecks`・`checkDom`（`Dom.lean`） | `domChecksF`・`checkDomF`（`Fast.lean`） | 等しい（`domChecksF_eq`）。`@[csimp]` で置き換え |
| `checkSSA`（`SSA.lean`） | `checkSSAF`（`SSAFast.lean`） | 速い実装が受理すれば仕様も受理する（`checkSSAF_sound`） |

- **割付**：命令列と `live_out` を `Array` にして O(1) で引き、ラベル → 位置（`labelMap`）と色の表
  （`firstMap`。同じ鍵が複数あれば最初のものが勝つので `lookupD` と同じ答え）を `Std.HashMap` に
  します。後不動点の検査は、命令 `i` ごとに `live_out(i)` を `Std.HashSet` にしてから、後継の
  `live_in` の各要素を O(1) で引きます。干渉の検査は、定義ごとにその命令の `live_out` と比べるだけで、
  色は HashMap で引きます。式の形は仕様と同じで、引き方だけが違うので、`simp` で等式が示せます。
- **支配木**：`idom` と `succ` を HashMap で引きます。祖先の鎖を辿る部分はそのままなので、
  計算量はブロック数 × 木の深さです（深い木では 2 乗が残りますが、測った範囲では数十ミリ秒です）。
- **SSA**：重複の検査は HashSet で 1 回なめ（`nodupFast`）、ブロックの本体は前から 1 回なめて、
  それまでの定義を HashSet に足していきます（`blockUsesOk`。仕様の `defsBefore` は位置ごとに先頭から
  作り直していました）。別のブロックの定義は「temp → 定義するブロック」の表から候補を 1 つ引き、
  そのブロックが本当にその temp を定義し、本当に厳格な祖先であることを確かめます（祖先の集合は
  ブロックごとに 1 回だけ作ります）。候補を 1 つしか見ないので、二重定義のある証明書では仕様と
  答えが違うことがあり（そのときは仕様も「定義は一意」で拒否します）、示したのは含意だけです。
  SSA の定理は `ssa_use_dominated_fast` などとして、速い実装の受理から直接使えます。

`@[csimp]` は「関数 `f` と `g` が等しい」という証明済みの定理を使って、コンパイラに `f` の呼出しを
`g` に置き換えさせる仕組みです。定理は今までどおり `checkRegalloc` について述べたままで、`sable-check`
も Lean だけのコンパイラ `sablec` も（`SableC/Back.lean` は変えずに）速い実装を実行します。

---

## 9. 証明していないこと

- **段と段のつながり**。各証明書は単独で検査されます。SSA の証明書の命令と、割付の証明書の `instrs`
  が同じプログラムから来たことは確かめていません。設計書にある「Lean が検査した命令列から .s を
  書き出す」（`sable-check out/ -o prog.s`）も、まだありません。ただし、Lean だけで書いたコンパイラ
  `sablec` は、この検査器を割付のたびに呼び、受理された命令列そのものから `.s` を書きます
  （[17 章](17-sablec.md)。`-O` では支配木、SSA、並列コピーの検査器も通します。17 章 §9.2）。
- **Python の構文解析器が LL1.lean の文法どおりであること**。定理は Lean に書いた文法についてのもので、
  Python とは差分テストでつなぐ想定です。また、FIRST・FOLLOW の計算が数学的な定義（最小不動点）と
  一致することは形式化していません。示したのは「反復を ⊥ から始めて不動点に達した」ことで、
  それが最小不動点であることは標準的な議論に頼っています。
- **支配木の直近性**（§4）と、**SSA の意味の保存**（§5）。
- **生存解析の最小性**。後不動点であることだけを見ます。
- **スピル、フレームの具体化、プロローグとエピローグ、実行時ライブラリ**。割付の定理はスピルのない
  命令列についてのもので、抽象的なメモリの中身には触れません。
- **RISC-V の具体的な意味**。命令の意味は抽象化しているので、たとえば `rem` を `div` と取り違える
  命令選択の誤りは、割付の検査器には見えません（前後で同じ文字列なら受理されます）。
- **x0 の特別な振る舞い**（§3）。

---

[← 10. 可視化](10-viz.md) ／ [目次](index.md) ／ [12. 速さ →](12-speed.md)
