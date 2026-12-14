# 14. ユニット — ソースを分ける

ここまでの Sable は、1 本のプログラムを 1 つのファイルに書き、1 つのアセンブリにしていました。この章は
Turbo Pascal の**ユニット**を足した話です。プログラムを複数のファイルに分け、ファイルごとに別の
アセンブリ（別のオブジェクト）にして、最後にリンクします。仕様は[付録 B](B-units-dynlink.md) の §1 で、
この章はその実装の説明です（§2 の動的リンクは扱いません）。

| ファイル | 足したもの |
|---|---|
| `lexer.py`・`parser.py`・`ast.py` | 予約語 `unit`・`interface`・`implementation`、`A.Unit`、`uses` 節、`U.T` の型名 |
| `semant.py` | `UnitSym`、uses の有効範囲、修飾名 `U.x`、interface と implementation の 2 段の検査 |
| `lower.py`・`emit.py` | `U$` で始まるラベル、`U$.init` と `U$.inited`、`.globl` |
| `driver.py` | ユニットを探して 1 回だけ読む `Units`、`front_file`、解釈実行用の `merge` |
| `compiler.py`・`__main__.py` | `compile_program`、`link_units`、`-c`、`-I` |

例題は `examples/units/` にあります。5 本のプログラムと 10 個のユニットで、同じプログラムを 1 つの
ファイルに展開した版が `examples/units/flat/` にあります。

---

## 1. 使い方

```pascal
unit IntStack;

interface

const Capacity = 16;
type
  Stack = record
    items: array[1..Capacity] of Integer;
    top: 0..Capacity
  end;

procedure Clear(var s: Stack);
procedure Push(var s: Stack; x: Integer);
function  Pop(var s: Stack): Integer;
...
implementation

{$R+}

procedure Push(var s: Stack; x: Integer);
begin
  s.top := s.top + 1;
  s.items[s.top] := x
end;
...
end.
```

```pascal
program Adt;
uses IntStack, IntQueue;
var
  s: Stack;
...
```

プログラムをコンパイルすると、使うユニットも（間接に使うものも）全てコンパイルされ、ユニットごとの
`.s` がプログラムの `.s` の隣に書かれます。`--run` と `--exe` は、それぞれを別にアセンブルしてから
静的にリンクします。

```
$ python3 -m sable adt.pas --run < adt.in
(a[b]{c}): balanced
((]: not balanced
{[()()]}: balanced
((): not balanced
depths: 1 2 2 1 2 1 2 3 3 1 2
7
Runtime error 201
$ ls *.s
adt.s  intqueue.s  intstack.s
```

最後の `Runtime error 201` は、空のスタックから `Pop` したのを、ユニットの中の `{$R+}` が捕まえた
ものです。`--interp` も同じものを印字します。

`-c` は 1 つのファイルだけをコンパイルします。ユニットでもプログラムでも、出力はそのファイルの
モジュールだけで、ランタイムは付きません。3 つを別々にコンパイルして、[13 章](13-asm.md)のアセンブラと
リンカでつなぐこともできます。

```
$ python3 -m sable -c intstack.pas
$ python3 -m sable -c intqueue.pas
$ python3 -m sable -c adt.pas
$ python3 -m sable.asm adt.s intstack.s intqueue.s sable/runtime/crt0.s sable/runtime/rt.s -o adt
$ qemu-riscv64 ./adt < adt.in; echo "exit=$?"
...
7
Runtime error 201
exit=201
```

ユニットは、`uses` を書いたソースと同じディレクトリから、次に `-I DIR` で与えた順に探します。

---

## 2. 構文

付録 B の文法をそのまま再帰下降にしました。`Parser.comp_unit` が先頭の語で `program` と `unit` を
分け、`unit` は次の形を読みます。

```
unit        = "unit" ident ";"
              "interface" [ usesClause ] { constDecl | typeDecl | varDecl | heading ";" }
              "implementation" { decl }
              ( "begin" stmtSeq "end" | "end" ) "." .
```

宣言部を読む繰り返しは、プログラムのブロックと共通の `Parser.decls` に括り出し、`headings=True` の
ときは手続きを見出し（`Parser.heading`）だけで読みます。見出しは本体のない `A.Routine` で、
前方宣言（`forward`）と同じ形です。結果は `A.Unit` です。

