# 18. 3 つの機械 — `target/`

ここまでの章は、出力先を RISC-V（RV64IM）だけだと思って書いてきました。この章では、同じコンパイラに
**AArch64**（ARMv8-A, Linux）と **x86-64**（Linux）を足します。中間表現も最適化もレジスタ割り付けも
そのままで、変えるのは命令選択から後ろ、つまり「機械の都合」が入ってくる部分だけです。

```
python3 -m sable examples/gcd.pas --target aarch64 --run     # qemu-aarch64 で実行
python3 -m sable examples/gcd.pas --target x86_64 --run      # x86-64 のホストならそのまま実行
python3 -m sable examples/queens.pas --target x86_64 --k 9 --verify
```

| ファイル | 中身 |
|---|---|
| `sable/target/__init__.py` | `Target`：1 つの機械について後段が知るべきことの全部。`get(name)` |
| `sable/target/riscv64.py` | RISC-V。中身は `assem.py`・`select.py`・`emit.py` を指すだけ |
| `sable/target/aarch64.py` | AArch64 のレジスタ、命令選択、フレーム |
| `sable/target/x86_64.py` | x86-64 のレジスタ、命令選択、フレーム |
| `sable/target/common.py` | AArch64 と x86-64 の選択器が共有する骨組み（入口・出口・分岐の並べ方） |
| `sable/runtime/aarch64/`, `x86_64/` | `crt0.s` と `rt.s` を、それぞれの機械に 1 ルーチンずつ移したもの |
| `tests/test_targets.py` | 全ての例を両方の機械の 6 つの構成で走らせる試験と、ランダムなプログラムの性質 |

アセンブルとリンクは、RISC-V と同じく既定で Sable 自身のアセンブラとリンカです（[13 章 §8](13-asm.md)。
`a64.py`、`x64.py`、`twopass.py`）。`--toolchain gnu` にすると GNU の道具を使い、AArch64 は
`aarch64-linux-gnu-as` と `aarch64-linux-gnu-ld`、x86-64 はホストの `as` と `ld` です。できた実行ファイルは、
AArch64 は `qemu-aarch64` で、x86-64 はそのまま動かします。動的リンク（[15 章](15-dynlink.md)）は
RISC-V 専用のままです（ローダ `ld-sable.so` が RISC-V のコードなので）。

---

## 1. 機械を 1 つのクラスにまとめる — `Target`

[7 章](07-select.md)から [9 章](09-emit.md)までのコードは、機械について次のことを知っていました。

- レジスタの名前と番号（`assem.NAMES`、temp 0..31 が物理レジスタ）
- 引数と戻り値のレジスタ、静的リンクの `t2`、呼び出しが壊すレジスタと保つレジスタ
- 色を試す順番と、それを K 本に切る `colours(k)`
- 命令選択（`select.py`）、スピルの `ld`/`sd`（`regalloc/spill.py` の `rewrite` と `naive.py`）
- フレームの作り方（`emit.py`）、ランタイム（`runtime/rt.s`）
- アセンブラ・リンカ・qemu のコマンド（`compiler.py`）

これを 1 つのクラス `Target` の属性とメソッドに集めました。

```python
class Target:
    name: str
    regs: list[str]                 # 32 names; regs[t] for temp t < 32
    zero: int | None                # a register that reads 0, if the machine has one
    fp: int                         # the frame pointer
    args: list[int]                 # argument registers, in order
    ret: int                        # the result register
    link: int                       # the static link, on a call to a nested routine
    temps: list[int]                # caller-saved registers that are not arguments
    callee: list[int]               # callee-saved registers the allocator may use
    naive_scratch: list[int]        # the naive allocator's three registers

    def colours(self, k: int) -> list[int]: ...
    def select(self, f, callee_saved, long_branches=False) -> list[Instr]: ...
    def spill_load(self, r, slot) -> Oper: ...
    def spill_store(self, r, slot) -> Oper: ...
    def emit_function(self, f, code, colour, offsets, globl=False) -> list[str]: ...
    def runtime_source(self, name=None) -> str: ...
    def tools(self) -> tuple[str, str, list[str]]: ...     # as, ld, how to run
```

呼び出しが壊すレジスタ（`caller`）、色を試す順番（`allocatable`）、`colours(k)` は機械によらず
同じ形で書けたので、基底クラスに 1 度だけ書いてあります。

```python
@property
def allocatable(self) -> list[int]:
    return self.temps + list(reversed(self.args)) + self.callee

def colours(self, k: int) -> list[int]:
    alloc = self.allocatable
    if k >= len(alloc):
        return list(alloc)
    if k < self.kmin:
        raise ValueError(f"K must be at least {self.kmin}: {self.k_reason}")
    rest = (self.temps + self.callee)[:k - len(self.args)]
    return [r for r in alloc if r in self.args or r in rest]
```

これは `assem.colours` を一般にしただけで、RISC-V では K = 9..29 の全てで同じリストを返します
（`test_riscv_is_the_old_description`）。

### 割り付けは番号しか見ない

