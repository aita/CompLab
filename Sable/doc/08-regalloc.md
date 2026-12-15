# 8. レジスタ割り付け — `liveness.py`, `regalloc.py`, `naive.py`

[命令選択](07-select.md)が出すのは、無制限の temp の上の命令列です。これを 25 本のレジスタに
収めるのがこの章です。理論は Chaitin（1982）のグラフ彩色と Briggs ら（1994）の楽観的彩色、
実装の形は George と Appel（1996）の**反復レジスタ融合**（iterated register coalescing, IRC）で、
Appel の *Modern Compiler Implementation* 11 章の擬似コードにほぼ行ごとに対応しています。

| ファイル | 中身 |
|---|---|
| `sable/liveness.py` | 命令単位の生存解析と、干渉グラフ |
| `sable/regalloc.py` | IRC（`IRC` クラス）、スピルの書き換え（`rewrite`）、証明書（`certificate`） |
| `sable/naive.py` | 割り付けをしない割り付け器（全ての temp をフレームに置く） |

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
（`IRC.build`）。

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
`s1` を使うと保存と復元の 2 命令がかかるからです。引数レジスタを `a7` から逆順に並べている理由は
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
入っているものだけです（`compile_module` の `[r for r in tg.callee if r in tg.colours(opt.k)]`）。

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
elif (u in self.precolored and all(self.ok(t, u) for t in self.adjacent(v))) or \
     (u not in self.precolored and self.conservative(self.adjacent(u) | self.adjacent(v))):
    self.coalesced_moves.add(m)
    self.combine(u, v)
```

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

`cost[n]` は `n` の定義と使用の回数を、**10 のループの深さ乗**で重み付けした和です（`build`）。
ループの深さは `loop_depth` が命令列の**自然ループ**から数えます（Appel §18.1）。前のラベル `h` への
ジャンプ `k` は、`h` が `k` を支配する（入口から `k` へのどの道も `h` を通る）ときだけループの
後退辺です。そのループの本体は、`h` を通らずに `k` へ届く命令と `h` 自身で、本体の命令ごとに深さを
1 足します。支配は「`h` を除くと入口から `k` へ届かない」ことで確かめます。
費用を次数で割るのは、次数の高い節点を外すほど多くの隣が楽になるからです。

以前は「その命令をまたぐ後退ジャンプの数」で数えていました。[7章 §7](07-select.md)の並べ方では
ループの後退辺が後退ジャンプになるので近似にはなりますが、ループでない後退ジャンプ（then 部を
合流点の後ろに置いたときの `j` など）も深さ 1 と数えてしまいます。`if` が長く連なるプログラムでは
深さが数百になり、`10 ** 深さ` が浮動小数点の範囲を超えて落ちることがありました。今は深さを
数えるのは本物のループだけで、念のため指数も 300 で頭打ちにしています。

### 書き換え

実スピルがあれば、`rewrite` がプログラムを書き換えて、割り付けを最初からやり直します。

- スピルした temp ごとに、フレームに 8 バイトの枠を 1 つ作る（`naive.new_spill_slot`）。
- その temp を使う命令の直前に `ld new, {off}(s0)`、定義する命令の直後に `sd new, {off}(s0)` を入れる。
- `new` は**命令ごとに新しい temp** で、生存範囲は 1〜2 命令しかありません。これを `fresh` に記録し、
  次の回では `no_spill` として扱います（組の 1 つ目が真になり、最後にしか選ばれません）。短い temp を再びスピルしても何も良くならず、
  無限に繰り返すだけだからです。

回数は普通 2 回で収まります。`examples/` の全ての関数で、K = 25 では最大 2 回、K = 9 では
`quicksort` と `manyargs` の 3 回が最大でした（§9）。20 回を超えたら `RuntimeError` で止めます。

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
callee-saved の列を渡しません（`compile_module` で `[]`）。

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
    bne %40, zero, 1f
    call __rt_error200
1:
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
move は 29 個です。費用はループの中で使う `%40` が 51、`%39` が 22、`%42` が 20 で、ループの外の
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
    bne a1, zero, 1f
    call __rt_error200
1:
    rem t0, a0, a1
    mv a0, a1
    mv a1, t0
.LP.Gcd.B2:
    bne a1, zero, .LP.Gcd.B3
.LP.Gcd.B1:
    ret
```