```python
class Unit:
    pos: Pos
    name: Name
    uses: tuple[Name, ...]          # the interface's uses clause
    iface: tuple[Decl, ...]
    impl: tuple[Decl, ...] | None
    init: Compound | None           # the initialisation part, if any
```

`impl` が `None` になるのは、**interface だけを読んだ**ときです。`parse_comp_unit(text, iface_only=True)`
は `implementation` の語を読んだところで止まります。ユニットを使う側に要るのは interface だけなので
（§1.4）、`-c main.pas` は使うユニットの implementation を構文解析すらしません。implementation に
構文の誤りがあっても、使う側の `-c` は通ります（テスト `test_interface_only_is_parsed_for_a_user`）。

`U.x` という修飾名は、構文解析では普通のフィールド参照 `Field(Name U, x)` です。`U` がユニットか
レコード変数かは、有効範囲を見ないと分からないからです（§3）。`Field` には書いたままの綴り `text` を
足しました（誤りのメッセージに使います）。型の位置だけは構文で決まるので、`type_ref` と `simple_type`
が `U.T` を `TName(T, unit=U)` にし、`^U.T` も読みます。

予約語は 3 つ増えて 41 語になりました。

---

## 3. 名前の解決

### 有効範囲の層

[2 章](02-semant.md)の有効範囲は「組み込み → 主プログラム → 手続き → with」の 4 層でした。`uses A, B` は
組み込みと自分の宣言の間に、**ユニットごとに 1 層**を挟みます（`Checker.use_units`）。

```
組み込み ← A の層 ← B の層 ← 自分の宣言 ← 手続き ← ...
```

各層には、そのユニットの interface が宣言した名前と、ユニット自身の名前（修飾子として使う
`UnitSym`）が入ります。後に書いたユニットの層が内側なので、同じ名前なら後のものが先のものを隠し、
自分の宣言は両方を隠します。`examples/units/qualified.pas` は、Alpha と Beta が同じ名前
（`Name`、`Size`、`Count`、`Value`、`Bump`）を持つ例です。

```pascal
program Qualified;
uses Alpha, Beta;

var
  Count: Integer;                     { hides Alpha.Count and Beta.Count }
  ...
procedure Show;
begin
  WriteLn('unqualified: ', Name, ' ', Size, ' ', Value);
  WriteLn('Alpha: ', Alpha.Name, ' ', Alpha.Size, ' ', Alpha.Value, ' ', Alpha.Count);
  ...
```

```
unqualified: beta 5 202
Alpha: alpha 3 101 1
Beta:  beta 5 202 2
program Count: 7
```

修飾しない `Name` は Beta のもの、`Alpha.Name` は Alpha のものです。

`UnitSym` が持つのは、そのユニットの interface が**自分で宣言した**名前だけです。interface の `uses` で
見えている名前は入りません。だから `uses` は推移しません。Top が Base の `Note` を使いたければ、Left と
Right が Base を使っていても、Top 自身が `uses Base` と書かなければなりません。

```
top.pas:19:3: a statement must be an assignment or a procedure call
top.pas:19:7: 'Note' is not declared
```

（`top.pas` の `uses` から `Base` を消して、`diamond.pas` をコンパイルしたものです。）

### 修飾名 `U.x`

`U.x` の `U` は、その場所で `U` を引いて `UnitSym` が出たときだけユニット名として読みます
（`Checker.unalias`）。そうなら、`x` のための `A.Name` を 1 つ作り、`info.alias` に
「この `Field` はこの `Name` のこと」と書き、その `Name` だけはユニットの名前の表で引きます
（`lookup_name`）。あとは普通の名前と同じ処理です。

```python
def unalias(self, e: A.Expr) -> A.Expr:
    if not isinstance(e, A.Field) or not isinstance(e.base, A.Name):
        return e
    if e in self.info.alias:
        return self.info.alias[e]
    u = self.scope.lookup(e.base.id)
    if not isinstance(u, UnitSym):
        return e
    n = A.Name(e.base.pos, e.name, f"{e.base.text}.{e.text or e.name}")
    self.info.alias[e] = n
    self.qual[n] = u
    return n
```

