# SableOCaml — 目次

SableOCaml は、Turbo Pascal に似た言語 Sable を RISC-V（RV64IM、Linux のユーザーモード）に
コンパイルする、OCaml による独立した実装です（AArch64 と x86-64 にも出力できます。[4 章](04-targets.md)）。Python の [Sable](../../Sable/doc/index.md) が
参照実装で、同じソースから**バイト単位で同じ**アセンブリ、実行形式、共有ライブラリを書くことを
目標にしています。アルゴリズムの説明は Sable の本にあるので、この本は OCaml に移すときに決めたことと、
同じバイト列にするための工夫を書きます。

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
$ ./_build/default/bin/sablec.exe examples/gcd.pas --run
$ ./_build/default/bin/sablec.exe examples/units/diamond.pas --run --dynamic
$ ./_build/default/bin/sablec.exe examples/gcd.pas --target aarch64 --run   # qemu-aarch64
$ test/identity/compare.sh        # Python の Sable とのバイト単位の比較（Python が要る）
```
