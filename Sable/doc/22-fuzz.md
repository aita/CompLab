# 22. 前半のファジング — `tests/fuzz/`, `tests/test_fuzz_front.py`

[16 章](16-props.md)の生成器は、型が合っていて必ず止まるプログラムだけを作りました。コンパイラが
**正しいプログラムを正しく訳すか**を見るためです。この章はその逆で、前半（字句解析、構文解析、
意味解析、ユニットの読み込み）に**壊れた入力**を浴びせます。ここで見たいのは訳の正しさではなく、
どんな入力でも行儀よく終わること、そして 3 つの実装（Python の `sable`、OCaml の `sablec.exe`、
Lean の `sablec`）が同じことを言うことです。

| ファイル | 中身 |
|---|---|
| `tests/fuzz/__init__.py` | プロファイル（`fast`・`thorough`）と `fuzz_settings(n)` |
| `tests/fuzz/mutate.py` | 入力の生成器。乱数の元（`Chooser`）を差し替えて、Hypothesis からも `random.Random` からも使う |
| `tests/fuzz/cross.py` | 3 つのコンパイラに同じ入力を通して比べるキャンペーン（`python3 -m tests.fuzz.cross`） |
| `tests/fuzz/cases/*.pas` | 見つけたバグの最小の再現。回帰試験 |
| `tests/test_fuzz_front.py` | Python の前半への Hypothesis の性質、回帰試験、3 つの実装の小さな比較 |

---

## 1. 性質

入力は 1 つのディレクトリです（`main.pas` と、あればユニットのファイル、`inc/`）。そこで
`main.pas -o out.s` を、ときどき `-O0`・`-c`・`--k 9`・`-I inc` を付けて、標準入力は `/dev/null` で
コンパイルします。性質は 2 つです。

**1. 行儀よく終わる。** 終了コードは 0 か 1。1 のときは標準エラーの全ての行が診断
`ファイル:行:桁: メッセージ` か `sable: ...`（`sablec:` は `sable:` と読む）。次のどれも失敗です。

| 失敗 | 何が起きたか |
|---|---|
| `Traceback` | Python の例外が外まで出た（`CompileError` 以外） |
| `Fatal error: exception` | OCaml の捕まえていない例外（終了コード 2） |
| `PANIC` | Lean の `panic!`（既定の値で先へ進んでしまうので、終了コードでは分からない） |
| シグナル | スタックあふれ（SIGSEGV）など |
| 120 秒の時間切れ | 止まらない、あるいは入力の大きさに対して指数の時間 |
| 40 秒より遅い | 同じ。並列で回すので余裕を見た値 |

**2. 3 つが一致する。** 終了コードと標準エラー（バイト単位）が Python と同じで、書いたファイル（`.s`）の
名前の集まりも同じ。移植は Python と同じ診断を出す約束ですが、`.s` の中身までバイト単位で同じである
必要はありません（[17 章](17-sablec.md)、`SableOCaml/test/identity`）。そのため `.s` は名前だけを比べ、
代わりにプログラムを動かして比べます。`-c` なしで Python が受け付けたものは、各コンパイラの `.s`
（`out.s` と、書いたユニットの `.s`）を Sable の `sable.asm` でリンクして qemu-riscv64 で動かし
（標準入力は /dev/null、10 秒まで）、標準出力と終了コードが Python のものと同じことを確かめます。
受け付けたプログラムは後半も通るので、後半が落ちないことの試験にもなっています。

Hypothesis の試験（`test_fuzz_front.py`）では、性質 1 を Python の中で直接確かめます。`front_file`
（受け付けたら `compile_module` も）が `CompileError` か結果を返すこと、`UnicodeDecodeError` は
ドライバの「not a UTF-8 text file」になるので許すこと、それ以外の例外と 60 秒の時間切れ
（`SIGALRM`）は失敗です。プロセスを起こさないので速く、失敗した入力は Hypothesis が縮めます。

---

## 2. 生成器 — `mutate.py`

