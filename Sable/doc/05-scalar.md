# 5. スカラー最適化 — `opt/sccp.py`, `opt/simple.py`, `opt/adce.py`, `opt/dse.py`, `pipeline.py`

SSA の上で走る、ループを特別扱いしない最適化を 5 つ見ます。疎な条件付き定数伝播（SCCP）、
コピー伝播、支配木に沿った値番号付け、不要コード除去、番地の畳み込みです。§8 と §9 では、後から足した
2 つ、制御依存を使う積極的な不要コード除去（ADCE）と死んだ store の除去（DSE）を見ます。どれも
[SSA](04-ssa.md) の 2 つの性質、**定義は 1 つ**と**定義は使用を支配する**に寄りかかっていて、
そのおかげで 1 回の走査か、ワークリスト 1 つで書けています。

パスの順序は `pipeline.py` に、データとして書いてあります（書き方は §6）。この章のパスだけにすると
こうなります。

```python
SCALAR = Fixpoint(10, (SCCP, COPYPROP, DVNT, COPYPROP, DCE))
SSA: list[Step[Q.Function]] = [SCALAR, LOOPS, SCALAR, ADDRFOLD, DCE]
```

`SCALAR` は 5 つのパスを、どれかが何かを変える間、10 回まで繰り返します。`SSA` はそれを 2 度、間に
ループのパスを挟んで走らせ、最後に番地の畳み込みと不要コード除去を 1 度ずつかけます。実物の `SCALAR` には、
後の章で足したパスが 5 つ（`LOADVN`・`DIVCONST`・`DIVCHECKS`・`PRE`・`DEADSLOTS`。[21 章 §10〜§12](21-backopt.md)、
[24 章](24-pre.md)、[23 章 §6](23-real.md)）と、この章の §8・§9 の `ADCE`・`DSE`（`DCE` の後）が入っていて、
`DVNT` の場所には [26 章](26-gvn.md)の和と積の組み替え（`REASSOC`）と楽観的な大域値番号付け（`GVN`）が
入っています。`GVN` は `DVNT` の見つけるものを全て見つけるので、`-O` では `DVNT` の代わりに走ります。全部を
並べると次のとおりです。

```python
SCALAR = Fixpoint(10, (SCCP, COPYPROP, REASSOC, GVN, LOADVN, DIVCONST, DIVCHECKS, PRE, COPYPROP, DCE, ADCE, DSE,
                       DEADSLOTS))
```

`LOOPS` は [6 章](06-loops.md)の話です。この章の最後（§7）で、これら全体の効果を実際に測った数字を
載せます。

---

## 1. 疎な条件付き定数伝播 — `sccp.py`

Wegman と Zadeck の *Constant Propagation with Conditional Branches*（TOPLAS 1991）の算法です。

### 束

各 temp は 3 段の束の値を持ちます。

```
        ⊤           まだ定義が評価されていない（「何にでもなりうる」楽観的な仮定）
   … -1 0 1 2 …    定数
        ⊥           変わる（定数でない）
```

```python
def meet(a: Lat, b: Lat) -> Lat:
    if a == TOP:
        return b
    if b == TOP:
        return a
    return a if a == b else BOT
```

値は ⊤ から始まり、下へしか動きません（⊤ → 定数 → ⊥）。各 temp は高々 2 回しか値を変えないので、
算法は止まります。引数と静的リンクは最初から ⊥ です。

### 2 つのワークリスト

値に加えて、CFG の**辺**が「実行されうる」かどうかを持ちます。最初は全ての辺が実行されない、と
楽観的に仮定し、入口への仮の辺 `(-1, entry)` だけをワークリストに入れて始めます。

```python
    def run(self) -> None:
        f = self.f
        while self.edge_work or self.ssa_work:
            while self.edge_work:
                e = self.edge_work.pop()
                if e in self.exec_edges:
                    continue
                self.exec_edges.add(e)
                b = e[1]
                blk = f.blocks[b]
                for p in blk.phis:
                    self.visit(b, p)
                if b not in self.reached:
                    self.reached.add(b)
                    for q in [*blk.body, blk.term]:
                        self.visit(b, q)
            while self.ssa_work:
                t = self.ssa_work.pop()
                for b, q in self.users.get(t, []):
                    if b in self.reached:
                        self.visit(b, q)
```

- **辺のワークリスト**：辺が新しく実行されうると分かったら、行き先の φ を評価し直し、行き先に
  初めて着いたなら本体全体と終端を評価します。
- **SSA のワークリスト**：temp の値が束を下ったら、その temp を使う命令（到達済みのブロックにあるもの）
  を評価し直します。`users` は SSA の def-use の鎖そのものです。

評価（`visit`）の要点は 2 つです。

```python
            case Q.Phi(dst=d, args=args):
                v: Lat = TOP
                for p, a in args.items():
                    if (p, b) in self.exec_edges:
                        v = meet(v, self.get(a))
                self.set(d, v)
            ...
            case Q.Branch(rel=r, a=x, b=y, then=t, else_=e):
                vx, vy = self.get(x), self.get(y)
                if isinstance(vx, int) and isinstance(vy, int):
                    self.edge_work.append((b, t if Q.evaluate(r, vx, vy) else e))
                elif vx == BOT or vy == BOT:
                    self.edge_work += [(b, t), (b, e)]
```

**φ は実行されうる辺から来た引数だけを合わせます。** **分岐の条件が定数なら、片方の辺だけを
実行されうるとします。** この 2 つが組み合わさって、「もう片方の道は決して通らないから、この値は
定数だ」という推論ができます。定数どうしの演算は [3 章](03-quad.md)の `evaluate` で計算するので、
畳み込んだ結果は機械が計算する値と同じです。ほかに、片方が ⊥ でも `x * 0` と `x and 0` は 0 と
しています。

### 書き換え

解き終わったら `rewrite` が関数を書き換えます。

- 定数と分かった純粋な命令は `Copy(dst, 即値)` に置き換え、使用は即値に置き換える。
- 被演算子が両方定数で**必ず成り立つ** `Check` を消す。
- 片方の辺しか実行されない分岐を `Jump` にし、もう片方の φ から引数を外す。
- 到達しなかったブロックを消す。

必ず**失敗する**検査は残ります。それはプログラムの振る舞いそのもの（実行時エラーで止まること）
だからです。`examples/errors.pas` の `a[6]`（`a: array[1..5]`）は、最適化の後も
`check201 5 <=u 4` として残り、実行すると `Runtime error 201` で止まります。

### 例 1 — 取られない分岐（`examples/swap.pas`）

```pascal
  debug := False;
  n := 10;
  if debug then n := n * 1000;
  a := 0; b := 1;
  for i := 1 to n do
  begin
    t := a + b; a := b; b := t
  end;
  WriteLn('fib ', n, ' = ', a);
  if n * 2 = 20 then WriteLn('folded') else WriteLn('not folded')
```

SSA を作った直後（`--dump=ssa`）の該当部分です。

```
B8:
    call __rt_writeln()
    %83 = 0                          ← debug := False
    %84 = 10                         ← n := 10
    if %83 != 0 goto B10 else B11
B10:
    %85 = %84 * 1000
    %86 = %85
    jump B11
B11:
    %87 = φ(B8: %84, B10: %86)       ← if の後の n
    ...
    %104 = %87 * 2
    if %104 == 20 goto B17 else B19
```

