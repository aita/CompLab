# 8. レジスタ割り付け — `liveness.py`, `regalloc/`, `naive.py`

[命令選択](07-select.md)が出すのは、無制限の temp の上の命令列です。これを 25 本のレジスタに
収めるのがこの章です。理論は Chaitin（1982）のグラフ彩色と Briggs ら（1994）の楽観的彩色、
実装の形は George と Appel（1996）の**反復レジスタ融合**（iterated register coalescing, IRC）で、
Appel の *Modern Compiler Implementation* 11 章の擬似コードにほぼ行ごとに対応しています。

| ファイル | 中身 |
|---|---|
| `sable/liveness.py` | 命令単位の生存解析（`successors`・`liveness`） |
| `sable/regalloc/__init__.py` | 入口 `allocate`。回の繰り返し（最大 `MAX_ROUNDS` 回）と、整数と実数のクラス分け（`register_classes`・`colour_round`） |
| `sable/regalloc/irc.py` | IRC の 1 回（`IRC` クラス）。Build・MakeWorklist・Simplify・Coalesce・Freeze・SelectSpill・AssignColors の順にメソッドが並び、最後に `-O` だけの偏りのある彩色と `weigh_callee_saved`（§6、§12） |
| `sable/regalloc/spill.py` | スピルの書き換え RewriteProgram（`rewrite`。§5） |
| `sable/regalloc/loopdepth.py` | ループの深さとスピルの費用の重み（`loop_depth`・`spill_weight`・`calls_itself`。§5） |
| `sable/regalloc/remat.py` | `-O` の再実体化（`remat_values`・`remat_spill_costs`・`dead_defs`。§12） |
| `sable/regalloc/callsplit.py` | `-O` の x86-64 で、呼び出しをまたぐ実数を分ける（`split_around_calls`。§13） |
| `sable/regalloc/certificate.py` | 色を塗った命令列（`apply_colour`）と証明書（`certificate`。§10） |
| `sable/naive.py` | 割り付けをしない割り付け器（全ての temp をフレームに置く） |

`regalloc/` は、Appel の本の手順の名前でファイルを分けてあります。`-O0` の道筋で読むのは
`__init__.py`・`irc.py` の前半・`spill.py`・`loopdepth.py`・`certificate.py` で、`remat.py`・`callsplit.py`
と `irc.py` の後半（`# Advanced` の見出しから）は `-O` だけのものです。

割り付けの結果は、Lean で書いた検査器が証明書から確かめます（[11章 §3](11-lean.md)）。
この章の最後（§10）で、何を証明書に書くかを説明します。

---

## 1. 生存解析 — `liveness.py`

流れグラフの節点は**命令 1 つずつ**です。基本ブロックにまとめて解く方が速いのですが、命令単位に
しておくと、後継の作り方が Lean の検査器とまったく同じになります（`successors`）。

```python
def successors(code: list[Instr]) -> list[list[int]]:
    where = {i.label: k for k, i in enumerate(code) if isinstance(i, LabelI)}
    succ: list[list[int]] = []
    for k, i in enumerate(code):
        jumps = None if isinstance(i, (LabelI, MoveI)) else i.jumps
        if jumps is None:
            succ.append([k + 1] if k + 1 < len(code) else [])
        else:
            succ.append([where[j] for j in jumps if j in where])
    return succ
```

`jumps` が `None` なら次の命令、リストならそのラベルの位置です。条件分岐は落ちる先もリストに
持っている（[7章 §7](07-select.md)）ので、ここに「次の命令にも行く」という特例はありません。
関数の外のラベル（`__rt_error201` など）は `where` にないので、辺になりません。

方程式は教科書どおりで、後ろから前へ不動点まで回します（`liveness`）。

```
in[n]  = use[n] ∪ (out[n] − def[n])
out[n] = ∪ { in[s] | s ∈ succ[n] }
```

命令を後ろから順に更新するので、ループのない部分は 1 周で決まり、ループ 1 段ごとに数周で
収束します。返すのは各命令の `live_out` だけです。

---

## 2. 干渉

**同時に生きている 2 つの値は、同じレジスタに置けません。** これを Appel の規則で辺にします
（Build の後半、`IRC.add_interference`。前半の `add_nodes_and_costs` が節点とスピルの費用を作ります）。

- move でない命令では、定義された各 temp と、その命令の `live_out` の全ての temp の間に辺を張る。
- move `d ← s` では、`d` と `s` の間には辺を張らない。同じ値なのだから同じレジスタでよく、この
  例外が融合（§4）を可能にします。

```python
d = R.defs(i)
live = live_out[k]
if isinstance(i, MoveI):
    live = live - {i.src}
    ...
for x in d:
    for y in (*live, *d):
        ...   # add_edge(x, y) を展開したもの（12 章 §2.3）
```

`(*live, *d)` と定義も並べるのは、同じ命令の定義どうしも干渉させるためです。`call` は caller-saved の 14 本を
同時に定義するので、これらは互いに干渉します（物理レジスタどうしの辺は彩色に影響しませんが、
定義された値がすぐ死ぬ場合でも、その命令の瞬間にはレジスタを占めることを表します）。

物理レジスタ（temp 0..31）は**あらかじめ色の決まった、次数無限の節点**です（`node` で
`degree = INF`）。隣接リストは持たず、辺は `adj_set` にだけ入ります。

### 呼び出しの効果

[7章 §5](07-select.md)で見たとおり、`call` は `t0`..`t5` と `a0`..`a7` を定義します。呼び出しを
またいで生きている temp は、上の規則でこれら 14 本すべてと干渉します。その temp に残る色は
`s1`..`s11` だけになり、割り付けは自動的に callee-saved レジスタを選びます。

### 色にならない物理レジスタ

`zero` と `s0` も命令に現れる物理レジスタで、生きていれば干渉の相手になります。たとえば
`bne %40, zero, ...` があると、`zero` は関数の入口からその分岐まで生きていることになり、その間に
定義される temp は全て `zero` と辺を持ちます（§8 の `P.Gcd` で、どの temp の隣にも `zero` があります）。
`zero` も `s0` も色ではないので正しさには影響しませんが、次数が 1 ずつ多く数えられるので、
K = 25 の境目では単純化が 1 つ遅れることがあり得ます。

---

## 3. 単純化と彩色

K 色でグラフを塗る問題は一般には NP 完全ですが、Kempe の観察が実用的な手順を与えます。

> **隣接が K 未満の節点は、残りのグラフがどう塗られても、必ず色が残る。**

**Simplify** はそういう節点をグラフから外してスタックに積みます（`simplify`）。外すと隣の次数が
1 減り（`decrement_degree`）、次数が K から K−1 に落ちた隣は新たに外せるようになります。
**AssignColors** はグラフが空になったらスタックを逆に降ろし、隣（融合したものを含む）が使っていない
色を与えます（`assign_colors`）。

### 色の順番

色の候補は `assem.ALLOCATABLE` の順に試します。

```python
# The order in which the allocator tries colours: caller-saved first, so that
# a callee-saved register, which costs a save and a restore, is the last resort.
ALLOCATABLE = TEMPS + list(reversed(ARGS)) + CALLEE
```

つまり `t0 t1 t2 t3 t4 t5 a7 a6 … a0 s1 s2 … s11` の 25 本です。callee-saved を最後にするのは、
`s1` を使うと保存と復元の 2 命令がかかるからです。`-O` では callee-saved の中の順番も変えます（§6）。引数レジスタを `a7` から逆順に並べている理由は
コードの注釈にはありませんが、効果としては、`a0` や `a1` のように呼び出しのたびに使うレジスタを、
融合で決まらなかった値がなるべく取らないようになります。

### K と `--k`

K は色の数で、既定は 25 です。`--k N` で減らせます（`assem.colours`）。

```python
def colours(k: int) -> list[int]:
    if k >= len(ALLOCATABLE):
        return list(ALLOCATABLE)
    if k < 9:
        raise ValueError("K must be at least 9: a0..a7 are needed for every call")
    rest = (TEMPS + CALLEE)[:k - 8]
    return [r for r in ALLOCATABLE if r in ARGS or r in rest]
```

`a0`..`a7` は呼び出しの引数として必ず要るので常に入れ、残りを `t0`.. `s1`.. の順に足します。
K = 9 なら `a0`..`a7` と `t0` の 9 色です。コマンドラインは 9..25 の外の K を受け付けず、
`--k must be between 9 and 25: a0..a7 are needed for every call` と言って終わります（`__main__.py`）。
9 個目からの引数はスタックで渡すので（[7章 §5](07-select.md)）、レジスタで渡す引数は今も最大 8 本で、
8 個以上の引数の呼び出しでは `a0`..`a7` が同時に要ります。下限 9 はそのためで、スタックの引数を
足しても変わりません。

K を減らすと `s1`.. の一部（K ≤ 14 なら全部）が色から外れます。色でないレジスタは割り付けが
決して使わないので、保存する必要もありません。そこで命令選択に渡す callee-saved の列は、色に
入っているものだけです（`compiler.py` の `ModuleCompiler` の `[r for r in self.tg.callee if r in self.tg.colours(opt.k)]`）。

---

## 4. 融合 — Briggs と George

命令選択は move を大量に出します。引数ごと、結果ごと、callee-saved ごとに 1 つです。
`examples/gcd.pas` の `P.Gcd` では、選択直後の 40 個（ラベル 6 個を含む）のうち 29 個が move でした。
**融合**（coalescing）は move の両端を 1 つの節点にまとめ、move を消します。

ただし無条件にまとめると、次数の高い節点ができて塗れたはずのグラフが塗れなくなります。
そこで「融合しても悪くならない」と言える場合だけ融合します（`coalesce`）。

- **Briggs の判定**（仮想 temp どうし）：まとめた節点の隣接のうち、次数が K 以上のものが K 個未満なら
  安全。次数 K 未満の隣はどうせ単純化で外れるので、残る隣は K 個未満になり、まとめた節点も外せます
  （`conservative`）。
- **George の判定**（一方が物理レジスタ `r`）：仮想 temp `t` の隣接の全てが、次数 K 未満か、
  既に `r` と干渉しているなら安全（`ok`）。物理レジスタは次数無限で Briggs の判定が使えないので、
  こちらを使います。

```python
def can_merge(self, u: int, v: int) -> bool:
    """George's test when u is a register, Briggs's when both are virtual."""
    if u in self.precolored:
        return all(self.ok(t, u) for t in self.adjacent(v))
    return self.conservative(self.adjacent(u) | self.adjacent(v))
```

`coalesce` は、`can_merge` が真なら `combine(u, v)` で 2 つをまとめます。

判定に落ちた move は `active_moves` に移り、隣の次数が下がって状況が変わったときに
`enable_moves` で再び候補に戻ります。これが「反復」の意味です。