選択直後にラベル以外で 35 あった命令が 8 命令になりました。呼び出しもフレームの枠もないので、
プロローグもエピローグもありません（[9章](09-emit.md)）。`call __rt_error200` は 0 除算の検査
（`Check`）が選択で出すもので、`Call` ではないので、呼び出しをまたぐ temp を作りません。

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
P.Move inplace=0 tail=1 inlined=0 loops=1 licm=4 checks=0 strength=0 pointers=0 lftr=0 quads=(29, 19) merged=0 rounds=2 spilled=10 coalesced=23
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

1 回目の出来事は 106 個です。種類ごとにまとめます。

```
  1 simplify        %54
  2 simplify        %55
  3 constrain       a0  %52
  ...
 17 constrain       a0  %70
 18 freeze          %32
 19 simplify        %32
 ...
 24 potential-spill %78  cost 0.0377
 25 simplify        %78
 ...
 60 potential-spill %88  cost 0.0571
 61 simplify        %88
 62 simplify        %52
 ...
 71 simplify        %89
 72 select          %89 s1
 73 select          %77 s2
 ...
 81 select          %52 s10
 82 select          %88 s11
 83 actual-spill    %87
 84 actual-spill    %86
 85 actual-spill    %85
 ...
 94 actual-spill    %84
 ...
100 actual-spill    %78
 ...
```

- 1〜2：`Inc(moves)` の読み出しと足し算の結果は呼び出しをまたがないので、すぐ単純化されます。
- 3〜17：引数を渡す `mv a0, %52` や、ループの中で値を入れ替える `mv %71, %52` などは、両端が干渉して
  いる（`%52` は呼び出しの後も生きるので `a0` と干渉する）ので constrain になります。
- 18〜23 など：move に関わる節点のうち次数 K 未満のもの（`%32` などの引数の写しや、`%53` などの番地）は、融合の相手が
  見つからないので凍結（Freeze、§4）して単純化します。
- 24〜61：残りは全て次数 K 以上です。SelectSpill（§5）は費用 ÷ 次数の最も小さいものを選びます。
  保存用の temp は使用が入口と出口の 2 回しかなく、次数が 50 ほどあるので 0.04 前後で、11 個全部が
  先に積まれます。
- 62〜82：残った 10 個の値が単純化され、降ろすときに `s1`..`s10` を取ります。`s11` を写した `%88` は、
  `s11` を使う値がないのでそのまま `s11` が残ります（楽観的彩色が当たった例です）。
- 83〜100：`s1`..`s10` を写した `%78`..`%87` には色が残らず、実スピルになります（`spilled=10`）。

`rewrite`（§5）は 10 個の枠を作り、入口の `mv %78, s1` を `mv %90, s1; sd %90, {off}(s0)` に、出口の
`mv s1, %78` を `ld %100, {off}(s0); mv s1, %100` に書き換えます。2 回目（91 個の出来事）では、
この短い temp が George の判定で `s1`..`s10` に融合し（`coalesce s1 %90 George` など）、move が
消えます。2 回目にも `%88` と `%75` が potential-spill に選ばれますが、どちらも降ろすときに色が
残り、実スピルはありません。こうして保存と復元が残ります。

```
.LP.Move.frame:
    addi sp, sp, -96
    sd ra, 88(sp)
    sd s0, 80(sp)
    addi s0, sp, 96
    sd s1, -96(s0)
    ...
    sd s10, -24(s0)
    mv s8, a6
    mv s7, a7
    ...
    li s1, 4
```