SCCP だけを 1 回かけて、解いた値と書き換えの結果を見ます（`SCCP(f).run()` の後の `val`、それから
`rewrite()`）。

```
%83: 0   %84: 10   %85: top   %86: top   %87: 10   %104: 20

B8:
    call __rt_writeln()
    %83 = 0
    %84 = 10
    jump B11                         ← 分岐が消えた
B11:
    %87 = φ(B8: 10)                  ← B10 からの引数が消えた
    ...
    %104 = 20
    jump B17                         ← 'folded' の側だけが残る
```

`%83 != 0` が偽と決まるので `B8 → B10` の辺は実行されず、`B10` は一度も評価されません。`%85` と
`%86` は ⊤ のままです。φ `%87` は実行される辺 `B8 → B11` の引数 `10` だけを見て 10 になり、`n * 2` は
20、最後の分岐も片方に決まります。`n` が 10 と分かったことで、`for` の上限も定数になります
（後のパスの後には `if %94 == 10` という判定が残ります）。

ただし公平に言えば、この例は SCCP でなくても解けます。`debug` の値はループにもどの分岐にも依存しない
ので、「定数の畳み込み」と「条件が定数の分岐の削除」を交互に繰り返せば、同じ結果に着きます。

### 例 2 — 楽観的でなければ解けないもの

SCCP が本当に強いのは、**値が定数であることと、分岐が取られないことが互いに依存している**ときです。
これを見るために `examples/optimistic.pas` を用意しました。

```pascal
program Optimistic;
{ i は 1 のまま変わらない。それが分かるのは、i <> 1 の枝が決して取られないと仮定したときだけ }
var i, k, s: Integer;
begin
  i := 1; s := 0;
  for k := 1 to 10 do
  begin
    if i <> 1 then i := i + 1;
    s := s + i
  end;
  WriteLn(s, ' ', i)
end.
```

`i` がループの先頭で 1 なら `i <> 1` は偽で、`i := i + 1` は実行されず、次の周も `i` は 1 です。
「`i` は 1」と「その分岐は取られない」は、どちらか一方だけでは示せません。SSA ではこうなっています。

```
B2:
    %44 = φ(B0: %41, B4: %49)        ← ループの先頭の i（%41 = 1）
    %45 = φ(B0: %43, B4: %53)
    %46 = φ(B0: %42, B4: %51)
    if %44 != 1 goto B6 else B7
...
B6:
    %47 = %44 + 1
    %48 = %47
    jump B7
B7:
    %49 = φ(B2: %44, B6: %48)        ← if の後の i
    %50 = %46 + %49
    %51 = %50
    jump B3
```

比べるために、分岐の条件を無視して両方の辺を常に実行されうるとする版（`Branch` の評価だけを
差し替えた `SCCP` の派生クラス）も走らせました。φ の値（ループの外で使われる `%54`、`%55` を含む）は
こうなりました。

```
分岐を無視する版   {'%44': 'bot', '%45': 'bot', '%46': 'bot', '%49': 'bot', '%54': 'bot', '%55': 'bot'}
SCCP              {'%44': 1, '%45': 'bot', '%46': 'bot', '%49': 1, '%54': 1, '%55': 'bot'}
```

分岐を無視すると、`B6` が評価されて `%48 = 2` が φ `%49` に流れ込み、`%49` も `%44` も ⊥ になります。
その後で「条件が定数の分岐を消す」パスをかけても、`%44` が ⊥ なので `if %44 != 1` は消せません。
SCCP では、`%44` が 1 である間は `B2 → B6` の辺が実行されないので `%49` も 1 のまま、`%44 = φ(1, 1)` で
1 に落ち着きます。最適化の後はこうです。

```
$ python3 -m sable examples/optimistic.pas --dump=opt
B2:
    %45 = φ(B4: %52, B9: 1)
    %46 = φ(B4: %50, B9: 0)
    jump B7
...
B5:
    call __rt_write_int(%50, 0)
    call __rt_write_char(32, 0)
    call __rt_write_int(1, 0)        ← i は 1
B7:
    %50 = %46 + 1                    ← s := s + 1
    jump B3
```

楽観的な仮定（⊤ と「実行されない辺」から始める）と、2 つの情報を同時に解くこと、の両方が要ります。
Wegman と Zadeck が示したのはこの組み合わせの強さで、別々のパスをどの順に何回繰り返しても、
ここには着きません。

---

## 2. コピー伝播 — `copyprop`

SSA では `x := y` の後、`x` と `y` はどちらも二度と書き換えられないので、`x` の使用は全て `y` に
置き換えてよく、コピーは消せます。全ての引数が同じ値（か φ 自身）である φ もコピーです。

```python
        alias: dict[int, Operand] = {}
        for b in f.blocks.values():
            for p in b.phis:
                vals = {a for a in p.args.values() if a != p.dst}
                if len(vals) == 1:
                    alias[p.dst] = next(iter(vals))
            for q in b.body:
                if isinstance(q, Q.Copy) and q.dst not in kept:
                    alias[q.dst] = q.src
```

`find` で別名の鎖を辿りきって置き換え、別名になった φ とコピーを消します。消したことで新しい φ が
コピーになることがあるので、別名がなくなるまで繰り返します。φ の書き換えで定義と使用の支配関係が
崩れないのは、`x := y` の `y` の定義が `x` の定義を支配し、`x` の定義が `x` の使用を支配するからです。

コピー伝播が [4 章](04-ssa.md)の交換の問題を作るのでした。`t := a; a := b; b := t` のコピーが消え、
φ の引数が互いを指すようになります。それでもコピー伝播をするのは、コピーが値番号付けの邪魔に
なるからです（`x := y` の後の `x + 1` と `y + 1` は、コピーを消して初めて同じ式に見えます）。

### 番地は temp のままにする — `kept`

1 つだけ例外があります。`Load` と `Store` の**番地**（`base`）は temp でなければなりません
（RISC-V の `ld rd, off(rs)` の `rs` はレジスタです）。SCCP が番地を定数と見抜いても、`quad.py` の
`map_operands` は番地には即値を入れません。

```python
    def base(t: Temp) -> Temp:
        r = f(t)
        return r if isinstance(r, int) else t
```

コピー伝播も同じで、番地の別名の鎖は**最後の temp で止め**（`find_base`）、その temp が即値の別名
だったなら `kept` に入れて、その `Copy` を消さずに残します。

```pascal
{$R+}
type PNode = ^Node;
     Node = record v, w: Integer end;
var p: PNode;
    k: Integer;
begin
  p := nil;
  k := 0;
  if k = 0 then WriteLn(p^.w)
end.
```

```
$ python3 -m sable nil.pas --dump=opt
B0:
    %37 = 0                          ← kept：番地 %37 のために残ったコピー
    jump B2
B2:
    check204 0 != 0                  ← 必ず失敗する検査は残る
    %39 = load8 [%37 + 8]
```

検査の被演算子は即値になりましたが、`load8` の番地は `%37` のままで、その定義 `%37 = 0` も残って
います。実行すると `Runtime error 204` で止まります（`--interp` でも `--run` でも同じです）。

