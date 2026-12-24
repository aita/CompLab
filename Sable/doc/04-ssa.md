# 4. SSA — `ssa/dom.py`, `ssa/build.py`, `ssa/destruct.py`

下降が出した Quad IR では、同じ temp に何度でも代入できます。`for` の制御変数 `%35` は入口で 1 を
もらい、ループを回るたびに `%35 = %42` で書き換えられます。この章では、これを**静的単一代入形式**
（SSA）に変えます。SSA では全ての temp の定義がプログラム上にちょうど 1 つしかなく、制御の流れが
合流する所では **φ 関数**が「どの道から来たか」で値を選びます。

SSA にするのは、[5 章](05-scalar.md)と [6 章](06-loops.md)の最適化を簡単にするためです。定義が
1 つしかないので、「この temp の値は何か」を問うのに到達定義の解析が要りません。定義を見に行けば
それが答えです。しかも Sable の SSA は**厳格**で、定義はあらゆる使用を支配します。この 2 つの性質の
おかげで、コピー伝播も値番号付けも不要コード除去も、ほぼ 1 回の走査で書けます。

最適化が終わったら SSA から出ます。φ は機械にない命令だからです。出るときに起きる「交換の問題」は、
この章の後半の主題です。

| ファイル | 中身 | 典拠 |
|---|---|---|
| `ssa/dom.py` | 支配木と支配辺境 | Cooper, Harvey, Kennedy, *A Simple, Fast Dominance Algorithm* (2001) |
| `ssa/build.py` | 生存解析、φ の配置、改名、`check_ssa` | Cytron, Ferrante, Rosen, Wegman, Zadeck, *Efficiently Computing Static Single Assignment Form and the Control Dependence Graph* (TOPLAS 1991) |
| `ssa/destruct.py` | 臨界辺の分割、並列コピー、逐次化 | Briggs, Cooper, Harvey, Simpson, *Practical Improvements to the Construction and Destruction of Static Single Assignment Form* (SPE 1998) |

---

## 1. 例題

`examples/gcd.pas` の `Gcd` で通して見ます。

```pascal
function Gcd(a, b: Integer): Integer;
var t: Integer;
begin
  while b <> 0 do
  begin
    t := a mod b;
    a := b;
    b := t
  end;
  Gcd := a
end;
```

下降の直後（`--dump=quad`）と SSA を作った直後（`--dump=ssa`）です。

```
$ python3 -m sable examples/gcd.pas --dump=quad,ssa
function P.Gcd(%32, %33)                function P.Gcd(%32, %33)
B0:                                     B0:
    %34 = 0                                 %37 = 0
    %35 = 0                                 %38 = 0
    jump B2                                 jump B2
B1:                                     B1:
    ret %35                                 ret %41
B2:                                     B2:
                                            %39 = φ(B0: %32, B3: %44)
                                            %40 = φ(B0: %33, B3: %45)
    if %33 != 0 goto B3 else B4             if %40 != 0 goto B3 else B4
B3:                                     B3:
    check200 %33 != 0                       check200 %40 != 0
    %36 = %32 rem %33                       %42 = %39 rem %40
    %34 = %36                               %43 = %42
    %32 = %33                               %44 = %40
    %33 = %34                               %45 = %43
    jump B2                                 jump B2
B4:                                     B4:
    %35 = %32                               %41 = %39
    jump B1                                 jump B1
```

（2 つのダンプを左右に並べました。）`a`（`%32`）と `b`（`%33`）は `B0` から来た値と `B3` から戻ってきた
値が `B2` で合流するので、`B2` に φ が 2 つ立ちます。`t`（`%34`）と結果（`%35`）には φ がありません。
なぜかは §4 で見ます。以降、この変換の 3 つの段を順に追います。

1. 支配木と支配辺境を計算する（`dom.py`）。
2. φ を置く場所を決める（`build.py` の前半）。
3. 支配木を辿りながら全ての temp に新しい名前を付ける（`build.py` の後半）。

---

## 2. 支配木 — Cooper, Harvey, Kennedy

ブロック `a` が `b` を**支配する**とは、入口から `b` への全ての道が `a` を通ることです。`b` の
支配者のうち `b` に最も近いもの（`b` 自身を除く）が**直接支配者** `idom(b)` で、`idom` を親とすると
支配関係は入口を根とする木になります。

