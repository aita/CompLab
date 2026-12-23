# ラムダ 1. 名前と代入

ラムダ計算の計算規則は1つだけです。

```
(λx. t) s  →  t[x := s]
```

難しいのは右辺、**代入**です。この章では、名前つきの素朴な代入がなぜ間違うのかを見て、
名前を番号に置き換え、その番号の計算が正しいことを証明します。

実装は [`named.ml`](../../src/lambda/named.ml) と [`debruijn.ml`](../../src/lambda/debruijn.ml)、
証明は [`Subst.lean`](../../lean/Fisher/Lambda/Subst.lean) です。

## 用語

| | |
|---|---|
| 束縛変数・自由変数 | `λx. x y` の `x` は束縛されていて、`y` は自由 |
| α同値 | 束縛変数の名前だけが違う項を、同じとみなすこと。`λx. x` と `λy. y` |
| 捕獲 (capture) | 代入で持ち込んだ自由変数が、行き先の `λ` に束縛されてしまうこと |
| 基 (redex) | `(λx. t) s` の形。簡約できる場所 |
| de Bruijn 添字 | 変数を名前でなく「何個外側の `λ` か」で指す番号。0 から数える |
| 同時代入 | 1つの変数でなく、全部の変数を一度に置き換える代入 |

## 1. 素朴な代入は捕獲する

`x` を見つけたら `s` に置き換える、と書くとこうなります。

```ocaml
let rec subst_naive x s = function
  | Var y -> if x = y then s else Var y
  | Lam (y, t) -> Lam (y, if x = y then t else subst_naive x s t)
  | App (t, u) -> App (subst_naive x s t, subst_naive x s u)
```

これは間違いです。

```
$ fisher capture examples/lambda/capture.lam
(λx y. x) y
    naive:   λy. y
    correct: λy1. y
```

`λx y. x` は「1つめの引数を返す」関数なので、`y` を渡せば「何を受け取っても外の `y` を返す」
関数になるはずです。素朴な代入の答え `λy. y` は、受け取ったものを返す恒等関数です。
外から来た `y` が、内側の `λy` に**捕獲**されました。

## 2. 名前を付け替える

正しくするには、ぶつかる束縛変数の名前を先に付け替えます。

```ocaml
if S.mem y fs then                                   (* y は s に自由に現れる *)
  let y' = fresh (S.add x (S.union fs ft)) y in
  Lam (y', subst x s (subst y (Var y') t))
else Lam (y, subst x s t)
```

動きますが、証明には向きません。代入の中で別の代入を呼ぶので、`t` についての単純な帰納法が
通りません。しかも、結果は `fresh` がどの名前を選ぶかに左右されるので、どの定理も
「α同値を除いて」と断らなければなりません。

## 3. 名前を捨てる

束縛変数の名前に意味がないなら、書かなければよい。de Bruijn 添字は、変数を「何個外側の `λ` か」で
指します。

```
$ fisher index -e '\f. (\x. f (x x)) (\x. f (x x))'
λf. (λx. f (x x)) (λx. f (x x))
    λ. (λ. 1 (0 0)) (λ. 1 (0 0))
```

α同値な項は同じ番号の列になります。α同値の判定は、ただの等しさの判定です。

自由変数は、外側にもう1段 `λ` が並んでいると思って番号をつけます。

```
$ fisher index examples/lambda/capture.lam
(λx y. x) y
    (λ. λ. 1) 0   with 0 = y
```

代償は、**同じ変数の番号が、置かれた深さで変わる**ことです。`λ` を1つくぐるたびに、
外を指す番号は1つ増えます。だから代入は、持ち込む項の番号を付け替えながら進みます。

## 4. TAPL の定義

TAPL 6章は2つの操作で書いています。`shift d c` は、`c` 以上の番号に `d` を足します。
`c` より小さい番号は項の内側で束縛されているので、動かしてはいけません。

```ocaml
let rec shift d c = function
  | Var k -> Var (if k < c then k else k + d)
  | Lam (x, t) -> Lam (x, shift d (c + 1) t)
  | App (t, u) -> App (shift d c t, shift d c u)

let rec subst j s = function                          (* [j ↦ s]t *)
  | Var k -> if k = j then s else Var k
  | Lam (x, t) -> Lam (x, subst (j + 1) (shift 1 0 s) t)
  | App (t, u) -> App (subst j s t, subst j s u)

let inst t s = shift (-1) 0 (subst 0 (shift 1 0 s) t)
```

`inst` が β簡約の右辺です。3手かかります。

1. `s` を1つ上げる。`λ` の内側へ持ち込むので。
2. 0番を `s` に置き換える。
3. 全体を1つ下げる。`λ` が1つ消えたので。