番地の temp が `Copy` ではなく**φ**で定義されていることもあります。`if k = 0 then p := nil else p := nil`
の後の `p` は、引数が両方 0 の φ です。この φ も別名（`%38 → 0`）になりますが、そのまま消すと番地
`%38` の定義がなくなります。そこで `kept` に入った φ は消さずに、そのブロックの先頭の
`%38 = 0` という `Copy` に置き換えます（`examples/phibase.pas` が回帰テストです）。

---

## 3. 支配木に沿った値番号付け — `dvnt`

Briggs, Cooper, Simpson の *Value Numbering*（SPE 1997）の、支配木を使う版（DVNT）です。

支配木を前順に辿りながら、`(演算子, 被演算子, 被演算子)` から「それを最初に計算した temp」への
表を持ちます。ある命令のキーが表にあれば、同じ値はもう計算されていて、その定義は今の位置を
支配しています（表に入っているのは祖先のブロックの命令だけだからです）。だからその命令は
`Copy(dst, 先の temp)` に置き換えてよく、後のコピー伝播が使用を付け替えます。

```python
def _vn_key(q: Q.Quad) -> _Key | None:
    """What q computes, as a hashable key; None if it is not numbered."""
    match q:
        case Q.Bin(op=op, a=a, b=b):
            x, y = _k(a), _k(b)
            if op in COMMUTATIVE and repr(x) > repr(y):
                x, y = y, x
            return ("bin", op, x, y)
        case Q.Addr(sym=s):
            return ("addr", s)
        case Q.FrameAddr(slot=s, base=b):
            return ("frame", s, b)
    return None
```

`dvnt` は支配木を前順に辿り、ブロックごとに `_number_block` を呼びます。これがキーを表で引き、
あれば `Copy` に置き換えます。

- 表は**有効範囲付き**です。ブロックを出るときに、そのブロックで足したキーを消します
  （[4 章](04-ssa.md)の改名と同じ、出る印を積む走査です）。兄弟のブロックで計算した値は使えません。
  それはどちらの道を通ったかで存在しないかもしれない値だからです。
- **可換な演算子**（`+ * and or xor = <>`）は被演算子を並べ替えてからキーにします。`i + j` と `j + i`
  は同じキーです。
- SSA では temp の名前がそのまま値の番号です。被演算子が同じ temp なら同じ値で、改名の後に
  書き換えられる心配がありません。
- **`Check` も番号付けします。** 同じ検査に支配されている検査は、そこに着いた時点で一度成り立って
  いるので、失敗しえません。消します。

### 例

```pascal
{$R+}
var t: array[0..9] of Integer;

function H(i, j: Integer): Integer;
begin
  H := (i + j) * t[i] + t[i] * (j + i)
end;
```

DVNT だけの働きを見るため、`-O` のスカラー最適化に後から足した 3 つのパス（読み出しの値番号付け、
定数の乗除算、0 除算検査の除去。[21 章 §10〜§12](21-backopt.md)）と組み替え（[26 章 §1](26-gvn.md)）を
`--skip` で外して出しました（§6）。今の `-O` では DVNT の代わりに 26 章の GVN が走りますが、この例の出力は
DVNT のものとバイト単位で同じです。

```
$ python3 -m sable vn.pas --skip reassoc,loadvn,divconst,divchecks --dump ssa,opt
==== ssa ====                                ==== opt ====
function P.H(%32, %33)                       function P.H(%32, %33)
B0:                                          B0:
    %48 = 0                                      %49 = %32 + %33
    %49 = %32 + %33                              %50 = addr G.t
    %50 = addr G.t                               check201 %32 <=u 9
    check201 %32 <=u 9                           %51 = %32 shl 3
    %51 = %32 shl 3                              %52 = %50 + %51
    %52 = %50 + %51                              %53 = load8 [%52 + 0]
    %53 = load8 [%52 + 0]                        %54 = %49 * %53
    %54 = %49 * %53                              %58 = load8 [%52 + 0]
    %55 = addr G.t                               %60 = %58 * %49
    check201 %32 <=u 9                           %61 = %54 + %60
    %56 = %32 shl 3                              jump B1
    %57 = %55 + %56
    %58 = load8 [%57 + 0]
    %59 = %33 + %32
    %60 = %58 * %59
    %61 = %54 + %60
    %62 = %61
    jump B1
```

2 回目の `addr G.t`、範囲検査、シフト、番地の加算が消え、`j + i` は `i + j` の `%49` になりました。
ところが `load8` は 2 回残っています。**DVNT はメモリからの読み出しを番号付けしません。** 2 つの `Load` の
間に `Store` や `Call` があれば値が変わりうるので、同じ番地でも同じ値とは言えません。間に何も
ないことを確かめるにはメモリの依存の解析が要ります。`Load` の結果が別の temp なので、`%54` と `%60` も
同じ値と分かりません。その解析をするのが、後で足した読み出しの値番号付け `loadvn`（21 章 §10）です。
今の `--dump=opt` では 2 つ目の `load8` が `%53` の写しになり、最後は `%61 = %54 + %54` になります。

### 分岐の条件は使わない

`examples/gcd.pas` の `Gcd` の、DVNT までの形です（上と同じく 21 章 §10〜§12 のパスを外しました）。

```
B2:
    %39 = φ(B3: %40, B6: %32)
    %40 = φ(B3: %42, B6: %33)
    if %40 != 0 goto B3 else B4
B3:
    check200 %40 != 0
    %42 = %39 rem %40
    jump B2
```

`B3` は `%40 != 0` が成り立ったときにしか来ないので、`check200 %40 != 0` は失敗しえません。しかし
DVNT が消すのは「同じ `Check` に支配された `Check`」だけで、**分岐の条件から分かる事実**は使いません。
DVNT はこの検査を消せません。今は、分岐の条件を見る `divchecks`（[21 章 §12](21-backopt.md)）が消すので、
`--dump=opt` の `B3` は `%42 = %39 rem %40` と `jump B2` だけです。

### 値番号付けが損になるとき

同じ値を 1 度しか計算しないのはいつも得、とは限りません。`examples/hanoi.pas` の `Move` は
`Move(n - 1, ...)` を 2 回呼びます。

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

DVNT は 2 つの `n - 1` を 1 つにします（`--dump=opt` では `%44 = %32 - 1` を両方の呼び出しが使います）。
すると `n - 1` の値は 1 回目の呼び出しをまたいで生きていなければならず、呼び出しで壊れない
callee-saved レジスタが 1 つ余計に要ります。

```
-O0                                  -O
P.Move:                              P.Move:
    ...                                  ...
    sd s1, -48(s0)                       sd s1, -56(s0)
    sd s2, -40(s0)                       sd s2, -48(s0)
    sd s3, -32(s0)                       sd s3, -40(s0)
    sd s4, -24(s0)                       sd s4, -32(s0)
    ...                                  sd s5, -24(s0)      ← n - 1 のための s5
.LP.Move.B3:                             ...
    addi a0, s4, -1                  .LP.Move.B3:
    ...                                  addi s5, s4, -1
    call P.Move                          mv a0, s5
    ...                                  ...
.LP.Move.B7:                             call P.Move
    addi a0, s4, -1                      ...
    ...                              .LP.Move.B7:
                                         mv a0, s5
```