支配木の計算には Lengauer–Tarjan のほぼ線形の算法が有名ですが、Sable は Cooper・Harvey・Kennedy の
反復法を使っています。ブロックを逆後順（reverse postorder, RPO）に番号付けし、次を変化がなくなるまで
繰り返すだけです。

```python
    def intersect(a: int, b: int) -> int:
        while a != b:
            while num[a] > num[b]:
                a = idom[a]
            while num[b] > num[a]:
                b = idom[b]
        return a

    changed = True
    while changed:
        changed = False
        for b in rpo[1:]:
            done = [p for p in preds[b] if p in idom]
            new = done[0]
            for p in done[1:]:
                new = intersect(p, new)
            if idom.get(b) != new:
                idom[b] = new
                changed = True
```

`idom(b)` は「処理済みの前任全ての、木の上での共通の祖先」です。`intersect` は 2 本の指を、RPO 番号の
大きい（深い）方から順に親へ動かし、出会った所を返します。RPO で回すので、ループのない部分は 1 周で
決まり、ループがあっても少ない周回で収まります。論文の主張は、実用的な大きさの CFG では、この
単純な方法が Lengauer–Tarjan より速いということでした。Sable にとっては、それに加えて 20 行で書けて
読めることが大きな利点です。

`Gcd` ではこうなります。

```
rpo   [0, 2, 4, 1, 3]
idom  {0: 0, 2: 0, 4: 2, 1: 4, 3: 2}
```

`B2`（ループの判定）は入口 `B0` に、ループ本体 `B3` と出口側の `B4` は `B2` に直接支配されます。

`DomInfo` は木と一緒に、木の前順の番号 `pre` と部分木の大きさ `size` を持っています。

```python
    def dominates(self, a: int, b: int) -> bool:
        return self.pre[a] <= self.pre[b] < self.pre[a] + self.size[a]
```

「`a` が `b` を支配する」は「`b` が `a` の部分木に入っている」ことなので、前順の番号の区間で定数時間で
答えられます。後のパス（値番号付け、ループの検出、範囲検査の除去）はこの問いを何度も発します。

この算法が支配者を正しく求めることは、`tests/test_units.py` の `test_dominators_against_brute_force`
が、ランダムな CFG 60 個で「`a` を取り除くと `b` に着けなくなる」という定義どおりの計算と突き合わせて
確かめています。`--viz` のページでは、この反復を 1 手ずつ再生できます（[10 章](10-viz.md)）。

---

## 3. 支配辺境

`a` の**支配辺境** DF(a) は、「`a` が前任の 1 つを支配するが、`a` 自身は真には支配しない」ブロックの
集合です。`a` で定義した値が、他の道から来た値と初めて出会う所、と読めます。φ を置くべき場所の
候補がこれです。

計算も同じ論文の方法です。2 つ以上の前任を持つブロック `b`（合流点）について、各前任から `idom(b)` の
手前まで木を登り、通ったブロック全ての辺境に `b` を加えます。

```python
        elif len(preds[b]) >= 2:
            for p in preds[b]:
                r = p
                while r != idom[b]:
                    frontier[r].add(b)
                    r = idom[r]
```

`Gcd` では `DF(B2) = {B2}`、`DF(B3) = {B2}`、ほかは空です。`B2` には `B0` と `B3` の 2 本が入り、
`B3` から登ると `B3`、`B2` を通って `idom(B2) = B0` で止まるからです。

### 入口の特別扱い

`dom.py` には入口だけの特別な場合があります。

```python
        if b == f.entry:
            # The entry is a join of the edges into it and the start of the
            # function: it is in the frontier of everything up to the root.
            for p in preds[b]:
                r = p
                while True:
                    frontier[r].add(b)
                    if r == b:
                        break
                    r = idom[r]
```

入口に戻る辺（入口がループの先頭になっている場合）があると、入口は「関数の開始」と「戻る辺」の
合流点です。ところが CFG の上では前任が 1 つしかないことがあり、合流点の規則（前任 2 つ以上）に
かかりません。しかも `idom(入口) = 入口` なので、普通の規則のように `idom` の手前で止めると、入口
自身が辺境に入りません。定義に戻れば、入口はどのブロックにも真に支配されないので、前任を支配する
全てのブロック（入口自身を含む）の辺境に入るべきです。