3手めで番号が負にならないのは、0番がもう残っていないからです。1手めで `s` の番号が全部1以上に
なり、2手めで `t` の0番が消えています。**この「残っていない」が、証明で必要になる事実です。**

## 5. 同時代入 — 証明のための定義

TAPL の定義は実装しやすい反面、`shift` と `subst` の交換についての補題がたくさん要ります。
証明では別の定義を使います。代入 `σ` を**番号から項への関数**とし、全部の変数を一度に置き換えます。

```lean
def up (σ : Nat → Term) : Nat → Term          -- λ をくぐる
  | 0 => var 0
  | n + 1 => rename Nat.succ (σ n)

def subst (σ : Nat → Term) : Term → Term
  | var n => σ n
  | lam t => lam (subst (up σ) t)
  | app t u => app (subst σ t) (subst σ u)
```

β簡約の右辺は、0番に `s` を、`n + 1` 番に `n` を割り当てる代入です。「1つ下げる」が代入の中に
含まれるので、負の数は出てきません。

この形のよいところは、代入が関数なので**合成できる**ことです。

```lean
theorem subst_subst (t : Term) : ∀ (τ σ : Nat → Term),
    subst τ (subst σ t) = subst (subst τ ∘ σ) t
```

証明は4段の階段です。改名と改名、代入と改名、改名と代入、代入と代入。どの段も `t` についての
帰納法で、`lam` の場合に「`up` と合成が交換する」ことを使い、それを1つ前の段が保証します。

合成が分かれば、代入補題は両辺の代入を番号ごとに比べるだけです。

```lean
theorem substitution_lemma (t s u : Term) :
    inst (inst t s) u = inst (subst (up (scons u var)) t) (inst s u)
```

名前で書けば `t[x := s][y := u] = t[y := u][x := s[y := u]]` です。名前つきのときは
「`x` は `u` に自由に現れない」という条件が要りますが、番号では `up` がそれを引き受けています。

## 6. 2つの定義は同じ

残るのは、実装した定義と証明した定義が同じであることです。

```lean
theorem tapl_beta (t s : Term) : unshift 0 (substAt 0 (shift 1 0 s) t) = inst t s
```

0番だけについて帰納法を回すと、`lam` の下で1番の話になって止まります。
**任意の深さ `j` へ一般化します。**

```lean
theorem unshift_substAt (t : Term) : ∀ j s,
    unshift j (substAt j (shift 1 j s) t) = subst (at_ j s) t
```

ここで `unshift`（1つ下げる）を、`c` 以上を1つ減らす改名とみなしたくなります。それは一般には
成り立ちません。自然数の `0 - 1` は 0 なので、`c = 0` で0番が残っている項では、`λ` をくぐった先で
話が合わなくなります。4節の「0番はもう残っていない」を使わなければならず、上の補題は
`substAt` と `unshift` を**組にして**扱うことで、それを式の中に含めています。

## していないこと

- **名前つきの代入の正しさは証明していません。** `named.ml` の `subst` と de Bruijn の `inst` が
  一致することは、乱数で作った2万個の項で試しただけです（[`props.ml`](../../tests/props.ml)）。
  名前を3つしか使わないので、捕獲は頻繁に起きます。`subst_naive` が同じ試験に落ちることも
  確かめています。
- **OCaml のコードそのものは証明の対象ではありません。** Lean の `shift`・`substAt`・`unshift` は、
  OCaml の関数を写したものです。

## 参考文献

- B. C. Pierce, *Types and Programming Languages*, MIT Press 2002、5〜7章。4節の定義。
- N. G. de Bruijn, "Lambda calculus notation with nameless dummies", *Indagationes Mathematicae* 34,
  1972。番号で束縛を表す方法の出どころ。
- M. Abadi, L. Cardelli, P.-L. Curien, J.-J. Lévy, "Explicit substitutions", *JFP* 1(4), 1991。
  代入を合成できる対象として扱う計算。
- H. P. Barendregt, *The Lambda Calculus: Its Syntax and Semantics*, North-Holland 1984。代入補題。

## 実装の地図

| 何 | どこ |
|---|---|
| 捕獲する代入、しない代入 | `named.ml` の `subst_naive`・`subst` |
| 番号との往復 | `debruijn.ml` の `of_named`・`to_named` |
| TAPL の代入 | `debruijn.ml` の `shift`・`subst`・`inst` |
| 同時代入と合成 | `Subst.lean` の `subst`・`subst_subst` |
| 代入補題 | `Subst.lean` の `substitution_lemma` |
| 2つの定義の一致 | `Subst.lean` の `tapl_beta` |

---

[目次](../index.md) ・ [2. 簡約と合流性 →](02-confluence.md)