`addi` を 1 回省いた代わりに、`s5` の保存と復元（呼び出しごとに 2 命令）と `mv` が増えました。
§7 で見るとおり、`hanoi` の実行命令数は `-O` で増えています。値番号付けは「計算の回数」だけを見て、
レジスタの圧力や呼び出しをまたぐ費用を見ません。これは多くのコンパイラに共通の弱点で、普通は
再実体化（rematerialization）で補います。Sable が作り直すのは定数と番地だけで（[8 章 §12](08-regalloc.md)）、
この `n - 1` のような計算は作り直しません。

---

## 4. 不要コード除去 — `dce`

印を付けて掃く（mark-sweep）形の、SSA の上の不要コード除去です。

1. **効果のある命令**（`Store`、`Call`、`Check`）と全ての**終端**を生きているとし、その使用を印付ける。
2. 印の付いた temp の定義（SSA なので 1 つ）を生きているとし、その使用を印付ける。ワークリストが
   空になるまで。
3. 印の付いていない、**取り除ける**命令（純粋な命令と `Load`）を消す。

```python
def removable(q: Q.Quad) -> bool:
    """Pure, or a load: neither has an effect if its result is unused."""
    return Q.is_pure(q) or isinstance(q, Q.Load)
```

結果が使われない `Call` は、呼び出しは残して結果の temp だけ外します。両方の行き先が同じになった
分岐は `Jump` にします。

終端を無条件に生きているとしているので、**制御の流れは消しません**。結果を誰も使わないループも、
ループそのものは残ります。

```pascal
  x := 0;
  for i := 1 to 100 do x := x + 1;
  WriteLn('done')
```

```
B2:
    %41 = φ(B4: %45, B6: 1)
    jump B3
B3:
    if %41 == 100 goto B5 else B4
B4:
    %45 = %41 + 1
    jump B2
```

`x` の計算は消えましたが、`i` を数える空のループは 100 回回ります。分岐も消すには制御依存
（逆支配辺境）を使う「積極的な」不要コード除去（Cytron ら 1991 の後半）が要ります。それが §8 の `adce` で、
`dce` の後に走り、このループを消します（上の形は `--skip adce` で見られます）。

---

## 5. 番地の畳み込み — `addrfold`

`t := b + c`（`c` は即値）の直後に `[t + o]` を読み書きするなら、それは `[b + (c + o)]` です。
RISC-V の `ld`/`sd` は 12 ビットの符号付きオフセットを持つので、和が `-2048..2047` に収まれば加算を
1 つ省けます。`addrfold` はこの置き換えをし、使われなくなった加算は最後の `dce` が消します。

`optimize` の最後に 1 度だけ走ります。番地の計算を値番号付けやループ最適化から見えなくしないためです
（畳んでしまうと、強さの低減が見るべき `b + c` が消えてしまいます）。

もっとも、手元の例でこれが効くのは 1 か所だけでした。`examples/` の全ての関数にかけて、書き換わった
命令を数えた結果です。

```
examples/errors.pas sable_main store8 [%58 + 0] = 0 => store8 [%47 + 40] = 0
```

`a[6] := 0` の番地 `a + (6 - 1) * 8` を SCCP が `%47 + 40` まで畳み、それを `addrfold` が `store8` に
畳みました。ほかで効かないのは、定数のオフセットの多くを下降が最初から `place` で畳んでいるから
です（[3 章](03-quad.md)の `store1 [%36 + -2]`）。

---

## 6. 不動点まで繰り返す

`SCALAR` は 5 つのパスを、どれも何も変えなくなるまで（最大 10 回）繰り返します。パスが互いに機会を
作り合うからです。SCCP が畳んだ定数がコピーになり、コピー伝播が別名を消して値番号付けが同じ式を
見つけ、それがまたコピーになり、不要コード除去が使われなくなった定義を消し、すると φ の引数が
揃ってコピーになり……という具合です。

全ての例の全ての関数（30 個）で、`SCALAR` が何回回ったかを数えました（何も変わらなかったことを
確かめる最後の 1 回を含みます）。

| 回数 | 1 回目の `SCALAR` | ループ最適化の後の `SCALAR` |
|---|---|---|
| 1 | 2 | 25 |
| 2 | 25 | 4 |
| 3 | 1 | 1 |
| 4 | 2 | 0 |

ほとんどは 1 回で落ち着き、確認の 1 回で止まります。4 回かかったのは `matrix` の主プログラムと
`quicksort` の `Sort` でした。

### 6.1 パスとパイプライン — `passes.py`

`-O` のパスは、全部で 31 あります（この章の 6 つ（`dvnt` は並びから外れ、26 章の `gvn` が代わりに走ります）、
ループの 4 つ、19 章・21 章・23 章・24 章・26 章のものなど）。
それぞれを手で呼ぶ代わりに、パスを 1 つの形で書き、並びをデータにしてあります（`passes.py`）。

```python
@dataclass(frozen=True, slots=True)
class Pass[C]:
    name: str                       # --skip と --list-passes の名前
    level: Level                    # 何の上で働くか
    doc: str                        # 1 行の説明
    run: Callable[[C], Report]      # 走らせる関数
    stats: tuple[str, ...] = ()     # --stats に報告する数の名前（飛ばしたときは 0）
```

`level` はパスの働く IR の段で、コンパイラがそこに着く順に `module`（モジュール全体、SSA の前）、
`quad`（SSA でない 1 つの手続き：SSA の前か、SSA から出た後）、`ssa`、`loops`（ループの森）、
`select`（命令選択と emit の選ぶこと）、`code`（割り付けた命令）の 6 つです。`run` は段ごとの
文脈（`ssa` なら `Q.Function`、`loops` ならループの森を持つ `Loops`、`code` なら命令と色を持つ `Code`）
を受け取り、報告を返します。報告は、何かを変えたか（`bool`）か、`--stats` の数（`{"licm": 3}`）か、
モジュールのパスなら手続きごとの数（`ByRoutine`）です。

並びの 1 段（`Step`）は、パス 1 つか、`Fixpoint(rounds, passes)`（どれかが何かを変える間、`rounds` 回まで
繰り返す。この §6 の繰り返しそのもの）か、`Nest`（ループの森のように、パスのために作る構造と、その上の
パスの並び。[6 章](06-loops.md)）です。`pipeline.py` は段ごとの並びを持ち、`compiler.py` はコンパイラが
その段に着いたところで、`Runner` に並びを走らせます。

```python
MODULE: list[Step[Q.Module]] = [INPLACE, TIDY, TAILREC, SINCOS, INLINE]
BEFORE_SSA: list[Step[Routine]] = [PROMOTE]
SSA: list[Step[Q.Function]] = [SCALAR, LOOPS, SCALAR, ADDRFOLD, DCE]
OUT_OF_SSA: list[Step[Routine]] = [MERGE, WRAP]
SELECTION: list[Step[Choices]] = [NEAR, ROTATE, HOIST, LIGHT]
AFTER_ALLOCATION: list[Step[Code]] = [PEEPHOLE, SCHED]
```

`Runner` は 3 つのことを引き受けます。

- **`--skip`**：名前を挙げたパスを走らせません（`python3 -m sable prog.pas --skip licm,sched`）。数は 0 と
  報告するので、`--stats` の行の形は変わりません。`Nest` の名前（`loops`）を挙げれば、中のパスごと飛ばします。