生成器はどれも `Chooser`（`below(n)` で 0..n-1 を 1 つ返すもの）から引きます。キャンペーンは
`random.Random(f"{seed}/{i}")` を、試験は Hypothesis の `data.draw` を渡すので、同じ生成器が
再現できる乱数と縮む乱数の両方で動きます。元にする**コーパス**は `examples/*.pas`、
`examples/units/*.pas`、`lean/tests/front/*.pas`、`tests/fuzz/cases/*.pas` です。

| 生成器 | 作るもの |
|---|---|
| `random_bytes` | 一様なバイト列、またはコーパスに不正な UTF-8（切れた列、サロゲート `ED A0 80`、冗長な形 `C0 AF`、U+10FFFF より上、NUL、BOM、U+0085、U+2028、`\r`、`^Z`）を差したもの |
| `token_mutant` | コーパスの字句を消す・2 つにする・入れ替える・予約語や記号や別の字句に替える、途中で切る、変な文字（制御文字、NBSP、絵文字、`{`、`'`、`#$`、空白の混じった指令）を差す、別のプログラムの一部を継ぎ足す |
| `grammar_mutant` | 文法を知った変更。下の表 |
| `random_program` | 構文はおおむね正しく、名前と型を宣言済みのものからでたらめに選んだプログラム。型検査の奥まで届く |
| `unit_tree` | プログラムとユニットのディレクトリ。下の表 |

`grammar_mutant` の変更：

| 変更 | 例 |
|---|---|
| 部分木の入れ替え・写し | `begin`..`end`、`case`..`end`、`record`..`end`、`(`..`)`、`[`..`]` の組を入れ替える、片方で上書きする、内側で外側を置き換える |
| 宣言されていない名前 | 名前を 1 か所だけ `Zq17` に、あるいは全部を予約語や組み込みの名前に |
| 二重の宣言 | `var` などの直後の宣言を繰り返す、手続きを丸ごと繰り返す |
| 型の違う値 | 式の位置に `'abc'`、`nil`、`[1, 2]`、`@Main`、`(1, 2)`、`Length(1)` など |
| 悪い範囲 | `5..3`、`'z'..'a'`、`'a'..1`、`0..18446744073709551616`、`1..2..3` |
| 大きな数 | 2^63、2^64、4301 桁、`$` の後に 300 桁、`#256`、`#$100`、`1 shl 64`、`1 div 0` |
| 深い入れ子 | 10〜30000 段の括弧、単項の `-`・`not`・`@`、`^`、`[1]`、`begin`、`if`、`while`、`repeat`、`case`、レコード、配列、手続き。上限（256 段、高さ 1000）の前後を狙う |
| 広くて深いレコード | 8 欄で 8 段、64 欄で 7 段などのレコードのレコード |
| 長いもの | 30 万字の名前、長い文字列と `#65` の列、長い注釈、5000 個の文、長い式、5000 個の宣言、重なった `case` のラベル |

`unit_tree` の変更：`uses` の向きをでたらめに（循環、自分を使う、2 回書く、ない `Missing`）、
ファイルがない、ファイル名の大文字小文字が違う、ファイルが別のユニットを宣言している・プログラム
である、interface の手続きに本体がない・2 つある、implementation の `uses`、初期化部、修飾名
`U.T`・`U.F`・`U.Nothing`、組み込みと同じ名前のユニット（`Integer`、`WriteLn`）、プログラムと同じ
名前のユニット、ユニットの名前を隠す変数、ファイル名にできない長さの名前（252 字以上）、`-I` の
ディレクトリに置いたユニット。最後に、どれか 1 つのファイルを上の生成器でさらに壊します。

生成器の出力は 2 MiB までです（それより大きくなる変更は捨てます。最初の版は長い名前を何度も
長くして 1.5 GB のファイルを作り、メモリが尽きました）。

---

## 3. 動かし方

```
$ python3 -m pytest -q tests/test_fuzz_front.py                          # fast。25 秒ほど
$ SABLE_FUZZ_PROFILE=thorough python3 -m pytest -q tests/test_fuzz_front.py   # 50 倍
$ python3 -m tests.fuzz.cross --n 2000 --seed 7                          # 3 つの実装で 2000 個
$ python3 -m tests.fuzz.cross --seed 7 --only 1234                        # その 1 つをやり直す
```