3 ブロックの関数（`B0` が `B1` か `B2` へ分岐し、`B1` は `B0` へ戻る）で確かめるとこうなります。

```
idom      {0: 0, 2: 0, 1: 0}
frontier  {0: {0}, 2: set(), 1: {0}}
```

`B0` は前任が `B1` の 1 つだけですが、`DF(B1)` と `DF(B0)` に入っています。辺境の計算も、上の
ランダムなテストで定義どおりの式と突き合わせています。

もっとも SSA の構築は、この場合を避けて通ります。`build` は最初に `ensure_entry_has_no_preds` で、
入口に飛び込む辺があれば前に空のブロックを足して新しい入口にします。`dominators` は SSA の構築以外
（ループの検出や値番号付け）からも、テストのランダムな CFG からも呼ばれるので、どんな CFG でも
正しく答えるように書いてあります。

---

## 4. φ の配置 — 刈り込み付き

Cytron らの方法では、temp `v` を定義するブロックの集合を `D` として、`v` の φ を**反復支配辺境**
DF⁺(D) に置きます。φ もまた定義なので、φ を置いたブロックの辺境にもまた φ が要る、という反復です。

```python
    for v, sites in defsites.items():
        has_phi: set[int] = set()
        pending = list(sites)
        while pending:
            x = pending.pop()
            for y in d.frontier[x]:
                if y not in has_phi and v in live[y]:
                    has_phi.add(y)
                    f.blocks[y].phis.append(Q.Phi(v, {}))
                    if y not in sites:
                        pending.append(y)
```

条件に `v in live[y]` が入っているのが**刈り込み**（pruned SSA）です。DF⁺ の全てに φ を置く最小 SSA
では、合流点で生きていない変数にも φ が立ち、誰も使わない φ が大量にできます。Sable はまずブロック
単位の生存解析（`block_liveness`）を解き、`v` がブロックの入口で生きているときだけ φ を置きます。

`Gcd` の生存解析の結果です（入口で生きている temp）。

```
live-in  {0: [32, 33], 1: [35], 2: [32, 33], 3: [32, 33], 4: [32]}
```

- `a`（`%32`）と `b`（`%33`）は `B3` で定義され、`DF(B3) = {B2}`、`B2` の入口で生きている。→ φ を置く。
- `t`（`%34`）も `B3` で定義され、`DF(B3) = {B2}` だが、`B2` の入口では**生きていない**（`t` は
  毎回 `B3` で書いてから読む）。→ φ を置かない。
- 結果（`%35`）は `B0` と `B4` で定義されるが、`DF(B0)` も `DF(B4)` も空。→ φ は要らない。

§1 の SSA で `t` に φ がなかったのはこのためです。最小 SSA なら `B2` に `t` の φ が立ち、それは
[不要コード除去](05-scalar.md)で消えるまで、後のパスの手間を増やすだけでした。

生存解析は φ を特別に扱います。φ は「ブロックの入口で定義し、引数はそれぞれの入辺の終わり（前任の
出口）で使う」ものとして、前任の `out` に φ の引数を加え、後継の `live_in` から φ の定義を除きます。
構築の時点ではまだ φ はありませんが、同じ関数を φ のある CFG に使っても正しいように書いてあります。

---

## 5. 改名

φ を置いたら、全ての定義に新しい名前を付け、全ての使用を「そこに届いている名前」に書き換えます。
支配木を前順に辿り、temp ごとに「今の名前」のスタックを持つのが Cytron らの方法です。

1. ブロックに入ったら、φ の定義に新しい名前を付けてスタックに積む。
2. 本体の命令を順に見て、使用をスタックの先頭に書き換え、定義には新しい名前を付けて積む。
3. CFG の後継それぞれについて、その φ の「このブロックから来た辺」の引数に、スタックの先頭を書く。
4. 支配木の子を処理する。
5. ブロックを出るとき、このブロックで積んだ分を下ろす。

```python
    work: list[tuple[int, bool, list[int]]] = [(f.entry, False, [])]
    while work:
        b, leaving, pushed = work.pop()
        if leaving:
            for t in pushed:
                stacks[t].pop()
            continue
        ...
        work.append((b, True, pushed))
        for c in reversed(d.children[b]):
            work.append((c, False, []))
```

再帰ではなく明示的なスタックで、「出る」印の付いた要素を積んでおくことで 5 を実現しています。
深い支配木（長い直線のコード）でも Python の再帰の上限に当たりません。

