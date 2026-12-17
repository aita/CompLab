# SableOCaml — 目次

SableOCaml は、Turbo Pascal に似た言語 Sable を RISC-V（RV64IM、Linux のユーザーモード）に
コンパイルする、OCaml による独立した実装です（AArch64 と x86-64 にも出力できます。[4 章](04-targets.md)）。Python の [Sable](../../Sable/doc/index.md) が
参照実装で、同じソースから**同じように動く**プログラム（同じ出力、同じ終了コード、同じ実行時エラー）と
同じ診断を出すことを求めています。今の SableOCaml はアセンブリ、実行形式、共有ライブラリまで Python と
バイト単位で同じですが、それは試験の条件ではありません（移植ごとに OCaml らしい書き方を選んでよく、
試験はバイト列の違いを数えて報告するだけです）。アルゴリズムの説明は Sable の本にあるので、
この本は OCaml に移すときに決めたことと、同じ結果にするための工夫を書きます。

| 章 | 内容 | コード |
|---|---|---|
| [1. フロントエンド](01-front.md) | 字句・構文解析、意味解析、ユニット、Quad への変換 | `lib/front/` |
| [2. Quad IR と中間・後半部](02-ir-back.md) | Quad IR、SSA、最適化、命令選択、レジスタ割り付け、出力 | `lib/ir/`, `lib/back/` |
| [3. アセンブラ、リンカ、ドライバ](03-asm-link.md) | 2 パスのアセンブラ、静的・動的リンカ、`sablec`、端から端までのテスト | `lib/asm/`, `bin/`, `test/asm/`, `test/e2e/` |
| [4. 3 つの機械](04-targets.md) | `--target aarch64`・`x86_64`、`Target` のレコード、割り付けの後で決める長い分岐 | `lib/back/target.ml`, `riscv64.ml`, `aarch64.ml`, `x86_64.ml`, `common.ml` |

付録として、Sable の [付録 A（言語）](../../Sable/doc/A-language.md) と
[付録 B（ユニットと動的リンク）](../../Sable/doc/B-units-dynlink.md) が SableOCaml の仕様でもあります。

## 作り方と試し方

```
$ dune build                      # bin/sablec.exe, bin/sableas.exe
$ dune test                       # 全てのテスト（qemu-riscv64 がなければ実行のテストは飛ばす）
$ ./_build/default/bin/sablec.exe examples/gcd.pas -o /tmp/gcd.s --run   # 既定では examples/gcd.s を書く
$ ./_build/default/bin/sablec.exe examples/units/diamond.pas --run --dynamic
$ ./_build/default/bin/sablec.exe examples/gcd.pas --target aarch64 --run   # qemu-aarch64
$ test/identity/compare.sh        # Python の Sable と振る舞いを比べる（Python が要る）
```

## コードの形

Python の写しですが、OCaml らしく書くことにしています。振る舞いが Python と同じであることは変えずに、
次の決まりで書いています。

- **閉じたヴァリアントと綴りの関数**。文字列で区別していたものはヴァリアントにし、綴りは 1 つの
  `to_string` に置きます：字句（`Lexer.Kw.t`・`Sym.t`）、構文木の演算子（`Ast.unop`・`binop`）、
  Quad の演算（`Quad.op`、構成子の並びは Python の enum の順で、比較の順もこれに従います）、
  インタプリタのランタイム呼び出し（`Quadinterp.routine`）、`sablec` の機械（`Riscv64 | Aarch64 | X86_64`）・
  レジスタ割り付け（`Back.regalloc`：`Irc | Naive`）・ツールチェーン。照合は網羅的なので、増やしたときに漏れが型で分かります。
- **`.mli` が境界**。内部のあるライブラリのモジュールには `.mli` があり、外から使うものだけを見せます。
  使われなくなった値は未使用の警告（dune の dev プロファイルでは誤り）で見つかります。
- **可変はそれが正しい道具の所だけ**。Quad の命令とブロックの欄（パスがその場で書き換える）、IRC の
  ワークリスト・隣接・色の表、生存解析の配列、インタプリタのメモリ、字句・構文解析のカーソル、
  熱いパスの temp ごと・ブロックごとの大きな `Hashtbl`、意味解析の記号（同一性で比べる）。それ以外の
  局所的な `ref` と `while` は、畳み込み（`fold_left`・`fold_left_map`）と末尾再帰にしました。
  失敗が例外的でない所は `option`/`result` で返します（`Hashtbl.find_opt`、`Tbl.find_or`、
  インタプリタの `ending`）。`sablec` の引数は、argparse が 1 つずつ渡す設定を、変えない
  レコードの上に畳み込んで作ります。
- **順序の守り方**。出力に順序が出る表は、Python の dict と同じ意味の `Ordered_table`（挿入順、
  置き換えでは動かない）と、CPython の set と同じ反復順の `Probe_set` です。`Hashtbl` の反復順は
  挿入順ではないので、出力に届く反復には使いません。順序によらない集まり（`layout.ml` の自然ループの体、callee-saved の
  集合、反転する分岐）は `Set.Make (Int)` です（SSA のループ最適化のループの体 `Forest.loop.blocks` は、
  反復順が出力に届くので `Probe_set` です）。temp・ブロック・スロットの番号は作る順で決まるので、
  OCaml の引数の右から左の評価に頼らず、作る呼び出しは `let` で順に並べ、`List.map`・`concat_map`・
  `fold_left` のように前から評価するものだけを使います。誤りの並べ替えは安定な整列です。