- **`--stats`**：パスの報告した数を、走った順に集めます。手続きの行の数の並びは、パスの並びの順です。
- **パスの後の呼び出し**（`after`）：パスごとに、飛ばしても呼びます。`compiler.py` はこれで、覗き穴と
  スケジューリングの後のダンプ（`peep`・`sched`）を書きます。環境変数 `SABLE_CHECK_PASSES` があれば、
  SSA の上のパスの後ごとに、手続きがまだ厳格な SSA か（`ssa/build.py` の `check_ssa`）を確かめ、崩れていれば
  どのパスの後かを言って止まります。新しいパスを書くときに使います。

`python3 -m sable --list-passes` は、全てのパスを走る順に、名前・段・説明で並べます。

```
$ python3 -m sable --list-passes
inplace     module  strings and sets updated in place (ch. 21 §6)
tidy        module  jumps to empty blocks bypassed, unreachable blocks removed (ch. 3 §12)
tailrec     module  tail recursion made a loop (ch. 21 §5)
...
sccp        ssa     sparse conditional constant propagation (ch. 5 §1)
...
loops       ssa     the loop forest with preheaders, for the loop passes (ch. 6 §1-§3)
licm        loops   loop-invariant code motion (ch. 6 §4)
...
sched       code    instruction scheduling (ch. 21 §18)
```

**パスを足すには**、モジュールにパスの関数を書き、`pipeline.py` に 1 行で名前・段・説明・関数を与え、
並びのどこかに置きます。たとえば [26 章](26-gvn.md)の、SSA の上の、何かを変えたかを返す
`gvn(f: Q.Function) -> bool` は、こう足しました（DVNT の場所に）。

```python
GVN = Pass("gvn", S, "optimistic global value numbering, through φ (ch. 26 §2)", gvn)
SCALAR = Fixpoint(10, (SCCP, COPYPROP, REASSOC, GVN, LOADVN, ...))
```

で、`--skip gvn`、`--list-passes`、`SABLE_CHECK_PASSES` がそのまま効きます。数を `--stats` に出すなら
`run` が `{"gvn": n}` を返し、`stats=("gvn",)` と宣言します（`--stats` の行に新しい数が増えるので、
比べる試験の期待も変わります）。

OCaml 版（`SableOCaml/lib/back/passes.ml`・`pipeline.ml`）と Lean 版（`lean/SableC/Opt/Passes.lean`、
`Opt/Pipeline.lean`）も同じ形です。パスは名前・段・説明・数の名前の記録と関数で、並びは
`Pass`・`Fixpoint`・`Nest` の 3 通りの段のリストです。OCaml の `run` は文脈を書き換え、Lean の `run` は
新しい文脈を返します。パスの名前は 3 つの言語で同じで、`--list-passes` の表も同じです（`lean/tests/sablec_opt.sh`
と `SableOCaml/test/identity/driver.sh` が比べます）。パスを足すときは、3 つの並びの同じ場所に足します。

---

## 7. 効果を測る

最適化がどれだけ仕事を減らすかを、2 つの方法で測りました。

**解釈実行の命令数**（[3 章](03-quad.md)の `steps`）。下降の直後（`tidy` だけ）、`SCALAR` だけ、
`optimize` の全部、の 3 通りで、いずれも SSA から出た後の Quad を `quadinterp.run` で実行しました。
ただし、SSA から出るとコピーと臨界辺のブロックの `jump` が増えます。どちらも機械語では
[レジスタ割り付けの融合](08-regalloc.md)と[ブロックの並べ方](07-select.md)で大半が消えるので、
`Copy` と `Jump` を除いた数（「実質」）も数えました。

**機械語の実行命令数**。`--run` で作った実行ファイルを `qemu-riscv64 -one-insn-per-tb -d exec,nochain`
で走らせ、実行された命令を数えました。ランタイムライブラリ（`write_int` など）と起動の命令も含みます。
`-O0` と `-O` で、レジスタ割り付けはどちらも反復レジスタ融合です。

| 例 | 解釈 下降直後 | scalar のみ | 全部 | 実質 下降直後 → 全部 | 機械語 `-O0` → `-O` |
|---|---|---|---|---|---|
| ackermann | 108850 | 95257 | 95258 | 68008 → 68003 | 288655 → 254554 |
| cases | 1270 | 1225 | 1224 | 964 → 913 | 7114 → 7302 |
| gcd | 1531 | 1290 | 1293 | 705 → 705 | 2277 → 2035 |
| hanoi | 480 | 448 | 448 | 445 → 413 | 3712 → 3870 |
| list | 371 | 321 | 324 | 228 → 214 | 2246 → 2212 |
| matrix | 2821 | 2371 | 1635 | 2397 → 1201 | 5706 → 3864 |
| queens | 1079418 | 906026 | 905650 | 865507 → 690621 | 1149177 → 966503 |
| quicksort | 3060 | 2429 | 2391 | 2494 → 1823 | 7035 → 5967 |
| ranges | 2418 | 2344 | 1838 | 1872 → 1148 | 4327 → 2999 |
| sieve | 34875 | 37068 | 36072 | 24627 → 20176 | 45601 → 38739 |
| swap | 266 | 236 | 238 | 112 → 107 | 3273 → 3249 |
| words | 1723 | 1662 | 1572 | 1444 → 1010 | 10559 → 10217 |

（どの組み合わせでも出力は `examples/*.out` と一致しました。解釈の数字はコミット `e3a1297` の時点のもので、
機械語の数字は後で測り直したもの（[8 章 §9](08-regalloc.md) と同じ）です。）

読み取れることを挙げます。

- **ループのある例ほど効きます。** `matrix` は実質で半分（2397 → 1201）、機械語で 3 分の 2
  （5706 → 3864）になりました。その大半は「scalar のみ」と「全部」の差、つまり
  [ループ最適化](06-loops.md)です。範囲検査の除去と不変式の移動が効いています。
- **`sieve` は解釈の命令数が増えています**（34875 → 36072）。内訳を見ると、`Copy` が 4628 から 8446 に、
  `Jump` が 5620 から 7450 に増え、それ以外は 24627 から 20176 に減っています。増えたのは SSA を出る
  ときのコピー（`count` の φ、[4 章](04-ssa.md)の `B40` など）と、臨界辺と前ヘッダのブロックの
  `jump` です。機械語ではそれらが消え、45601 → 38739 と減っています。解釈の命令数は
  「機械がする仕事」の近似としては粗い、ということです。
- **`gcd` と `ackermann` は実質がほぼ変わりません。** もともと temp だけで書かれた小さな関数で、
  消すものがコピーくらいしかないからです。それでも機械語では 1 割ほど減っています。実質の命令が
  同じなので、差はコピー（`mv`）とジャンプの側にあります。
- **`hanoi` と `cases` は機械語で増えました。** `hanoi` の理由は §3 で見た、値番号付けが呼び出しを
  またぐ値を作ったことです。`cases` では、`--stats` によると割り付けで溢れた temp が `-O0` の 2 個から
  `-O` の 5 個に増えていました。最適化は temp の数を減らしますが、残った値の生存区間を延ばすことが
  あり、それは割り付けの負担になります。

`tests/test_examples.py` の `test_optimisation_reduces_work` は、`matrix` は 0.75 倍未満、`sieve` は
0.99 倍未満、`queens` は 0.9 倍未満になることを確かめています（こちらの基準は `tidy` をかける前の
Quad の命令数で、上の表の「下降直後」より少し多くなります）。