支配木の上で辿るので、使用を書き換えるときのスタックの先頭は、必ずそのブロックを支配するブロックで
付けた名前です。これが SSA の「定義は使用を支配する」の出どころです。φ の引数だけは例外で、
前任の出口で書くので、定義が支配するのは φ のあるブロックではなく前任です。

---

## 6. 厳格さ

SSA が**厳格**であるとは、全ての使用がその定義に支配されていることです。定義のない道を通って使用に
着くことがあると、改名のときスタックが空で、名前を付けられません。

```python
    # Strictness: what is live on entry and is not a parameter starts at 0.
    undefined = sorted(live[f.entry] - params)
    f.blocks[f.entry].body[:0] = [Q.Copy(t, Q.Imm(0)) for t in undefined]
```

関数の入口で生きている temp は、どこかの道で定義される前に読まれうる temp です。引数（と静的
リンク）以外にそういう temp があれば、入口で `:= 0` を与えます。Sable の言語の規則では局所変数は 0 で
始まり、下降はそれを全て明示的な `Copy(t, 0)` で書いているので（[3 章](03-quad.md)）、意味は
変わりません。

実際には、下降が全ての局所変数を初期化しているので、この集合はふつう空です。手元の `examples/` の
全ての関数で確かめたところ、`tidy` の後に入口で生きている temp は引数と静的リンクだけでした。この
3 行は、下降の規則が将来変わっても SSA が壊れないための保険です。

`build` の結果の形は `check_ssa` が確かめます。

- 全ての temp の定義がちょうど 1 つ（引数・φ・本体を通して）。
- φ の引数の前任の集合が、CFG の前任の集合と一致する。
- φ の引数は前任の出口で、本体と終端の使用はその場所で、定義に支配されている。

`check_ssa` は Lean の検査器（§10）が決めるのと同じ条件の Python 版で、テストで使います。
`test_each_pass_keeps_meaning` は、SSA 構築の後と、最適化のパスを 1 つかけるごとに `check_ssa` を
呼びます。最適化のパスは SSA を壊してはならない、という約束がこれで守られます。

---

## 7. SSA から出る — 辺の上のコピー

φ `x = φ(B1: a, B2: b)` の意味は「`B1` から来たら `x := a`、`B2` から来たら `x := b`」です。だから φ を
消すには、それぞれの**辺の上に**コピーを置けばよいことになります。辺の上にコードを置く場所が
なければ、辺の始点（前任の末尾）に置きます。ただし、前任が分岐で終わり、行き先が複数あると、末尾に
置いたコピーは他の行き先へ行く道でも実行されてしまいます。

それが問題になるのは、辺が**臨界辺**（後継が複数あるブロックから、前任が複数あるブロックへの辺）の
ときです。`cfg.split_critical_edges` は、臨界辺の全てに空のブロックを 1 つ挟みます。

```python
def split_critical_edges(f: Q.Function) -> list[tuple[int, int, int]]:
    ...
        for attr in ("then", "else_"):
            s = getattr(t, attr)
            if len(preds[s]) > 1:
                m = f.new_block()
                m.term = Q.Jump(s)
                setattr(t, attr, m.id)
                for p in f.blocks[s].phis:
                    if b.id in p.args:
                        p.args[m.id] = p.args.pop(b.id)
```

分割の後、φ のあるブロックへの辺は 2 通りです。前任の後継が 1 つだけなら、コピーを前任の末尾に
置きます。前任が分岐で終わるなら、臨界辺ではないので行き先の前任はそれ 1 つだけで、コピーを行き先の
先頭に置けます。後者は引数が 1 つの φ で、ふだんはコピー伝播（5 章）が消してしまいますが、
`--skip copyprop,gvn` のように外すと残ります（以前はここで `assert` が落ちていました）。

`examples/sieve.pas` の素数を数えるループで見ます。

```pascal
  for i := 2 to N do
    if not composite[i] then Inc(count);
```