`regalloc/`・`naive.py` は `target` を引数に取るようになりましたが、見るのは `colours(k)` と
スピルの 2 命令（`naive.py` はさらに作業用レジスタ 3 本）だけです。`liveness.py` は何も変わって
いません。もともと `defs`・`uses`・`jumps` しか読まず、レジスタは「32 未満の数」でしかなかったから
です（[7 章 §1](07-select.md) の、`asm` を文字列のまま運ぶ設計の効き目がここで出ます）。

証明書も同じです。[11 章](11-lean.md)の Lean の検査器は、レジスタを番号としてしか知りません。
条件は「`allocatable` の要素が 1..31」だけです。そこで、どの機械でも **temp 0 は色にしない**ように
番号を振りました。

| 機械 | temp 0 | temp 1..31 |
|---|---|---|
| RISC-V | `zero` | `ra sp gp tp t0 …`（ハードウェアの番号どおり） |
| AArch64 | `xzr` | `x0`..`x30`（temp n が x(n−1)） |
| x86-64 | なし（使わない） | `rax rcx rdx rbx rsp rbp rsi rdi r8 … r15`（ハードウェアの番号 + 1）、17..31 は空き |

これで `--verify` は 3 つの機械のどれでもそのまま通ります。検査器には 1 行も手を入れていません。
`tests/test_targets.py` は、`-O` の K 最大と、`-O`・`-O0` の K 最小の 3 構成で、全ての例の証明書を Lean に通しています。

### RISC-V は 1 バイトも変えない

RISC-V の `Target` は、既存の関数を呼ぶだけです。

```python
class RiscV64(Target):
    regs = list(R.NAMES)
    args = list(R.ARGS)
    link = R.T2
    temps = list(R.TEMPS)
    callee = list(R.CALLEE)
    ...
    def select(self, f, callee_saved, long_branches=False):
        from ..select import Selector, select
        if long_branches:
            return Selector(f, callee_saved, True).run()
        return select(f, callee_saved)
```

`select.py` も `emit.py` も RISC-V のまま残し、`Target` を通る道と通らない道で出力が同じことを
確かめました。手順は、変更の前に全ての例（`examples/*.pas` と `examples/units/*.pas`）を
`-O`/`-O0` × `irc`/`naive` × K = 25/9 でコンパイルし、アセンブリ・証明書・全ての `--dump` の
SHA-256 を保存しておき、変更のたびに比べる、というものです。一致しなかったのは、§7 で直した
長い分岐の例（`farbranch.pas` の naive）だけです。

---

## 2. AArch64

### レジスタと呼び出し規約

AAPCS64 を、RISC-V と同じやり方で簡単にしたものです。

| レジスタ | 役割 |
|---|---|
| `x0`..`x7` | 引数 1..8（9 個目からはスタック）。`x0` が戻り値 |
| `x8`..`x15`, `x18` | caller-saved の一時レジスタ |
| `x18` | **静的リンク**（それ以外は普通の一時レジスタ） |
| `x19`..`x28` | callee-saved |
| `x16`, `x17` | 出力段の作業用（大きなオフセット）。色にしない |
| `x29`, `x30`, `sp` | フレームポインタ、リンクレジスタ、スタック（16 バイト境界） |

静的リンクを `x18` にしたのは、GCC が入れ子関数の静的チェーンに使うのが `x18` だからです。
`x18` は Darwin と Windows では「プラットフォームレジスタ」として予約されていますが、Linux では
普通の caller-saved レジスタです。RISC-V の `t2` と同じく、静的リンクを渡す瞬間以外は色として
使います。`temps` の最後に置いたので、ほかの一時レジスタが空いている限り選ばれません。
`x16` と `x17` を色にしないのは、リンカが遠い分岐のために挟むベニヤ（veneer）が壊してよいレジスタだからで、
RISC-V の `t6` の役をさせています。

色は 9 + 8 + 10 = **27 本**、K は 9..27 です。

### 即値

RISC-V の即値は「12 ビットの符号付き」の 1 種類でした。AArch64 では命令ごとに違います。

- `add`・`sub`・`cmp` は **12 ビットの符号なし**。負の数は `sub`・`cmn` に裏返します。
- `and`・`orr`・`eor` は **ビットマスク即値**。「2, 4, …, 64 ビットの要素の繰り返しで、各要素は
  1 の連続を回転したもの」だけが入ります。`0xff` や `-8`（…11111000）は入り、`5`（101）は入りません。
  0 と −1 も入りません（`logical_imm`）。
- それ以外は `mov` で作ります。1 命令（`movz` か `movn`）で済まなければ、16 ビットずつ `movk` で
  埋めます。0 でない 16 ビットが少なければ `movz` から、`0xffff` でないものが少なければ `movn` から
  始めます（`mov_imm`）。

次の関数で見ます。

```pascal
function F(x, s: Integer): Integer;
begin
  F := (x and 255) + (x xor 5) + x * 100000 + (x shl s) - 4096 + 1234567890123
end;
```

```
P.F:
.LP.F.B0:
    and x9, x0, #0xff
    mov x8, #5
    eor x8, x0, x8
    add x9, x9, x8
    movz x8, #34464
    movk x8, #1, lsl #16
    mul x8, x0, x8
    add x9, x9, x8
    lsl x8, x0, x1
    add x9, x9, x8
    mov x8, #4096
    sub x9, x9, x8
    movz x8, #1227
    movk x8, #29179, lsl #16
    movk x8, #287, lsl #32
    add x0, x9, x8
.LP.F.B1:
    ret
```