プロファイルは `SABLE_FUZZ_PROFILE` で選びます（16 章の `SABLE_HYPOTHESIS_PROFILE` とは別で、
Hypothesis の設定を全体には読み込まず、各試験に `@fuzz_settings(n)` で付けます。片方がもう片方の
設定を変えてしまわないためです）。`fast` は生成器ごとに 50〜100 個、1 例 10 秒の期限、`thorough`
はその 50 倍で期限なしです。

`test_fuzz_front.py` の後半は、OCaml か Lean の `sablec` が作ってあるときだけ動きます（なければ
skip）。`tests/fuzz/cases/*.pas` の 1 つ 1 つと、キャンペーンの最初の 40 個を 3 つで比べます。

キャンペーン（`cross.py`）は Python、`../SableOCaml/_build/default/bin/sablec.exe`、
`lean/.lake/build/bin/sablec` のうちあるものを使います（`SABLEC_OCAML`・`SABLEC_LEAN` で差し替え）。
入力ごとにコンパイラごとの写しのディレクトリで動かし、失敗した入力は `--save`（既定は一時ディレクトリの
`sable-fuzz/`）に `s<seed>-i<番号>/` として、入力（`src/`）、オプション（`args`）、理由（`why`）、
各コンパイラの標準エラーと終了コード、書いた `.s` を残します。

```
$ python3 -m tests.fuzz.cross --n 40
fuzz: 40 inputs (1 accepted, 1 of them run, 39 rejected), seed 0, py, ml, lean: 0 failing, 1 s
```

回帰の入力は 3 か所でも試します。`lean/tests/front.sh` は `tests/fuzz/cases` を Lean の前半と比べ
（受け付けるものは実行の出力、誤りは診断）、`SableOCaml/test/identity/driver.sh` は OCaml の
`sablec` と比べ（終了コード、診断、`--interp` と `--run` の出力。`.s` の違いは参考として数えるだけ）、誤りになるものは `tests/test_front_errors.py`・`front.sh` の
`check_error`・`SableOCaml/test/front/bad/b232.pas`・`b233.pas` にも入れました。

---

## 4. 見つけたバグ

3 つの実装はすでに何度も見直してあり（`test_front_errors.py` の項目はその跡です）、字句・構文・
型のメッセージは何千個の入力でも 1 文字も食い違いませんでした。見つかったのは、どれも
「普通は書かない大きさや文字」の所です。

### 4.1 長すぎるユニット名で Python が例外 — `cases/longunit.pas`

`uses` に 300 字の名前を書くと、Python はファイル `aaa…a.pas` を探す `Path.is_file()` で
`OSError: [Errno 36] File name too long` を受け、トレースバックを出して終わりました。
`is_file` が黙って `False` にするのは「ない」類のエラー（`ENOENT` など）だけで、`ENAMETOOLONG` は
そのまま投げます。OCaml と Lean は「ない」と読んで `unit '…' not found` を出していました。直し方：
`driver.py` の `_is_file` で `OSError` を `False` にし、OCaml・Lean と同じ診断にしました。

### 4.2 指令の前後の空白が 3 つとも違った — `cases/directive.pas`

`{$R+<VT>}` の `R+` を Python は `str.strip()` で切り出していました。これは Unicode の空白を
全部（垂直タブ、`\x1c`〜`\x1f`、NBSP、U+2028 …）取ります。OCaml の `strip_ascii` は空白・タブ・
改行・復帰・改ページ・垂直タブを、Lean の `String.trim` は空白・タブ・改行・復帰だけを取ります。
その結果、範囲検査が入るかどうか（`.s`）が実装で変わりました。

| 指令 | Python | OCaml | Lean |
|---|---|---|---|
| `{$R+<VT>}` | 検査あり | 検査あり | なし |
| `{$R+<FS>}`（`\x1c`） | あり | なし | なし |
| `{$<NBSP>R+}` | あり | なし | なし |
| `{$R+<FF>}` | あり | あり | なし |