```
$ python3 -m sable examples/sieve.pas --dump=opt,dessa
==== opt ====                               ==== dessa ====
B17:                                        B17:
    %74 = φ(B19: %80, B35: 0)                   %77 = load1 [%118 + 0]
    %118 = φ(B35: %111, B19: %119)              if %77 != 0 goto B40 else B21
    %77 = load1 [%118 + 0]                  B18:
    if %77 != 0 goto B18 else B21               if %118 == %115 goto B20 else B19
B18:                                        B19:
    %80 = φ(B17: %74, B21: %78)                 %118 = %118 + 1
    if %118 == %115 goto B20 else B19           %74 = %80
B19:                                            jump B17
    %119 = %118 + 1                         ...
    jump B17                                B21:
...                                             %78 = %74 + 1
B21:                                            %80 = %78
    %78 = %74 + 1                               jump B18
    jump B18                                ...
                                            B40:
                                                %80 = %74
                                                jump B18
```

`%118` は `composite[i]` の番地を指すポインタで、`i` とその終わりの判定はポインタの比較
`%118 == %115` に置き換わっています（[21 章 §4](21-backopt.md)）。dessa の `B19` が `%119` を経ずに
`%118 = %118 + 1` としているのは、ラッチの写しの融合（[21 章 §7](21-backopt.md)）の後の形だからです。

`B18` の φ `%80`（`count` のこの時点の値）は、`B17`（合成数で `Inc` を飛ばした道）と `B21`（`Inc` した
道）から来ます。`B17 → B18` は、分岐で終わる `B17` から合流点 `B18` への臨界辺です。`%80 = %74` を
`B17` の末尾に置くと、`B21` へ行く道でも実行されてしまいます（この例では `B21` が `%80` を上書きする
ので結果は同じですが、一般には壊れます）。そこで新しいブロック `B40` が辺の上に挟まり、コピーは
そこに置かれました。`sieve` の全体では、こうして `B40`、`B41`、`B42` の 3 つのブロックが増えています。

挟んだブロックは、[レジスタ割り付け](08-regalloc.md)がコピーを融合で消せば空の `jump` だけになり、
命令の並べ方（[7 章](07-select.md)）で多くは消えます。

---

## 8. 並列コピーと交換の問題

1 つのブロックの φ は全て、**同時に**引数を読みます（[3 章](03-quad.md)の解釈実行器が一斉に
代入しているのはこのためです）。したがって 1 本の辺の上のコピーは、全てのソースを同時に読んで全ての
行き先に同時に書く**並列コピー** `(d₁, …, dₙ) := (s₁, …, sₙ)` です。これを 1 つずつのコピーの列に
するとき、ある行き先が他のコピーのソースでもあれば、先に書いてしまうと値が失われます。

### 例 — `examples/swap.pas`

```pascal
  a := 1; b := 2; n := 7;
  for i := 1 to n do
  begin
    t := a; a := b; b := t;
    Write(a, b, ' ')
  end;
```

SSA を作った直後は、交換は普通のコピーの列です。

```
$ python3 -m sable examples/swap.pas --dump=ssa,opt
==== ssa ====
B2:
    %67 = φ(B0: %62, B4: %71)
    %68 = φ(B0: %63, B4: %72)
    %69 = φ(B0: %66, B4: %74)
    %70 = %67                        ← t := a
    %71 = %68                        ← a := b
    %72 = %70                        ← b := t
    call __rt_write_int(%71, 0)
    call __rt_write_int(%72, 0)
```

[コピー伝播](05-scalar.md)はコピーを全て消し、使用を元の名前に置き換えます。`%71` は `%68` に、`%72` は
`%70` を経て `%67` になります。すると φ はこうなります。

```
==== opt ====
B2:
    %67 = φ(B4: %68, B23: 1)
    %68 = φ(B4: %67, B23: 2)
    %69 = φ(B4: %73, B23: 1)
    call __rt_write_int(%68, 0)
    call __rt_write_int(%67, 0)
```

`B4` から来る辺の並列コピーは `(%67, %68, %69) := (%68, %67, %73)` です。`%67` と `%68` が互いのソースに
なっていて、**循環**しています。φ ごとに 1 つずつ素朴にコピーを置くと、`%67 = %68` の後の `%68 = %67`
は書き換えたばかりの `%67` を読み、両方が同じ値になります。これが Briggs らの名付けた**交換の問題**
（swap problem）です。最適化の前の SSA では起きず、コピー伝播が φ の引数を元の名前に戻したことで
初めて起きる、という点が厄介です。

実際に、`destruct` の代わりに「φ の引数ごとに、φ の順にコピーを置く」素朴な方法で SSA を出し、
解釈実行してみました（臨界辺の分割はしたうえでです）。