## 8. 積極的な不要コード除去 — `opt/adce.py`

§4 の `dce` は終端を全て生きているとしたので、結果を誰も使わないループも `if` も残りました。逆から
考えるのが**積極的な**（aggressive）不要コード除去（ADCE）です。Cytron, Ferrante, Rosen, Wegman, Zadeck の
*Efficiently Computing Static Single Assignment Form and the Control Dependence Graph*（TOPLAS 1991）の §7.1 に
あり、Cooper と Torczon の *Engineering a Compiler* では §10.2 の `Mark` と `Sweep`、Muchnick では §18.10 です。

**効果のあるものしか生きていない**と仮定して始め、生きていると分かったものから印を広げます。分岐が生きるのは、
生きたものが「その分岐がどちらへ行くか」で走ったり走らなかったりするときだけです。それを言うのが
**制御依存**で、制御依存は**後支配木**から求めます。

### 後支配と制御依存

ブロック Y が X を**後支配する**（post-dominate）とは、X から手続きの終わりまでの全ての道が Y を通ることです。
支配（[4 章](04-ssa.md)）の向きを逆にしたもので、CFG の辺を全て逆に向け、仮の出口 `EXIT` を入口にして
支配木を作れば、それが後支配木です。`EXIT` からは、`ret` で終わる全てのブロックへ辺を引きます。

```python
    rsuccs = {EXIT: rets + stuck} | preds
    rpreds: dict[int, list[int]] = {EXIT: []} | {b: list(succs[b]) for b in rpo}
    for b in rets + stuck:
        rpreds[b].append(EXIT)
    rrpo = _reverse_postorder(EXIT, rsuccs)
    ipdom = immediate_dominators(rrpo, rpreds, EXIT)
    rdf = dominance_frontiers(rrpo, rpreds, ipdom, EXIT)
```

支配木を作る Cooper・Harvey・Kennedy の反復（`ssa/dom.py` の `immediate_dominators`）も支配辺境も、どんな
グラフにもそのまま使えるので、逆にしたグラフを渡すだけです。`stuck` は `ret` に届かないブロック
（出口のない無限ループ）で、逆にしたグラフで `EXIT` から届くように、これにも `EXIT` から辺を引きます。

Y が X の分岐に**制御依存する**のは、

```
Y が X の後継の 1 つ S を後支配し、かつ Y が X を厳密には後支配しないとき
```

です。X から S へ行けば Y を必ず通り、もう一方へ行けば通らないかもしれない。だから Y が走るかどうかは
X の分岐が決めます。Y が制御依存する X の集まりは、逆にしたグラフでの Y の支配辺境、**逆支配辺境**
RDF(Y) です（Cytron ら §6）。支配辺境の計算（[4 章 §3](04-ssa.md)）を逆にしたグラフにかけたものが `rdf` です。

### 印を付けて掃く

印の広げ方は 3 通りです。

```
初め：  効果のある命令（store・call・check）と全ての ret が生きている
命令 i が生きた  →  i の使う temp の定義が生きる。i のブロックは「役に立つ」
ブロック B が役に立つ  →  RDF(B) の全てのブロックの分岐が生きる
φ が生きた  →  値の来る前任のブロックが全て役に立つ
```

最後の行は SSA ならではです。φ の値は、制御がどの前任から来たかで決まります。だから前任ごとに
「そこを通るかどうか」を決める分岐も生かさなければなりません。前任を役に立つとすれば、その RDF の分岐が
生きます。

```python
    while temps or blocks:
        while temps:
            t = temps.pop()
            if t not in defs:
                continue                        # a parameter or the static link
            b, q = defs[t]
            use(q)
            make_useful(b)
            if isinstance(q, Q.Phi):
                for p in q.args:
                    if p in reached:
                        make_useful(p)
        while blocks:
            for c in pd.rdf[blocks.pop()]:
                live_term(c)
```

掃くときは、生きていない φ と取り除ける命令を消し、**生きていない分岐を、いちばん近い役に立つ後支配者への
`jump` にします**。分岐から出る道は、どれもそのブロックに着くまで役に立つものを 1 つも通りません（途中に
役に立つブロックがあれば、それが分岐に制御依存して、分岐が生きていたはずです）。だから間のブロックは
何もしていないも同然で、`jump` にした後で届かなくなり、`remove_unreachable` が消します。着く先に生きた φ が
ないことも同じ理屈で言えます（生きた φ があれば、その前任は全て役に立つので、途中にあってはいけない）。

### 止まらないループを消さない

ここに落とし穴があります。Cytron らの ADCE は、効果のないループを**止まるかどうかに関係なく**消します。

```pascal
n := 1;
while n <> 0 do n := n + 2;     { n は奇数のまま：止まらない }
WriteLn('never')
```

このループには効果がないので、そのままでは分岐が死に、`WriteLn('never')` に飛んでしまいます。止まらない
プログラムが止まって何かを書くのは、意味を変えています（性質に基づく試験は、燃料の尽きるプログラムを
捨てるので、これを見つけられません。[16 章](16-props.md)）。

Sable の規則はこうです。

- **閉路を閉じる辺の元の終端は生きている。** 逆後順で後ろ（か自分）へ戻る辺 `b → s` の元 `b` です。どの閉路も
  そういう辺を 1 本は含みます（逆後順に沿ってずっと進むだけでは元に戻れない）。すると、どの閉路にも生きた
  命令があり、上の「途中は何もしていない」区間には閉路がなくなります。閉路のない区間は必ず抜けるので、
  分岐を飛ばしても、止まらなかったものが止まることはありません。
- **`ret` に届かないブロックの終端も生きている**（出口のないループ）。
- **ただし、回数の決まったループの後ろ向きの辺は除く**（`counted`）。でなければ、どんなループも消せません。

回数の決まったループとは、次を満たす自然なループ（頭 h、[6 章 §1](06-loops.md)）です。

1. h の φ `i` が、どの後ろ向きの辺でも同じ `i' = i + c`（`c + i`、`i - c`）で、**c は奇数の定数**。
2. ループの全てのラッチを支配する（つまり毎回通る）ブロックの分岐が、`i` か `i'` と、ループの中で
   定義されない値 `n`（定数、引数、ループの外の temp）を比べ、成り立てばループの外へ出る。
3. その出る条件 `x R n` が、ある x で成り立つ。`== != <= >= <=u >=u` はいつでも（x = n）、`<` は n が最小の整数で
   なければ、`>` は n が最大でなければ、`<u` は n ≠ 0、`>u` は n ≠ -1 なら成り立ちます。

c が奇数なら、`i` は 2^64 で割った余りの全ての値を、2^64 回以内に 1 度ずつ取ります（奇数は 2^64 と互いに素
だから）。2 の条件は毎回調べられるので、3 の x に `i` が着いたところで必ず出ます。止まるのは確かで、
ただ 2^64 回かかるかもしれない、という保証です。`for` ループは `i == hi` で出るので、いつもこれに当たります。
上の `n := n + 2` は c が偶数なので当たらず、残ります。