構文木は書き換えません（[2 章](02-semant.md)の方針のまま）。式の型や定数の値は元の `Field` にも
写しておき、下降（`lower.py`）は `value`・`place`・`is_reg`・`in_` の入口で
`info.alias.get(e, e)` と読み替えるだけです。

`U` が他の名前に隠されていれば、`U.x` はただのフィールド参照です。`qualified.pas` の `Shadowed` は
`Alpha` という名前のレコード変数を宣言するので、その中の `Alpha.Count` はレコードのフィールドです。

```pascal
procedure Shadowed;
type Pair = record Count, Size: Integer end;
var Alpha: Pair;                      { hides the unit Alpha here }
begin
  Alpha.Count := 42;
  Alpha.Size := Beta.Size;
  WriteLn('record Alpha: ', Alpha.Count, ' ', Alpha.Size)
end;
```

下降の結果は、フレームの中のレコードへの読み書きだけになっています（`-O0` の Quad）。

```
function P.Shadowed()
B0:
    %32 = frameaddr fp slot1
    call __rt_memzero(%32, 16)
    %33 = frameaddr fp slot1
    store8 [%33 + 0] = 42
    %34 = frameaddr fp slot1
    store8 [%34 + 8] = 5
    ...
```

ユニットの中から自分の名前で修飾すること（ユニット U の中で `U.x`）はできません。U の名前は U を
使う側の層にしかないからです。

### interface と implementation

ユニットの検査は 2 段です。`Checker.unit_interface` が uses と interface を読み、`UnitSym` を返します。
`Checker.unit_implementation` が、**同じ `Checker` の同じ有効範囲**で implementation と初期化部を
読みます。implementation の宣言は interface と同じ層に入るので、interface の名前をもう一度宣言すれば
`already declared` の誤りです。ただし interface の見出しを持つ手続きの本体は、前方宣言の本体と同じ
扱いで受け付けます。

付録 B は「見出しは interface と字句まで同じ引数・結果型で繰り返す」と決めているので、本体の見出しを
interface のものと比べます（`same_heading`：引数の渡し方、名前、型の名前、結果の型）。違えば
`'P' does not match its heading in the interface` です。本体のない interface の手続きは、最後に
`'Push' is declared in the interface but not implemented` になります。

ユニットの最上位の変数は、`VarSym` を作るときに `escapes=True` にします。他のオブジェクトから番地で
読まれるかもしれないので、主プログラムの変数と違ってレジスタには載せません（§1.5）。

---

## 4. ユニットを探す、1 回だけ読む — `driver.Units`

`Checker` は `uses` の名前を自分では探しません。`Checker(info, load)` の `load` が、`A.Name` を受け取って
`UnitSym` を返す関数です。それを作るのが `driver.Units` で、1 回のコンパイルの間のユニットを全て
持っています。

```python
def load(self, n: A.Name, where: Path) -> UnitSym:
    ids = [u.id for u in self.stack]
    if n.id in ids:
        cycle = self.stack[ids.index(n.id):]
        names = " -> ".join([u.text for u in cycle] + [cycle[0].text])
        raise CompileError([(n.pos, f"circular unit reference: {names}")])
    if n.id in self.loaded:
        return self.loaded[n.id].sym
    ...
```

- **1 回だけ読む**：`loaded` は小文字のユニット名から読み終えたユニットへの表です。2 度目の `uses` は同じ
  `UnitSym` を返します。型は名前で同一なので（`types.py` の型は `eq=False`）、ユニット Geometry の
  `Point` は、プログラムから見ても、Geometry を使う Shapes から見ても、同じ 1 つのオブジェクトです。
  `examples/units/rects.pas` は Geometry の `Point` を Shapes の `MakeRect` に渡し、Shapes の `Rect` の
  中の `Point` を Geometry の `Show` に渡します。
- **循環**：`stack` は interface を読んでいる途中のユニットの列です。A を読む途中で B を読み、B の
  途中でまた A が出たら、`stack` の A から先が循環です。
- **探す場所**：`uses` を書いたファイルのディレクトリ、次に `-I` の順。ファイル名はユニット名の小文字に
  `.pas` を付けたものです。中の名前が違えば `stack.pas declares unit 'Foo', not 'Stack'` です。