両端が干渉している move（あるいは両端とも物理レジスタの move）は二度と融合できないので
`constrained_moves` に入ります。融合できるのは**色になるレジスタだけ**です（`mergeable = set(colours)`）。
`s0` との move や、K を減らして色から外れたレジスタとの move は、最初から候補に入りません。

### Freeze

単純化できる節点も融合できる move もなく、次数 K 未満の move に関わる節点が残っているとき、
**Freeze** はその節点の move を諦めて（`frozen_moves`）、普通の節点として単純化を許します。

### 優先順位

`IRC.run` の主ループは、Appel の本の順番そのものです。

```python
while self.simplify_wl or self.worklist_moves or self.freeze_wl or self.spill_wl:
    if self.simplify_wl:
        self.simplify()
    elif self.worklist_moves:
        self.coalesce()
    elif self.freeze_wl:
        self.freeze()
    else:
        self.select_spill()
```

確実に塗れるものから外し、次に安全な融合、それも尽きたら move を諦め、最後にやむなくスピルの候補を
選びます。どの集合からも番号の最も小さいものを取る（`min`）ので、結果は決定的です。

---

## 5. スピル — SelectSpill と RewriteProgram

次数 K 未満の節点がなく、融合も凍結もできないとき、**SelectSpill** は次数 K 以上の節点を 1 つ選んで
楽観的にスタックに積みます（Briggs ら 1994）。積んだ節点も、降ろすときに隣がたまたま同じ色を
使っていれば色が残ります。残らなかったときに初めて**実スピル**になります。

どれを選ぶかは Chaitin の費用です。

```python
def priority(self, n: int) -> tuple[bool, float]:
    return n in self.no_spill, self.cost[n] / max(self.degree[n], 1)
```

組の 1 つ目は、前の回のスピルの書き換えで生まれた短い temp（`no_spill`）かどうかです。組は前から
比べるので、そうした temp は費用がどれほど大きくても**最後に**しか選ばれません。以前は `no_spill` に
大きな費用（無限大）を与えていましたが、深いループの中の普通の temp の費用（10 の深さ乗）がそれを
超えることがあり、書き換えた temp をまたスピルして終わらなくなることがありました。

`cost[n]` は `n` の定義と使用の回数を、**10 のループの深さ乗**（`spill_weight`）で重み付けした和です
（`add_nodes_and_costs`。`-O` で作り直せる temp は別の費用になります。§12）。
ループの深さは `regalloc/loopdepth.py` の `loop_depth` が命令列の**自然ループ**から数えます（Appel §18.1）。前のラベル `h` への
ジャンプ `k` は、`h` が `k` を支配する（入口から `k` へのどの道も `h` を通る）ときだけループの
後退辺です。そのループの本体は、`h` を通らずに `k` へ届く命令と `h` 自身で、本体の命令ごとに深さを
1 足します。支配は「`h` を除くと入口から `k` へ届かない」ことで確かめます。
費用を次数で割るのは、次数の高い節点を外すほど多くの隣が楽になるからです。

以前は「その命令をまたぐ後退ジャンプの数」で数えていました。[7章 §7](07-select.md)の並べ方では
ループの後退辺が後退ジャンプになるので近似にはなりますが、ループでない後退ジャンプ（then 部を
合流点の後ろに置いたときの `j` など）も深さ 1 と数えてしまいます。`if` が長く連なるプログラムでは
深さが数百になり、`10 ** 深さ` が浮動小数点の範囲を超えて落ちることがありました。今は深さを
数えるのは本物のループだけで、念のため指数も 300 で頭打ちにしています（`MAX_WEIGHT_EXPONENT`）。

`-O` では、**どの周回も自分自身を呼ぶ**ループは深くしません（`loop_depth(code, recursion=True)`、
`calls_itself`）。ヘッダからラッチまでのどの道も通る、その手続き自身への `jal`/`call`/`bl` が 1 つあるループです
（`if` の両方の枝に別々の自分への呼び出しがあるだけでは、これに当たりません）。
末尾再帰をループにした（[21 章 §5](21-backopt.md)）`hanoi` の `Move` のように、周回ごとに新しい呼び出しを
始めるループは、呼び出しの回数と同じ程度にしか回らないので、10 倍の重みは入口の保存と復元に比べて
重すぎます（§9）。一部の周回だけが自分を呼ぶループは、今までどおり深くします。

### 書き換え

実スピルがあれば、`rewrite`（`regalloc/spill.py`）がプログラムを書き換えて、割り付けを最初からやり直します。

- スピルした temp ごとに、フレームに 8 バイトの枠を 1 つ作る（`naive.new_spill_slot`）。`-O` では、定数や
  番地のように作り直せる temp は枠を作らず、使う所で作り直します（再実体化、§12）。
- その temp を使う命令の直前に `ld new, {off}(s0)`、定義する命令の直後に `sd new, {off}(s0)` を入れる。
- `new` は**命令ごとに新しい temp** で、生存範囲は 1〜2 命令しかありません。これを `fresh` に記録し、
  次の回では `no_spill` として扱います（組の 1 つ目が真になり、最後にしか選ばれません）。短い temp を再びスピルしても何も良くならず、
  無限に繰り返すだけだからです。

回数は普通 2 回で収まります。`examples/` の全ての関数で、K = 25 では `manyargs` の 3 回、K = 9 では
`manyargs` の 4 回が最大でした（§9。§12 の再実体化を入れる前は `divconst`・`quicksort`・`manyargs` の 3 回）。20 回（`MAX_ROUNDS`）を超えたら `RuntimeError` で止めます。

---

## 6. callee-saved の保存は割り付けが決める

[7章 §5](07-select.md)で、関数の入口で `s1`..`s11` を temp に写し、出口で戻すようにしました。
その temp（以下「保存用の temp」）は関数全体で生きているので、その関数の全ての temp と干渉します。
ここから 2 通りの結末があります。

1. **関数が callee-saved を使わない**。保存用の temp `%t` と `s1` の move は George の判定に通り、
   `%t` は `s1` に融合されます。入口の `mv %t, s1` と出口の `mv s1, %t` は両方とも `mv s1, s1` になり、
   消えます。
2. **関数が `s1` を使いたい**（呼び出しをまたいで生きる値がある）。その値は caller-saved と全部
   干渉しているので、`s1`..`s11` しか色がありません。ところが `s1` は保存用の temp が使っています。
   保存用の temp は使用が 2 回しかなく、費用 ÷ 次数が非常に小さいので、SelectSpill が真っ先に選び、
   実スピルになります。書き換えた後の move は `mv %new, s1; sd %new, {off}(s0)` で、`%new` は
   次の回で `s1` に融合されるので、残るのは `sd s1, off(s0)` だけです。これが保存です。

保存するレジスタの数も、どれを保存するかも、割り付けが費用で決めています。「この関数は
`s1`..`s3` を使うので 3 本保存する」というコードはどこにもありません。

### `-O` での保存の重さ

上の 2. では、保存用の temp が実スピルになれば `s1` は保存されます。ところが `s1` をもらった値が、
呼び出しをまたいで 1 度読まれるだけのものなら、その値をスピルする（フレームへの書き込み 1 つ、読み出し
1 つ）方が、保存と復元よりも安いか同じです。`-O` では（`allocate(..., tuned=True)`）、`IRC` が次の 3 つを
します（[21 章 §13](21-backopt.md)）。`-O0` は最適化しない道筋なので、何も変えません（Lean の `sablec` の `-O` にもこの 3 つを
写してあります。[17 章 §9](17-sablec.md)）。

- **`weigh_callee_saved`。** 塗った後、保存用の temp がスピルになった `s` レジスタ r ごとに、r の色を
  もらった temp（融合したものを除く）の費用の和を、保存用の temp の費用と比べます。和の方が小さいか
  同じで、そのどれも `no_spill` でなければ、保存用の temp の代わりにそれらをスピルします。保存用の temp は
  次の回で r に融合し、r は保存されません。
- **色の順番。** callee-saved の中では、前の回の書き換えでもう保存することになったレジスタ（保存用の
  temp の行き先が `fresh` の temp のもの）を先に試します。保存の費用はもう払っているからです。
- **保存用の temp の好み。** 保存用の temp は、自分のレジスタが空いていればそれを取ります。そうしないと、
  書き換えた後の回で `s9` の保存用の temp が `s10` を取り、使わないレジスタを保存することがありました。

---

## 7. 割り付けない割り付け — `naive.py`

`--regalloc=naive` は、**全ての仮想 temp をフレームに置く**割り付け器です。各命令の前に、仮想の
使用を `t0`, `t1`, `t2` に読み、後で仮想の定義を `t0` から書き戻します。

```python
out.append(t_.spill_load(r, slot(t)))
...
out.append(t_.spill_store(scratch[0], slot(d)))
```

RISC-V では `spill_load` と `spill_store` が `ld r, {off}(s0)` と `sd r, {off}(s0)` を作り、
`t0 t1 t2` は機械の記述の `naive_scratch` です。

命令をまたいでレジスタに値を残さないので、割り付けの誤りというものが起こりえません。最初に動いた
バックエンドで、IRC の正しさを測る物差しです。`s1`..`s11` は一切使わないので、命令選択には
callee-saved の列を渡しません（`ModuleCompiler` で `[]`。割り付けは `allocate_naive`）。

---

## 8. 実例 — `P.Gcd`、`P.SumSq`、`P.Move`

`examples/gcd.pas` の 2 つの関数と `examples/hanoi.pas` の `P.Move` で、IRC の出来事（`Result.events`）を
最初から最後まで追います（`-O`、K = 25）。出来事の列は `--viz` が再生しているもの（[10章](10-viz.md)）と同じで、次の Python で取り出しました。

```python
from sable.compiler import compile_source, Options
out = compile_source(open("examples/gcd.pas").read(), Options(trace=True))
for f in out.trace["functions"]:
    if f["name"] == "P.Gcd":
        for r in f["regalloc"]["rounds"]:
            for kind, n, other, note in r["events"]:
                print(kind, n, other, note)
```

### P.Gcd — 全部が融合する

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

選択後の命令（`--dump=asm`、callee-saved の move は一部省略）です。ループは回転していて
（[21 章 §1](21-backopt.md)）、判定 `B2` が本体 `B3` の後にあります。

```
P.Gcd:
    mv %48, s1
    ...
    mv %58, s11
    mv %32, a0
    mv %33, a1
.LP.Gcd.B0:
.LP.Gcd.B6:
    mv %39, %32
    mv %40, %33
    j .LP.Gcd.B2
.LP.Gcd.B3:
    rem %42, %39, %40
    mv %39, %40
    mv %40, %42
.LP.Gcd.B2:
    bne %40, zero, .LP.Gcd.B3
.LP.Gcd.B1:
    mv a0, %39
    mv s1, %48
    ...
    mv s11, %58
    ret
```