条件の 3 が効く例が `while i <= n - 1 do ...` です。出る条件は `i > n - 1` で、n - 1 が最大の整数なら
どの i でも成り立たず、ループは止まりません。Sable はこれを消しません（`n` が定数なら消します）。
`tests/test_adce_dse.py` に、止まらないループが 4 通りと、入れ子の内側だけが止まらない例があり、
-O でも燃料が尽きることを確かめています。

### 例 — `examples/deadcode.pas`

```pascal
function Squares(n: Integer): Integer;
var i, k: Integer;
begin
  k := 0;
  for i := 1 to n do k := k + i * i;
  Squares := n
end;
```

`k` を誰も使わないので、`dce` は `i * i` と `k` の和を消します。それでもループは残ります（左）。ADCE を
加えると、手続きは `ret %32` だけになります（右）。

```
$ python3 -m sable examples/deadcode.pas --skip adce,dse --dump opt      $ python3 -m sable examples/deadcode.pas --dump opt
function P.Squares(%32)                                              function P.Squares(%32)
B0:                                                                  B0:
    if 1 > %32 goto B5 else B6                                           jump B1
B1:                                                                  B1:
    ret %32                                                              ret %32
B2:
    %46 = φ(B4: %51, B6: 1)
    jump B3
B3:
    if %46 == %32 goto B5 else B4
B4:
    %51 = %46 + 1
    jump B2
B5:
    jump B1
B6:
    jump B2
```

左で追うと、生きているのは `ret %32` だけです。B1 は役に立ちますが、B1 は B0 から出る全ての道の上にある
（B0 を後支配する）ので、RDF(B1) は空で、どの分岐も生きません。後ろ向きの辺 `B4 → B2` は、φ `%46` が
`%46 + 1`（c = 1）で、B3（ラッチ B4 を支配する）が `%46 == %32` で B5（ループの外）へ出るので、回数の決まった
ループの辺で、B4 の終端も生かしません。B0 と B3 の分岐は死に、いちばん近い役に立つ後支配者 B1 への `jump` に
なり、B2〜B6 は届かなくなって消えます。

ループが生きていても、中の `if` だけが死ぬこともあります。

```pascal
  for i := 1 to n do
  begin
    s := s + i;
    if i mod 2 = 1 then odd := odd + 1 else odd := odd - 1
  end;
```

`odd` は使われないので、`dce` の後も `i mod 2` の計算（`%56 = %51 - %68` までの 4 命令）と
`if %56 == 1 goto B6 else B8` が残ります。分岐は生きた命令を何も制御していないので、ADCE は B3（2 つの腕が
合流する所）への `jump` にし、`i mod 2` の計算も使う者がなくなって消えます。`s` の和の φ が生きているので、
ループの出口の分岐（B3）は生きたままです。

### この ADCE がしないこと

- **コードを動かさない。** 一部の道でだけ死んでいる計算を、使われる道の上へ沈める（code sinking、部分的に
  死んだコードの除去 PDCE。Knoop, Rüthing, Steffen 1994）はしません。
- **呼び出しはいつも生きている。** 呼ぶ先に効果がないかどうか（純粋か）を調べないので、結果を使わない
  関数の呼び出しは、`dce` と同じく、結果の temp を外すだけで残ります。
- **検査はいつも生きている。** `check201` の入ったループは、検査が失敗しうる限り消えません。失敗しないと
  分かった検査は、先に他のパスが消します（§1、[6 章 §6](06-loops.md)）。
- **回数の決まらないループは残す。** 条件の 3 を満たさない `while i <= n - 1`、`i := i * 2` で進むループ、
  ポインタをたどるループは、効果がなくても残ります。

---

## 9. 死んだ store の除去 — `opt/dse.py`

`dce` も ADCE も、`store` をいつも生きているとします。メモリに書いた値を誰が読むか分からないからです。しかし
読む者を全て知っているメモリもあります。死んだ store の除去（DSE）はそこだけを見て、**書いた値を誰も読まない
store** を消します（Muchnick §18.10、Cooper・Torczon §10.2）。

### 追うメモリ

場所と別名は、読み出しの値番号付け `loadvn` のもの（[21 章 §10](21-backopt.md)、`loads.py` の `locator`）を
そのまま使います。場所は（もの、オフセット、幅）で、ものは大域（`addr G`）、フレームのスロット、正体の
分からないポインタのどれかです。このうち DSE が追うのは 2 つです。

- **自分のフレームのスロット**で、番地が load と store の基底にしか行かないもの（コピーと定数の足し算を
  `locator` がたどる範囲で）。番地が引数・比較・store する値・φ・番地の計算に使われたら、その
  スロットは追いません。手続きが自分のフレームポインタを入れ子の手続きに渡すなら（スロットのない
  `frameaddr`。[19 章](19-promote.md)）、スロットは 1 つも追いません。こうして残ったスロットは、この手続きの
  load のほかに読む者がなく、`ret` の後は誰も読みません。
- **大域**の定数のオフセット。呼び出しは大域のどれでも読みうるし、ポインタ越しの load（`var` 引数、ポインタ）も
  読みうるし、`ret` の後は呼んだ側が読みえます。

### データフロー方程式

各点で、追うバイトのうち**死んでいる**ものの集合を求めます。そこから先、どの道でも、読まれる前にもう一度書かれる
か、（自分のスロットなら）読まれないまま `ret` に着くバイトです。どの道でも成り立たなければならないので、合流
では積を取る must の問題で、後ろ向きに解きます。

```
out[b] = ∩ in[s]      （b の全ての後継 s。b が ret で終わるなら、自分のスロットの全てのバイト）
in[b]  = b の命令を後ろから順に、out[b] に当てたもの

store [w]         死 ∪= w のバイト           （追う場所のとき）
v = load [r]      死 −= r と重なりうるバイト （r が自分のスロットか大域なら、その重なる所。
                                              ポインタなら大域の全て。オフセットが範囲外なら全て）
call              死 −= 大域の全てのバイト
```

ポインタ越しの store は何も死なせません（どこを書いたか、確かには分からない）。初めは全てのブロックで「全てが
死んでいる」とし、変わらなくなるまで回ります（最大の不動点。止まらないループの中で書くだけで誰も読まない
バイトは、死んだままになります）。最後に、直後で書くバイトが全て死んでいる store を消します。バイトの集合は
Python の int のビットで持ちます（Lean も自然数のビット、OCaml は整数の集合）。

### 例

`deadcode.pas` の `Reset` は、大域 `total` に 2 度書きます。間の `calls := calls + 1` は `calls` を読み書きしますが、
`total` とは別の大域なので重なりません。

```
--skip adce,dse                           -O
function P.Reset()                        function P.Reset()
B0:                                       B0:
    %38 = addr G.total                        %38 = addr G.total
    store8 [%38 + 0] = -1                     %39 = addr G.calls
    %39 = addr G.calls                        %40 = load8 [%39 + 0]
    %40 = load8 [%39 + 0]                     %41 = %40 + 1
    %41 = %40 + 1                             store8 [%39 + 0] = %41
    store8 [%39 + 0] = %41                    store8 [%38 + 0] = 0
    store8 [%38 + 0] = 0                      jump B1
    jump B1
```

`Span` は局所のレコード `p`（スロット 1、16 バイト）を使います。

```pascal
  p.lo := 0;
  p.hi := n;
  p.lo := n div 2;
  for i := 1 to 3 do p.lo := p.lo + i;
  Span := p.hi - p.lo
```