`and 255` は 1 命令ですが、`xor 5` は `5` がビットマスク即値でないので `mov` が要ります。
`- 4096` は 12 ビットにわずかに入らず（4095 まで）、やはり `mov` です。100000 は `movz` + `movk`、
1234567890123 は 3 命令です。

即値の形にはもう 1 つ落とし穴があります。`add`・`sub`・`cmp` の即値形式では、レジスタ 31 が `xzr` では
なく **`sp`** を意味します。だから 0 を `xzr` で済ませる RISC-V の手（`reg`）を、この位置では使えません。
`rn` が即値 0 も新しい temp に作ります。

### ロードとストア

`ldr x, [b, #off]` のオフセットは **8 の倍数で 0..32760**（符号なし、8 で割って符号化）、
`ldur` は **−256..255**（符号付き 9 ビット、倍数でなくてよい）です。フレームの枠は fp からの負の
オフセットなので、ほとんどが `ldur`/`stur` になります。どちらにも入らなければオフセットを
レジスタに作りますが、AArch64 には RISC-V にない **[ベース, インデックス]** の形があるので、`add` は
要りません。

```
    ldr x0, [x1, x2]       // RISC-V なら li + add + ld
```

1 バイトのアクセスは `ldrb w0, [...]`・`strb w0, [...]` で、レジスタは 32 ビットの名前（`w`）です。
雛形では `` `d0.w`` と書き、`format_instr` が幅に合った名前を埋めます。

### 比較と分岐

RISC-V は比較と分岐が 1 命令でした（`blt a, b, L`）。AArch64 は条件フラグを使い、`cmp` と `b.lt` の
2 命令です。これを **1 つの `Oper`** にまとめて、RISC-V と同じ「`jumps` に両方の後継を持つ
1 命令」として扱います。値としての比較は `cmp` + `cset` です。

```
    cmp x1, #0
    b.ne .LP.Gcd.B3
```

`b.cond` は ±1 MiB 届くので、RISC-V の「900 命令を超えたら長い分岐」（[7 章 §8](07-select.md)）は
要りません（1 つの関数が 1 MiB を超えると届きませんが、そこまで大きな関数は想定していません）。
実行時検査は `cmp`、検査が成り立てば次の `b` を飛び越す `b.cond 1f`、`b __rt_error200` の 3 命令です。
エラーへ `b.cond` で直接飛ばないのは、ランタイムがプログラムの本文の後ろにあり、本文が 1 MiB を超えると
`b.cond` が届かないからです（`b` は ±128 MiB）。成り立つ普通の道では、実行するのは `cmp` と `b.cond` の
2 命令で、直接飛ぶ形と同じです。

### 除算 — RV64 の意味を守る

Quad IR の `DIV` と `REM` の意味は RV64 のものです（[3 章](03-quad.md)）。0 で割ると商は −1、
余りは被除数、`INT_MIN div -1` は `INT_MIN`、`INT_MIN mod -1` は 0。AArch64 の `sdiv` は、0 で割ると
**0** を返し、`INT_MIN / -1` は `INT_MIN` を返します（例外はありません）。違うのは 0 で割った商だけです。

```
    cmp `s1, #0
    sdiv `d0, `s0, `s1
    csinv `d0, `d0, xzr, ne     // 除数が 0 なら ~0 = -1
```

`cmp` を先に置くのは、割り付けが `` `d0`` と `` `s1`` を同じレジスタにすることがあるからです
（`s1` がここで死ぬなら干渉しません）。1 つの `Oper` の中では「全ての読み出しの後で書く」が規則です。

余りには検査が要りません。`sdiv` と `msub`（a − q·b）で、0 で割れば q = 0 なので a、
`INT_MIN mod -1` は q = `INT_MIN` で a − q·(−1) = 0 と、どちらも RV64 と同じ値がひとりでに出ます。

```
    sdiv x8, x0, x1
    msub x8, x8, x1, x0