```
素朴な解体                       正しい出力（examples/swap.out）
21 22 22 22 22 22 22             21 12 21 12 21 12 21
231 322 233 322 233              231 312 123 231 312
fib 10 = 55                      fib 10 = 55
folded                           folded
```

最初の 2 行が壊れています。2 行目は 3 つの値の回転（`t := x; x := y; y := z; z := t`）で、長さ 3 の
循環です。

### 逐次化 — `sequentialize`

```python
def sequentialize(par: list[tuple[int, Q.Operand]], fresh: int) -> list[tuple[int, Q.Operand]]:
    pending = [(d, s) for d, s in par if d != s]
    out: list[tuple[int, Q.Operand]] = []
    while pending:
        reads = {s for _, s in pending if isinstance(s, int)}
        ready = [(d, s) for d, s in pending if d not in reads]
        if ready:
            d, s = ready[0]
            out.append((d, s))
            pending.remove((d, s))
            continue
        d, s = pending[0]                   # every copy is in a cycle: break one
        out.append((fresh, s))
        pending[0] = (d, fresh)
    return out
```

1. 行き先がどの残りのコピーにも読まれていないコピーは、今すぐ実行してよい。実行して取り除く。
2. そういうコピーがなければ、残りは全て循環の上にある。先頭のコピー `d := s` のソース `s` を作業用の
   temp `fresh` に退避し、そのコピーを `d := fresh` に替える。これで `s` を読む者がいなくなり、`s` へ
   書くコピーが 1. で動けるようになる。

2. の「全て循環の上にある」は次の理由です。並列コピーの行き先は互いに異なるので、各 temp に入って
くるコピーは高々 1 つです。動けるコピーがないとき、どの行き先も誰かに読まれています。コピーを
「ソース → 行き先」の辺と見て、あるコピーから辺を辿り続けると、行き先は毎回誰かに読まれているので
止まらず、有限なのでいつか循環に入ります。もし循環の外から入ってきたなら、入った点には辺が 2 本
入ることになり、「入ってくるコピーは 1 つ」に反します。よって全てのコピーが循環の上にあります。

`fresh` は辺ごとに 1 つです。1 つの循環を切ると、その循環は鎖になって 1. で全て流れ、最後に
`d := fresh` が出ていきます。それまで他の循環は動けないので、2. が次に呼ばれるのは `fresh` が空いた
後です。

`swap.pas` の結果です（`--dump=dessa`）。

```
B4:
    %73 = %69 + 1
    %69 = %73                ← 循環に関わらないコピーが先に出る
    %113 = %68               ← 循環を切る：%68 を退避
    %68 = %67
    %67 = %113
    jump B2
...
B7:
    %111 = %79 + 1
    %79 = %111
    %115 = %81               ← 長さ 3 の回転も 1 つの退避で済む
    %81 = %82
    %82 = %80
    %80 = %115
    jump B6
```

`tests/test_units.py` の `test_sequentialize` は、即値を含むランダムな並列コピー 200 個について、
逐次化の結果を実行した値が並列代入の値と一致することを確かめています。

コピーの数は「循環に入っていないコピーの数 + 各循環の長さ + 1」で、これより少なくはできません
（追加の temp なしで循環を回すには、RISC-V にない交換命令が要ります）。素朴な方法のように φ ごとに
コピーを置くと数は同じでも順序が間違い、全てのコピーを一度 temp に退避すると数が倍になります。

---

## 9. 何が残るか

`destruct` の後、`compile_module` はもう一度 `tidy` をかけ、空になったブロックを短絡します。
`examples/swap.pas` の `fib` のループ（`t := a + b; a := b; b := t`）では、SSA を出た後の形はこうです。

```
B13:
    %95 = %92 + %93
    jump B14
B14:
    if %94 == 10 goto B16 else B15
B15:
    %99 = %94 + 1
    %92 = %93
    %93 = %95
    %94 = %99
    jump B13
```

下降が出したループ（[3 章](03-quad.md)の形）では、本体と増分のブロックに `%46 = %32 + %33`、
`%34 = %46`、`%32 = %33`、`%33 = %34`、`%47 = %35 + 1`、`%35 = %47` の 6 命令がありました。SSA を
通った後は加算 2 つとコピー 3 つの 5 命令です。`t` を経由する 1 回のコピーが消えています。φ からできたコピーは、多くが[レジスタ割り付け](08-regalloc.md)の融合で
消えます。融合が消せないのは、上の `%113` のように本当に値を退避する必要があるものだけです。