仮想 temp は 16 個（保存用の 11 個と `%32 %33 %39 %40 %42`）、仮想どうしの辺は 115 本、融合の候補の
move は 29 個です。費用はループの中で使う `%40` が 41、`%39` が 22、`%42` が 20 で、ループの外の
`%32`, `%33` は 2 です。

出来事は 31 個で、1 回で終わります。

```
  1 coalesce  s1  %48  George
  ...
 11 coalesce  s11 %58  George
 12 coalesce  a0  %32  George
 13 coalesce  a1  %33  George
 14 coalesce  a0  %39  George
 15 coalesce  a1  %40  George
 16 constrain a1  a0
 17 constrain a1  %42
 18 simplify  %42
 19 coalesce  a0  a0   same
 20 coalesce  s1  s1   same
 ...
 30 coalesce  s11 s11  same
 31 select    %42 t0
```

- 1〜11：保存用の temp は全て、対応する `s` レジスタに George の判定で融合します。`P.Gcd` は呼び出しを
  しないので、callee-saved を使う理由がありません（§6 の結末 1）。
- 12〜15：引数の `%32`, `%33` が `a0`, `a1` に、ループの変数 `%39`, `%40` も `a0`, `a1` に融合します。
  `a := b` の move `mv %39, %40` は、両端がそれぞれ `a0` と `a1` になったので、16 で constrain（両端が
  物理レジスタ）になり、`mv a0, a1` として残ります。
- 17：`mv %40, %42` は、`%40` が `a1` になった後で `%42` と `a1` が干渉している（`rem` の結果を作る
  時点で `a1` = `b` はまだ生きている）ので融合できません。
- 18：これで `%42` は move に関わらなくなり、単純化の候補になります。単純化は融合より先に試すので
  （§4 の「優先順位」）、残りの move より先に単純化されます。
- 19〜30：融合で両端が同じ節点になった move（出口の `mv a0, %39` が `mv a0, a0` になったものなど）を
  片付けています。
- 31：最後に `%42` に色の順番の最初の `t0` を与えます。

出力（`.s`）では、消えなかった move だけが残ります。

```
P.Gcd:
.LP.Gcd.B0:
.LP.Gcd.B6:
    j .LP.Gcd.B2
.LP.Gcd.B3:
    rem t0, a0, a1
    mv a0, a1
    mv a1, t0
.LP.Gcd.B2:
    bne a1, zero, .LP.Gcd.B3
.LP.Gcd.B1:
    ret
```

選択直後にラベル以外で 33 あった命令が 6 命令になりました。呼び出しもフレームの枠もないので、
プロローグもエピローグもありません（[9章](09-emit.md)）。`mod b` の 0 除算の検査は、ループの条件
`b <> 0` から `b` が 0 でないと分かるので、`-O` では選択の前に消えています（[21 章 §12](21-backopt.md)）。

### P.SumSq — 展開の後

```pascal
function SumSq(n: Integer): Integer;
var i, s: Integer;
begin
  s := 0;
  for i := 1 to n do s := s + Sq(i);
  SumSq := s
end;
```

`-O` は `Sq` を `SumSq` に展開するので（[21 章 §5](21-backopt.md)、`--stats` の `inlined=1`）、ループの中に
呼び出しが残りません。選択後の命令（callee-saved の move は一部省略）です。

```
P.SumSq:
    mv %66, s1
    ...
    mv %76, s11
    mv %32, a0
.LP.SumSq.B0:
    li %77, 1
    bgt %77, %32, .LP.SumSq.B10
.LP.SumSq.B9:
    li %49, 1
    li %50, 0
    j .LP.SumSq.B7
.LP.SumSq.B4:
    addi %49, %49, 1
.LP.SumSq.B7:
    mul %53, %49, %49
.LP.SumSq.B6:
    add %50, %50, %53
.LP.SumSq.B3:
    bne %49, %32, .LP.SumSq.B4
.LP.SumSq.B11:
    mv %60, %50
.LP.SumSq.B1:
    mv a0, %60
    mv s1, %66
    ...
    mv s11, %76
    ret
.LP.SumSq.B10:
    li %60, 0
    j .LP.SumSq.B1
```

`i` は `%49`、`s` は `%50` です。`i := i + 1` は SSA から出た後のラッチの写しの融合
（[21 章 §7](21-backopt.md)、`merged=2`）で `addi %49, %49, 1` になっていて、割り付けに move が
渡りません。仮想 temp は 17 個、仮想どうしの辺は 128 本、融合の候補の move は 25 個で、費用は `%49` が 51、
`%50` が 22、`%53` が 20、`%32` が 12 です。出来事は 33 個で、1 回で終わります。

```
  1 simplify        %49
  2 simplify        %53
  3 simplify        %77
  4 coalesce        s1  %66  George
  ...
 14 coalesce        s11 %76  George
 15 coalesce        a0  %32  George
 16 coalesce        %60 %50  Briggs
 17 constrain       a0  %60
 18 simplify        %60
 19 coalesce        s1  s1   same
 ...
 29 coalesce        s11 s11  same
 30 select          %60 t0
 31 select          %77 t0
 32 select          %53 t1
 33 select          %49 t2
```

- 1〜3：move に関わらない `%49`, `%53`, `%77` は、最初から次数 K 未満なので単純化されます。
- 4〜14：呼び出しがないので、保存用の temp は全て `s` レジスタに融合します。callee-saved は使われず、
  保存も復元も出ません（§6 の結末 1）。
- 15：`n`（`%32`）は `a0` に融合します。
- 16〜17：出口の値 `%60` と `s` の `%50` は仮想どうしなので Briggs の判定で融合します。その後の
  `mv a0, %60` は、`%60` が `a0`（= `n`）とループの中で同時に生きているので融合できず、constrain に
  なります。
- 30〜33：残りは色の順番の最初から `t0`, `t1`, `t2` を取ります。`%77`（定数 1）は `%60` と同時に
  生きないので、同じ `t0` です。

```
P.SumSq:
.LP.SumSq.B0:
    li t0, 1
    bgt t0, a0, .LP.SumSq.B10
.LP.SumSq.B9:
    li t2, 1
    li t0, 0
    j .LP.SumSq.B7
.LP.SumSq.B4:
    addi t2, t2, 1
.LP.SumSq.B7:
    mul t1, t2, t2
.LP.SumSq.B6:
    add t0, t0, t1
.LP.SumSq.B3:
    bne t2, a0, .LP.SumSq.B4
.LP.SumSq.B11:
.LP.SumSq.B1:
    mv a0, t0
    ret
.LP.SumSq.B10:
    li t0, 0
    j .LP.SumSq.B1
```

ループは 1 周 4 命令で、フレームはありません。展開の前は、ループの中で `Sq` を呼ぶので `n`, `i`, `s` の
3 つが呼び出しをまたいで生き、`s1`..`s3` の保存と復元が要りました。それが今どう起きるかは、
呼び出しの残る次の例で見ます。

### P.Move — 凍結、スピル、2 回目

`examples/hanoi.pas` の `Move` は、`-O` の後も自分を呼び出します。

```pascal
procedure Move(n: Integer; from, to_, via: Char);
begin
  if n = 0 then Exit;
  Move(n - 1, from, via, to_);
  Inc(moves);
  if n >= 4 then WriteLn('disk ', n, ': ', from, ' -> ', to_);
  Move(n - 1, via, to_, from)
end;
```

```
P.Move inplace=0 tail=1 inlined=0 loops=1 licm=4 checks=0 strength=0 pointers=0 lftr=0 quads=(29, 19) merged=0 rounds=2 spilled=10 coalesced=24
```

2 つめの呼び出しはループになり（`tail=1`）、`moves` の番地と 3 つの文字列の番地はループの前に出ます
（`licm=4`）。選択後の命令の要所です（フレームの枠は `n = 0` の早い `ret` の後に作ります。
[21 章 §9](21-backopt.md)）。

```
.LP.Move.frame:
    mv %78, s1
    ...
    mv %88, s11
    mv %70, %34          ← via
    mv %71, %48          ← n
    mv %72, %49          ← from
    mv %73, %51          ← to_
    mv %74, %53          ← moves の番地
    mv %75, %56          ← 'disk ' の番地（%76, %77 も文字列）
    ...
    li %89, 4
.LP.Move.B3:
    addi %52, %71, -1
    mv a0, %52
    ...
    jal P.Move
    ...
```

呼び出しをまたいで生きる値は `%52`, `%70`..`%77`, `%89` の 10 個です。どれも呼び出しが壊す
caller-saved の全てと干渉するので、色は `s1`..`s11` しかありません。そこを保存用の temp `%78`..`%88`
（`s1`..`s11` を写したもの）が関数全体で占めています。§6 の結末 2 が起きる形です。

このうち `%74`..`%77`（`G.moves` と 3 つの文字列の番地）と `%89`（定数 4）は、何も読まない命令（`la`・`li`）で
作れる値です。`-O` の割り付けは、こうした値をスピルするとき枠に置かず、使う所で作り直します（再実体化、
§12）。その分、費用がほとんどかからないので、SelectSpill が真っ先に選びます。

1 回目の出来事は 106 個です。種類ごとにまとめます。

```
  1 simplify        %54
  2 simplify        %55
  3 constrain       a0  %52
  ...
 11 simplify        %68
  ...
 17 constrain       a0  %70
 18 freeze          %32
 19 simplify        %32
  ...
 24 potential-spill %53  cost 0
 25 simplify        %53
  ...
 38 potential-spill %89  cost 0
 39 simplify        %89
 40 potential-spill %74  cost 0.0323
 41 simplify        %74
 42 potential-spill %78  cost 0.0455
  ...
 46 potential-spill %80  cost 0.0476
 47 simplify        %80
 48 freeze          %34
  ...
 55 simplify        %51
 56 potential-spill %81  cost 0.0541
  ...
 60 potential-spill %83  cost 0.0571
 61 simplify        %83
 62 simplify        %52
  ...
 66 simplify        %73
 67 coalesce        s7  %84  George
  ...
 71 coalesce        s11 %88  George
 72 coalesce        s7  s7   same
  ...
 77 select          %73 s1
 78 select          %72 s2
 79 select          %71 s3
 80 select          %70 s4
 81 select          %52 s5
 82 select          %83 s6
 83 actual-spill    %82
 84 actual-spill    %81
 85 select          %51 a3
 86 select          %49 a1
 87 select          %48 a0
 88 select          %34 a2
 89 actual-spill    %80
 90 actual-spill    %79
 91 actual-spill    %78
 92 actual-spill    %74
 93 actual-spill    %89
 94 actual-spill    %77
 95 actual-spill    %76
 96 actual-spill    %75
 97 select          %58 t0
  ...
106 select          %54 t0
```

