# 16. 性質に基づく試験 — `tests/props/`, `tests/test_props_*.py`

ここまでの試験は、人が書いた例題（`examples/`）を全ての段に通して、期待した出力と比べるものでした。
例題は人が思いつく形しか試せません。この章では [Hypothesis](https://hypothesis.readthedocs.io/) で
**でたらめな入力を作り**、コンパイラの各段が守るべき**性質**を確かめます。性質が破れたら、Hypothesis は
その入力を小さく削って（**縮小**、shrinking）、破れたままの最小の入力を見せてくれます。

| ファイル | 中身 |
|---|---|
| `tests/props/__init__.py` | 設定のプロファイル（`dev`・`ci`・`thorough`）と `examples(n)` |
| `tests/props/gen.py` | 型が合っていて必ず止まる Sable のプログラムを作る生成器 |
| `tests/props/oracle.py` | 解釈実行器による基準（`reference`）と、パスを 1 つずつ掛ける `each_pass` |
| `tests/props/astprint.py` | `sable.ast` の構文木を Pascal に戻す印字器（括弧は最小限） |
| `tests/props/certs.py` | 証明書を Python で確かめる関数と、Lean の検査器 `sable-check` を呼ぶ関数 |
| `tests/props/rv64.py` | RV64IM の小さな復号器と、`li` の列を実行する小さな解釈器 |
| `tests/test_props_programs.py` | でたらめなプログラムによる差分試験、証明書、構文解析の往復 |
| `tests/test_props_arith.py` | `quad.evaluate` と RV64 の算術、SCCP の畳み込み |
| `tests/test_props_ssa.py` | でたらめな CFG での支配木・支配辺境、SSA、並行コピーの逐次化 |
| `tests/test_props_asm.py` | `li` の列、GNU as との比較、復号して符号化し直す往復 |
| `tests/test_props_regalloc.py` | でたらめな機械語の関数でのレジスタ割り付け |
| `tests/test_props_units.py` | ユニットへの分割、静的リンクと動的リンク |
| `tests/test_props_opt.py` | 3 つのターゲットでの `-O`・`-O0` と解釈実行器。OCaml 版と Lean の `sablec` の振る舞い |

---

## 1. 動かし方

```
$ python3 -m pytest -q tests/test_props_*.py                 # 既定（dev）。2 分ほど
$ python3 -m pytest -q -m "not slow"                          # qemu を使う重い性質を外す
$ SABLE_HYPOTHESIS_PROFILE=ci python3 -m pytest -q tests/test_props_*.py
$ SABLE_HYPOTHESIS_PROFILE=thorough python3 -m pytest -q tests/test_props_*.py   # 10 倍。数十分
```

プロファイルは環境変数 `SABLE_HYPOTHESIS_PROFILE` で選びます。

| プロファイル | 例の数 | 違い |
|---|---|---|
| `dev`（既定） | 各試験に書いた数 | 1 例 5 秒の期限。見つけた反例は `.hypothesis/` に覚えておき、次の実行で最初に試す |
| `ci` | 同じ | 乱数を固定（`derandomize`）。毎回同じ例になるので、CI が気まぐれに落ちない。期限なし、例の保存なし |
| `thorough` | 10 倍 | 期限なし。夜に回すためのもの。`test_props_opt.py` は K もでたらめに選ぶ |

qemu で実行ファイルを動かす性質には `@pytest.mark.slow` を付けました（`pyproject.toml` に登録してあります）。
既定の実行に含まれますが、`-m "not slow"` で外せます。

---

## 2. 性質と、その基準

性質を書くときに一番大事なのは**基準**（oracle）、つまり「正しい答え」をどこから持ってくるかです。
コンパイラ自身を基準にすると、同じ間違いを両側でしてしまえば見逃します。ここでは基準を次の 3 つから
取りました。

1. **Quad の解釈実行器**（[3 章](03-quad.md)）。Quad IR の意味は解釈実行器が決める、というのが
   この処理系の約束です。最適化も機械語も、下降した直後の Quad を解釈した結果と同じでなければなりません。
2. **定義そのもの**。支配木なら「全ての道が通る」、彩色なら「干渉する 2 つは別の色」を、
   遅くても間違えようのない方法で直接計算します。
3. **別の実装**。GNU as、RISC-V の仕様書の表から起こした復号器、Lean の検査器。

### 2.1 プログラム全体 — `test_props_programs.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_every_pass_keeps_the_meaning` | 60 | 35 s | 下降直後の Quad を解釈した出力と終了コード |
| `test_folding_agrees_with_run_time` | 60 | 4 s | 定数を変数に置き換えた同じプログラム |
| `test_machine_code_agrees_with_interpreter`（slow） | 40 | 9 s | 解釈実行器 |
| `test_reals_agree_on_every_machine`（slow） | 20 | | 解釈実行器（3 つの機械） |
| `test_certificates_are_accepted` | 23 | 10 s | Python の検査と Lean の `sable-check` |
| `test_parser_round_trip` | 150 | 3 s | 印字して読み直した構文木 |
| `test_parser_round_trip_examples` | 全例題 | 1 s | 同上 |

**各パスが意味を保つ。** 生成したプログラムを下降し、`reference` で解釈して出力と終了コードを得ます。
それから `compile_module` の `-O` と同じ順で、その場の更新（`inplace`）、末尾再帰とインライン展開、
レジスタ昇格（`promote`）、SSA 化、`sccp`・`copyprop`・`dvnt`・`loadvn`・`divconst`・`divchecks`・`dce`・
ループ最適化・`addrfold`、SSA から出る、ラッチの写しの融合、shrink-wrapping（`peel_entry` を含む）を
1 つずつ掛け、**掛けるたびに**解釈し直して比べます（`oracle.each_pass`）。最後に `-O` の
全体を通したものと `-O0` も比べます。どのパスで変わったかが分かるので、失敗の報告がそのまま
「`dvnt` の後で違う」のように場所を指します。

**畳み込みと実行時の計算が同じ。** 意味解析は定数式をその場で畳みます（[2 章](02-semant.md)）。
畳み込みは実行時の計算と別に書かれたコードなので、両者がずれることがあります。生成器は同じプログラムを
2 通りに印字できます。普通の印字と、式の中のリテラルを全て変数に置き換え、主プログラムの最初で
その変数にリテラルを入れる印字（`pascal(hoist=True)`）です。前者では意味解析が畳み、後者では実行時に
計算されます。両方の出力が同じでなければなりません。

**機械語が解釈実行器と同じ。** 3 つの構成でコンパイルし、自前のリンカ（`link_own`）で実行ファイルにして
qemu で動かします。`-O`（K=25）、`-O0 --regalloc=naive`、`-O` の K=9 です。K=9 は退避（spill）を
たくさん起こすために、naive は割り付けを飛ばした素朴なコードのために選びました。

**証明書が受理される。** `--cert` と同じ証明書を作り、`tests/props/certs.py` で確かめます。支配木は
「頂点を 1 つ消して入口から届かなくなる頂点」という定義どおりに総当たりで計算し直し、支配辺境も定義から
計算します。SSA は各変数の定義が 1 つで、使う場所を定義が支配すること。並行コピーは逐次化した列を
実行して同じ結果になること。割り付けは `tests/certcheck.py` の検査を使います。それに加えて同じ
証明書を Lean の `lean/.lake/build/bin/sable-check` に渡し、受理されることを確かめます（ビルドされて
いなければ Lean の部分は飛ばします）。

**実数。**生成するプログラムの 4 分の 1 は実数の変数・フィールド・引数・結果を持ちます（[23 章](23-real.md)）。
上の性質は全てそのまま実数にも掛かり、特に「畳み込みと実行時の計算が同じ」は、意味解析が Python の
`float` で畳んだ値と、機械の浮動小数点の命令と `SysReal` が実行時に計算した値がビット単位で同じことを
確かめます。`test_reals_agree_on_every_machine`（slow）は実数のあるプログラムだけを作り、解釈実行器と、
RISC-V・AArch64・x86-64 のそれぞれの `-O`・`-O0 --regalloc=naive`・最小の K の出力を比べます。

**構文解析の往復。** 生成したプログラムを構文解析し、構文木を `astprint.show` で Pascal に戻し、
もう一度構文解析して、位置以外が同じ構文木になることを確かめます。印字器は括弧を必要なところにしか
付けないので、優先順位と結合の向きの扱いが試されます。全ての例題でも同じことをします。

### 2.2 算術 — `test_props_arith.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_evaluate_is_rv64` | 3000 | 1 s | 仕様書どおりに書いた RV64 の算術 |
| `test_sccp_folds_as_evaluate` | 400 | 0.7 s | `quad.evaluate` |
| `test_sccp_keeps_meaning_with_unknowns` | 400 | 0.7 s | 解釈実行器 |

`quad.evaluate` は解釈実行器と SCCP の両方が使う、Quad の演算の定義です。これが機械と違えば、
どちらも揃って間違えます。そこで RISC-V の仕様書の言葉どおりに書いた小さなモデル（`div` で 0 割りは
−1、`MinInt div -1` は `MinInt`、`rem` の符号は被除数、シフトは下位 6 ビット、など）と比べます。
値は一様な乱数ではなく 0、±1、`MinInt`、`MaxInt`、2 の冪の近くを多めに引きます。

SCCP の性質は、定数だけからなる式の関数を作り、SCCP が `Ret` を定数に畳んだら、その定数が `evaluate`
で計算したものと同じであることです。引数が分からない場合も混ぜて、SCCP の後で解釈した結果が変わらない
ことも確かめます。

### 2.3 SSA — `test_props_ssa.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_idom_and_frontier_by_definition` | 300 | 0.3 s | 定義からの総当たり |
| `test_ssa_is_strict_and_keeps_meaning` | 300 | 1 s | 有界の解釈 |
| `test_sequentialize` | 1000 | 1.3 s | 並行コピーの意味と、余分な一時変数の数 |

でたらめな CFG（入口から届かないブロック、自己ループ、合流の多い形を含む）を作り、Cooper・Harvey・
Kennedy の支配木と支配辺境を、定義から総当たりで計算したものと比べます。CFG の各ブロックに変数の
代入と `print` を置けば Quad の関数になるので、SSA にして `check_ssa` を通し、全てのパスを掛け、SSA
から出た後も、決まった歩数までの `print` の列が変わらないことを確かめます（ループが止まらないことが
あるので歩数で打ち切ります）。

並行コピーの逐次化では、意味が同じであることに加えて**数**を確かめます。逐次化に必要な最小の
コピー数は「自分自身へのコピーでないもの」の数に、循環の数を足したものです。一時変数は循環を
切るときにだけ使い、循環がなければ使いません。今の実装はこの最小をちょうど達成しています。

### 2.4 アセンブラ — `test_props_asm.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_li_loads_the_value` | 2000 | 0.6 s | `li` の列を小さな RV64 解釈器で実行 |
| `test_same_words_as_gnu` | 23 | 0.2〜3 s | GNU `as`・`ld`・`objcopy` |
| `test_li_near_maxint_as_gnu` | — | — | GNU `as`（バグ 2 の回帰試験） |
| `test_li_zero_as_gnu`（xfail） | — | — | GNU `as`（`li zero` の違い、[13 章](13-asm.md#li-の展開)） |
| `test_decode_then_encode` | 1500 | 0.7 s | 仕様書の表から起こした復号器 |

`li_sequence` が作る命令の列を `tests/props/rv64.py` の解釈器で実行し、目的の値がレジスタに入る
ことを確かめます。命令の列（ラベル、分岐、`li`、`la`、`call` を含む）をでたらめに作り、1 回の
GNU `as`・`ld` にまとめて渡して、自前のアセンブラとバイト単位で同じことも確かめます（呼び出しの回数を
減らすために 1 例を 1 本のファイルにまとめます）。最後に、正しい命令語をでたらめに作って復号器で
テキストに戻し、自前のアセンブラで符号化し直して同じ語になることを確かめます。分岐先は
`.zero` で埋めて距離を合わせます。

### 2.5 レジスタ割り付け — `test_props_regalloc.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_colouring_is_valid_and_keeps_meaning` | 150 | 0.9 s | 干渉グラフと解釈 |
| `test_lean_accepts_the_colouring` | 20 | 1.3 s | Lean の検査器 |
| `test_k9_terminates_under_pressure` | 30 | 0.2 s | 止まること、退避が起きること |

選択後の機械語（引数は `a0`〜`a3`、演算、`mv`、呼び出し側保存レジスタを壊す `call`、前向きの分岐、
回数の決まったループ）をでたらめに作り、K=25、16、9 で割り付けます。確かめることは 3 つです。
干渉する 2 つの一時変数が同じ色でないこと（`tests/certcheck.py`）。割り付け前と後（退避の `ld`・`sd` を
含む）の関数を同じ引数で解釈して、戻り値が同じであること。K=9 で生きている値の多い関数でも割り付けが
止まること。

解釈が本当に効いているかを、色をわざと 1 つ壊して確かめました。80 回のうち 23 回は解釈で見つかり、
残りは証明書の検査で見つかりました。解釈だけでは足りず、検査だけでも「壊れていても結果が同じ」
場合を見落とさないので、両方を置いています。

### 2.6 ユニットと動的リンク — `test_props_units.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_units_keep_the_meaning` | 40 | 2 s | 1 本のままのプログラムの解釈 |
| `test_static_and_dynamic_linking_agree`（slow） | 15 | 1.5 s | 同上 |

生成したプログラムを[14 章](14-units.md)のユニットに切り分けます（`Program.split`）。型と大域変数で
1 つ、手続きを先頭から幾つかずつ（数はでたらめ）で 1 つずつ、主プログラムが 1 つです。後のユニットは
前の全てのユニットを `uses` します。切り分けたものを `front_file` で読み、`merge` して解釈した結果が、
1 本のままのプログラムを解釈した結果と同じでなければなりません。

slow の方では機械語まで進めます。1 本のままのプログラムを動的リンクしたもの、ユニットを静的リンク
（`link_units`）したもの、ユニットを動的リンク（`link_dynamic`、[15 章](15-dynlink.md)）したものの 3 つを
qemu で動かし、どれも解釈実行器と同じ出力になることを確かめます。

### 2.7 最適化器を狙う性質 — `test_props_opt.py`

| 性質 | 例の数 | 時間 | 基準 |
|---|---|---|---|
| `test_every_target_agrees_with_interpreter`（slow） | 8 | 10 s | 解釈実行器（`--interp` と同じもの） |
| `test_ocaml_agrees_with_interpreter` | 10 | 4 s | 解釈実行器 |
| `test_lean_sablec_agrees_with_interpreter` | 10 | 5 s | 解釈実行器 |

どれも §2.1 と同じ生成器のプログラムを使います。生成器は §3 の「最適化器が触るもの」を作るように
広げてあり、§2.1 の各パスの性質と証明書の性質も、そのまま同じプログラムで最適化器を試します。

**3 つのターゲットで端から端まで。** 道具のそろったターゲット（riscv64 は qemu と自前のリンカ、
aarch64 は qemu と GNU の道具、x86_64 はそのまま）ごとに、`-O` と `-O0` を、ターゲットの最大の K と
K=9 で（`thorough` では 9〜27 からでたらめに選んだ K も、ターゲットの範囲に収めて）コンパイルして動かし、
出力と終了コードが解釈実行器と同じことを確かめます。K=9 は退避と再計算（[8 章](08-regalloc.md) §12）を
たくさん起こします。コマンドラインと同じく、プログラムと SysReal（[23 章](23-real.md)）を別々のモジュールに
コンパイルしてリンクします。SysReal はどのプログラムでも同じユニットなので、構成ごとに 1 度だけコンパイルし、
アセンブルしたものを使い回します（`tests/props/build.py`。試験の前に作っておくので例の期限に入りません。
`test_props_programs.py` の実数の性質と `test_targets.py` のでたらめなプログラムも同じです）。実数を使う
小さなプログラムでは SysReal がコードのほとんどで、例ごとに構成の数だけコンパイルしていた頃は、それだけで
dev の 5 秒の期限を越えていました。

**2 つの移植の振る舞い。** 同じプログラムを SableOCaml の `_build/default/bin/sablec.exe`（道具のそろった
全てのターゲット）と、Lean の `lean/.lake/build/bin/sablec`（riscv64 だけ。`sablec` のターゲットは riscv64
だけです）で `-O` と `-O0` にコンパイルして動かし、出力と終了コードが解釈実行器と同じことを確かめます
（`test_ocaml_agrees_with_interpreter`、`test_lean_sablec_agrees_with_interpreter`）。基準は Python 版と
同じ解釈実行器です。移植は Python と同じ命令の列を書かなくてよいので、`.s` そのものは比べません。
ビルドされていない移植の試験は飛ばします。例題については `test_sablec.py` と
`SableOCaml/test/identity/compare.sh` が同じ振る舞いを確かめ（Python の `.s` と違うファイルの数を
参考として知らせるのはシェルスクリプトの `compare.sh` と `lean/tests/units.sh` だけです）、
例題は人が書いたものだけです。

以前は、この 2 つの代わりに `test_three_implementations_agree` が、3 つの実装の `.s` がバイト単位で
同じことを確かめていました。その性質がバグ 9（§5）を見つけました。今は移植に Python と同じバイト列を
求めないので（[17 章](17-sablec.md)）、振る舞いの比較に替えました。

生成器を広げたときに、`thorough` で `test_props_programs.py`・`test_props_opt.py`・`test_props_units.py` と
`test_targets.py` のでたらめなプログラムの性質を回しました（約 4400 本、18 分。各パスの性質が 600 本で
8 分）。それとは別に、同じ生成器で各パスの性質を 2100 本、3 つの実装の同一性（当時の性質）を 1300 本、3 つの
ターゲットの `-O`・`-O0` を最大の K、K=9、でたらめな K で 1200 本、試験の外の小さなスクリプトで
回しました。見つかったのはバグ 9 だけで、ほかは全て解釈実行器と同じ結果でした。

---

## 3. 生成器 — 型が合い、必ず止まる

差分試験の生成器は、コンパイラが受理すべきプログラムしか作ってはいけません。コンパイルの誤りになる
入力を作ると、試験はそれを捨てるしかなく、時間を無駄にします。また、止まらないプログラムや、未定義の
動作を含むプログラムでは、出力を比べる意味がありません。`gen.py` はプログラムを直接文字列で作らず、
小さなモデル（`Ty`、`Expr`、`Stmt`、`Routine`、`Program`）を作って、それに自分自身を Pascal で印字させます。

**型。** 式は全て**型を指定して**作ります。`expr(INT)` は結果が Integer になる形の中から選び、その形が
必要とする型でオペランドを作ります。変数や手続きは、生成中の有効範囲にあるものから選ぶので、宣言より
前に使うことはありません。型は Integer、Byte、Boolean、Char、列挙、部分範囲、配列、レコード、集合
（`set of 0..63`）、文字列、ポインタ、実数です。実数の定数式が ∞ になる、定数の 0 で割る、定数の
`Trunc`・`Round` が整数の範囲を出る、という誤りは、モデルが Python の `float` で畳んで見つけ、その式を
リテラルに替えて避けます（`Gen.steer`）。

**定数。** Sable は定数式を意味解析で畳み、定数の 0 割りや範囲外の定数の添字をコンパイルの誤りにします。
モデルは同じ規則で畳み（`Expr.const`）、生成器は両方を避けます。0 になる定数の除数は 1 に、定数の
添字は範囲の中から選びます。範囲外の定数を部分範囲の変数に入れるのも誤りなので、その場合は下限を
入れます（部分範囲の値引数も同じ。`Gen.in_range`）。選択子の型に入らない `case` のラベルも誤りなので、
`Byte` や部分範囲の変数をそのまま選択子にはせず、`e mod 9` のような Integer の式にします。

**止まること。** `while` と `repeat` は、他の誰も代入しない数え上げの変数で回り、多くて 4 回で
止まります。`for` は小さな範囲を、他の誰も代入せず内側のループも使わない制御変数で回ります。
再帰のために、全ての手続きの最初の引数を `d`（まだ潜ってよい深さ）にしました。本体は `if d > 0` の
中にあり、手続きの中からの呼び出しは必ず `d - 1` を渡します。主プログラムは 0〜3 を渡します。
これで呼び出しの木の深さは 3 で抑えられます。

**未定義の動作がないこと。** `{$R-}` では添字を必ず範囲に入れます（`lo + Abs(e mod n)`）。`var` 引数には
引数とちょうど同じ型を渡します（短い `string` を長い `string` の `var` 引数に渡すとあふれるため）。
文字列の添字は、長さより後ろのバイトが分かっている変数（最初は 0 で埋まっている）にだけ使います。
`{$R+}` では範囲外の添字が実行時の誤り 201 になり、それも比べる振る舞いの一部です。同じく、実行時に
0 になった除数は誤り 200 になり、比べる対象に入ります。

プログラムの最後では大域変数を全て `WriteLn` します。途中の計算が出力に出ないと、間違って計算しても
気づかないからです。

**縮小しやすいこと。** Hypothesis は引いた乱数を 0 の方へ縮めて例を小さくします。生成器は
「乱数が 0 のときが一番単純」になるように書きました。`pick` は最初の要素へ、`chance` は「しない」へ、
繰り返しの回数は 0 回へ縮みます。そのため選択肢の並びは単純なものを先に置いてあります。乱数を 0 に
寄せると、文が減り、式が浅くなり、リテラルが 0 に近づきます。

### 最適化器が触るもの

最適化器のバグは、最適化が働く形のプログラムでしか出ません。レビューで、生成器の作るプログラムには
入れ子の手続きが浅く少なく、定数も命令の即値に収まるものがほとんどで、入れ子の手続きを消す処理の
バグ（[21 章](21-backopt.md) §5、`examples/deadnest.pas`）は Python から OCaml と Lean へそのまま移され、
手で書いた生成器で初めて見つかった、と指摘されました。そこで生成器に次の形を足しました。どれも
`chance` で選ぶので、縮小すると消えます。

| 形 | 生成器 | 試す最適化 |
|---|---|---|
| 4 段までの入れ子の手続き（各 0〜2 個）。外の手続きの局所変数を静的リンクで読み書きする | `routine` | `promote`、インライン展開 |
| 呼ばれない手続き（入れ子の 2 割、外側の 1 割）。その中にも入れ子がある | `routine`・`program` | 呼ばれない入れ子の削除 |
| 何も呼ばない小さな Integer の手続き `L…`（入れ子なら親の局所変数を書く） | `small_routine("leaf")` | インライン展開 |
| 自分を呼んで終わる手続き `T…`（主プログラムから深さ 3〜39） | `small_routine("tail")` | 末尾再帰、`peel_entry`、shrink-wrapping |
| 同じ場所を 2 つの `var` 引数に（4 割）。手続きが名前でも変える大域変数を `var` で | `call_user` | `loadvn`、`promote`、その場の更新 |
| `^Integer` のほか、レコード・集合・文字列へのポインタ。`New` のし直し、`p := q`、`if p <> nil` | `pointer_stmt` | `loadvn`（別名） |
| 変数・配列の要素・`p^` のレコードへの `with` | `with_` | 番地の計算 |
| 下限が 0 から遠い配列（−1000、4096、2⁴⁰ など）、20 要素までの配列 | `gen_types` | `addrfold`、帰納変数 |
| `set of 0..255`（32 バイト）と文字列の `S := S + [x]`、`s := s + c`（範囲外の要素も） | `update` | その場の更新 |
| 定数での `div`・`mod`（2 の冪、奇数、負、`MinInt`、`MaxInt`、2⁶²） | `int_expr`・`pure_int` | `divconst`、`divchecks` |
| `Break` や `Exit` で抜ける `for` | `search` | ループ最適化 |
| Integer の配列の、同じかもしれない添字（`Abs(e mod n)`）への store と load をループの中で交互に。同じかもしれない 2 つの `^Integer` を通しても | `shuffle` | 命令のスケジューリング（メモリの依存）、AArch64 の `scaled`、`loadvn` |
| 広い範囲と遠い値の `case`（2⁴⁰ や −2⁶² の近く） | `wide_case` | 比較の連鎖、SCCP |
| 10〜22 個の値を同時に生かし、呼び出しをまたいで印字する（多くは即値に入らない定数） | `pressure` | K=9 の退避と再計算 |
| 9 個以上の引数 | `routine` | 呼び出しの規約 |

プログラムの最後の印字も広げました。レコードと配列は葉まで（配列は先頭 8 要素まで）、ポインタの先も、
集合は `for` で要素を 1 つずつ印字します。間違った値が大域変数のどこに残っても出力に出ます。

**効いているかの確かめ。** `deadnest` の直し（`sable/opt/inline.py`）を試験の中だけで元に戻し、
`compile_module`（`-O`）を生成したプログラムに掛けると、広げた生成器は 356 例目で `KeyError` を
起こしました（広げる前の生成器では 2794 例目。どちらも 1 回ずつ回した数で、乱数次第で前後します）。縮小した結果は次のとおりで、呼ばれない `P6` の中の `F10` の中の `P11` が、`P6` の
局所変数 `l7` を書きます（`P6` が消えると、`l7` のスロットもなくなります）。

```
procedure P5(d: Integer);
  procedure P6(d: Integer);
  var l7: Integer;
    function F10(d: Integer; p8: TR2; p9: Integer): Integer;
      procedure P11(d: Integer);
      begin
        if d > 0 then
          begin
            l7 := d div F10(d - 1, p8, d)
          end
      end;
    begin
      if d > 0 then
        begin
          l7 := d
        end
    end;
  begin
    if d > 0 then
      begin
        l7 := d
      end
  end;
begin
  if d > 0 then
    begin
      Write
    end
end;
```

各パスの性質（§2.1）はこれを見つけません。`P11` は一度も実行されないので、解釈実行器はスロットが
ないことに気づきません。落ちるのは命令選択でスロットを引くときなので、機械語や証明書を作る性質が
見つけます。

### 縮小の例

バグ 1（§5）がまだ直っておらず、生成器がそれを避けていたころ、避けるのをやめて既定の設定で回すと、Hypothesis は 300 例以内に次のプログラムを見つけ、
ここまで縮めます。

```
program Gen;
{$R-}
type
  TSet = set of 0..63;
var
  g1: Integer;
  c2: Integer;
begin
  c2 := 0;
  while (c2 < 1) and (g1 = g1) do
    begin
      c2 := c2 + 1;
      g1 := g1
    end;
  Write(False = (False = ([] = [])));
  WriteLn(g1, ' ', c2, ' ')
end.
```

ループと `WriteLn` は、生成器がいつも作る骨組みなので残ります。残った式 `[] = []` が原因で、
そこから手で 1 行のプログラムにしました（§5）。縮小が骨組みまでしか削れないのは、生成器が
「止まるループ」と「最後の出力」を 1 つの選択で作るからで、そこは人が引き継ぎます。

失敗はいつも Pascal のソースとして表示されます（`Program._repr_pretty_`）。データクラスの中身が
表示されても読めないからです。表示された `@reproduce_failure(...)` を試験に付ければ、同じ例をもう一度
動かせます。

---

## 4. 生成器のバグ

性質が破れたとき、悪いのがコンパイラとは限りません。生成器が間違っていることもあります。
見つけたものを挙げておきます。

- 式の中で `Char + Char` を作っていた。Sable では Char どうしの `+` は連結ではなく型の誤りです。
  片方を必ず文字列にしました。
- 定数の添字が範囲外になる生の添字を作っていた。生の添字は定数でないときだけにしました。
- `with` の中で足したフィールドの名前を、終わりで別の名前ごと消していた。名前ではなく、足したもの
  そのものを消すようにしました。
- `hoist=True` で同じリテラルを 1 つの変数にまとめるとき、鍵を「種類と値」にしていたので、
  別の列挙型の最初の要素（`te1m0` と `te2m0`、どちらも 0）が同じ変数になり、`thorough` の実行で
  「`TE1` と `TE2` は比べられない」という誤りになった。鍵を型の名前とリテラルの文字列にしました。
- 集合をその場で更新する文（`update`）で、範囲外の要素を試すために生の Integer の式を要素にしたところ、
  それが定数に畳まれると「定数の集合の要素が範囲外」というコンパイルの誤りになった。定数のときは
  `and 255`（`and 63`）を掛けた要素にしました。

---

## 5. 見つけたコンパイラのバグ

見つけたバグは 27 個で、**すべて直っています**。表の 11 以降は、後のバグ探しで見つけて直したものです。性質の試験を書いた作業ではコンパイラを直さず
（意味解析、下降、リンカは他の作業と重なっていたため）、それぞれ最小のプログラムを `examples/` に
回帰試験として置いて報告しました。直したのはその後の別の作業です。

直るまでの間、生成器はバグを避けていました（`gen.py` の `KNOWN_BUGS` に名前を入れ、名前があれば
その形を作らない）。避けないと、同じバグで毎回落ちて、他のバグを探せなくなるからです。直るたびに
名前を消しました。今の `KNOWN_BUGS` は空です。

| | バグ | 見つけた性質 | 回帰試験 | 直したところ |
|---|---|---|---|---|
| 1 | `[] = []` で下降が落ちる | 各パスが意味を保つ | `emptyset.pas` | `types.is_small_set` |
| 2 | `li` が 2⁶³ の近くで GNU as と違う語 | GNU as と同じ語 | `test_li_near_maxint_as_gnu` | `isa.li_sequence` |
| 3 | 定数の `Succ`・`Pred` が折り返さない | 畳み込みと実行時の計算 | `predmin.pas` | `semant`（`Succ`・`Pred` の畳み込み） |
| 4 | naive の割り付けで分岐が届かない | 機械語と解釈実行器 | `farbranch.pas`、`test_far_branch_with_own_linker` | `compiler.py`・`target/riscv64.py` |
| 5 | 範囲外の定数を Byte に入れても切り詰めない | ユニットに分けても同じ | `byteconst.pas` | `lower.store` |
| 6 | Byte の値引数の値が置き場所で変わる | （コードを読んで） | `byteparam.pas` | `lower`（呼び出しの引数） |
| 7 | 実行時の `Chr` が値をバイトに切り詰めない | 畳み込みと実行時の計算 | `chrwrap.pas` | `lower`（`Chr`）、Lean と OCaml の下降も |
| 8 | メモリの集合が左、レジスタの集合が右の比較 | 機械語と解釈実行器 | `setleft.pas`、`setmix.pas` | `lower.set_value`・`semant`（集合の演算の型）、Lean と OCaml も |
| 9 | Lean の `sablec -O0` が `tidy` を 2 回掛け、ブロックのラベルが 1 つ消える | 3 つの実装の同一性 | `whilefalse.pas`（`test_sablec.py`） | Lean の `Back.compileFunction`（`tidied`） |
| 10 | 左の `[]` が右の `[k]` を小さい集合にし、k = 255 が落ちる | 畳み込みと実行時の計算 | `emptyleft.pas` | `semant.set_cons`、Lean と OCaml も |
| 11 | 文字列の定数や引数のない文字列関数に添字を付けると下降が落ちる | （バグ探しで、コードを読んで） | `strconstidx.pas` | `lower.place`、Lean と OCaml も |
| 12 | `with` を通すと `const` 引数を書き換えられる | （バグ探しで、コードを読んで） | `constwith.pas`、`test_front_errors.py` の `constwith` | `semant.const_root`、Lean と OCaml も |
| 13 | `Str(i:w, s)` が整数の幅を無視する | （バグ探しで、コードを読んで） | `strwidth.pas` | `lower`（`Str`）、`__rt_int_str`（3 つのターゲット）、`runtime.py`、OCaml の解釈実行器、Lean と OCaml も |
| 14 | LFTR の終わりの番地が 2⁶⁴ で回り、`Break` のあるループが早く終わる | 機械語と解釈実行器（帰納変数の形の生成） | `lftrbreak.pas`、`lftrtrap.pas`、`lftrne.pas` | `loop/opts._lftr_safe`、Lean と OCaml も |
| 15 | 解釈実行器のメモリが 32 MiB で、64 MiB の変数や大きな `New` が止まる | （バグ探し） | `bigmem.pas` | `runtime.Memory`・`quadinterp`、OCaml の `Quadinterp` |
| 16 | OCaml の解釈実行器で `[0..MaxInt]` が空の集合 | （バグ探し） | `setrangemax.pas` | OCaml の `Quadinterp.set_call`（`Set_range`） |
| 17 | `{$R+}` でも部分範囲の値引数と `Read` を検査しない | （バグ探し） | `rcheckarg.pas`、`rcheckread.pas` | `parser`（`Call` の `rcheck`）・`lower.argument`・`lower.read`、Lean と OCaml も |
| 18 | 選択子の型に入らない `case` ラベル、関数と同じ名前の引数・局所、同じ名前の 2 つの引数、2 度目の `forward` を通す | （バグ探し） | `test_front_errors.py` の `caseconst`・`funcname`・`forward2` | `semant.case_label`・`declare`・`new_routine`・`routine_decl`、Lean と OCaml も |
| 19 | 64 ビットに入らない整数の `Read` が黙って回る | （バグ探し） | `readbig.pas` | `__rt_read_int`（3 つのターゲット）、`runtime.py`、OCaml の解釈実行器、Lean の `Runtime.lean` |
| 20 | `const` の文字列引数が仮引数の最大長で切られず、短い実引数では `s[High(s)]` が隣のデータを読む | （バグ探し） | `conststr.pas`、`constvarstr.pas` | `lower.argument`・`const_string`、Lean と OCaml も |
| 21 | `forward` の関数の本体が結果の型を省けない | （バグ探しで、コードを読んで） | `fwdresult.pas`、`test_front_errors.py` の `fwdresult` | `parser.heading`・`semant.check_heading_again`、Lean と OCaml も |
| 22 | `Char` どうしの `+` が、片方がリテラルでないと誤り | （バグ探しで、コードを読んで） | `charconcat.pas` | `semant.binary`、Lean と OCaml も |
| 23 | `SizeOf(String)`・`SizeOf(string[5])` が構文の誤り | （バグ探しで、コードを読んで） | `sizeofstr.pas`、`test_front_errors.py` の `stringtype` | `parser.designator`・`semant.type_or_expr`、Lean と OCaml も |
| 24 | `^String` が構文の誤り | （バグ探しで、コードを読んで） | `ptrstring.pas` | `parser.type_`・`semant`（一番外の `string`）、Lean と OCaml も |
| 25 | 集合とポインタの型付き定数が「constant expression expected」 | （バグ探しで、コードを読んで） | `typedsetconst.pas`、`test_front_errors.py` の `setconstexpr` | `semant.check_init`・`lower.encode_init`、Lean と OCaml も |
| 26 | 集合の定数式（`L - ['q']`）が書けない | （バグ探しで、コードを読んで） | `setconstexpr.pas` | `semant.const_decl`・`set_value`、Lean と OCaml も |
| 27 | `Char` の集合と整数の集合が混ざっても通る（`v := ['a']` に `set of 0..63`） | （バグ探しで、コードを読んで） | `test_front_errors.py` の `setmix`、OCaml の `bad/b310` | `semant.set_cons`・`binary`・`comparison`・`types.show`、Lean と OCaml も |

**バグ 1 — `[] = []` で下降が落ちる**（`examples/emptyset.pas`、`KNOWN_BUGS` の `empty-set-compare`）。

```
program a; var b: Boolean; begin b := [] = []; WriteLn(b) end.
```

空の集合の型には要素の型がなく（`<error>`）、`lower.binary` の `is_scalar` → `types.bounds` が
`TypeError: not an ordinal type: <error>` を投げます。意味解析が通すのだから、下降も扱えるべきです。
**直し方：** `types.is_small_set` が、要素の型が `<error>`（つまり `[]` どうし）の集合を、1 つの
レジスタに入る小さな集合と見なすようにしました。空の集合はどの集合型とも比べられるので、一番小さい
形で十分です。

**バグ 2 — `li` が GNU as と違う語になる**（`test_li_near_maxint_as_gnu`）。値が
`0x7FFFFFFFFFFFF800` から `MaxInt` のとき、`li_sequence` は `addiw 1; slli 63; ...` を出しますが、
GNU as は `addiw -1; slli 63; ...` を出します。値は同じなので動作は正しく、バイトが違うだけです。
`(v - lo) >> 12` を 64 ビットで折り返していないためです。**直し方：** `sable/asm/isa.py` で
`hi = sext(v - lo, 64) >> 12` としました。詳しくは [13 章](13-asm.md#li-の展開)にあります。
直るまでは試験を xfail にし、ランダムな命令の列からはこの範囲の値を除いていました。今は除かず、
境界の値 `MaxInt - 2048` と `MaxInt - 2047` を多めに引きます。

同じ比較で調べ直したところ、もう 1 つ違いがありました。`li zero, -2147483648` のように、書き込み先が
`zero` で `lui` だけで作れる値のとき、GNU as は余分な `addiw zero, zero, 0`（`sext.w`）を付けます。
GNU as の判定の癖で、どちらも何もしない命令の列なので、合わせていません（13 章、`test_li_zero_as_gnu`
が xfail で記録）。ランダムな命令の列ではこの組み合わせだけ書き込み先を `t0` に替えています。

**バグ 3 — 定数の `Succ`・`Pred` が 64 ビットで折り返さない**（`examples/predmin.pas`、`succ-pred-fold`）。

```
program PredMin;
begin
  WriteLn(Pred(-9223372036854775807 - 1));
  WriteLn(Succ(9223372036854775807))
end.
```

意味解析の畳み込みが折り返さないので、解釈実行器は `-9223372036854775809` と `9223372036854775808`
を印字し、機械語は `9223372036854775807` と `-9223372036854775808` を印字します。
`test_folding_agrees_with_run_time` が見つけました。**直し方：** 意味解析で `Succ`・`Pred` を
畳むときに、他の算術の畳み込みと同じ `wrap` で 64 ビットに折り返すようにしました。

**バグ 4 — `-O0 --regalloc=naive` で分岐が届かない**（`examples/farbranch.pas`、`naive-long-branch`、
`test_far_branch_with_own_linker`）。ループの本体が長いと、自前のリンカが

```
sable: .Lsable_main.B5 is out of reach from 0x100fc: branch offset 8472 does not fit in 13 bits
```

で止まります。`select` は割り付けの前の命令数（900 を超えるか）で長い分岐を使うか決めますが、naive の
割り付けは退避の `ld`・`sd` で関数を何倍にも膨らませます。割り付けの後で長さを見直すべきです。
GNU ld は分岐を緩和するので、`tests/test_examples.py`（GNU でリンクする）では表に出ず、
自前のリンカで試す `test_props_programs.py` の方で確かめています（直るまでは xfail でした）。
**直し方：** `compiler.py` が、まず短い分岐で選択して割り付け、割り付けた後のコードが ±4 KiB
（1024 命令）を超えうるのに短い分岐が残っていれば（`target/riscv64.py` の `out_of_reach`）、
長い分岐で選択し直して割り付け直すようにしました。

**バグ 5 — 範囲外の定数を Byte に入れても切り詰めない**（`examples/byteconst.pas`）。`{$R-}` で
`b := -1` が、`b` がレジスタにあれば `-1`、メモリにあれば `255` を印字しました。ユニットに分けると
大域変数がメモリに移るので、`test_units_keep_the_meaning` が見つけました。**直し方：** 性質の試験を
書いている間に、別の作業で `lower.py` の `store` が、Byte に定数を入れるときに `v & 255` を入れるように
なりました。

**バグ 6 — Byte の値引数に範囲外の値を渡すと、置き場所で結果が変わる**（`examples/byteparam.pas`）。
バグ 5 の周りのコードを読んで見つけました。`{$R-}` で Byte の値引数に 300 を渡すと、引数がレジスタに
あれば `300`、入れ子の手続きが読むためにメモリにあれば `44` を印字します。値引数を渡すことは代入
なので、どちらも `44` であるべきです。**直し方：** 下降が、Byte の値引数に幅の広い値を渡すとき、
呼び出す側で `and 255` を掛けるようにしました（定数ならその場で切り詰めます）。

**バグ 7 — 実行時の `Chr` がバイトに切り詰めない**（`examples/chrwrap.pas`）。
`test_folding_agrees_with_run_time` が見つけました。

```
program ChrWrap;
var i: Integer;
begin
  i := -134;
  WriteLn(UpCase(Chr(i)), UpCase(Chr(-134)))
end.
```

意味解析は定数の `Chr(-134)` を `-134 mod 256 = 122`、つまり `'z'` に畳み、`UpCase` で `'Z'` に
なります。実行時の `Chr(i)` は値をそのまま Char として扱っていたので、`UpCase` の「`'a'` 以上
`'z'` 以下か」の比較が −134 で偽になり、`'z'` にならないまま（印字は下位バイトの `'z'`）でした。
Char の値は印字すれば下位バイトしか出ないので、比較を通るまで違いが見えません。**直し方：** 下降が
定数でない `Chr` の引数に `and 255` を掛けるようにしました。同じ直しを Lean の `sablec` と OCaml の
移植の下降にも入れてあります。

**バグ 8 — `[i] + [j] = g` で、`g` のビットを番地として渡す**（`examples/setleft.pas`、
`set-left-in-memory`）。`thorough` の実行で `test_machine_code_agrees_with_interpreter`
が、80 行ほどのプログラムが qemu で落ちる（SIGSEGV）ことを見つけました。Hypothesis の縮小は時間切れで
大きいまま残ったので、行を 1 つずつ消す素朴な最小化（ddmin）と手で、次まで縮めました。

```
program a;
var g: set of 0..63; i, j: Integer;
begin
  WriteLn([i] + [j] = g)
end.
```

`set of 0..63` の `g` は 1 つのレジスタに入る小さな集合です。`[i]` は要素が Integer なので、
相手の型が分からない `[i] + [j]` はメモリに置く大きな集合になります。比較は左の型で下降され、
`__rt_set_eq(%38, %32)` の `%32` に `g` の**ビットそのもの**（ここでは 0）を番地として渡します。
機械語は番地 0 を読んで落ち、解釈実行器は落ちずに間違った答えを出します（`g := [0, 1]; i := 1` で
`[i] + [j] = g` は TRUE のはずが FALSE）。`<=`、`>=` も同じで、`g = [i] + [j]` のように小さい方が
左なら正しく動きます。（見つけた時点では、比較の下降で小さい方をメモリに広げる直し方を考えていました。）直るまで、生成器は左が大きく右が小さいときに左右を入れ替えて
（`<=` と `>=` も入れ替えて）避けていました。

直し方：調べると、比較だけでなく、表現の違う集合が出会うところがほかにもありました。
`b := g`（小さい集合を大きな集合へ代入）は `g` のビットを番地として `memcpy` し、
`([i] + [j]) + g` も同じように壊れていました。そこで下降に `set_value(e, st)` を足し、集合の値を
`st` の表現にそろえます。小さい集合を大きくするときは 32 バイトの一時領域を `memzero` して、
先頭 8 バイトにビットを書きます（要素 k はバイト k÷8 のビット k mod 8 なので、リトルエンディアンの
64 ビットの書き込みと同じ並びです）。大きな集合を小さくするときは先頭 8 バイトを読みます（要素 0..63）。
これを比較（どちらかが大きければ大きい方で比べる）、`+`・`-`・`*`（意味解析で、どちらかが大きければ
結果も大きな集合にする）、代入、値引数で使います。回帰試験は `examples/setmix.pas` で、
すべての形を解釈実行器と機械語で比べます。

**バグ 9 — Lean の `sablec -O0` でブロックのラベルが 1 つ消える**（`examples/whilefalse.pas`）。
当時の `test_three_implementations_agree`（3 つの実装の `.s` をバイト単位で比べた性質。§2.7）が最初の実行で見つけました。Hypothesis が縮めたもの（使われない
型の宣言が 4 つ、このループ、最後の `WriteLn`）から、手で削ると次になります。

```
program WhileFalse;
var c: Integer;
begin
  while (c < 1) and False do
    c := c + 1;
  WriteLn(c)
end.
```

下降した直後は `B0: jump B2`、`B2: if %32 < 1 goto B5 else B4`、`B5: jump B4` です。`tidy` のジャンプの
短絡（`thread_jumps`）はブロックを 1 回ずつ順に見るので、`B0` の `jump B2` を見た時点では `B2` はまだ
分岐で、短絡しません。後で `B2` の両方の行き先が `B4` になり、`B2` は `jump B4` だけのブロックになります。
`tidy` は 1 回では動かなくなる点（不動点）まで行かないのです。Python と OCaml は `-O0` で `tidy` を
1 回掛け、`B2` のラベルが `.s` に残ります。Lean の `compileO0` は `quad` のダンプのために `tidy` を掛け、
`Back.compileFunction` の中でもう一度掛けていたので、2 回目に `B0` が `B4` へ直に飛び、`B2` が
届かないブロックとして消えました。動作は同じで、`.s` が 1 行違うだけです。例題の `.s` は
`test_sablec.py` が比べていましたが、この形の例題がありませんでした。**直し方：** `Back.compileFunction`
に `tidied` を足し、`compileO0` は `tidy` したものを渡して 2 度目を掛けないようにしました（Python の
`tidy` を直して不動点まで回すと、Python・OCaml・Lean の全ての例題の `.s` が変わるので、基準の
Python に合わせました）。

**バグ 10 — `[] = [k]` で k = 255 が落ちる**（`examples/emptyleft.pas`）。リテラルを変数に
置き換えたプログラム（`hoist=True`）で、`[] = [255]` の畳み込みは FALSE、`[] = [k]` の実行は TRUE でした。
集合の構成子は、比べる相手の型をもらいます（[2 章](02-semant.md)）。左の `[]` は要素がないので型が
決まらず、要素の型のない小さい集合（0..63、1 レジスタ）です。それを右の `[k]` がもらうと、
255 は小さい集合に入らないので落ち、`[k]` も空になっていました。`[k] = []` の向きでは右の `[]` が
`[k]` の型（0..255）をもらうので正しく、向きで答えが変わっていました。

直し方は、要素の型のない集合型を「求める型」として渡さないことです。`[k]` は自分の要素から
0..255 の集合になり、左の `[]` はその型をもらい直します。その副作用として、`[] = [300]` と
`[] <= [k, 300]` も、`[300] = []` が前からそうだったのと同じく「constant set element out of range」で
拒まれるようになりました。

バグ 11 から後は、性質の試験ではなく、フロントエンドを読んで小さなプログラムを試すバグ探しで
見つけたものです。

**バグ 11 — 文字列の定数への添字で下降が落ちる**（`examples/strconstidx.pas`）。
`const C = 'abc'` の `C[i]`、`Ord(C[0])`、ユニットの定数 `U.s[1]`、`function G: string` の `G[3]` は
意味解析を通るのに、`lower.place` が名前を変数と決めつけて（`assert isinstance(sym, VarSym)`）落ちて
いました。**直し方：** 変数でも `with` のフィールドでもない名前は、関数の結果や文字列リテラルと同じく
値を作業領域に作り、その番地に添字を付けます（[3 章](03-quad.md)）。関数の本体の中の `G[3]` は、
`G` だけを書いたときと同じく `G` の再帰呼び出しです。`C[1] := 'x'`・`G[1] := 'x'` は前と同じく
「cannot assign to this expression」です。

**バグ 12 — `with` を通すと `const` 引数を書き換えられる**（`examples/constwith.pas`）。

```
procedure P(const r: TR); begin with r do a := 5 end;
```

は通り、呼び出し側の変数が 5 になっていました。`with r do V(a)`（`var` 引数）、`Inc(a)`、`Read(a)`、
`Str(1, s)` も同じです。`Checker.const_root` は指示子を根の名前までたどりますが、根が `WithField`
だと「const 引数ではない」と答えていたからです。**直し方：** `WithField` なら、その `with` 文の
レコードの式へ続けてたどります（[2 章](02-semant.md)）。誤りの位置はフィールドの名前の位置です。

**バグ 13 — `Str(i:w, s)` が整数の幅を無視する**（`examples/strwidth.pas`）。`Str(12:10, s)` が
`'12'` で、`Write(12:10)` と違っていました。実数の `Str(x:w:d, s)` は幅と桁を SysReal の `StrReal` に
渡していましたが、整数の `__rt_int_str` は幅の引数を持っていませんでした。**直し方：** `__rt_int_str` に
第 4 引数として幅を足し（3 つのターゲットの `rt.s`、Python の `runtime.py`、OCaml の解釈実行器）、
`Write` と同じく空白を詰めてから最大長で切ります（[9 章](09-emit.md)）。幅の式は `Write` と同じく値より
先に評価します。`Str` の畳み込みはないので、他に合わせる所はありません。

**バグ 14 — LFTR の終わりの番地が回る**（`examples/lftrbreak.pas`）。

```
for i := 0 to 2305843009213693955 do
begin s := s + a[j]; j := j + 1; if j = 7 then Break end
```

は `-O` で 4 周で出て、`28 7` でなく `10 4` を書いていました（全てのターゲット）。LFTR
（[21 章 §4](21-backopt.md)）は `if i = n` を `if q = q₀ + (n − i₀)·c` に替えますが、この右辺は 2⁶⁴ で
回ります。`(n − i₀)·8 = (2⁶¹ + 3)·8` は 2⁶⁴ を法として 24 になり、`q` は 3 回進んだところでそこへ
着きました。「2⁴⁴ 周回らない限り同じ」という前の説明は、ループが `n − i₀` 周すべて回るときにしか
成り立たず、`Break`、別の判定、`Halt`、実行時の誤りで先に止まるループでは崩れます
（`examples/lftrtrap.pas` は範囲検査の誤り 201 の代わりに `10 4` を書いていました）。

直し方は、置き換えてよいときを `_lftr_safe` で確かめることです。`c` が奇数のとき、`n` と `i₀` が
定数で `(n − i₀)·|c| < 2⁶⁴` のとき、または判定が唯一の出口で `i = n` のとき抜ける向きで、ループに呼び出しも検査も内側の
ループもなく、`q` を通る読み書きが毎周走るときです（理由は 21 章 §4）。Lean の `lftrSafe` と
OCaml の `lftr_safe` も同じ規則です。

**バグ 15 — 解釈実行器のメモリが 32 MiB**（`examples/bigmem.pas`）。性質の試験ではなく、3 つの実装を
大きな入力で比べるバグ探しで見つけたものです。言語は 1 つ 64 MiB までの変数を許し、機械語のヒープは
`brk` で伸びるのに、Python と OCaml の解釈実行器はメモリを 32 MiB に固定していたので、64 MiB の
大域変数は「bad address」、1 MiB の `New` 40 回は Runtime error 203 で止まりました。直し方：
メモリをデータとスタックの分から始め、ヒープに合わせて伸ばします（1 GiB まで。
[3 章 §11](03-quad.md)）。

**バグ 16 — OCaml の解釈実行器で `[0..MaxInt]` が空**（`examples/setrangemax.pas`）。`__rt_set_range` の
OCaml 版が、範囲の両端を `Int64.to_int` で `int`（63 ビット）にしてから 0..255 に切っていたので、
2^62 以上の端が負に折り返り、`i := 0; j := MaxInt; b := [i..j]` が空の集合になりました。直し方：
`Int64` のまま切ってから `int` にします。

**バグ 17 — `{$R+}` でも値引数と `Read` を検査しない**（`examples/rcheckarg.pas`、`rcheckread.pas`）。
`{$R+}` の下で、部分範囲型への代入と関数の結果（関数の名前への代入）は Runtime error 201 になるのに、
`procedure P(x: Small)`（`Small = 1..10`）を `P(t * 3)`（t = 5）と呼ぶと 15 がそのまま渡り、`Read(v)`（`v: 1..10`）に
11 を読むと 11 が入っていました。`rcheck` の印が代入・添字・`^` にしかなく、呼び出しにはなかったからです。
**直し方：** 構文解析器が `Call` にも `(` の所の `rcheck` を付け、下降が値引数（`const` も）と `Read` の
値に代入と同じ `range_check` を掛けます（[3 章 §10](03-quad.md)）。`{$R-}` の下では前と同じく検査しません。

**バグ 18 — 通るべきでない宣言と `case` ラベル**（`test_front_errors.py` の `caseconst`・`funcname`・
`forward2`、OCaml の `bad/b300`〜`b302`）。`Byte` の選択子に `case b of 300:` と書くと、決して当たらない
腕が黙って通っていました。Turbo Pascal と同じく `constant out of range`（型付き定数の範囲外と同じ文言）に
します。選択子の型は式の型なので、`{$R-}` の下で実際に 256 になりうる `Succ(b)` でも、
`case Succ(b) of 256:` は誤りになりました（`Succ` の型は `b` と同じ `Byte`。付録 A §5）。`function f(f: Integer): Integer` と `function f: Integer; var f: Integer;` も通っていました。
関数の中では関数の名前が結果を表すので、Turbo Pascal は「Duplicate identifier」です。
`'f' is already declared in this scope` にします。調べてみると `procedure q(a: Integer; var a: Char)`
（同じ名前の 2 つの引数）も通っていたので、一緒に直しました（`new_routine`）。同じ手続きの `forward` を
2 度書くのも通っていたので、同じ誤りにしました（`routine_decl`）。[2 章](02-semant.md)を見てください。
OCaml の `bad/b137.pas`（8 つの引数の 1 つが関数と同じ名前 `f`）は、これで誤りになりました。

**バグ 19 — 大きすぎる整数の `Read` が回る**（`examples/readbig.pas`）。`__rt_read_int` は数字ごとに
`v * 10 + d` を 64 ビットで計算するだけだったので、`18446744073709551617`（2⁶⁴ + 1）は 1 と読めて
いました。**直し方：** 数字のない入力と同じく Runtime error 106 にします。掛ける前に「v ≤ 上限 ÷ 10」、
足した後に「v ≤ 上限」を符号なしで比べます。上限は 2⁶³ − 1、`-` の後なら 2⁶³ なので、ちょうど
`-9223372036854775808` は読めます（[9 章](09-emit.md)）。3 つのターゲットの `rt.s`、Python の
`runtime.py`、OCaml の解釈実行器を直し、Lean の `Runtime.lean` は `tests/gen-runtime.sh` で作り直しました。

**バグ 20 — `const` の文字列引数が切られない**（`examples/conststr.pas`）。`procedure P(const s: S5)` に
`string[10]` を渡すと、`s` は 10 文字のままで、`Length(s) = 10` なのに `High(s) = 5`、`{$R+}` では
`s[7]` が Runtime error 201 でした。値引数なら呼ばれた側が 5 文字に切って写します。付録 A §4 は
`const` を「値渡しと同じ意味」と定めているので、値引数に合わせます。逆に実引数が短いと、`{$R+}` が
許す `s[High(s)]` が実引数の領域の外を読みました。`procedure P(const s: S7)` の `P('ab')` の `s[7]` は
リテラルの隣の読み出し専用のデータで、解釈実行器では 0、機械語では 110 や 116 でした（機械語と解釈
実行器を比べる性質の試験で見つかったもの）。**直し方：** 呼ばれた側がいつも、最大長で切られ `s[High(s)]`
まで定まった自分の `High(s) + 1` バイトを見られるようにします。最大長が仮引数と同じ文字列は前と同じく
番地で渡し、定数は 0 で埋めて読み出し専用の領域に置き、他は 0 にしたフレームの作業領域に写します
（[3 章 §10](03-quad.md)）。下降で決まるので `-O` と `-O0` で同じです。

後の見直しで、この「最大長が仮引数と同じなら番地で渡す」にも穴が見つかりました
（`examples/constvarstr.pas`）。`var` の文字列引数には型より長い文字列を渡せる（`procedure V(var v: S3)` に
`string[10]`、[2 章](02-semant.md)）ので、`V` の中の `v` は型が `string[3]` でも 8 文字を持ちえます。
`V` から `procedure Show(const s: S3)` に `Show(v)` と渡すと、番地のままなので `[abcdefgh] 8 3` と、また
`Length(s) > High(s)` でした。**直し方：** 実引数が `var` の文字列引数（`var_string_param`）なら、最大長が
同じでも写します。他に型の最大長が中身の上限にならない場所も調べました。`with` が見せるのはレコードの
フィールドで、`var` のレコード引数のフィールドも型は宣言どおりです。`^S3` に `^S10` は代入できません
（行き先の型が同じでなければならない）。型のない `Pointer` を通した読み替えだけは、どの使い方でも
型を偽れるので扱いません。

バグ 21 から 26 は、本（付録 A と 1・2 章）や Turbo Pascal が書けるとしているのに、フロントエンドが
拒んでいたものです。

**バグ 21 — `forward` の関数の本体が結果の型を省けない**（`examples/fwdresult.pas`）。
`function F(n: Integer): Integer; forward;` の後の `function F; begin ... end;` が
「':' expected but ';' found」でした。付録 A は引数の並びと結果の型を省けると書き、1 章の文法は `":"`
を必ず求めていて、本の中で食い違っていました。Turbo Pascal に合わせ、省けるほうに揃えました。
**直し方：** `Parser.heading` は関数でも `;` が来れば結果の型なしで読み、関数だったこと
（`Routine.function`）を覚えます。省いてよいかは意味解析が決めます。`forward` の宣言の本体なら
`check_heading_again` が結果の型も省いた見出しと突き合わせ、そうでなければ
「the function 'F' needs a result type」です。手続きの `forward` に `function P;` の本体を書くと、
見出しが合わないことになります。

**バグ 22 — `Char` どうしの `+`**（`examples/charconcat.pas`）。`c + c`、`c + Chr(66)`、
`const A = 'a'; B = A + A` が「operator '+' on Char and Char」でした。`Checker.binary` は、片方が
文字列の型かリテラルのときだけ連結にしていたからです（`A + #66` は `#66` がリテラルなので通って
いました）。**直し方：** 両方が `Char` か文字列なら連結にします。両方が定数なら畳みます。

**バグ 23 — `SizeOf(String)`**（`examples/sizeofstr.pas`）。`string` は予約語なので、式の中に書けません
でした。**直し方：** `factor` と `designator` が予約語 `string` を名前 `string` として読み、一番外の
有効範囲に型 `string` を置きました。`SizeOf`・`Low`・`High` の引数が `string[n]` なら、その文字列型を
使います（`type_or_expr`）。ほかの場所の `string` は「type 'string' used as a value」です。

**バグ 24 — `^String`**（`examples/ptrstring.pas`）。`^` の後には名前しか読めませんでした。
**直し方：** `^string` を、行き先が型 `string` の `TPointer` にします。

**バグ 25 — 集合とポインタの型付き定数**（`examples/typedsetconst.pas`）。`check_init` が値を
`Info.consts` にだけ探し、集合の構築子と `nil` はそこにないので、「constant expression expected」でした。
**直し方：** 集合の型なら集合の定数式（バグ 26）を、ポインタの型なら `nil` を受け付けます。
`encode_init` は集合の要素のビットと 8 バイトの 0 を `.data` に書きます。

**バグ 26 — 集合の定数式**（`examples/setconstexpr.pas`）。集合の定数は構築子しか書けず、
`const M = L - ['q']` も `N = L` も「constant expression expected」でした。**直し方：** `set_value` が、
定数だけの構築子・集合の定数の名前・それらの `+`・`-`・`*` の要素を計算します（どの集合も 0..255 の
外は持たないので、その中だけ）。定数の宣言では、その要素から構築子を作り直して `ConstSym` に持つので、
下降は前と同じ形のままです。

この 6 つを直すついでに、2 つの小さな食い違いも直しました。定義のない `forward` の手続きの誤り
「forward routine 'k' is never defined」が名前を小文字で出していたのを書いたとおりの綴りに、
`High(x)` の `x` が誤りのときに続けて出ていた `high of <error>` を出さないようにしました。

**バグ 27 — `Char` の集合と整数の集合が混ざる**（`test_front_errors.py` の `setmix`、OCaml の
`bad/b310`）。`var v: set of 0..63` への `v := ['a']`、`const K: set of Char = [1]`、`['a'] + [1]` が
通っていました（`v := ['a']` は `65 in v` が偽になるだけで、何も知らせません）。集合の構築子は置かれた
所の集合の型をもらう（`set_cons` の `want`）のに、要素がその型の族かを見ていなかったからです。
`same_ordinal_family` は正しく `Char` と `Integer` を分けますが、構築子の型を決めるときには呼ばれず、
集合どうしの `+`・`-`・`*` と比較も、両方が集合なら族を見ずに通していました（`s = t` に
`set of 0..10` と `set of Char`）。**直し方：** 要素の族が求められた集合と違う構築子は、求めを無視して
要素の型の集合（`['a']` なら Char の集合）になり、置かれた所が「cannot assign set of Char to set of 0..63」
「cannot initialise set of Char with set of 0..255」と知らせます。集合どうしの演算と比較は、要素の族が
違えば「operator '+' on set of Char and set of 0..255」「cannot compare set of 0..10 with set of Char」です。
メッセージで構築子 `['a']` の型が `set of 0..255` と整数の集合に見えていたので、`types.show` は
`Char` の 0..255 の部分範囲を `Char` と書くようにしました（`cannot initialise Small with set of Char`）。

ついでに、宣言した手続きの名前を小文字で出していた「procedure 'myproc' used as a value」と
「'myproc' takes 1 arguments, 0 given」を、最初に宣言したときの綴りにしました（`RoutineSym.text`）。
`no field 'bar'` も書いたとおりの綴りにしました。型の名前（`'foot' is not a type`）は、構文木の
`TName` が小文字の名前しか持たないので、そのままです。

---

## 6. 残っていること

- `KNOWN_BUGS` は空です。新しいバグを見つけて、
  直るまで避けたいときは、名前を足して生成器のその形を `if "名前" in KNOWN_BUGS` で囲んでください。
- ユニットの分割は「型と大域変数」「手続きの組」「主プログラム」の形だけです。interface と
  implementation で公開する名前を絞る形、ユニットの初期化部、修飾名 `U.x` はまだ生成しません。
- 入力（`Read`・`ReadLn`）を使うプログラムは生成しません。標準入力はいつも空です。
- 移植の振る舞いの性質は、1 本のプログラムを動かして比べるだけです（Lean とは riscv64 だけ）。ユニットに
  分けたもの、診断、`--dump` の段の並び、証明書が検査器に通ることは、例題についてだけ
  `SableOCaml/test/identity/compare.sh` と `test_sablec.py` が確かめています。

---

[← 15. 動的リンク](15-dynlink.md) ／ [目次](index.md) ／ [17. Lean だけのコンパイラ →](17-sablec.md)