```
--skip adce,dse                           -O
B0:                                       B0:
    %50 = frameaddr fp slot1                  %50 = frameaddr fp slot1
    store8 [%50 + 0] = 0                      %71 = %32 shr 63
    store8 [%50 + 8] = 0                      %72 = %32 + %71
    store8 [%50 + 0] = 0                      %55 = %72 sar 1
    store8 [%50 + 8] = %32                    store8 [%50 + 0] = %55
    %71 = %32 shr 63                          jump B6
    %72 = %32 + %71                       ...
    %55 = %72 sar 1                       B2:
    store8 [%50 + 0] = %55                    %58 = φ(B4: %63, B6: 1)
    jump B6                                   %60 = load8 [%50 + 0]
...                                           %61 = %60 + %58
B2:                                           store8 [%50 + 0] = %61
    %58 = φ(B4: %63, B6: 1)                   jump B3
    %60 = load8 [%50 + 0]
    %61 = %60 + %58
    store8 [%50 + 0] = %61
    jump B3
```

初めの 2 つは局所変数のゼロ初期化です。`p.lo` の 3 つの store のうち、前の 2 つは読まれる前に上書きされます。
`p.hi := n` は、`loadvn` が `p.hi` の読み出しを `%32` に置き換えたので、もう誰も読みません（`ret` で死にます）。
残るのは、ループが読む `n div 2` と、次の回が読むループの中の store です。ループの中の store も、最後の回のものは
`ret` で死にますが、同じ store が前の回では読まれるので消せません。`deadslots`（[23 章 §6](23-real.md)）は
「1 度も読まれないスロット」の store しか消せないので、ここでは何もできませんでした。

### この DSE がしないこと

- **番地が逃げるスロットは追わない。** `var` 引数に渡したレコードや、添字が変数の配列（番地の計算に使われる）の
  store は、最後に書いたものも残ります。
- **呼び出しをまたぐ大域は追わない。** 呼ぶ先がその大域を読まないと分かっていても、呼び出しは全ての大域を読む
  とします（手続きをまたぐ解析はしません）。主プログラムの最後の `ret` でも、大域は生きているとします。
- **部分的に死んだ store は動かさない。** 一部の道でだけ上書きされる store を、読まれる道へ沈めることはしません。

### 効果を測る

[20 章](20-bench.md)の 11 本のベンチマークを、`--skip adce,dse` と既定の `-O` で比べました（RISC-V、小さい入力、
実行した命令の数）。

| プログラム | `--skip adce,dse` | `-O` | 差 |
|---|---|---|---|
| sieve | 3032930 | 3032930 | 0 |
| matmul | 984903 | 984903 | 0 |
| sort | 2573200 | 2573200 | 0 |
| fib | 1165477 | 1165477 | 0 |
| queens | 1001680 | 1001680 | 0 |
| nbody | 2155826 | 2155826 | 0 |
| words | 208053 | 208053 | 0 |
| sets | 670232 | 670232 | 0 |
| nested | 1095997 | 1095997 | 0 |
| calls | 1046710 | 1046710 | 0 |
| aobench | 1181929 | 1180417 | −1512（−0.13%） |

10 本は 1 命令も変わりませんでした。手で書いた、出力を全部使うプログラムには、死んだループも死んだ store も
ほとんどないということです。`aobench` だけは、レコードの一時領域のゼロ初期化と、すぐ上書きされる成分の store が
消え、それで `loadvn` が読み出しを 2 つ値に置き換えられるようになりました（消えた store が、ポインタ越しの
読み出しと重なりうるとされていたからです）。

`examples/` と `bench/programs/` の全ての手続き（ユニットを使うものを除く）で数えると、SSA の上のパスを終えた
後の分岐は 3652 から 3646 に、store は 3142 から 3068 に減りました。分岐の 6 つのうち 5 つは `deadcode.pas` の
ものです。store では、`SysReal`（実数のユニット）の `Format` が `NaN` を 1 文字ずつ書く所で、展開した `Put` が
長さの大域 `blen` に 1、2、3 と続けて書く、前の 2 つが消えます（実数を使う例は、どれもこの 2 つを数えています）。
ほかは `inline.pas`・`manyargs.pas` で展開した手続きが `var` 引数越しに書いて、すぐ上書きする大域と、レコードの
一時領域のゼロ初期化でした。どちらのパスも、効くのは展開や他のパスが後に残したものを片付ける所です。
コンパイルの時間は、測れるほどには変わりませんでした（`aobench.pas` で 3 回の最良が 0.78 秒と 0.69 秒、
ゆらぎの方が大きい）。

---

## まとめ

- SCCP は値の束と「実行されうる辺」を同時に楽観的に解き、取られない分岐に守られた定数まで見つけます。
  必ず成り立つ検査は消し、必ず失敗する検査は残します。
- コピー伝播は SSA のコピーと自明な φ を消します。ただし `Load`/`Store` の番地は temp のまま残します。
- 値番号付けは支配木に沿った有効範囲付きの表で、可換性と重複した検査も扱います。メモリの読み出しと
  分岐の条件は使いません。φ を通る等しさは見えず、`-O` ではそれも見つける [26 章](26-gvn.md)の GVN が
  代わりに走ります。
- 不要コード除去は効果のある命令と終端から印を付けます。制御の流れは消しません。
- 積極的な不要コード除去は効果のある命令だけから印を付け、後支配木の逆支配辺境（制御依存）で分岐を生かします。
  止まらないかもしれないループは、閉路を閉じる辺の終端を生かして残し、回数の決まったループだけを消します。
- 死んだ store の除去は、番地の逃げない自分のスロットと大域だけを、後ろ向きの must の問題で調べます。
  ベンチマークでは `aobench` の 0.13% のほか、効果はありませんでした。
- 番地の畳み込みは最後に 1 度だけで、手元の例ではほとんど効きません。
- ループのない例では効果は小さく、値番号付けが機械語を悪くする例もあります。

| 場所 | 中身 |
|---|---|
| `opt/sccp.py` `SCCP.run`・`visit` | 2 つのワークリストと評価 |
| `opt/sccp.py` `SCCP.rewrite` | 定数・分岐・検査・到達しないブロック |
| `opt/simple.py` `copyprop` | コピー伝播と `kept` |
| `opt/simple.py` `dvnt` | 支配木に沿った値番号付け |
| `opt/simple.py` `dce`・`removable` | 不要コード除去 |
| `opt/simple.py` `addrfold` | 番地の畳み込み |
| `opt/adce.py` `postdominators`・`mark`・`sweep` | 後支配木と逆支配辺境、印付けと分岐の付け替え |
| `opt/adce.py` `cycle_anchors`・`counted` | 止まらないかもしれない閉路と、回数の決まったループ |
| `opt/dse.py` `own_slots`・`_transfer`・`_solve` | 追うメモリ、死んだバイトの方程式 |
| `passes.py` `Pass`・`Fixpoint`・`Nest`・`Runner` | パスとは何か、並びの走らせ方、`--skip` |
| `pipeline.py` `SCALAR`・`SSA`・`optimize` | パスの順序と不動点 |

---

[← 4. SSA](04-ssa.md) ／ [目次](index.md) ／ [6. ループ最適化 →](06-loops.md)