- 1〜2：`Inc(moves)` の読み出しと足し算の結果は呼び出しをまたがないので、すぐ単純化されます。
- 3〜17：引数を渡す `mv a0, %52` や、ループの中で値を入れ替える `mv %71, %52` などは、両端が干渉して
  いる（`%52` は呼び出しの後も生きるので `a0` と干渉する）ので constrain になります。
- 18〜23、48〜55：move に関わる節点のうち次数 K 未満のもの（`%32` などの引数の写し）は、融合の相手が
  見つからないので凍結（Freeze、§4）して単純化します。
- 24〜39：作り直せる値です。前ヘッダの `la %53, G.moves` などと、その写しの `%75`..`%77`、定数 4 の
  `%89` は、作り直せば定義が消え、使う所の重みと消える定義の重みが同じなので費用が 0 になり（§12）、
  最初に積まれます。`%74`（40）は `G.moves` の番地の写しで、ループの中で 2 度使うので 0 ではありませんが、
  それでも保存用の temp より先です。
- 42〜61：残りは次数 K 以上です。SelectSpill（§5）は費用 ÷ 次数の最も小さいものを選びます。
  保存用の temp は使用が入口と出口の 2 回しかなく、次数が 50 ほどあるので 0.05 前後で、`s1`..`s6` を写した
  `%78`..`%83` が積まれます。
- 62〜76：残った 5 つの値 `%52`, `%70`..`%73` が単純化されると、`s7`..`s11` を写した `%84`..`%88` の
  次数が下がり、George の判定で `s7`..`s11` に融合します（67〜71）。出口の `mv s7, %84` などは両端が同じに
  なって消えます（72〜76）。この 5 本は保存しません。
- 77〜82：降ろすときに、呼び出しをまたぐ 5 つの値が `s1`..`s5` を取ります。`s6` を写した `%83` は、`s6` を
  使う値がないので自分の `s6` を取ります（楽観的彩色が当たった例です）。
- 83〜96：`s1`..`s5` を写した `%78`..`%82` には色が残らず、実スピルになります。作り直せる 5 つ（`%74`..`%77`、
  `%89`）も実スピルです。どれも呼び出しをまたいで生きるので `s` レジスタしか色がなく、そこは呼び出しを
  またぐ 5 つの値と保存用の temp で埋まっています。
- 85〜88：引数の写し `%51`, `%49`, `%48`, `%34` は、move の相手（`a3` など）の色を選びます（偏りのある彩色、
  §12）。
- 実スピルは保存用の temp 5 個と作り直せる値 5 個の 10 個です（`spilled=10`）。

`rewrite`（§5）は保存用の temp `%78`..`%82` に枠を 5 つ作り、入口の `mv %82, s5` を
`mv %94, s5; sd %94, {off}(s0)` に、出口の `mv s5, %82` を `ld %102, {off}(s0); mv s5, %102` に書き換えます。
作り直せる 5 つには枠を作りません。ループの前の `la %53, G.moves` などの定義と写しを消し、使う命令の前に
`la %95, G.moves` や `li %97, 4` を置きます。2 回目（77 個の出来事）では、保存と復元の短い temp が George の
判定で `s1`..`s5` に融合し（`coalesce s1 %90 George` から `s5 %94`、復元の側は `s1 %98` から）、move が
消えます。出力の枝で作り直した文字列の番地 `%103`..`%105` は `a0` に融合し、`la a0, S.1` になります。
`%83` と `%84`（`s6`, `s7` を写したもの。費用 ÷ 次数は 0.0556 と 0.0571）が potential-spill に選ばれますが、
どちらも降ろすときに自分の `s6`, `s7` を取り、実スピルはありません。`%85`..`%88` は `s8`..`s11` に融合します。
こうして、`s1`..`s5` の保存と復元だけが残ります。

```
.LP.Move.frame:
    addi sp, sp, -64
    sd ra, 56(sp)
    sd s0, 48(sp)
    addi s0, sp, 64
    sd s1, -56(s0)
    ...
    sd s5, -24(s0)
    mv s4, a2
    mv s3, a0
    mv s2, a1
    mv s1, a3
```

保存する本数は 5 本、入口と出口で 10 命令です。呼び出しをまたぐ値は 10 個ありますが、そのうち番地と定数の
5 つは使う所で作り直すので（§12）、そのためにレジスタを保存することも、フレームに枠を作ることもありません。
K を変えると何が起きるかは §9 の「K = 9 の方が速いこともあった」で見ます。

---

## 9. 数字で見る — K = 25, K = 9, naive

`examples/` の全ての例を、K = 25（既定）、`--k 9`、`--regalloc=naive` でコンパイルしました（最適化は
全て `-O`）。「命令」は `.s` のうちランタイムより前の部分で、字下げされた行のうち `.` で始まらない
もの（つまり命令の行）の数です。「スピル」と「最大回数」は `--stats` の `spilled` の和と `rounds` の
最大値です。「実行」は qemu の `-one-insn-per-tb -d exec,nochain` で記録した、実行した翻訳ブロックの
数で、1 ブロックが 1 命令なので実行命令数です（ランタイムの命令を含みます）。どの構成でも全ての例が
期待どおりの出力と終了コードでした。

| 例 | 命令 K25 | K9 | naive | スピル K25 | K9 | 回数 K25 | K9 | 実行 K25 | K9 | naive |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| ackermann | 53 | 53 | 89 | 5 | 3 | 2 | 2 | 131050 | 131128 | 292707 |
| bigoffset | 147 | 173 | 300 | 8 | 12 | 2 | 2 | 2569 | 2644 | 2936 |
| bytecast | 56 | 56 | 59 | 0 | 0 | 1 | 1 | 1291 | 1291 | 1294 |
| byteconst | 12 | 12 | 12 | 0 | 0 | 1 | 1 | 176 | 176 | 176 |
| byteparam | 49 | 51 | 71 | 0 | 0 | 1 | 1 | 294 | 296 | 316 |
| cases | 207 | 214 | 300 | 9 | 7 | 2 | 2 | 6146 | 7465 | 8915 |
| chrwrap | 23 | 23 | 27 | 0 | 0 | 1 | 1 | 285 | 285 | 289 |
| deadnest | 21 | 21 | 52 | 0 | 0 | 1 | 1 | 130 | 130 | 134 |
| deeprec | 27 | 27 | 47 | 0 | 0 | 1 | 1 | 240231 | 240231 | 540249 |
| divcheck | 127 | 128 | 307 | 0 | 2 | 1 | 2 | 1931 | 1971 | 3168 |
| divconst | 344 | 388 | 797 | 9 | 17 | 2 | 3 | 52763 | 53734 | 68158 |
| divzero | 18 | 18 | 21 | 0 | 0 | 1 | 1 | 613 | 613 | 616 |
| emptyset | 24 | 24 | 24 | 0 | 0 | 1 | 1 | 484 | 484 | 484 |
| errors | 33 | 34 | 58 | 1 | 1 | 2 | 2 | 669 | 674 | 741 |
| farbranch | 258 | 258 | 988 | 0 | 0 | 1 | 1 | 1063 | 1063 | 2515 |
| forbyte | 61 | 71 | 101 | 1 | 3 | 2 | 2 | 968 | 1131 | 1420 |
| fwdhead | 81 | 82 | 146 | 4 | 4 | 2 | 2 | 413 | 413 | 541 |
| gcd | 87 | 87 | 212 | 0 | 0 | 1 | 1 | 1210 | 1210 | 2373 |
| hanoi | 85 | 81 | 124 | 11 | 10 | 2 | 2 | 2692 | 2718 | 3988 |
| hoist | 173 | 173 | 475 | 0 | 0 | 1 | 1 | 15452 | 15452 | 51184 |
| hugeoffset | 152 | 180 | 284 | 8 | 12 | 2 | 2 | 3020 | 3094 | 3352 |
| inline | 231 | 240 | 593 | 2 | 3 | 2 | 2 | 92999 | 93025 | 253697 |
| inplace | 575 | 663 | 1232 | 13 | 21 | 2 | 2 | 80921 | 111460 | 239272 |
| latch | 113 | 124 | 243 | 2 | 5 | 2 | 2 | 2204 | 2320 | 4039 |
| list | 81 | 94 | 151 | 5 | 6 | 2 | 2 | 2102 | 2231 | 2512 |
| lnames | 123 | 123 | 304 | 1 | 1 | 2 | 2 | 678 | 678 | 1227 |
| loadvn | 239 | 277 | 507 | 3 | 8 | 2 | 2 | 3915 | 3974 | 4262 |
| manyargs | 1088 | 1136 | 2449 | 52 | 87 | 3 | 4 | 10995 | 11085 | 13525 |
| matrix | 118 | 135 | 257 | 8 | 11 | 2 | 2 | 3670 | 3849 | 6526 |
| nestinline | 132 | 150 | 329 | 5 | 6 | 2 | 2 | 1390 | 1491 | 2447 |
| optimistic | 24 | 24 | 35 | 0 | 0 | 1 | 1 | 289 | 289 | 352 |
| peel | 193 | 197 | 322 | 12 | 12 | 2 | 2 | 5025 | 5231 | 7470 |
| phibase | 29 | 29 | 41 | 0 | 0 | 1 | 1 | 138 | 138 | 146 |
| pointers | 226 | 253 | 563 | 4 | 13 | 2 | 2 | 67220 | 69195 | 217283 |
| predmin | 16 | 16 | 16 | 0 | 0 | 1 | 1 | 1137 | 1137 | 1137 |
| promote | 370 | 396 | 661 | 22 | 23 | 2 | 2 | 9234 | 9416 | 10860 |
| promote2 | 453 | 495 | 876 | 25 | 36 | 2 | 2 | 43715 | 48251 | 124933 |
| queens | 142 | 162 | 278 | 8 | 11 | 2 | 2 | 827318 | 928898 | 2567436 |
| quicksort | 175 | 192 | 397 | 9 | 10 | 2 | 3 | 5203 | 5839 | 9541 |
| ranges | 96 | 102 | 208 | 2 | 3 | 2 | 2 | 2372 | 2493 | 4388 |
| readsum | 50 | 57 | 77 | 5 | 6 | 2 | 2 | 1950 | 1975 | 2006 |
| remat | 130 | 144 | 250 | 8 | 9 | 2 | 2 | 53833 | 57282 | 98488 |
| rotate | 224 | 225 | 572 | 1 | 1 | 2 | 2 | 2397 | 2398 | 5602 |
| setclamp | 139 | 145 | 176 | 1 | 1 | 2 | 2 | 3714 | 3720 | 3748 |
| setleft | 135 | 135 | 271 | 2 | 4 | 2 | 2 | 1214 | 1214 | 1347 |
| setmix | 314 | 322 | 643 | 3 | 6 | 2 | 2 | 3287 | 3295 | 3604 |
| sieve | 85 | 96 | 173 | 5 | 5 | 2 | 2 | 21355 | 34079 | 67872 |
| strengthinc | 21 | 21 | 37 | 0 | 0 | 1 | 1 | 231 | 231 | 339 |
| swap | 90 | 98 | 132 | 5 | 8 | 2 | 2 | 3207 | 3277 | 3443 |
| tour | 34 | 35 | 65 | 1 | 1 | 2 | 2 | 417 | 436 | 622 |
| typedconst | 40 | 40 | 50 | 0 | 0 | 1 | 1 | 318 | 318 | 328 |
| wideranges | 156 | 163 | 331 | 2 | 2 | 2 | 2 | 2206 | 2215 | 2778 |
| withptr | 62 | 67 | 109 | 2 | 2 | 2 | 2 | 602 | 607 | 664 |
| words | 258 | 295 | 502 | 16 | 19 | 2 | 2 | 6232 | 7245 | 10148 |
| wrap | 220 | 237 | 438 | 16 | 16 | 2 | 2 | 254848 | 254919 | 651180 |