---

## 10. 証明書

この章の 3 つの段は、それぞれ証明書を書き出し、Lean の検査器が確かめます（[11 章](11-lean.md)）。
書き出すのは `compile_module` で、最適化の**後**、SSA を出る直前の関数についてです。

| 証明書 | 作る関数 | 中身 | Lean |
|---|---|---|---|
| `dom` | `dom.dom_cert` | 入口、各ブロックの後継、`idom` | [§4 支配木](11-lean.md#4-支配木) |
| `ssa` | `build.ssa_cert` | 各ブロックの φ（即値でない引数）、命令ごとの定義と使用、`idom` | [§5 厳格 SSA](11-lean.md#5-厳格-ssa) |
| `pcopies` | `destruct.destruct` | 辺ごとの並列コピー、`fresh`、逐次化の結果 | [§6 並列コピー](11-lean.md#6-並列コピー) |

検査器は支配木を計算し直しません。`idom` を受け取り、「全ての辺 `u → v` で `idom(v)` が `u` の祖先か
`u` 自身」であることを確かめます。これだけで「木の祖先は支配者である」ことが証明できるので、
Python の Cooper–Harvey–Kennedy を信用する必要がありません。SSA の証明書は命令の中身を持たず、
定義と使用の temp だけを持ちます。検査するのは形（定義が 1 つで、使用を支配する）だけだからです。

`swap.pas` の `pcopies` の最初の要素です。

```
$ python3 -m sable examples/swap.pas --cert swap.json --verify
sable_main dom ok
sable_main ssa ok
sable_main pcopy ok
sable_main regalloc ok
certificate accepted
```

```json
{"parallel": [[67, 68], [68, 67], [69, 73]], "fresh": 113,
 "seq": [[69, 73], [113, 68], [68, 67], [67, 113]]}
```

検査器はこの `seq` を恒等の環境から記号的に実行し、`fresh` 以外の全ての temp で並列代入の結果と
一致することを確かめます。証明書では即値は temp ではないので、`destruct` は即値に「どのコピーも
書かない」名前を付けて載せます（`fresh + 1_000_000` から順に。`swap.pas` の `B23` からの辺は
`[[67, 1000114], [68, 1000115], [69, 1000114]]` で、`1` が 2 回現れるので同じ名前になっています）。

Lean の側で示しているのは、SSA の**形**と、並列コピーの逐次化が**意味を保つこと**です。SSA の構築が
Quad の意味を保つこと、φ をコピーにすることが意味を保つことは示していません。そこは解釈実行器との
突き合わせ（[3 章](03-quad.md)）が受け持っています。

---

## まとめ

- 支配木は Cooper–Harvey–Kennedy の反復法で、RPO の順に `intersect` を繰り返して求めます。
- 支配辺境は合流点の前任から `idom` まで登って求め、前任が 1 つでも入口は合流点として扱います。
- φ は反復支配辺境のうち、変数がブロックの入口で生きている所にだけ置きます（刈り込み付き SSA）。
- 改名は支配木の前順の走査で、temp ごとの名前のスタックを使います。入口で生きている temp には
  `:= 0` を与えて厳格にします。
- SSA から出るときは臨界辺を分割し、各辺の並列コピーを逐次化します。コピー伝播が作った循環は
  作業用の temp 1 つで切ります（交換の問題）。
- 支配木・SSA の形・逐次化は、証明書として Lean の検査器が確かめます。

| 場所 | 中身 |
|---|---|
| `ssa/dom.py` `dominators` | 支配木、支配辺境、前順の番号 |
| `ssa/build.py` `block_liveness` | φ を考慮したブロック単位の生存解析 |
| `ssa/build.py` `build` | 厳格さの `:= 0`、φ の配置、改名 |
| `ssa/build.py` `check_ssa` | SSA の形の検査（テスト用） |
| `cfg.py` `split_critical_edges` | 臨界辺の分割 |
| `ssa/destruct.py` `sequentialize`・`destruct` | 並列コピーの逐次化と証明書 |

---

[← 3. Quad IR と下降](03-quad.md) ／ [目次](index.md) ／ [5. スカラー最適化 →](05-scalar.md)