誤りの位置は、それが書かれたファイルの中の位置です。`CompileError` に `path` を足し、`Units` は
ユニットのファイルを検査していて起きた誤りにそのファイルの名前を付けます。

```
stack.pas:3:11: 'Push' is declared in the interface but not implemented
b.pas:3:6: circular unit reference: A -> B -> A
q.pas:2:6: unit 'Queue' not found
q.pas:2:6: queue.pas declares unit 'Foo', not 'Queue'
r.pas:4:11: 'Stack.store' is not declared
```

（最後のものは implementation の変数 `store` を外から読もうとしたものです。implementation の名前は
`UnitSym` に入らないので、外からは見えません。）

### 表を分け合う

`Info` の表（`types`・`consts`・`set_ctx` など）は構文木の節点がキーなので、1 回のコンパイルの全ての
ユニットで**同じ辞書を分け合っても**衝突しません（`Info.share`）。分け合う理由は集合の定数です。
Geometry の `const Horizontal = [East, West]` は `ConstSym` の値として構築子の節点そのものを持つので、
プログラムで `d in Horizontal` を下降するとき、Geometry の構文木の節点の `set_ctx` と `consts` を
引きます。手続きの一覧、`main`、`globals`、`exports` はモジュールごとのものです。

---

## 5. 下降 — ラベル、`.globl`、`U$.init`

### ラベル

`RoutineSym` に `unit` の欄を足し、ユニットの中の手続きは全て `unit` に自分のユニットの名前を持ちます。
ラベルはそこから決まります。

| もの | 主プログラム | ユニット `U` | 決めるところ |
|---|---|---|---|
| 最上位のルーチン `R` | `P.R` | `U$R` | `Checker.routine_decl` |
| 入れ子のルーチン | `P.R.Q` | `U$R.Q` | 同上（親のラベル + `.Q`） |
| 大域変数 `x` | `G.x` | `U$x` | `lower.global_label` |
| 型付き定数 | `C.k` / `C.R.k` / `C.R.Q.k` | `U$.C.k` / `U$.C.R.k` / `U$.C.R.Q.k` | 同上 |
| 文字列 | `S.n` | `U$S.n` | `ModuleState.string`（`prefix`） |
| 初期化 | — | `U$.init` | `Checker.unit_interface` |
| 初期化済みの印 | — | `U$.inited` | `lower.lower` |

`global_label` は前と同じく変数の名前を小文字で使います（`G.x` と同じ規則）。手続きのラベルは宣言の
綴りどおりです。だから Base の変数 `Inits` は `Base$inits`、手続き `Note` は `Base$Note` です。

`$` の直後が `.` の名前（`U$.…`）は、コンパイラが作る名前のためにとっておきます。初期化の `U$.init` と
`U$.inited`、型付き定数の `U$.C.…` です。Pascal の識別子は `.` で始まらないので、ルーチンや変数の
ラベル（`U$` の直後が識別子）とはぶつかりません。変数 `init` は `U$init`、最上位の手続き `C` の中の
入れ子の手続き `k` は `U$C.k`、最上位の型付き定数 `k` は `U$.C.k` で、全て別のラベルです。型付き定数の
`.C.` の後は主プログラムと同じく持ち主のルーチンの道筋で、手続き `D` の中の `k` は `U$.C.D.k` です
（テスト `test_no_label_collisions`）。

使う側は、ユニットの記号をそのまま参照します。プログラムが `Stack.Depth` を読めば、その `VarSym` の
持ち主（`owner`）はユニット Stack の初期化ルーチンで、`global_label` は `Stack$depth` を返します。
下降はこれを `Global` の場所として `addr Stack$depth` にするだけで、ユニットのための特別な処理は
要りません。

### `.globl`

`Q.Module` に `exports` を足しました。ユニットの `lower` は、`U$.init`、interface のルーチン、interface の
変数（型付き定数も）のラベルを入れ、`emit_module` はそのラベルの前に `.globl` を書きます。他のラベル
（implementation の変数と手続き、文字列、`U$.inited`、基本ブロックの `.L...`）はオブジェクトに局所です。
Alpha と Beta が同じ綴りの非公開の名前を持っていても衝突しません。

`-c left.pas` の出力（`-O`）：