```

除数が定数ならもっと簡単で、0 なら −1（`mov`）、それ以外は（−1 も）定数を置いて `sdiv` 1 つです。
`INT_MIN / -1` も `sdiv` 自身が `INT_MIN` を返すので、x86-64（§3）のように −1 を特別扱いする必要はありません。
（Sable のプログラムでは、0 除算は手前の `Check` が実行時エラー 200 にするので、0 の場合の値が
観測されることはありません。それでも Quad の意味としては全域なので、選択はそれを守ります。）

シフトはレジスタの量を 64 で割った余りで使うので、Quad の意味（量は 64 を法とする）にそのまま一致します。

### フレーム

形は RISC-V と同じにしました。`x29` が入口の `sp`、戻り番地が fp − 8、呼び出し元の fp が fp − 16。

```
    stp x29, x30, [sp, #-16]!       // fp-16 = 古い x29, fp-8 = x30
    add x29, sp, #16
    sub sp, sp, #32
    ...
    sub sp, x29, #16
    ldp x29, x30, [sp], #16
    ret
```

形を揃えたので、`quadinterp.frame_layout` を 3 つの機械とインタプリタで共有したままです。

9 個目からの引数も RISC-V と同じ置き方です（[7章 §5](07-select.md)）。呼ぶ側は `bl` の前に
`str x8, [sp, #0]`、`str x8, [sp, #8]`、… と書き、呼ばれた側は入口で `ldr x8, [x29, #0]`、`ldr x15, [x29, #8]`、
… と読みます。AArch64 の `sp` は temp ではない（レジスタ番号 31 は文脈で `sp` にも `xzr` にもなる）ので、
書き込みは `` str `s0, [sp, #8] `` のように `sp` をテンプレートに直接書きます（`Selector.store_arg`）。
32 KiB を超えるオフセットは `x16` で番地を作ります。読み込みは普通の `Q.Load` で、基底は `x29` です。

---

## 3. x86-64

### レジスタと呼び出し規約

System V をもとにしています。構文は **Intel 構文**（`.intel_syntax noprefix`）にしました。行き先が
先に来るので、ほかの機械と雛形の並びが同じになり、`%` が Sable の仮想レジスタ `%t` と紛れることも
ありません。

| レジスタ | 役割 |
|---|---|
| `rdi rsi rdx rcx r8 r9` | 引数 1..6（System V どおり） |
| `r10 r11` | 引数 7, 8（9 個目からはスタック） |
| `rax` | 戻り値、そして**静的リンク** |
| `rbx r12 r13 r14 r15` | callee-saved |
| `rbp`, `rsp` | フレームポインタ、スタック |

System V が引数に使うのは 6 本で、7 個目からはスタックです。ここでは残りの caller-saved のうち
`r10` と `r11` を 7, 8 個目に使いました。そうすれば、どの機械でも 8 個目までがレジスタで、9 個目からが
スタックという同じ形になり、呼び出しの選択（引数を precolour したレジスタへ move し、残りを
`[rsp]`, `[rsp+8]`, … に書く）もフレームの形も共有できます（`common.py`）。

静的リンクは System V なら `r10` ですが、ここでは 7 個目の引数なので、`rax` にしました。`rax` は
caller-saved で、引数には使わず、呼び出しの瞬間は空いています（戻り値が入るのは呼び出しの後です）。
これで caller-saved は System V の 9 本（`rax` と引数 8 本）ちょうどになります。

色は `rax` + 引数 8 本 + callee-saved 5 本の **14 本**です。出力段の作業用レジスタは要りません。
x86 の変位は 32 ビットあるので、大きなオフセットにレジスタを使わずに済むからです。K の範囲は 9..14 で、
外れるとこう言って止まります。

```
sable: error: --k must be between 9 and 14 on x86_64: the eight argument registers and rax are needed
for every call, and there are 14 in all
```

### 2 番地のコード

x86 の算術命令は `add d, s`、つまり **行き先が第 1 オペランドを兼ねる** 2 番地の形です。Quad の
`d = a op b` は 3 番地です。教科書どおり、move を足して 2 番地にします。

```
    mov t, a
    op  t, b        # dst=[t], src=[t, b]
    mov d, t
```

真ん中の命令は `t` を読んで書きます。`dst` と `src` に同じ temp があるので、割り付けは必ず同じ
レジスタを与えます（同じ temp なのですから）。前後の move は、[8 章](08-regalloc.md)の融合が
消せるときは消します。`t` は普通 `d` そのものですが、`d` が `b` と同じ temp なら（`x := y - x`）、
`mov d, a` が `b` を壊すので新しい temp にします。

さっきの関数 `F` の x86-64 版です。

```
P.F:
.LP.F.B0:
    mov rax, rdi
    and rax, 255
    mov r11, rdi
    xor r11, 5
    add rax, r11
    imul r11, rdi, 100000
    add rax, r11
    mov rcx, rsi
    shl rdi, cl
    add rax, rdi
    sub rax, 4096
    movabs r11, 1234567890123
    add rax, r11
.LP.F.B1:
    ret
```

`x and 255` は `mov rax, rdi` + `and rax, 255` の 2 命令です。`x` はこの後も使うので、`t` を `x` に
融合することはできません。一方 `(x shl s)` では `x` がここで死ぬので、`t` は `rdi` に融合され、
`shl rdi, cl` だけになっています。即値は 32 ビットの符号付きまで命令に入るので、AArch64 で
`mov` が要った `xor 5` も `- 4096` も 1 命令です。入らない 64 ビットの定数だけ `movabs` を使います。
`imul` には 3 オペランドの即値形式（`imul d, s, imm`）があるので、乗算は 2 番地にしません。

### precolour したレジスタ

x86 には、決まったレジスタしか使えない命令があります。これも教科書（Appel 9 章）どおり、
**物理レジスタの temp** を `dst`・`src` に書いて表します。割り付けはそれを干渉として見るだけです。

**シフト**の量は `cl` だけです。

```python
self.to(t, a)
self.mv(RCX, b)
self.op(f"{ALU[op]} `d0, cl", [t], [t, RCX])
```

`mov rcx, b` の時点で `t` は生きているので、`t` と `rcx` は干渉し、`t` が `rcx` になることはありません。

**除算** `idiv` は rdx:rax を割り、商を `rax`、余りを `rdx` に置きます。

```
    mov rax, a          # MoveI: dst = rax
    cqo                 # dst = [rdx], src = [rax]: rax の符号を rdx に広げる
    idiv b              # dst = [rax, rdx], src = [rax, rdx, b]
    mov d, rax          # 余りなら rdx
```

`b` は `mov rax, a` と `cqo` の時点で生きているので、`rax` とも `rdx` とも干渉します。
`cqo` を `idiv` と別の `Oper` にしたのはこのためです。1 つの `Oper` にすると、`b` がそこで死ぬ場合に
`b` を `rdx` に置かれ、`cqo` が `b` を壊してしまいます（定義は `live_out` とだけ干渉するからです）。

`idiv` は 0 で割ると、そして `INT_MIN / -1` でも **例外（#DE）** を起こします。RV64 の意味を守るには、
除数がレジスタのときは先に調べるしかありません。

```
    cmp `s2, -1
    je 1f
    test `s2, `s2
    je 2f
    idiv `s2
    jmp 3f
1:  neg rax             # x div -1 = -x（INT_MIN は INT_MIN のまま）。余りなら xor edx, edx
    jmp 3f
2:  mov rax, -1         # x div 0 = -1。余りなら mov rdx, rax（= x）
3:
```

`1f` などの数字ラベルは、RISC-V の検査（[7 章 §6](07-select.md)）と同じく GNU as の局所ラベルで、
いくつ並べてもぶつかりません。分岐は `Oper` の中に閉じているので、`jumps` は `None`
（次へ落ちるだけ）のままです。除数が定数なら、0 と −1 は `idiv` なしで済み、それ以外は検査なしの
`idiv` です。

### 比較

値としての比較は `cmp` + `setcc` + `movzx` です。`setcc` は下位 1 バイトしか書かないので、`movzx` で
残りを 0 にします。

```
    cmp `s0, `s1
    setl `d0.b
    movzx `d0.d, `d0.b
```

`` `d0.b`` は `al`・`sil`・`r8b` などの 1 バイトの名前、`` `d0.d`` は `eax`・`r8d` などの 32 ビットの名前
です（32 ビットへの書き込みは上位 32 ビットを 0 にします）。分岐は `cmp` + `jcc` を 1 つの `Oper` にし、
`jcc` は ±2 GiB 届くので長い分岐の心配はありません。

### フレーム

```
    push rbp
    lea rbp, [rsp+16]
    sub rsp, 32
    ...
    lea rsp, [rbp-16]
    pop rbp
    ret
```

`call` が戻り番地を積むので、入口の `rsp` は戻り番地を指しています。`rbp` を「入口の `rsp` + 8」に
すると、戻り番地が fp − 8、古い `rbp` が fp − 16 になり、**RISC-V と同じ形**になります。入口の `rsp` は
16 の倍数 + 8 なので、fp も `sp` も 16 バイト境界に揃います。

fp は `call` の直前の `rsp` でもあります。だから呼ぶ側が `mov qword ptr [rsp+8], r8` と書いた 10 個目の
引数を、呼ばれた側は `mov r9, qword ptr [rbp+8]` で読めます。`rsp` は temp 5 なので、書き込みは
普通の `Q.Store` の選択をそのまま使います。

### naive 割り付けと作業用レジスタ

`naive.py` は、各命令の前に仮想の使用値を 3 本の作業用レジスタに読み込みます。RISC-V では
`t0 t1 t2` でした。x86-64 では caller-saved が全部（引数 8 本と `rax`）呼び出しの直前や除算の途中で
使われているので、作業用にできるのは callee-saved の `rbx r12 r13` だけです。callee-saved なので、
`naive.py` は関数の入口でそれらを枠に保存し、`ret` の前に戻します（`keep`）。RISC-V と AArch64 の
作業用レジスタは caller-saved なので、この保存は出てきません。

naive では「`` `d0`` と `` `s0`` が同じ作業用レジスタ」になるので、2 番地の命令（`dst` と `src[0]` が
同じ temp）もそのまま正しく動きます。

---

## 4. ランタイム

`runtime/rt.s` の全てのルーチン（`__rt_init` から `__rt_set_le` まで 35 個の公開ルーチンと、
`__rt_putc`・`__rt_digits` などの内部のもの）を、1 つずつ書き写しました。メッセージ
（`Runtime error 201` など）も終了コードも同じです。

| | RISC-V | AArch64 | x86-64 |
|---|---|---|---|
| システムコール | `ecall`、番号は `a7` | `svc #0`、番号は `x8` | `syscall`、番号は `rax` |
| read / write / exit / brk | 63 / 64 / 93 / 214 | 63 / 64 / 93 / 214 | 0 / 1 / 60 / 12 |
| 壊れるレジスタ | `a0` | `x0` | `rax`, `rcx`, `r11` |

AArch64 の Linux は、RISC-V と同じ「汎用」のシステムコール番号を使うので、番号は 1 つも変わりません。
x86-64 は歴史的な番号です。`__rt_digits` の符号なし除算は、AArch64 では `udiv` と `msub`、x86-64 では
`div`（rdx:rax）です。x86-64 の `rt.s` も Intel 構文なので、プログラムと 1 つのファイルにつないで
アセンブルできます。

---

## 5. コマンドライン

| オプション | |
|---|---|
| `--target riscv64\|aarch64\|x86_64` | 既定は `riscv64`。`--run`・`--exe`・`-c`・`--dump asm,alloc`・`--verify`・`--viz` が従う |
| `--k N` | 既定は機械のレジスタ全部（25 / 27 / 14）。範囲は機械ごと |
| `--toolchain sable\|gnu` | 既定は `sable`（3 つの機械のどれでも）。`gnu` は GNU の `as`/`ld` |
| `--dynamic`, `--serve` | RISC-V だけ |

ユニットを使うプログラムは、`--toolchain sable` ならプログラムとユニットごとの `.s` を別々のオブジェクトに
アセンブルし、`crt0.s`・`rt.s` と一緒にリンクします（`compiler.link_units(..., target)`）。`--toolchain gnu`
なら、ユニットごとの `.s` を GNU `as` で別々にアセンブルし、`ld` でまとめます（最初のファイルがランタイムを
持ちます）。

---

## 6. レジスタの数とスピル

3 つの機械で、例ごとに静的な命令数とスピルした temp の数を数えました（`-O`、IRC）。各欄は
「既定の K（全部）での命令数 / スピル ‖ K = 9 での命令数 / スピル」です。命令数はプログラムの部分だけ
（ランタイムを除く）で、RISC-V の擬似命令は実際の命令数で数えています（`la`・`call` は 2、`li` は値に
よって 1..8）。スピルは割り付けがスタックに追い出した temp の数で、callee-saved を保存するための
temp（[8 章 §6](08-regalloc.md)）を含みます。例は、この表を最初に作ったときの 19 本で、数は
[21 章](21-backopt.md)の変換（§1〜§13）を全て入れた後、[8 章 §12](08-regalloc.md)（再実体化と偏りのある彩色）の
前の `-O` で数え直したものです。

| 例 | riscv64 | aarch64 | x86_64 |
|---|---:|---:|---:|
| ackermann | 55 / 5 ‖ 55 / 3 | 47 / 3 ‖ 51 / 3 | 51 / 3 ‖ 55 / 3 |
| cases | 261 / 9 ‖ 268 / 7 | 208 / 5 ‖ 222 / 7 | 205 / 5 ‖ 217 / 7 |
| divzero | 24 / 0 ‖ 24 / 0 | 18 / 0 ‖ 18 / 0 | 16 / 0 ‖ 16 / 0 |
| errors | 41 / 1 ‖ 42 / 1 | 34 / 1 ‖ 35 / 1 | 32 / 1 ‖ 32 / 1 |
| gcd | 97 / 0 ‖ 97 / 0 | 93 / 0 ‖ 93 / 0 | 125 / 0 ‖ 125 / 0 |
| hanoi | 119 / 11 ‖ 112 / 10 | 99 / 10 ‖ 97 / 10 | 96 / 10 ‖ 93 / 10 |
| list | 91 / 5 ‖ 103 / 6 | 81 / 4 ‖ 95 / 6 | 79 / 4 ‖ 92 / 6 |
| matrix | 127 / 8 ‖ 148 / 11 | 120 / 6 ‖ 140 / 9 | 139 / 6 ‖ 158 / 9 |
| optimistic | 28 / 0 ‖ 28 / 0 | 21 / 0 ‖ 21 / 0 | 21 / 0 ‖ 21 / 0 |
| phibase | 33 / 0 ‖ 33 / 0 | 23 / 0 ‖ 23 / 0 | 23 / 0 ‖ 23 / 0 |
| queens | 152 / 8 ‖ 174 / 11 | 144 / 8 ‖ 166 / 11 | 151 / 8 ‖ 168 / 11 |
| quicksort | 198 / 9 ‖ 219 / 10 | 187 / 7 ‖ 203 / 9 | 203 / 7 ‖ 209 / 9 |
| ranges | 111 / 2 ‖ 117 / 3 | 101 / 2 ‖ 107 / 3 | 105 / 2 ‖ 108 / 3 |
| readsum | 68 / 5 ‖ 73 / 6 | 58 / 5 ‖ 63 / 6 | 53 / 5 ‖ 58 / 6 |
| sieve | 99 / 5 ‖ 107 / 5 | 92 / 3 ‖ 103 / 5 | 94 / 3 ‖ 101 / 5 |
| swap | 109 / 5 ‖ 117 / 8 | 89 / 4 ‖ 99 / 8 | 87 / 4 ‖ 97 / 8 |
| tour | 39 / 1 ‖ 40 / 1 | 35 / 1 ‖ 36 / 1 | 35 / 1 ‖ 36 / 1 |
| typedconst | 48 / 0 ‖ 48 / 0 | 33 / 0 ‖ 33 / 0 | 31 / 0 ‖ 31 / 0 |
| words | 318 / 16 ‖ 352 / 19 | 318 / 15 ‖ 423 / 19 | 282 / 13 ‖ 315 / 19 |
| **計** | **2018 / 90 ‖ 2157 / 101** | **1801 / 74 ‖ 2028 / 98** | **1828 / 72 ‖ 1955 / 98** |

読みどころです。

- **既定の K でのスピルは、RISC-V が少し多くなります**（90 対 74・72）。スピルの大半は「呼び出しを
  またぐ値のための callee-saved の保存」（[8 章 §6](08-regalloc.md)）なので、呼び出しをまたいで生きる
  値が 1 つ増えれば保存も 1 つ増えます。RISC-V の分岐は即値と比べられないので、`-O` はループの中で
  比べる定数を前ヘッダで `li` してレジスタに置きます（[21 章 §2](21-backopt.md)）。`hanoi` の
  `n >= 4` の `4` がその例で、ループの中に呼び出しがあるので、表の時点ではこの値も呼び出しをまたいで
  生き、スピルの 1 つになっていました（11 対 10）。AArch64 と x86-64 は `cmp` が即値を取るので、この値が
  ありません。今は 8 章 §12 の再実体化で、この `4` は使う所で `li t0, 4` と作り直し、`s` レジスタも
  フレームの枠も使いません。
- **K = 9 では 3 つとも増えます**（RISC-V 101、AArch64 と x86-64 は 98）。K = 9 は「引数 8 本 + 1 本」で、
  callee-saved が 1 本も色に残らないので、呼び出しをまたぐ値は全部スタックに行きます。
- **命令数の差は、レジスタよりも命令の形で決まります。** AArch64 が RISC-V より約 11% 少ないのは、
  `cmp` が 12 ビットの即値と直接比べられること（RISC-V の分岐は即値を取らないので `li` が要ります）、
  `[ベース, インデックス]` のアドレス、ランタイムを呼ぶ RISC-V の `call` が 2 命令（`auipc` + `jalr`）なのに AArch64 の `bl` は 1 命令であること（同じモジュールの手続きは RISC-V でも `jal` 1 命令です）、などの積み重ねです。
  `words` の K = 9 だけは AArch64 の方が多くなります（423 対 352）。`sable_main` のフレームが大きく（`sub sp, sp, #624`）、スピルした temp の枠が `ldur`/`stur` の届く −256 より遠いので、読み書きのたびに `mov x16, #-584` と `str x8, [x29, x16]` の 2 命令になるからです（RISC-V の `sd`/`ld` は 12 ビットのオフセットに入ります）。既定の K でも callee-saved の保存と復元が同じ理由で 2 命令ずつになり（`mov x16, #-608`、`str x19, [x29, x16]`）、合計は 318 対 318 で同じです。
- **x86-64 は 2 番地なのに、命令数は AArch64 とほぼ同じです。** move は融合でほとんど消え、
  32 ビットの即値が命令に入る分を取り戻しています。残るのは、戻り値（`rax`）と第 1 引数（`rdi`）が
  別のレジスタであることの `mov rdi, rax` などです。`gcd` が 125 命令と多いのは、`-O` が `Gcd` を
  `sable_main` に展開し（[21 章 §5](21-backopt.md)）、`P.Gcd` 自身と展開した先の 4 つの `mod` ごとに、
  RV64 の除算の意味に合わせる列（§3、12 命令）が並ぶからです（0 除算の検査は [21 章 §12](21-backopt.md) で
  消えました）。

### 浮動小数点のレジスタ

実数（[23 章](23-real.md)）は、3 つの機械とも ABI の浮動小数点のレジスタに置きます。`Target` には
`fnames`・`fargs`・`ftemps`・`fcallee`・`fmove_asm` が加わり、実数を使う関数の temp 32..63 がこれらです。

| | AArch64（`d0`〜`d31`） | x86-64（`xmm0`〜`xmm15`、SSE2） |
|---|---|---|
| 演算 | `fadd`・`fmul`・`fsqrt` など 3 番地 | `addsd`・`mulsd`・`sqrtsd` など 2 番地（`movapd` で写してから） |
| 比較 | `fcmp` と `cset`（`eq`・`mi`・`ls`。NaN では偽） | `cmpeqsd`・`cmpltsd`・`cmplesd` のマスクを `movq` で取り出して `and 1` |
| 変換 | `scvtf`、`fcvtzs`、整数のレジスタとは `fmov` | `cvtsi2sd`、`cvttsd2si`、整数のレジスタとは `movq` |
| 符号、絶対値 | `fneg`、`fabs` | リテラルプールのマスクと `xorpd`・`andpd` |
| 定数 | リテラルプールから `adrp x16` と `ldr`、0 は `fmov d, xzr` | リテラルプールから `movsd`、0 は `xorpd` |
| callee-saved | `d8`〜`d15` | なし |

x86-64 は浮動小数点の callee-saved のレジスタがないので、呼び出しをまたぐ実数は全てスタックに行きます。
`--k` は各クラスの色の数で、浮動小数点のレジスタは x86-64 の 16 本で頭打ちです（23 章 §5）。

---

## 7. 長い分岐は割り付けの後で決める

[7 章 §8](07-select.md)の RISC-V の選択は、「選択した命令が 900 を超えたら全ての条件分岐を長い形に
する」と、**割り付けの前**の長さで決めていました。`-O0 --regalloc naive` では全ての temp が枠に
置かれ、ほとんどの命令の前後に `ld`・`sd` が付くので、関数は割り付けで 3〜4 倍に伸びます。
`examples/farbranch.pas` は選択の直後には 900 命令に満たないのに、割り付けの後では条件分岐が
±4 KiB に届かず、Sable 自身のリンカが `branch offset 8472 does not fit in 13 bits` で止まっていました
（GNU ld は緩和で隠してしまいます）。

直し方は「割り付けた後の長さで決め、足りなければ選び直す」です（`ModuleCompiler.select_and_allocate`）。

```python
long_branches = False
while True:
    instrs = tg.select(f, callee, long_branches, ...)
    ... 割り付け（allocate_naive または allocate_irc） ...
    if ...:                    # -O の shrink-wrapping を戻すときもやり直す（21 章 §3）
        ...
    elif long_branches or not tg.out_of_reach(f, self.code[f.name], self.colours[f.name]):
        return instrs, res
    else:
        long_branches = True
    f.slots.clear()
    f.slots.update(slots)          # 1 回目のスピルの枠を捨てる
```

`out_of_reach` は機械ごとです。RISC-V では、割り付けた命令列にまだ短い条件分岐が残っていて、
しかも出力段が書く命令数の**上限**（`max_size`：プロローグ 7、エピローグ 5、`li` は値で 1/2/8、
`la`・`call` は 2（実行時検査の `call __rt_errorN` も）、12 ビットに入らない枠のオフセットは +3、色が同じ move は 0）が 1024 を超えるとき
真です。1024 命令 = 4 KiB なので、上限が 1024 以下なら、どの分岐も必ず届きます。AArch64（±1 MiB）と
x86-64（±2 GiB）では常に偽です。

選択の中の「900 命令」の規則はそのまま残してあるので、選び直しが起きない関数の出力は 1 バイトも
変わりません。`examples/` の中で選び直しが起きるのは、`farbranch.pas` の `-O0 --regalloc=naive` と、
`inplace.pas` の `-O0` の `--k 9`（IRC）と `-O0 --regalloc=naive` です。`inplace.pas` の K = 9 は、選択の直後は
900 命令に満たないのに、スピルの読み書きで 1024 命令を超える例です（[17 章](17-sablec.md)の `sablec` も
この選び直しを写しています）。`-O` では、どの例も選び直しが起きません。

---

## 8. 試験

`tests/test_targets.py` は次のことを確かめます。

- `examples/*.pas` と `examples/units/` のプログラム（ユニットごと）の全てを、AArch64 と x86-64 で、
  `-O`/`-O0` × {K 最大, K 最小, naive} の 6 構成でコンパイルし、Sable のアセンブラとリンカで作って
  （`-O` では GNU の道具でも作って）動かし、期待する出力（`.out`）と終了コード（`.code`）になること。
  符号化そのものを GNU as と比べる試験は [13 章 §8.5](13-asm.md) にあります。証明書は Python の検査に通し、Lean の
  検査器があれば `-O` の K 最大と、`-O`・`-O0` の K 最小の 3 構成で通す。
- `Target` の記述が整合していること（色が 1..31、callee-saved と caller-saved が交わらない、
  `colours(k)` が k 本で引数を全部含む）と、RISC-V の記述が `assem.py` と同じであること。
- AArch64 のビットマスク即値と `mov_imm`。
- `INT_MIN div -1` などの除算と、64 以上の量のシフトが、3 つの機械とインタプリタで一致すること。
- `Write` の幅が −2⁶³ のように小さく、「幅 − 長さ」が桁あふれするとき、空白を詰めないこと
  （3 つのランタイムの `__rt_pad` は以前、空白を出し続けていました。[9 章](09-emit.md)）。
- （遅い試験）本文が 1 MiB を超えるプログラム（`{$R+}`、700 行の手続き 9 つ、`-O0` naive）の範囲検査が、
  3 つの機械でランタイムの `__rt_error201` に届くこと。RISC-V の `j` と AArch64 の `b.cond` は ±1 MiB
  しか届かず、以前はリンクできませんでした（§2、[7 章 §6](07-select.md)）。
- （遅い試験）[16 章](16-props.md)のランダムなプログラムが、3 つの機械の全てで、`-O`・K 最小・
  `-O0` naive の 3 構成で、インタプリタと同じ出力になること。`SABLE_HYPOTHESIS_PROFILE=thorough` の
  300 本でも全て一致しました。

---

## 9. まとめ

- 機械について後段が知ることは `Target` に集まる。レジスタは番号、命令は雛形の文字列のままなので、
  生存解析・割り付け・証明書・Lean の検査器は機械を知らない。
- AArch64 の面白さは即値にある。命令ごとに違う形（12 ビット符号なし、ビットマスク、16 ビットずつの
  `movk`）と、レジスタ 31 が `sp` か `xzr` か。
- x86-64 の面白さは 2 番地と固定レジスタにある。`mov t, a ; op t, b` と precolour した `rax`・`rdx`・
  `rcx` を書けば、あとは融合と干渉が片付ける。
- RV64 の除算の意味は、AArch64 では `csinv` 1 命令、x86-64 では明示的な検査で守る。
- レジスタが 14 本でも 27 本でも、これらの例ではスピルは変わらない。差を作るのは命令の形。

---

[← 17. Lean だけのコンパイラ](17-sablec.md) ／ [目次](index.md) ／ [19. 脱出した変数のレジスタ昇格 →](19-promote.md)