K = 25 の「スピル」はほとんどが §6 の callee-saved の保存です。`gcd` は 0 になりました。`-O` が `Sq` を
`SumSq` に展開して（[21 章 §5](21-backopt.md)）、`SumSq` が何も呼ばない葉の関数になったからです。

`--stats` の行は次のようなものです（`gcd.pas`、K = 25）。

```
sable_main inplace=0 tail=0 inlined=5 loops=5 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(91, 29) merged=4 rounds=1 spilled=0 coalesced=27
P.Gcd inplace=0 tail=0 inlined=0 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(10, 3) merged=0 rounds=1 spilled=0 coalesced=27
P.Sq inplace=0 tail=0 inlined=0 loops=0 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(3, 1) merged=0 rounds=1 spilled=0 coalesced=24
P.SumSq inplace=0 tail=0 inlined=1 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(19, 6) merged=2 rounds=1 spilled=0 coalesced=24
```

同じものを `--k 9` で。

```
sable_main inplace=0 tail=0 inlined=5 loops=5 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(91, 29) merged=4 rounds=1 spilled=0 coalesced=5
P.Gcd inplace=0 tail=0 inlined=0 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(10, 3) merged=0 rounds=1 spilled=0 coalesced=5
P.Sq inplace=0 tail=0 inlined=0 loops=0 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(3, 1) merged=0 rounds=1 spilled=0 coalesced=2
P.SumSq inplace=0 tail=0 inlined=1 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(19, 6) merged=2 rounds=1 spilled=0 coalesced=2
```

`coalesced` が減るのは、融合の相手だった保存用の temp と `s` レジスタの move が、K = 9 ではもともと
ないからです。展開の前は `P.SumSq` が `Sq` を呼んでいて、`spilled=3` は K = 25 では `s1`..`s3` の保存、
K = 9 では呼び出しをまたぐ `n`, `i`, `s` そのもののスピルでした（色に `s` レジスタがないので、呼び出しを
またぐ値の行き先はフレームしかありません）。

### K = 9 の方が速いこともあった

§6 の「保存の重さ」を入れる前は、`hanoi`（K = 25 で 3152 対 K = 9 で 3080）、`ackermann`（137754 対
131128）、`wrap`（265802 対 254919）、`fwdhead`（415 対 413）で K = 9 の方が実行命令が少なくなりました。
割り付けが「`s` レジスタに置くと保存と復元がかかる」ことを費用に入れず、callee-saved を色の順番の最後に
する（§3）ことで間接的に避けていただけだったからです。

`ackermann` では、`-O` が 2 つの末尾呼び出しをループにし（[21 章 §5](21-backopt.md)）、再帰は内側の
`Ack(m, n - 1)` だけが残ります。K = 25 はそれをまたぐ `m - 1` を `s1` に置くので、`m = 0` で `n + 1` を
返すだけの呼び出しでも入口で `s1` を保存し、出口で復元していました。K = 9 は `m - 1` を再帰の枝でだけ
フレームに書いて読みます。今は、内側の再帰を通るループが §5 の規則で深くならないので `m - 1` の費用が保存用の temp の
費用以下になり、`weigh_callee_saved` が `m - 1` の方をスピルします（どちらか一方だけでは `s1` の保存が
残ります）。131050 命令で、K = 9（131128）より少なくなりました。`wrap` も 254848 対 254919、`fwdhead` は
413 で同じです。

`hanoi` は 3152 から 3119 に減りましたが、K = 9 の 3080 との差（1.3%）が残りました（§12 を入れる前の
数です）。`P.Move` のフレームを作る所（[21 章 §9](21-backopt.md)で `n = 0` の早い `ret` の後に移りました）を比べます。

```
K = 25                          K = 9
    sd s5, -64(s0)                  sd a4, -64(s0)
    ...（s6〜s9 も同様）             sd a5, -24(s0)
    sd s10, -24(s0)                 mv a5, a1
    mv s9, a6                       sd a5, -32(s0)
    mv s8, a7                       ...
    ...                             sd a6, -88(s0)
    mv t0, t3                       sd a7, -80(s0)
    sd t0, -96(s0)                  sd t0, -72(s0)
```

保存する `s` レジスタは 10 本から 6 本に減りました。残る差は、ループの前に出した（[21 章 §2](21-backopt.md)）
文字列の番地（`la`）と定数 4 と、呼び出しをまたぐ引数の置き場所です。`Move` のループは呼び出し 1 回あたり
平均 2 周ほどしか回らないので、`s` レジスタに置く（入口の保存と写し、出口の復元）のと、フレームに置く
（入口の書き込み、使うたびの読み出し）のとがほとんど同じ費用になり、静的な使用の回数で見積もる費用では
見分けられません。

ここまでが §12 の前の話です。§12 で `la` と定数を使う所で作り直す（再実体化）ようにすると、`hanoi` は
K = 25 で 2756、K = 9 で 2718 になりました。どちらも 12% ほど減りましたが、K = 9 も同じだけ得をするので、
差（1.4%）は消えませんでした。差の本当の出どころは別にありました。K = 25 の `P.Move` は入口で
`mv t1, a0` と `mv t0, a1` をしていて、これはフレームを作らずに返る `n = 0` の呼び出し（32 回のうち
16 回）でも実行されます。引数の temp が、色を塗る順番の都合で `a0`・`a1` ではなく `t1`・`t0` をもらって
いたのです。§12 の偏りのある彩色（move の相手の色を選ぶ）でこの 2 つが消え、表のとおり K = 25 が 2692、
K = 9 が 2718 になって、K = 25 の方が少なくなりました。AArch64 でも 2436 対 2462（§12 の前は 2656 対
2761）です。

他の例では K = 25 の方が少なく、ループの中で使う値を多く持つ `sieve`（34079 対 21355）や `queens`
（928898 対 827318）で差が出ます。ベンチマークでは `fib` が §5 の自分を呼ぶループの規則で 1,216,566 から
1,165,104 命令に減り、K = 9（1,165,109）と同じになりました（[20 章 §11](20-bench.md)）。

### naive との比較

K = 25 は、naive に比べて、静的な命令数で `matrix` 118 対 257、`ranges` 96 対 208、実行命令数で
`sieve` 21355 対 67872、`queens` 827318 対 2567436 です。naive は各命令の前後でメモリを読み書き
するので、ループの中の命令が 2〜3 倍に膨らみます。

`divzero` や `readsum` のように実行のほとんどがランタイムの中で起きる例では、差は小さくなります
（613 対 616、1950 対 2006）。

---

## 10. 証明書

割り付けが終わると、`certificate` が Lean の検査器（[11章 §3](11-lean.md)）に渡す JSON を作ります。

```python
cert: dict[str, Any] = {
    "allocatable": [c for cs in classes for c in cs] if classes is not None else colours,
    "instrs": [instr_json(i, slots) for i in code],
    "live_out": [sorted(s) for s in live],
    "color": sorted([t, r] for t, r in colour.items()),
    "result": [instr_json(i, slots) for i in apply_colour(code, colour)],
    ...
    "target": target,
}
```

（このあと、あれば `remat`・`removed`・`input`・`physical`・`classes` を足します。`remat`・`removed`・`input` と、
スロットの番号 `slots` は §12 の「証明書」で、`physical` と `classes` は下で説明します。どちらも
`regalloc/certificate.py` にあります。）

`instrs` は**最後の回の**命令列（スピルの書き換えを含む）、`live_out` はその生存集合、`color` は
仮想 temp から物理レジスタへの写像、`result` は色を代入して両端が同じ色の move を消した列です。
`P.Gcd` なら `instrs` が 40 個、`result` が 13 個（どちらもラベル 6 個を含む）です。検査器は生存集合が後不動点であること、干渉する
temp の色が異なること、`result` が自分で色を塗ったものと一致することを確かめ、「割り付けの前後で
観測できる振る舞いが同じ」という定理がそれを保証します。

```
$ python3 -m sable examples/gcd.pas --cert gcd.json --verify
...
P.Gcd regalloc ok
...
P.SumSq regalloc ok
certificate accepted
```

実数を使う関数（[23 章 §5](23-real.md)）では、証明書の終わりに `"physical": 64`（これより小さい番号が
物理レジスタ）と `"classes"`（整数のレジスタの色と、浮動小数点のレジスタの色）が加わります。検査器は、
干渉を同じクラスの中でだけ見て、色がその temp のクラスの色であることを確かめます。

検査器は割り付けのアルゴリズムを一切見ません。IRC がどんな順番で何を融合したかに関係なく、
**結果だけ**を確かめます。そのため、§8 のような選択の良し悪し（凍結した move が残る、など）は
検査の対象外で、正しさだけが保証されます。スピルの書き換えそのもの（選択直後の命令列と、
書き換えた `instrs` が同じ意味であること）はまだ検査していません（`-O` の再実体化だけは `remat` で
確かめます。§12）。naive の場合も、色のない
（空の写像の）証明書を同じ形で出します。

---

## 11. まとめ

- 生存解析は命令単位で、後継は `jumps` から作る。Lean の検査器が同じ後継を作れる。
- 干渉は「定義と live-out の間に辺、move の src は除く」。呼び出しは caller-saved を全部定義するので、
  呼び出しをまたぐ値は自動的に callee-saved へ行く。
- IRC は Simplify → Coalesce（Briggs / George）→ Freeze → SelectSpill の優先順で回し、
  AssignColors で実スピルが出たら短い temp で書き換えてやり直す。