```
# generated by Sable
    .text
    .globl Left$.init
    .p2align 2
Left$.init:
    addi sp, sp, -16
    sd ra, 8(sp)
    sd s0, 0(sp)
    addi s0, sp, 16
.LLeft$.init.B0:
    la t1, Left$.inited
    lbu t0, 0(t1)
    bne t0, zero, .LLeft$.init.B1
.LLeft$.init.B2:
    li t0, 1
    sb t0, 0(t1)
    call Base$.init
    la t0, Base$inits
    ld t1, 0(t0)
    la t0, Left$seen
    sd t1, 0(t0)
    la a0, Left$S.0
    call Base$Note
.LLeft$.init.B1:
    ld ra, -8(s0)
    mv t6, s0
    ld s0, -16(s0)
    mv sp, t6
    ret
    .globl Left$LeftValue
    ...
    .section .rodata
    .p2align 0
Left$S.0:
    .byte 4, 76, 101, 102, 116
    .bss
    .p2align 3
Left$seen:
    .zero 8
    .p2align 0
Left$.inited:
    .zero 1
```

`Left$seen`（implementation の変数）と `Left$.inited` には `.globl` がありません。`Base$.init`、
`Base$inits`、`Base$Note` はこのオブジェクトでは未定義で、リンカが Base のオブジェクトから解決します。

`examples/units/rects.pas` の 3 つのオブジェクトが公開する記号と、他のオブジェクトに求める記号
（ランタイムの `__rt_*` を除く）は次のとおりです。

```
Rects    globl: sable_main
         refs:  Geometry$.init Geometry$Move Geometry$Show Geometry$moves Geometry$origin
                Shapes$.init Shapes$Area Shapes$Corner Shapes$MakeRect Shapes$Shift Shapes$made
Geometry globl: Geometry$.C.dx Geometry$.C.dy Geometry$.init Geometry$Manhattan Geometry$Move
                Geometry$Show Geometry$moves Geometry$origin
         refs:  (なし)
Shapes   globl: Shapes$.init Shapes$Area Shapes$Corner Shapes$MakeRect Shapes$Shift Shapes$made
         refs:  Geometry$.init Geometry$Move
```

### `U$.init`

ユニットの初期化部は、主プログラムの本体と同じく水準 0 のルーチンとして検査します（ラベル `U$.init`）。
ユニットの最上位の変数はこのルーチンの「局所変数」で、全てメモリにあります。初期化部がなくても、
`U$.init` は空の本体で必ず作ります。

付録 B §1.6 の手順は、`FnLower.init_units` が本体の前に Quad で書きます。`sable_main` でも同じ関数を
呼び、そちらでは印の検査をせずに init を呼ぶだけです。

```python
def init_units(self) -> None:
    if self.info.unit:
        flag = self.tmp()
        self.emit(Q.Addr(flag, f"{self.info.unit}$.inited"))
        done = self.tmp()
        self.emit(Q.Load(done, flag, 0, 1))
        first = self.f.new_block()
        self.cur.term = Q.Branch(Op.NE, done, Imm(0), self.exit.id, first.id)
        self.start(first)
        self.emit(Q.Store(flag, 0, Imm(1), 1))
    for label in self.info.inits:
        self.call(label, [], result=False)
```

`examples/units/diamond.pas`（`-O0`、`--dump=quad`）：

```
function sable_main()
B0:
    call Left$.init()
    call Right$.init()
    call Top$.init()
    call Base$.init()
    %32 = addr S.0
    ...

function Base$.init()
B0:
    %32 = addr Base$.inited
    %33 = load1 [%32 + 0]
    if %33 != 0 goto B1 else B2
B1:
    ret
B2:
    store1 [%32 + 0] = 1
    %34 = addr Base$inits
    %35 = load8 [%34 + 0]
    %36 = %35 + 1
    %37 = addr Base$inits
    store8 [%37 + 0] = %36
    %38 = addr Base$S.0
    call Base$Note(%38)
    jump B1
```

印の検査は普通の分岐なので、SSA と最適化、レジスタ割り付け、Lean の検査をそのまま通ります。

---

## 6. 初期化の順序

`diamond.pas` は、Left と Right が Base を使い、Top が Base・Right・Left を（この順に）使い、プログラムが
`uses Left, Right, Top, Base` と書く例です。各ユニットの初期化部は自分の名前を `Base.Trace` に足し、
Base の初期化部は `Base.Inits` を 1 増やします。