保存する本数（10）は、呼び出しをまたぐ値の数で決まっています。これを入口と出口の 20 命令と
比べて、フレームに置く方が安い場合もあることは §9 の「K = 9 の方が速いこともある」で見ます。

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
| ackermann | 54 | 53 | 89 | 5 | 3 | 2 | 2 | 137754 | 131128 | 292707 |
| bigoffset | 153 | 177 | 300 | 8 | 12 | 2 | 2 | 2573 | 2646 | 2936 |
| bytecast | 56 | 56 | 59 | 0 | 0 | 1 | 1 | 1291 | 1291 | 1294 |
| byteconst | 12 | 12 | 12 | 0 | 0 | 1 | 1 | 176 | 176 | 176 |
| byteparam | 49 | 51 | 71 | 0 | 0 | 1 | 1 | 294 | 296 | 316 |
| cases | 207 | 214 | 300 | 9 | 7 | 2 | 2 | 6146 | 7465 | 8915 |
| chrwrap | 23 | 23 | 27 | 0 | 0 | 1 | 1 | 285 | 285 | 289 |
| deeprec | 27 | 27 | 47 | 0 | 0 | 1 | 1 | 240231 | 240231 | 540249 |
| divzero | 18 | 18 | 21 | 0 | 0 | 1 | 1 | 613 | 613 | 616 |
| emptyset | 24 | 24 | 24 | 0 | 0 | 1 | 1 | 484 | 484 | 484 |
| errors | 33 | 34 | 58 | 1 | 1 | 2 | 2 | 669 | 674 | 741 |
| farbranch | 258 | 258 | 988 | 0 | 0 | 1 | 1 | 1063 | 1063 | 2515 |
| forbyte | 61 | 71 | 101 | 1 | 3 | 2 | 2 | 968 | 1131 | 1420 |
| fwdhead | 82 | 82 | 146 | 4 | 4 | 2 | 2 | 415 | 413 | 541 |
| gcd | 95 | 95 | 224 | 0 | 0 | 1 | 1 | 1217 | 1217 | 2387 |
| hanoi | 106 | 96 | 124 | 11 | 10 | 2 | 2 | 3152 | 3080 | 3988 |
| hoist | 161 | 161 | 433 | 0 | 0 | 1 | 1 | 11414 | 11414 | 37046 |
| inline | 245 | 261 | 639 | 2 | 3 | 2 | 2 | 93009 | 93040 | 253736 |
| inplace | 575 | 677 | 1232 | 13 | 21 | 2 | 2 | 80921 | 111472 | 239272 |
| latch | 114 | 128 | 246 | 2 | 5 | 2 | 2 | 2205 | 2342 | 4050 |
| list | 84 | 96 | 154 | 5 | 6 | 2 | 2 | 2114 | 2233 | 2515 |
| manyargs | 1194 | 1381 | 2657 | 65 | 105 | 2 | 3 | 11112 | 11389 | 13739 |
| matrix | 118 | 139 | 257 | 8 | 11 | 2 | 2 | 3670 | 3858 | 6526 |
| nestinline | 141 | 164 | 344 | 5 | 6 | 2 | 2 | 1420 | 1537 | 2504 |
| optimistic | 24 | 24 | 35 | 0 | 0 | 1 | 1 | 289 | 289 | 352 |
| peel | 196 | 201 | 320 | 13 | 12 | 2 | 2 | 4929 | 5237 | 7388 |
| phibase | 29 | 29 | 41 | 0 | 0 | 1 | 1 | 138 | 138 | 146 |
| pointers | 234 | 267 | 575 | 4 | 13 | 2 | 2 | 67280 | 69621 | 217283 |
| predmin | 16 | 16 | 16 | 0 | 0 | 1 | 1 | 1137 | 1137 | 1137 |
| promote | 385 | 420 | 674 | 22 | 23 | 2 | 2 | 9254 | 9445 | 10876 |
| promote2 | 471 | 529 | 871 | 25 | 36 | 2 | 2 | 40744 | 46747 | 113206 |
| queens | 144 | 166 | 284 | 8 | 11 | 2 | 2 | 868490 | 970074 | 2690952 |
| quicksort | 175 | 189 | 377 | 10 | 10 | 2 | 3 | 5225 | 5815 | 9404 |
| ranges | 96 | 102 | 208 | 2 | 3 | 2 | 2 | 2372 | 2493 | 4388 |
| readsum | 55 | 61 | 83 | 5 | 6 | 2 | 2 | 1957 | 1984 | 2021 |
| rotate | 222 | 222 | 563 | 1 | 1 | 2 | 2 | 2256 | 2256 | 5288 |
| setclamp | 139 | 145 | 176 | 1 | 1 | 2 | 2 | 3714 | 3720 | 3748 |
| setleft | 138 | 143 | 271 | 2 | 4 | 2 | 2 | 1217 | 1222 | 1347 |
| setmix | 318 | 332 | 643 | 2 | 6 | 2 | 2 | 3291 | 3305 | 3604 |
| sieve | 89 | 97 | 173 | 5 | 5 | 2 | 2 | 23348 | 34080 | 67872 |
| strengthinc | 21 | 21 | 37 | 0 | 0 | 1 | 1 | 231 | 231 | 339 |
| swap | 90 | 98 | 132 | 5 | 8 | 2 | 2 | 3207 | 3277 | 3443 |
| tour | 34 | 35 | 65 | 1 | 1 | 2 | 2 | 417 | 436 | 622 |
| typedconst | 40 | 40 | 50 | 0 | 0 | 1 | 1 | 318 | 318 | 328 |
| wideranges | 162 | 171 | 346 | 3 | 3 | 2 | 2 | 2212 | 2224 | 2794 |
| withptr | 61 | 67 | 116 | 2 | 2 | 2 | 2 | 601 | 607 | 671 |
| words | 269 | 303 | 502 | 16 | 19 | 2 | 2 | 6449 | 7253 | 10148 |
| wrap | 224 | 237 | 438 | 16 | 16 | 2 | 2 | 265802 | 254919 | 651180 |

