#!/bin/sh
# ../sable/runtime/{crt0.s,rt.s} から SableC/Runtime.lean を作る（Lean の文字列リテラルにする）。
# Python の emit.runtime_source() と同じく crt0.s（あれば）と rt.s をこの順につなぐ。
# 使い方: lean/ で `sh tests/gen-runtime.sh > SableC/Runtime.lean`
#         `sh tests/gen-runtime.sh --raw` はつないだ本文をそのまま出す（検査用）。
cd "$(dirname "$0")/.." || exit 2
python3 -I - "$1" <<'PY'
import os, sys
rt = "../sable/runtime"
src = "".join(open(os.path.join(rt, n), encoding="utf-8").read()
              for n in ("crt0.s", "rt.s") if os.path.isfile(os.path.join(rt, n)))
if sys.argv[1:] == ["--raw"]:
    sys.stdout.write(src)
    sys.exit(0)
esc = src.replace("\\", "\\\\").replace('"', '\\"').replace("\t", "\\t").replace("\r", "\\r")
lines = esc.split("\n")
# 継続行の先頭の空白は読み飛ばされるので、最初の空白だけ `\x20` と書く
lines = ["\\x20" + l[1:] if l[:1] == " " else l for l in lines]
# 各行の改行は `\n` で書き、行末の `\`（文字列の継続）で物理的な改行を読み飛ばさせる
body = "\\n\\\n".join(lines)
print("""/-
  ランタイム：`sable/runtime/crt0.s` と `rt.s` をつないでそのまま文字列にしたもの（Python の `emit.runtime_source()`）。出力のアセンブリの末尾に付ける。
  自動生成：`sh tests/gen-runtime.sh > SableC/Runtime.lean`（手で書き換えないこと）。
  同じであることは `tests/back.sh` が確かめる。
-/
namespace SableC

def runtimeSource : String := "\\
""" + body + """"

end SableC""")
PY