```
init Base
init Left
init Right
init Top
main: Base Left Right Top
Base initialised 1 time(s)
11 11 22
```

`sable_main` は `Left$.init` を呼び、`Left$.init` はまず `Base$.init` を呼ぶので、Base が最初です。
`Right$.init` が呼ぶ `Base$.init` は印を見てすぐ帰ります。Top は Right を Left より先に書いていますが、
Top の番が来たときには 2 つとも済んでいるので、順序は変わりません。各ユニットが「自分の使うものを先に、
1 回だけ」を守るだけで、全体を知る者がいなくても TP と同じ深さ優先の順になります。

---

## 7. 分割コンパイルと、それを動かす

### モジュールの列 — `front_file`

`driver.front_file(path, include, full)` が 1 回のコンパイルの入口です。

1. ファイルを読み、プログラムならその `Checker` で `program` を検査します。途中の `uses` が `Units` を
   通してユニットの interface を（深さ優先で）読みます。
2. `full` なら、読んだユニットの implementation を、読み終えた順に検査します。interface の検査に使った
   `Checker` の続きです。
3. 全てを `lower` して、`Part`（名前、パス、ユニットか、直接使うユニット、`Info`、`Q.Module`）の列を
   返します。先頭がそのファイル自身のもので、ユニットは**それが使うユニットより後**に並びます。

```python
parts = front_file(Path("examples/units/rects.pas"))
[(p.name, p.uses) for p in parts]
# [('Rects', ['Geometry', 'Shapes']), ('Geometry', []), ('Shapes', ['Geometry'])]
```

`compiler.compile_program` は各 `Part` のモジュールを `compile_module` に通します。最適化、`--k`、
レジスタ割り付けの証明書は全てモジュールごとで、何も変わりません。`--cert` と `--verify` は全モジュールの
関数を 1 つの証明書にまとめて Lean の検査器に渡します。

```
$ python3 -m sable rects.pas --verify
sable_main dom ok
...
Geometry$.init dom ok
...
Shapes$Max regalloc ok
certificate accepted
```

### 同じユニットは同じアセンブリになる

`-c stack.pas` は `front_file(path, full=False)` の先頭だけです。ユニットの下降は、そのユニットの
`Info` だけから決まります（文字列の番号もフレームのスロットの番号もモジュールごと）。使うユニットの
interface を読むことは、使う側の記号を増やすだけで、使う側の `Info` を変えません。だから、プログラムと
一緒にコンパイルしても単独でコンパイルしても、ユニットの `.s` は同じです。テスト
`test_unit_alone_compiles_to_the_same_assembly` が、`-O` と `-O0` で全てのユニットについて確かめています。

### 静的リンク

`compiler.link_units` は、各モジュールの `.s`（ランタイム抜き）を別々にアセンブルし、`crt0.s` と `rt.s` の
オブジェクトを足して 1 つの実行形式にします。`--toolchain gnu` では `link_many` が同じことを GNU の
`as` と `ld` でします。

```python
def link_units(programs: list[str]) -> bytes:
    from .asm import assemble, link as link_objects
    return link_objects([assemble(p) for p in programs] + [runtime_object("crt0.s"), runtime_object("rt.s")])
```

### 解釈実行 — `merge`

Quad の解釈実行器は 1 つのモジュールを走らせます。`driver.merge` が複数のモジュールを 1 つにします。
ラベルはもともと衝突しません（ユニットのものは全て `U$` で始まり、主プログラムのものは始まらない）。
衝突するのはフレームのスロットの番号だけです。スロットの番号はモジュールの中で 1 から振るので、2 つめ
以降のモジュールでは、前のモジュールの最大の番号だけずらします（`f.slots` と `FrameAddr.slot`）。

```python
for m in copy.deepcopy(list(modules)):
    top = 0
    for f in m.functions:
        top = max(top, *f.slots, 0)
        if base:
            f.slots = {s + base: v for s, v in f.slots.items()}
            for b in f.blocks.values():
                for q in b.body:
                    if isinstance(q, Q.FrameAddr) and q.slot is not None:
                        q.slot += base
        funcs.append(f)
    data += m.data
    base += top
```

`--interp` と `--emit-quad` は、まとめたモジュールを使います。