K = 25 の「スピル」はほとんどが §6 の callee-saved の保存です。`gcd` は 0 になりました。`-O` が `Sq` を
`SumSq` に展開して（[21 章 §5](21-backopt.md)）、`SumSq` が何も呼ばない葉の関数になったからです。

`--stats` の行は次のようなものです（`gcd.pas`、K = 25）。

```
sable_main inplace=0 tail=0 inlined=5 loops=5 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(91, 32) merged=4 rounds=1 spilled=0 coalesced=27
P.Gcd inplace=0 tail=0 inlined=0 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(10, 4) merged=0 rounds=1 spilled=0 coalesced=27
P.Sq inplace=0 tail=0 inlined=0 loops=0 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(3, 1) merged=0 rounds=1 spilled=0 coalesced=24
P.SumSq inplace=0 tail=0 inlined=1 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(19, 6) merged=2 rounds=1 spilled=0 coalesced=24
```

同じものを `--k 9` で。

```
sable_main inplace=0 tail=0 inlined=5 loops=5 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(91, 32) merged=4 rounds=1 spilled=0 coalesced=5
P.Gcd inplace=0 tail=0 inlined=0 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(10, 4) merged=0 rounds=1 spilled=0 coalesced=5
P.Sq inplace=0 tail=0 inlined=0 loops=0 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(3, 1) merged=0 rounds=1 spilled=0 coalesced=2
P.SumSq inplace=0 tail=0 inlined=1 loops=1 licm=0 checks=0 strength=0 pointers=0 lftr=0 quads=(19, 6) merged=2 rounds=1 spilled=0 coalesced=2
```

`coalesced` が減るのは、融合の相手だった保存用の temp と `s` レジスタの move が、K = 9 ではもともと
ないからです。展開の前は `P.SumSq` が `Sq` を呼んでいて、`spilled=3` は K = 25 では `s1`..`s3` の保存、
K = 9 では呼び出しをまたぐ `n`, `i`, `s` そのもののスピルでした（色に `s` レジスタがないので、呼び出しを
またぐ値の行き先はフレームしかありません）。

### K = 9 の方が速いこともある

`hanoi` は K = 9 の方が命令が少なく（96 対 106）、実行も少ない（3080 対 3152）という結果でした。
`P.Move` のフレームを作る所（[21 章 §9](21-backopt.md)で `n = 0` の早い `ret` の後に移りました）を
比べると理由が分かります。