- callee-saved の保存は、保存用の temp が融合されるか（保存なし）スピルされるか（保存あり）として、
  割り付けが決める。
- K を減らすと callee-saved が色から外れ、呼び出しをまたぐ値は保存の代わりにスピルになる。
  どちらが安いかは関数による。
- `-O` では、定数や番地のように作り直せる値は、スピルするとき枠に置かず使う所で作り直し（再実体化）、
  色は move の相手の色に寄せる（§12）。

---

## 12. 再実体化と偏りのある彩色（`-O`）

§9 の `hanoi` で K = 25 が K = 9 より遅かった件をきっかけに、`-O`（`allocate(..., tuned=True)`）の
割り付けに 2 つを足しました。`-O0` の割り付けは変わりません（`-O0` は最適化しない道筋なので。§6）。

### 再実体化 — Chaitin と Briggs

`li %t, 4`、`la %t, S.1`、フレームの番地の `addi %t, s0, {off}` は、何も読まない（fp は関数の中で
変わりません）で値を作り、ほかに何もしません。こうした temp をスピルするとき、定義の後に `sd` して使う前に
`ld` する代わりに、**使う前に同じ命令をもう一度やり**、定義は消します（Chaitin 1982、Briggs ら 1992 の
rematerialization）。フレームの枠も要りません。

- **どれが作り直せるか（`regalloc/remat.py` の `remat_values`）。** 定義が 1 つだけで、その命令が `target.remat` を満たす
  temp。機械ごとに、何も読まない命令の名前（`remat_ops`：RISC-V は `li`・`la`、AArch64 は `mov`・`movz`・
  `movn`・`adrp`、x86-64 は `mov`・`xor`・`movabs`・`lea`。x86-64 の `mov` はメモリを読む ` ptr [` を除く）と、
  fp だけを読むフレームの番地の命令（`frame_ops`：`addi`・`add`・`lea`）を持ちます。さらに、そうした
  temp からの move で定義が 1 つだけの temp も同じ値を持つので作り直せます。`hanoi` の `P.Move` の
  文字列の番地は、[6 章](06-loops.md)の LICM が前に出した `la %56, S.1` を、SSA を出るときの写し
  `mv %75, %56` で受け取った `%75` で、これが呼び出しをまたいで生きていました。
- **費用。** 作り直すと、使う所ごとに命令が 1 つ（RISC-V は `la` と 12 ビットに収まらない `li` が 2 つ、
  64 ビットの `li` は 8 つ。AArch64 と x86-64 は行の数：`target.remat_size`）増え、store がなくなり、定義が消えます。消える定義は、move ならその元の temp が
  他で使われていなければ元の定義もです（`mv %75, %56` と `la %56` の両方）。費用は §5 と同じ 10 の深さ乗の重みで
  「使う所の重み × 大きさ − 消える定義の重み（× 大きさ）」（負なら 0）です。それが普通の費用（定義と
  使用の重みの和、つまり store と load）以下なら、それをその temp の費用にし、スピルするときは作り直します
  （`remat_spill_costs` が求め、`IRC.cheap` に入れます）。超えるなら今までどおり枠に置きます。
  `sieve` の `la G.composite` は前ヘッダで 1 回作られ、2 重ループの中で使われます。作り直すと内側の
  ループで毎回 `auipc`+`addi` の 2 命令になり、`ld` 1 つより多いので、枠に置く方を選びます
  （大きさを数えない最初の版では `sieve` が K = 9 で 4.1% 増えました）。
- **書き換え（`spill.py` の `rewrite`、`remat.py` の `dead_defs`）。** 作り直す temp には枠を作らず、定義の命令（と、使われなく
  なった元の temp の定義）を消し、使う命令の前に同じ命令を新しい temp に向けて置きます。その temp は
  §5 の短い temp と同じく `fresh` で、二度とスピルしません。

費用が小さくなるので、SelectSpill は作り直せる temp を先に選び、§6 の `weigh_callee_saved` も、
`s` レジスタをもらった値が作り直せるものなら、保存より作り直す方を選びやすくなります。`hanoi` の
`P.Move` は、`G.moves` の番地を `s` レジスタに（保存と復元つきで）、文字列の番地 3 つと定数 4 をフレームの枠に
置いていましたが、今はどれも使う所で作ります（出力の枝の `la a0, S.1` は呼び出しの直前です。出来事の列は §8）。

```
.LP.Move.B3:
    addi s5, s3, -1
    ...
    jal P.Move
    la t0, G.moves          ← 作り直した番地（前は s レジスタ）
    ld t0, 0(t0)
    addi t1, t0, 1
    la t0, G.moves
    sd t1, 0(t0)
    li t0, 4                ← 作り直した定数
    bge s3, t0, .LP.Move.B6
```

保存する `s` レジスタは 6 本から 5 本になり、入口（フレームを作らない `n = 0` の呼び出しも通る所）で
4 つの `la` を作ることもなくなりました。

### 偏りのある彩色

AssignColors は、色の候補の最初のもの（§3 の順番）を取っていました。`-O` では、その前に `IRC.biased` が
節点の move（融合しなかったもの）の相手を見て、相手がもう塗られていればその色を、まだなら相手の move の
相手（1 歩先）の色を、空いていれば選びます（Briggs ら 1994 の biased coloring）。そうすれば move は
両端が同じ色になって消えます。保存の要る callee-saved（保存用の temp の行き先）は選びません。

`hanoi` では、`P.Move` の引数の temp `%32`（`mv %32, a0`）と、その写し `%48`（`mv %48, %32`）が
どちらも凍結され、先に降ろされた `%48` が最初の色 `t1` を取り、`%32` も `t1` を選んでいました。
入口に `mv t1, a0` が残り、フレームを作らない呼び出しでも実行されます。1 歩先を見ると `%48` は
`%32` の相手の `a0` を取り、`%32` も `a0` になって move が消えます。

偏りのある彩色は、空いた色のうちどれを取るかを変えるだけですが、その選び方で後の節点に空く色も
変わります。楽観的な彩色（§4）では、最初の色を取っていれば塗れた temp が、偏りのある彩色では
塗れずに実スピルになることがあります。ベンチマークの `calls`（[20 章 §12](20-bench.md)）の
`P.Work` は RISC-V K = 9 でスピルが 8 から 9 に、回数が 2 から 3 に増え、ループの中に `li t0, 1000` が
2 つ入って、実行命令が 1,244,301 から 1,246,319 に（2,018）増えていました。そこで `-O` の AssignColors は、偏りのある彩色で
実スピルが出たら、同じスタックを最初の色の規則でもう一度塗り、そのスピルの費用（§5 の費用の和）が
真に小さいときはそちらを使います（`IRC.assign_colors` が呼ぶ `IRC.paint_biased_if_no_worse` と `IRC.paint`）。実スピルのない回（全体の 3 分の 2 ほど）は
1 度しか塗りません。`examples/` の全ての例を 3 つの機械と K = 25・9 で割り付けると、1499 回のうち 493 回で
塗り直しましたが（呼び出しのある関数の 1 回目は、保存用の temp が実スピルになるのでほとんど全てです）、
塗り直した結果を採ったことは一度もなく（下の表は変わりません）、`calls` は 1,244,289 になります。

### 測った数

§9 の表の構成で、§12 の前と後の実行命令（RISC-V と AArch64、K = 25 と K = 9）を比べました。
どの例、どの構成でも、実行命令も静的な命令も増えたものはありません。合計は次のとおりです（全 54 例、`remat` を除く）。

| | 前 | 再実体化 | +偏りのある彩色 |
|---|---:|---:|---:|
| RISC-V K = 25 | 1,929,134 | 1,928,733 | 1,925,953 |
| RISC-V K = 9 | 2,086,142 | 2,085,498 | 2,083,132 |
| AArch64 K = 25 | 2,075,434 | 2,075,171 | 2,072,457 |
| AArch64 K = 9 | 2,229,284 | 2,228,610 | 2,226,561 |

大きく減ったのは、再実体化では `hanoi`（RISC-V K = 25 で −11.6%）、`manyargs`・`nestinline`（K = 9 で
−1.1〜−1.4%）、`setleft`（AArch64 K = 9 で −2.4%）、偏りのある彩色では `sieve`（K = 25 で −8.5%）、
`promote2`（K = 9 で −3.6%）、`words`（K = 25 で −3.4%）、`hanoi`（K = 25 で −2.3%）です。
`examples/remat.pas` は、文字列の番地、大域変数とローカルな配列の番地、定数が再帰の呼び出しを
またいで生きる例で、K = 9 で 59153 から 57282 に（−3.2%）減ります。

[21 章 §2](21-backopt.md) の定数を前に出すこと（`hoist_homes`）を、作り直す定数については戻すべきか
も測りました。作り直すときは前ヘッダの `li` が `dead_defs` で消え、使う所で作るので、その定数については
前に出さなかったのと同じになります。前に出すこと自体をやめると、RISC-V K = 25 の合計が 1.6%
増えます（`sieve` +18.8%、`promote2` +19.3%、`rotate` +10.9%）。呼び出しのあるループで前に出す数の上限
（`room`）を外すと、K = 25 は全く変わらず、K = 9 では `cases` が −3.3% になる一方で AArch64 の
`divconst` がわずかに増えるので、上限もそのままにしました。

### 証明書

再実体化はスピルの書き換え（§5）の一種で、§10 の証明書の `instrs` は**最後の回の**命令列です。
そこでは作り直した命令は元の命令と同じ形（`li`・`la`・`addi`）のただの命令なので、彩色の検査だけでは、
作り直した値が元の値と同じであることは何も分かりません。実際、`Target.remat` がメモリからの読み出し
`ld` も受け付けるように変えると、`queens` は `-O --k 9` で誤った出力を出しますが、彩色の検査は全ての
行で通ります（メモリを読む `ld` を、そのメモリを書き換えた後でもう一度やるため）。

#### 割り付けがする作り直しの全て

割り付け（Python の `regalloc/`、OCaml 版の `regalloc.ml`、Lean の `sablec` の `Regalloc.lean` は同じ
手順です）が作り直すのは、次の 4 通りです。形は機械ごとに `Target.remat` が受け付けるもので、
`examples/` の全ての例を 3 つの機械と K = 25・9 で割り付けて数えると、RISC-V は `li`・`la`・
`addi`（fp から。`{off}` と数）、AArch64 は `mov #`・`movz`/`movn`（と `movk` の行）・`adrp`+`add`・
`add`（fp から）、x86-64 は `xor`・`mov`（64 と 32 ビット）・`movabs`・`lea [rip + 記号]`・`lea`（fp から）で、
どれも下の表（`rematArchOf`）の形に合いました。