---

## 8. テスト — `tests/test_units_split.py`

| テスト | 確かめること |
|---|---|
| `test_interp` | 各例題を、モジュールをまとめて解釈実行し、`.out`（と `.code`）と比べる |
| `test_each_pass_keeps_meaning` | まとめたモジュールに SSA と全ての最適化を通しても、同じ出力 |
| `test_flat_version_prints_the_same` | `flat/` の 1 ファイル版が同じ出力 |
| `test_machine_code` | `-O`・`-O0`・K=9 で、モジュールごとにアセンブルして静的リンクし、qemu で同じ出力。証明書も検査 |
| `test_gnu_toolchain` | GNU as/ld で別々にアセンブルしてリンク |
| `test_command_line` | `--interp` と `--run`、ユニットの `.s` がプログラムの隣に書かれること |
| `test_unit_alone_compiles_to_the_same_assembly` | §7 |
| `test_labels_and_exports` | §1.5 のラベルと `.globl` の集合 |
| `test_init_runs_once_in_written_order` | ダイヤモンドの初期化が 1 回ずつ、決まった順 |
| `test_later_unit_hides_earlier_and_own_names_hide_both` | §1.2 の隠し方 |
| `test_include_directories` | §1.3 の探す順（使う側のディレクトリ、次に `-I`） |
| `test_error_*` | 付録 B の誤りのメッセージ、字句まで同じ |

例題は次の 5 本です。

| 例題 | ユニット | 見どころ |
|---|---|---|
| `adt` | IntStack、IntQueue | 抽象データ型。レコードのスタック（`{$R+}`）と、ヒープの連結リストの待ち行列。入力を読み、最後は実行時エラー 201 |
| `diamond` | Base、Left、Right、Top | ダイヤモンド型の依存。初期化が 1 回ずつ、深さ優先の順 |
| `qualified` | Alpha、Beta | 同じ名前を持つ 2 つのユニット。修飾名、後のユニットが隠すこと、ユニット名を隠す変数 |
| `records` | Geometry | レコード型・列挙型・集合の定数・型付き定数・変数を公開するユニット |
| `rects` | Geometry、Shapes | interface が別のユニットの型を使うユニット |

---

## 9. 付録 B で決まっていなかったこと

最初の付録 B に書いていなかったことは、次のように決め、付録 B にも書き足しました。

- **変数のラベルの綴り**：手続きは宣言の綴り（`Stack$Push`）、変数は `G.x` と同じく小文字
  （`Stack$depth`）です。表の `G.x` → `U$x` をそのまま読みました。
- **interface の型付き定数**も `.globl` にします（型付き定数は初期値のある変数なので、「interface の
  変数」に含めました）。
- **ユニットの中での自分の名前による修飾**（U の中の `U.x`）はできません。
- **ユニットをプログラムのように実行**しようとすると（`sable stack.pas --run`）誤りです。`-c` なしで
  ユニットを渡すと、`-c` と同じに `.s` だけを書きます。
- 付録 B にないメッセージを 4 つ足しました：`'P' does not match its heading in the interface`、
  `unit 'U' used as a value`、`stack.pas is a program, not unit 'Stack'`、そして `uses A, A` の
  `'A' is already declared in this scope`。
- **ラベルの衝突**：最初の付録 B では、最上位の変数 `init` が `U$init` と、手続き `C` の入れ子の手続き `k` と
  最上位の型付き定数 `k` が同じ `U$C.k` とぶつかりました。コンパイラが作る名前を全て `U$.` の下
  （`U$.init`、`U$.inited`、`U$.C.k`）に移して塞ぎ、付録 B もそう改めました。

---

## 10. まとめ

- ユニットは、uses の層、修飾名の読み替え、2 段の検査で、意味解析の中にほぼ閉じています。下降は
  ラベルの頭と `U$.init` の数行が増えただけです。
- 1 回のコンパイルで各ユニットの interface を 1 回だけ読むので、型の同一性はそのまま保たれます。
- ユニットのアセンブリは使う側によらず同じで、`-c` で別々に作ったものをつないでも動きます。

---

[← 13. アセンブラとリンカ](13-asm.md) ／ [目次](index.md) ／ [15. 動的リンク →](15-dynlink.md)
