# ラムダ 2. 簡約と合流性

1つの項に基がいくつもあるとき、どれから潰してもよいのでしょうか。答えは
**「結果は変わらない。止まるかどうかは変わる」**です。前半が Church–Rosser の定理で、この章で
証明します。

実装は [`reduce.ml`](../../src/lambda/reduce.ml)、証明は
[`Confluence.lean`](../../lean/Fisher/Lambda/Confluence.lean) と
[`Strategy.lean`](../../lean/Fisher/Lambda/Strategy.lean) です。

## 用語

| | |
|---|---|
| `t → u` | 基を1つ選んで潰す、1歩の簡約 |
| `t ↠ u` | 0歩以上の簡約 |
| `t ⇒ u` | 並行簡約。いま見えている基を、好きなだけ同時に潰す |
| 正規形 | 基を含まない項。これ以上進めない |
| 合流性 (confluence) | `t ↠ u` かつ `t ↠ v` なら、ある `w` があって `u ↠ w` かつ `v ↠ w` |
| ダイヤモンド性 | 上の `↠` を全部1歩に変えたもの |
| 完全展開 | いま見えている基を**全部**同時に潰した項 |

## 1. 道は分かれて、また出会う

`graph` は、簡約で行ける項をすべて並べます。右端の番号が1歩で行ける先です。

```
$ fisher graph examples/lambda/diamond.lam
(λx. x x) (I a)
  0: (λx. x x) ((λx. x) a)   → 1, 2
  1: (λx. x) a ((λx. x) a)   → 3, 4
  2: (λx. x x) a   → 5
  3: a ((λx. x) a)   → 5
  4: (λx. x) a a   → 5
  5: a a   (normal form)
```

どの道を通っても5番に着きます。ただし長さは違います。引数を先に計算すれば `0 → 2 → 5` の2歩、
関数を先に開けば引数が2つに複製されて `0 → 1 → 3 → 5` の3歩です。

## 2. 1歩ではダイヤモンドにならない

合流性を示す素直な方針は、「1歩ずつ分かれたら1歩ずつで出会える」を示して敷き詰めることです。
しかし上の図がもう反例です。0番から1番と2番に分かれたあと、2番からは1歩で5番に着きますが、
1番から5番へは2歩かかります。**基を潰すと、残りの基が複製される**からです。

「何歩かで出会える」に弱めると、今度は敷き詰められません。小さな四角形の辺が伸びて、
図が閉じる保証がなくなります。

## 3. 並行簡約

そこで、1歩の定義のほうを変えます（Tait と Martin-Löf）。複製された基をまとめて潰せるように、
見えている基を好きなだけ同時に潰すのを1歩と数えます。

```lean
inductive Par : Term → Term → Prop where
  | var (n : Nat) : Par (var n) (var n)
  | lam  : Par t t' → Par (lam t) (lam t')
  | app  : Par t t' → Par u u' → Par (app t u) (app t' u')
  | beta : Par t t' → Par s s' → Par (app (lam t) s) (inst t' s')
```

`→ ⊆ ⇒ ⊆ ↠` なので、`⇒` を繰り返したものと `↠` は同じ関係です。だから `⇒` の合流性を示せば
足ります。

要になる補題は、並行簡約が代入と両立することです。

```lean
theorem Par.subst : Par t t' → (∀ n, Par (σ n) (τ n)) → Par (subst σ t) (subst τ t')
```

`beta` の場合に、代入と `inst` を入れ替える必要があります。
[1章](01-subst.md)の代入補題がここで使われます。

## 4. 完全展開 — 出会う場所を先に決める

並行簡約のダイヤモンド性は、`u` と `v` の組について場合分けしても示せますが、場合の数が増えます。
高橋の方法では、**出会う場所を `t` だけから決めてしまいます**。見えている基を全部潰した項です。

```ocaml
let rec develop = function
  | Var n -> Var n
  | Lam (x, t) -> Lam (x, develop t)
  | App (Lam (_, t), u) -> inst (develop t) (develop u)
  | App (t, u) -> App (develop t, develop u)
```

`t` からどう1歩進んでも、潰し残しがあるだけなので、あと1歩で完全展開に追いつきます。

```lean
theorem Par.triangle : Par t u → Par u (develop t)
```

`u` と `v` の両方にこれを使えば、`develop t` で出会います。ダイヤモンド性の証明は1行です。

```lean
theorem Par.diamond (h : Par t u) (k : Par t v) : ∃ w, Par u w ∧ Par v w :=
  ⟨develop t, h.triangle, k.triangle⟩
```

あとは敷き詰めるだけです。片方の辺が1歩の帯（`Par.strip`）を作り、それを重ねます。

完全展開は正規形とは限りません。潰した結果、新しい基ができることがあるからです。

