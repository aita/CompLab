#!/bin/sh
# ../sable/runtime/rt.s から SableC/Runtime.lean を作る（rt.s を Lean の文字列リテラルにする）。
# 使い方: lean/ で `sh tests/gen-runtime.sh > SableC/Runtime.lean`
# 引数にファイルを渡せばそれを読む（既定は ../sable/runtime/rt.s）。
cd "$(dirname "$0")/.." || exit 2
python3 -I - "${1:-../sable/runtime/rt.s}" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read()
esc = src.replace("\\", "\\\\").replace('"', '\\"').replace("\t", "\\t").replace("\r", "\\r")
lines = esc.split("\n")
# 継続行の先頭の空白は読み飛ばされるので、最初の空白だけ `\x20` と書く
lines = ["\\x20" + l[1:] if l[:1] == " " else l for l in lines]
# 各行の改行は `\n` で書き、行末の `\`（文字列の継続）で物理的な改行を読み飛ばさせる
body = "\\n\\\n".join(lines)
print("""/-
  ランタイム：`sable/runtime/rt.s` をそのまま文字列にしたもの。出力のアセンブリの末尾に付ける。
  自動生成：`sh tests/gen-runtime.sh > SableC/Runtime.lean`（手で書き換えないこと）。
  同じであることは `tests/back.sh` が確かめる。
-/
namespace SableC

def runtimeSource : String := "\\
""" + body + """"

end SableC""")
PY