1. **直接。** 定義が 1 つで、それが作り直せる形の temp をスピルするとき、定義を消し、使う命令ごとに
   その直前に同じ命令（コピー）を置く。
2. **move の鎖。** 作り直せる temp からの move で定義された temp（`mv %75, %56`）は、move を消し、
   鎖の根の命令（`la %56, S.1`）をコピーとして置く。
3. **使われなくなった元の定義。** 消した move の元の temp がほかで使われていなければ、その定義も消す
   （`dead_defs`。鎖をさかのぼって繰り返す）。
4. **後の回。** 前の回のコピーを元に持つ move を後の回で作り直すと、その move と前の回のコピーも消える
   （前の回の temp のコピーは 1 つ減り、0 になることもある）。

以前の証明書の `remat` は、作り直した temp ごとに、その temp（`temp`）、元の命令（`def`、`instr_json` の
形）、最後の命令列に残っているコピー（`copies`）だけを書き、コピーが 1 つも残っていない temp は
書きませんでした。そのため、次のことは書かれず、検査されていませんでした。

- 2〜4 で消した定義（どの定義を消したか）。move の鎖（`temp` と `def` のつながり）。コピーが残って
  いない temp（4）。
- `def` が、作り直した temp の本当の定義であること。コピーと `def` をそろって別の定数（`li 5` を `li 6`）
  に偽った証明書は受け付けられました。
- 作り直しが全て書かれていること。`remat` の項やコピーを 1 つ消すと、そのコピーはただの命令として
  扱われ、証明書は受け付けられました。

#### いまの証明書

そこで証明書の `regalloc` に次を書きます（`certificate`、`remat_json`）。

- **`input`**：割り付けに渡された命令列（命令選択の出力）。IRC の証明書にはいつもあり（`-O0` でも）、
  素朴な割り付け（`--regalloc naive`）の証明書にはありません。
- **`remat`**：作り直した temp ごとに `temp`・`def`・`copies`。コピーが残っていない temp も書きます。
  `rewrite` が作り直すたびに `rebuilt` に記録し、`remat_json` が最後の命令列でまだ定義されている
  コピーだけを `copies` に残します。
- **`removed`**：定義を消した temp（1〜4 で消した命令の定義先のうち、スピルで作った temp でないもの、
  つまり `input` の temp）。`rewrite` が回ごとに集めます。なければ書きません。

フレームの番地の `{off}` はスロットで値が決まるので、`instr_json` はスロットのある命令に `slot` も書きます
（検査器は asm の一部として読みます）。番号は関数ごとに、`instrs`、続けて `input` が最初に名指す順の
0, 1, …（`slot_numbers`）です。検査器に要るのはどの命令が同じスロットかだけで、スロットそのものの番号は
モジュールをまたいで続くため、そのままでは Lean の `sablec` の証明書と一致しません。

```json
"remat": [ { "temp": 59,
             "def": { "kind": "oper", "asm": "addi `d0, `s0, {off}", "defs": [59], "uses": [8],
                      "jumps": null, "slot": 0 },
             "copies": [71, 74] } ],
"removed": [59],
"input": [ ... ]
```

検査器（[11 章 §3](11-lean.md)、`SableProof/Remat.lean`）は、作り直した temp ごとに次を確かめます。
(a)〜(d) は最後の命令列だけで、(e)〜(h) は `input` と照らして確かめます。

- (a) **元の命令は作り直せる。** `jumps` のない `oper` で、定義は 1 つ、読むのは無しか fp だけ、asm は
  機械ごとの「作り直せる形」の表（`rematArchOf`。RISC-V は `li `d0, 数`・`la `d0, 記号`・
  `addi `d0, `s0, 数`・`addi `d0, `s0, {off}`、AArch64 は `mov`・`movz`/`movn` と `movk` の行・
  `adrp`+`add`・`add`、x86-64 は `xor`・`mov`・`movabs`・`lea`）のどれかに合います。表はデータで、
  どれもメモリを読みません。表にない形は拒否します。`ld` はどの形にも合わないので、上の誤った
  `Target.remat` の証明書は `rematerialised instruction is not a pure shape of the target` で拒否されます。
- (b) **コピーは元の命令と同じ。** コピーの temp を定義する命令は全て、定義先だけが違う同じ命令
  （asm・スロット・使用・`jumps` が同じ）です。
- (c) **書き換えの規律。** コピーの temp を使う命令はちょうど 1 つで、コピーより後ろにあり、コピーから
  その命令までにラベルがありません（`rewrite` はコピーを使う命令の直前に置き、間に入るのは同じ命令の
  ための他の load とコピー、後の回のものだけです）。作り直した temp そのものは最後の命令列に現れません
  （全ての使用が置き換わっています）。
- (d) **fp は変わらない。** 元の命令が読む temp（fp）を定義する命令が、関数のどこにもありません。
- (e) **元の命令は `input` での定義。** 作り直した temp の**鎖**（`rematChain`：その temp と、鎖の temp を
  `input` で定義する move の元を繰り返し足したもの）の temp を `input` で定義する命令は、鎖の中からの
  move か、元の命令（定義先だけ違う）だけです。作り直した temp の定義と、鎖のどれかを元の命令で定義する
  命令が `input` にあります。鎖の temp は全て仮想 temp（番号 32 以上）です。引数や callee-saved の
物理レジスタからの move をたどって鎖を始めると（関数の入口の物理レジスタの値を「作り直した」ことに
なる）、`rematerialised temp is not defined in input by its original` で拒否します（試験
`bad_remat_entry`）。上のそろえて偽った証明書は
  `rematerialised temp is not defined in input by its original` で拒否されます。`input` で読み出し
  （`ld`）や足し算が定義する temp を「作り直した」と書いた証明書も同じです。
- (f) **`input` でも fp は変わらず、コピーは新しい temp。** 元の命令の使用を `input` も定義せず、コピーの
  temp は `input` に現れません。
- (g) **消した定義は鎖のもの。** `removed` の temp はどれかの鎖の temp で、最後の命令列に現れません。
- (h) **ほかに何もしていない**（`alignGo`）。最後の命令列 `instrs` を `input` と先頭から照らし、`instrs` が
  `input` から次のことだけでできていることを確かめます：定義が `removed` の temp 1 つだけの命令を除く。
  コピー（`remat` のコピーを定義する命令）と、スピルのコードを入れる。スピルのコードは、その機械の
  スピルの load か store の形（riscv64 なら `ld`/`sd`、`input` が名指さない新しいスロット、土台は
  元の命令が読む fp）そのままで、読み書きするのは `input` に現れずコピーでもない新しい仮想 temp
  1 つだけの命令です。それ以外の命令（例えば `input` の temp に書く命令や、ジャンプ）を足した証明書は
  下の文言で拒否します（試験 `bad_spill_write`、`bad_spill_jump`）。残す命令は同じ命令（asm・スロット・`jumps`）で、定義はスピルのコードが読み書きする新しい
  temp に、使用はそれか、**使用していた temp を鎖に持つ** `remat` のコピーに付け替えてよい。
  `remat` の項やコピーを書き落とすと、そのコピーはどれにも当たらず
  `instrs is not input with rematerialisation and spill code` で拒否されます。

定理は 3 つです（[11 章 §3](11-lean.md)）。

- `remat_sound`：検査を通れば、最後の命令列を入口の環境から実行したとき、コピーを読む全ての命令が
  読む値は、元の命令を入口の環境で実行した値です（(a) の形の命令の値がメモリによらないことは仮定。
  `RematPure`）。彩色の定理で `result` の観測は `instrs` と同じなので、割り付け後のプログラムでも同じです
  （`remat_sound_result`）。
- `remat_origin`：`input` を同じ入口の環境から実行したとき、鎖の temp を読む全ての命令が読む値は、
  元の命令を入口の環境で実行した値（コピーが運ぶのと同じ値）か、まだ定義していない鎖の temp（仮想
  temp、`32 ≤ z`）の入口の値です。物理レジスタの入口の値は含みません。作り直した temp は鎖に入っています。
- `remat_aligned`：`instrs` は `input` と (h) の関係（`Aligned`：入れる・除く・付け替えて残すの 3 つの
  規則で作る関係）にあります。

合わせると、`instrs` でコピーを使う所は `input` で鎖の temp を使っていた所で、そこで読む値は `input` が
読む値と同じ（その temp を定義した後なら）です。

検査が言わないこともあります。`input` は割り付けに渡された命令列だと信じています（`input` と `instrs` を
そろえて偽れば、別のプログラムの証明書になります。命令選択の出力そのものは誰も検査していません）。
`remat_aligned` は命令の対応を言うだけで、`input` と `instrs` が同じ値を計算することを 1 つの定理として
示してはいません。枠に置くスピル（§5）の書き換えも、スロットとスピルの temp が対応していること
（store したスロットから load していること）は検査していません。素朴な割り付けの証明書には `input` が
なく、そこに `remat` や `removed` があれば `rematerialisation without input` で拒否します。`input`
のない証明書は仮想 temp を 1 つも名指してはいけません（素朴な割り付けの出力は全て物理レジスタです）。
IRC の証明書から `input` を取り除くと `certificate without input names a virtual temp` で拒否します
（試験 `bad_no_input`）。IRC の証明書は常に `input` を持ちます。
x86-64 の `xor` がフラグを書くことも、値の検査とは別の話です（下）。
`-O` で割り付けの後に走る覗き穴の最適化と命令のスケジューリング（[21 章 §17、§18](21-backopt.md)）も
証明書の外です。証明書の `instrs` と `result` は割り付けの出力（その 2 つを通す前）のもので、出力する
アセンブリとは一致しません。その 2 つの書き換えは `Aligned` の関係に入らないので、作り直した列で
証明書を作ると `remat_aligned` が拒否します。Lean の `sablec` は、最後の列の色の塗り方だけを
`input` のない証明書で別に確かめます（[21 章 §19](21-backopt.md)）。

再実体化の裏付けには、ほかに次の試験があります。