```
$ fisher develop -e '(\f. f a) (\x. x)'
(λf. f a) (λx. x)
    (λf. f a) (λx. x)
  ⇒ (λx. x) a
  ⇒ a
  2 developments, normal form
```

最初の項に見えている基は1つだけで、`(λx. x) a` はそれを潰して初めて現れます。
`develop` が必ず終わるのもこのためです。最初に見えている基しか相手にしません。

## 5. 何が得られるか

```lean
theorem church_rosser : Conv t u → ∃ w, Steps t w ∧ Steps u w
theorem normal_unique : Steps t u → Steps t v → Normal u → Normal v → u = v
theorem conv_consistent : ¬ Conv (var 0) (var 1)
```

- **Church–Rosser の定理。** β同値（簡約を左右どちら向きにも使ってつながること）な2つの項は、
  前向きの簡約だけで出会えます。
- **正規形はただ1つ。** 「この項の値」という言い方ができるようになります。
- **等しさは自明でない。** 2つの変数はβ同値になりません。どの項も等しくなってしまう計算では、
  何を計算しても意味がありません。

## 6. 止まるかどうかは戦略による

合流性が言うのは「止まれば同じ答え」までです。`Ω = (λx. x x) (λx. x x)` は自分自身にしか
簡約されず、正規形がありません（`omega_no_normal`）。では、捨てられる引数に Ω を置くとどうなるか。

```
$ fisher graph examples/lambda/omega.lam
K I omega
  0: (λx y. x) (λx. x) ((λx. x x) (λx. x x))   → 0, 1
  1: (λy x. x) ((λx. x x) (λx. x x))   → 1, 2
  2: λx. x   (normal form)
```

出口は2番にありますが、0番にも1番にも自分へ戻る辺があります。どの辺を選ぶかが**評価戦略**です。

| `-s` | 選ぶ基 | λ の下 | この項は |
|---|---|---|---|
| `normal` | 最も左、最も外 | 入る | 2歩で止まる |
| `applicative` | 最も左、最も内 | 入る | 止まらない |
| `name` | 最も左、最も外 | 入らない | 2歩で止まる |
| `value` | 引数を値にしてから | 入らない | 止まらない |

```
$ fisher run -s value -n 3 examples/lambda/omega.lam
K I omega
    (λx y. x) (λx. x) ((λx. x x) (λx. x x))
  → (λy x. x) ((λx. x x) (λx. x x))
  → (λy x. x) ((λx. x x) (λx. x x))
  → (λy x. x) ((λx. x x) (λx. x x))
  gave up after 3 steps
```

`value` は TAPL が使う戦略で、ふつうの言語の関数呼び出しです。`name` と `value` は λ の下に
入らないので、止まっても正規形とは限りません。

```
$ fisher run -s name -e '\x. (\y. y) x'
λx. (λy. y) x
    λx. (λy. y) x
  0 steps, stopped, but not a normal form
```

正規順序については、進むときは本当に β簡約であること（`normalStep_sound`）と、止まったら
正規形であること（`normalStep_none`）を証明しています。合流性と合わせると、
**正規順序が止まれば、その答えは他のどの道で着く正規形とも同じ**です（`normalize_unique`）。

## していないこと

- **正規順序が「正規形があれば必ず見つける」ことは証明していません。** 標準化定理（Curry–Feys）の
  帰結で、この章の道具だけでは足りません。証明したのは、止まった場合の答えの正しさです。
- **η簡約 `λx. t x → t` は扱いません。** β と合わせても合流しますが、並行簡約の場合分けが増えます。
- **正規形があるかどうかは判定できません。** 決定不能です。`fisher` は歩数で打ち切ります。

## 参考文献

- A. Church, J. B. Rosser, "Some properties of conversion", *Transactions of the AMS* 39, 1936。
- M. Takahashi, "Parallel reductions in λ-calculus", *Information and Computation* 118(1), 1995。
  4節の方法。
- H. P. Barendregt, *The Lambda Calculus: Its Syntax and Semantics*, North-Holland 1984。
  合流性の別証明と、標準化定理。
- B. C. Pierce, *Types and Programming Languages*, MIT Press 2002、5章。値呼びの規則。

## 実装の地図

| 何 | どこ |
|---|---|
| 1歩で行ける項のすべて | `reduce.ml` の `steps` |
| 4つの戦略 | `reduce.ml` の `normal`・`applicative`・`by_name`・`by_value` |
| 簡約グラフ | `reduce.ml` の `graph` |
| 並行簡約と完全展開 | `Confluence.lean` の `Par`・`develop`・`Par.triangle` |
| 合流性と帰結 | `Confluence.lean` の `confluence`・`church_rosser`・`normal_unique` |
| 正規順序と Ω | `Strategy.lean` の `normalStep_sound`・`omega_no_normal`・`kio_normal` |

---

[← 1. 名前と代入](01-subst.md) ・ [目次](../index.md)