直し方：字句の間の空白（`lexer.py` の `BLANKS` = 空白・タブ・復帰・改行・改ページ）だけを取る
ことにしました。Python は `strip(BLANKS)`、OCaml は `strip_ascii` から垂直タブを外し、Lean は
`Lexer.trimBlanks` を足しました。今は 3 つとも、`{$R+<VT>}` などは何もせず、`{$R+<FF>}` は検査を
入れます。

### 4.3 レコードのレコードで指数の時間 — `cases/widerec.pas`

64 欄のレコードを 7 段重ねると、3 つとも 120 秒で終わりませんでした。8 欄で 8 段（8^8 個の
`Char`、16 MiB。これは正しいプログラム）でも Python は 25 秒掛かりました（直した後は 0.1 秒）。
レコードの整列 `align_of` が、使うたびに全ての欄の整列を再帰で求めていたためです（欄の型も
レコードなら、またその欄を全部）。宣言で 1 回、欄を 1 つ足すたびに 1 回、下降で変数ごとに 1 回
呼ばれ、どれも葉の数（8^8）に比例しました。直し方：レコードの型に整列を持たせ（Python の
`RecordT.align`、OCaml の `ralign`、Lean の `.record` の 4 つ目の引数）、宣言のときに直下の欄から
1 回だけ求めます。

### 4.4 2^63 バイトを超えるレコード — `cases/bigrecord.pas`

4.3 を直すと、次は大きさです。配列は 1 つ 64 MiB までですが、レコードには上限がなく、64 MiB の
配列 64 個のレコードを 7 段重ねると 2^68 バイトになります。Python は `.zero 2^68` と
`li a0, 2^68` を書き（自前のアセンブラが誤りにする）、OCaml は `int`（63 ビット）があふれて
大きさ 1 のレコードにし、Lean は `li` で 64 ビットに切り詰めました。直し方：配列と同じく、
レコードも 1 つ 64 MiB まで（`record is too large`、[付録 A](A-language.md)）。欄は 1 つ 64 MiB 以下、
欄の数も限られるので、どの大きさも 2^62 から遠くなります。

---

## 5. 回した量

| 回 | 入力 | 受理 | 誤り | 時間（4 コア、ほかの仕事と共有） | 見つけたもの |
|---|---|---|---|---|---|
| seed 0 | 1500 | 97 | 1403 | 116 秒 | なし（`random_program` を足す前） |
| seed 1 | 3000 | 192 | 2808 | 387 秒 | 遅いだけ（2 万個の文で 25 秒。線形なので閾値を上げた） |
| seed 2 | 4000 | 244 | 3756 | 811 秒 | 1.5 GB の入力（生成器のバグ。2 MiB に制限） |
| seed 3 | 6000 | 335 | 5665 | 647 秒 | なし（4.1〜4.4 を直した後） |
| seed 4 | 5000 | 281 | 4719 | 404 秒 | なし（ユニットの名前の変化を足した後） |
| Hypothesis `thorough` | 約 2.5 万 | | | 327 秒 | なし（Python の中で、生成器ごとに 2500〜5000 個） |

4.1〜4.4 は、キャンペーンの合間に生成器を広げながら、ディレクトリの形や大きさの端を手で試して
見つけたものです（4.2・4.3 の形は今は生成器にあります）。

---

## 6. 残っていること

- コマンド行（`-I` の綴り、ないファイル、出力先に書けないとき）はでたらめにしていません。これは
  `SableOCaml/test/identity/driver.sh` が手で書いた場合を比べています。
- `--target aarch64`・`x86_64` では回していません。前半は機械によらないので、比べるのは RISC-V の
  `.s` だけです。
- メモリの使い方は比べていません。30 万字の名前などで Lean の `sablec` は Python より多く使いますが、
  入力の大きさに比例する範囲です。
- `random_program` は型の合わないプログラムがほとんどです（合うものは 16 章の生成器の仕事です）。

---

[← 21. 順位表の後で](21-backopt.md) ／ [目次](index.md) ／ [23. 実数 →](23-real.md)