- `tests/test_lean_certs.py` の `test_bad_remat_is_rejected` は、上の誤った `Target.remat`（`ld` も受け付ける）で
  `queens` を `-O --k 9` で翻訳し、出力が変わること、Lean の検査器と Python の写し（`tests/certcheck.py`）の
  両方が証明書を拒否すること、正しい翻訳の証明書は `remat` を持って受け付けられることを確かめます。
  `test_forged_remat` は本物の証明書（`remat.pas`、K = 9）のコピーや元の命令を 1 か所ずつ偽ります：
  asm の違うコピー、読み出しの元の命令、残っている元の temp、2 度使うコピー、そして `input` と照らすもの
  として、そろえて別の値にしたコピーと元の命令、`input` が計算する temp を作り直したと書いたもの、
  `remat` の項・コピー・`removed` の書き落とし。`lean/tests/` の `remat_ok.json`（`input` つき）と
  `bad_remat_*.json`（読み出し、asm やスロットの違うコピー、間のラベル、fp の再定義、別の値
  `value`、作り直せない値 `notremat`、項の書き落とし `missing`、コピーの書き落とし `copies`）は手書きの
  証明書で、(a)〜(h) のそれぞれが期待どおりの理由で、Lean の検査器と Python の写しの両方に拒否される
  ことを確かめます。`test_every_remat_is_recorded` は、3 つの機械で全ての例を最大と最小の K で翻訳し、
  `rewrite` が作り直した temp が全て `remat` に、消した `input` の定義の temp が全て `removed` にあり、
  両方の検査器が受け付けることを確かめます。
- `tests/test_props_regalloc.py` は、でたらめな命令列を `-O` の割り付け（`tuned=True`）でも塗り、`li`・`la`・
  フレームの番地（`addi %t, s0, {off}`）の定義と、それらの temp の写しを足して、色が正しいこと、Lean の
  検査器が受け付けること、割り付けの前後で同じ値を計算することを確かめます。AArch64 と x86-64 の定数の
  作り方（`movz`/`movk` の行、`xor`・`mov`・`movabs`）も、どの値でも `Target.remat` が受け付け、
  `remat_size` が命令の数を数えることを確かめます。
- `tests/test_targets.py` は、全ての例の選択後の命令について、`Target.remat` が受け付けるのはちょうど
  「定数」「記号の番地」「fp とスロットからのフレームの番地」の形のものだけであることを、機械ごとに別に書いた
  形と比べます。そして、3 つの機械の作り直しの形の全て（RISC-V の `li`・`la`・`addi`、AArch64 の `mov`・
  `movz`+`movk`・`adrp`+`add`・`add`、x86-64 の `mov`・`xor`・`movabs`・`lea`）が実際に作り直される
  プログラムを、最大と最小の K で実行し、インタプリタと同じ出力になることを確かめます。
- x86-64 の `xor r32, r32`（0 を作る）はフラグを書きます。割り付けはこれを選択後の 2 つの命令の間に
  置くので、フラグを読む命令（`jcc`・`setcc` など）が、フラグを書く `cmp`・`test` と同じ `Oper` の中に
  その後で入っていることが要ります。`tests/test_targets.py` がそれを全ての例で確かめます（分ける選択を
  入れるなら、先に `xor` を `remat_ops` から外します）。

大きさ（`remat_size`）は、フレームの番地を 1 命令と数えます。オフセットが 12 ビット（AArch64 は
`add` の即値）に収まらないと、出力では `li t6, off` と `add` など 2〜9 命令になりますが、割り付けの時点では
スピルの枠がまだ決まらず、比べる相手の枠の読み出し（`ld`）も同じように延びるのに数えていないので、
片方だけを数えることはしていません。`examples/` を K = 25 と K = 9 で割り付けて作り直したフレームの番地のうち、
そうなるのは RISC-V の 54 個のうち 3 個、AArch64 は 55 個のうち 0 個でした（費用の見積もりがずれるだけで、正しさには
関係しません）。

Lean の `sablec -O`（[17 章 §9](17-sablec.md)）は `Regalloc.lean` の `isRemat`・`rematValues`・
`rematCosts`・`deadDefs`・`biased` に、OCaml 版は `lib/back/regalloc.ml` と `Target.remat`・`remat_size`
に同じ手順を持ちます。基準は Python で、移植の試験が求めるのは同じ振る舞い（同じ出力と終了コード）と、
Lean では証明書が検査器に通ることです（命令の列までバイト単位で同じである必要はありません）。

## 13. 呼び出しをまたぐ実数を呼び出しの所で分ける（x86-64、`-O`）

x86-64 の System V ABI には callee-saved の xmm レジスタがありません（[23 章 §4](23-real.md)）。
呼び出しは 16 本全てを壊すので、呼び出しをまたいで生きる実数の temp は、xmm のどの色とも干渉し、
必ず実スピルになります。§5 のスピルは「定義の後に store、使う所ごとに load」なので、呼び出しの
前後だけでなく、呼び出しから離れた所の使用も全てメモリを通ります。aobench の `AmbientOcclusion` の
`theta`（`Sqrt(Rand)`）は `SinCos` の呼び出しをまたぎ、その後で 4 回使われるので、呼び出しの後に
`movsd xmm, [rbp-280]` が 4 回ありました（`theta * theta` では同じ枠を 2 回読みます）。
`SysReal.SinCos` も、`KernelCos` の結果を枠に置いてから読み直して符号を反転し、また枠に書いていました。

### 選んだ方法

3 つの案を比べました。

- **(a) Sable の中だけの約束で、xmm8〜xmm15 を callee-saved にする。** 呼び出しをまたぐ実数は
  レジスタに残せますが、その約束で呼ばれうる全ての手続き（`SysReal`、ユニット、`--dynamic` の共有
  ライブラリ、ランタイムのアセンブリ）が守らなければ壊れます。守る側は、使う xmm8〜xmm15 を入口で保存し
  出口で戻すので、`SinCos`・`KernelSin`・`KernelCos` のような葉の手続きが、呼ばれるたびに払うことに
  なります。証明書の検査器（Lean の `Coloring.lean` と `tests/certcheck.py`）の「呼び出しが壊す
  レジスタ」の表も、呼ぶ相手によって変えねばなりません。
- **(b) 呼び出しの所で分ける。** 値を呼び出しの直前に 1 回 store し、直後に 1 回 load して、ほかの所では
  レジスタに置く。どの約束も変えず、呼ばれる側も検査器も変わりません。
- **(c) 呼び出しそのものを減らす。** 呼び出しを含む手続きのインライン展開（[21 章 §5](21-backopt.md)）。
  aobench では `Trace` を展開すると、`AmbientOcclusion` の内側のループで実数がまたぐ呼び出しは
  `SinCos` だけになります（`RaySphere`・`RayPlane` には番地しか渡さず、実数は全てメモリの中です）。

(c) を入れた後の aobench で呼び出しをまたぐ実数は、`AmbientOcclusion` の `theta` 1 つと、`SinCos` の
中の 2 つ（引数 `x` と最初の結果）だけです。(a) で得られるのはこの 3 つの store と load ですが、その代わりに
`SinCos` は xmm8〜xmm15 の保存を毎回払います。(b) は同じ 3 つを 1 組の store と load に減らし、
危険がないので、(b) を選びました。(a) を AArch64 と RISC-V に当てはめる必要もありません（どちらも
callee-saved の浮動小数点のレジスタを持ち、呼び出しをまたぐ実数はそこに入ります）。

### `split_around_calls`

`split_around_calls`（`regalloc/callsplit.py`）は、`-O` で、callee-saved の浮動小数点のレジスタを持たない機械
（`Target.fcallee` が空、つまり x86-64）の、実数を使う関数で、割り付けの前に 1 回だけ働きます。

1. 呼び出し（浮動小数点の caller-saved を全て `defs` に持つ `Oper`）ごとに、その後で生きていて呼び出しが
   定義しない実数の仮想 temp を集める。作り直せる temp（§12 の `remat_values`。定数など）は除く。
2. temp ごとに、またぐ呼び出しを、間に temp の使用も定義もラベルも分岐もない並び（`_straight`）でまとめる。
   `Touch; Touch; Touch` のような続けての呼び出しは 1 組になる。
3. 分けたときの費用は「組ごとに store と load の 2 つ」を、スピルの費用（§5）と同じ 10 の深さ乗で重みを付けて
   足したもの。スピルしたときの費用は temp の定義と使用の重みの和（§5 の `cost` そのもの）。分けた方が
   **真に**小さいときだけ分ける。ループの中の呼び出しをまたぎ、1 周に 1 回しか使わない値（`Render` の
   `col`）は、分けると 1 周に 2 つの命令ですが、スピルなら定義と使用の 2 つなので、分けません。
4. 分ける temp `t` ごとに新しい実数の temp `s` を作り、組の最初の呼び出しの直前に `movapd s, t`、最後の
   呼び出しの直後に `movapd t, s` を置く。

`s` は呼び出しをまたいでしか生きないので、xmm の全ての色と干渉し、§5 のとおり実スピルになって、
2 つの move は `movsd [枠], t` と `movsd t, [枠]` になります（スピルの書き換えが作る短い temp は
`t` と融合します）。`t` 自身はもう呼び出しをまたがないので、ほかの temp と同じように色をもらいます。
2 つの move と `s` は割り付けに渡す命令列（証明書の `input`）の一部なので、証明書の形も検査器も
変わりません。

```
    movsd qword ptr [rbp-296], xmm9     ← theta を 1 回書く
    call SysReal$SinCos
    movsd xmm9, qword ptr [rbp-296]     ← 1 回読む
    lea rax, [rbp-208]
    movsd xmm8, qword ptr [rax]
    mulsd xmm8, xmm9                    ← 前は 4 回とも枠から読んでいた
    mulsd xmm0, xmm9
    mulsd xmm9, xmm9
```

RISC-V と AArch64 では何もしないので、出力は 1 バイトも変わりません（Lean の `sablec` は RISC-V だけ
なので、変える所はありません）。OCaml 版は `lib/back/regalloc.ml` の `split_around_calls` に同じものを
持ちます。

### 測った数

aobench を x86-64 の callgrind で数えると（64×64、副画素 2、サンプル 8）、これだけで 2 億 7439 万命令が
2 億 7227 万に（−0.8%）減りました。`SinCos` が 2691 万から 2648 万、`AmbientOcclusion` が 5389 万から
5219 万です。小さいのは、呼び出しをまたぐ実数がもともと少ないからです（上の (c)）。
`examples/realcalls.pas` は、1 つの呼び出しの後で何度も使う値、続けての 3 つの呼び出し、ループの中の
呼び出し（分けない）、呼び出しの引数でもある値、片方の枝の呼び出しを試します。`tests/test_calls.py` は、
手で書いた命令列で、呼び出しの前後に move が入ること、RISC-V と AArch64 では何もしないこと、スピルの方が
安いときは分けないことを確かめ、`realcalls.pas` の `Row` の 3 つの呼び出しに store と load が 1 つずつ
であること、証明書を Python の写しと Lean の検査器が受け付けることを確かめます。さらに、呼び出しをまたぐ
実数をループと枝の中で計算するでたらめなプログラムを x86-64 の `-O` で実行し、Quad IR のインタプリタと
ビット単位で同じ出力になることを確かめます。

---

[← 7. 命令選択](07-select.md) ／ [目次](index.md) ／ [9. 出力とランタイム →](09-emit.md)