```
K = 25                          K = 9
    sd s1, -96(s0)                  sd a4, -64(s0)
    sd s2, -88(s0)                  sd a5, -24(s0)
    ...（s3〜s9 も同様）             mv a5, a1
    sd s10, -24(s0)                 sd a5, -32(s0)
    mv s8, a6                       ...
    ...
```

`-O` は `Move` の 2 つめの呼び出し（末尾の自己呼び出し）をループにし、`WriteLn` の文字列の番地を
ループの前に出します（[21 章](21-backopt.md)）。K = 25 はループをまたいで生きるそれらの値と引数を
`s1`..`s10` に置き、そのために 10 本を入口で保存し、出口で 10 本を復元します。K = 9 は同じ値の多くを
呼び出しの前後でフレームに書いて読みます。`P.Move` の各値は呼び出しのあとで 1〜2 回しか使われないので、
使うたびに読む方が、保存と復元の 20 命令より安いのです。
割り付けは「`s` レジスタに置くと保存と復元がかかる」ことを費用に入れていません。callee-saved を
色の順番の最後にする（§3）ことで間接的に避けているだけで、使い道の少ない値に `s` レジスタを与える
かどうかは比べていません。実行命令数では `wrap`（254919 対 265802）と `fwdhead`（413 対 415）も
K = 9 の方が少なくなります（静的な命令数はどちらも K = 9 の方が多いか同じです）。他の例では K = 25 の方が
少なく、ループの中で使う値を多く持つ `sieve`（34080 対 23348）や `queens`（970074 対 868490）で差が出ます。

`ackermann` も K = 9 の方が 6,600 命令ほど少なくなります（131128 対 137754）。`-O` は 2 つの末尾呼び出しを
ループにし（[21 章 §5](21-backopt.md)）、再帰は内側の `Ack(m, n - 1)` だけが残ります。K = 25 はそれを
またぐ `m - 1` を `s1` に置くので、`m = 0` で `n + 1` を返すだけの呼び出しでも入口で `s1` を保存し、
出口で復元します（`m = 0` の枝は `n + 1` を計算するので、[21 章 §9](21-backopt.md) の入口への写しの
対象から外していて、フレームの縮小も効きません）。
K = 9 は `m - 1` を再帰の枝でだけフレームに書いて読みます。費用の見積もりではどちらも 2 回（保存と復元、
または書き込みと読み出し）で同点なので、この違いは割り付けが「どの枝がよく実行されるか」も「`s` レジスタの
保存の費用」も見ていないことから来ます。末尾呼び出しをループにする前は差が 2 万命令ありました
（234080 対 254554）。
ループの深さを自然ループで数えるように直す前（§5）は、見かけのループが
費用を傾けて、K = 25 でもフレームの側が選ばれていました（234107 命令）。

### naive との比較

K = 25 は、naive に比べて、静的な命令数で `matrix` 118 対 257、`ranges` 96 対 208、実行命令数で
`sieve` 23348 対 67872、`queens` 868490 対 2690952 です。naive は各命令の前後でメモリを読み書き
するので、ループの中の命令が 2〜3 倍に膨らみます。

`divzero` や `readsum` のように実行のほとんどがランタイムの中で起きる例では、差は小さくなります
（613 対 616、1957 対 2021）。

---

## 10. 証明書

割り付けが終わると、`certificate` が Lean の検査器（[11章 §3](11-lean.md)）に渡す JSON を作ります。

```python
return {
    "allocatable": colours,
    "instrs": [instr_json(i) for i in code],
    "live_out": [sorted(s) for s in live],
    "color": sorted([t, r] for t, r in colour.items()),
    "result": [instr_json(i) for i in apply_colour(code, colour)],
}
```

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

検査器は割り付けのアルゴリズムを一切見ません。IRC がどんな順番で何を融合したかに関係なく、
**結果だけ**を確かめます。そのため、§8 のような選択の良し悪し（凍結した move が残る、など）は
検査の対象外で、正しさだけが保証されます。スピルの書き換えそのもの（選択直後の命令列と、
書き換えた `instrs` が同じ意味であること）はまだ検査していません。naive の場合も、色のない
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

---

[← 7. 命令選択](07-select.md) ／ [目次](index.md) ／ [9. 出力とランタイム →](09-emit.md)
