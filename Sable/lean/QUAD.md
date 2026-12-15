# Quad IR の JSON 形式（Python ⇄ Lean）

Python の `python3 -m sable prog.pas --emit-quad prog.json` が書き、`python3 -m sable prog.json --run` が読む。
Lean 版コンパイラ（`lake exe sablec`）の前半は同じ形を書け、後半は同じ形を読める。
こうすると Python の前半と Lean の後半、Lean の前半と Python の後半を組み合わせて、片方ずつ試せる。
型は `SableC/Quad.lean`、Python 側は `sable/quadjson.py`。書き出すのは下降（lowering）の直後で、φ は現れない。

```json
{ "version": 1, "main": "sable_main",
  "data": [ { "label": "S.0", "size": 6, "align": 1, "init": [5, 104, 101, 108, 108, 111], "readonly": true },
            { "label": "G.count", "size": 8, "align": 8, "init": null, "readonly": false } ],
  "functions": [
    { "name": "P.Gcd", "params": [32, 33], "link": null, "entry": 0,
      "next_temp": 40, "next_block": 4,
      "slots": [[3, 8, 8, "t"]],                       // [スロット ID（モジュール全体で一意）, 大きさ, 整列, 名前]
      "blocks": [ { "id": 0, "phis": [], "body": [ ... ], "term": { ... } } ] } ] }
```

オペランドは temp なら整数、即値なら `{"imm": v}`（v は符号付き 64 ビットの範囲）。

| `k` | 形 |
|---|---|
| `bin` | `{"dst", "op", "a", "b"}`。`op` は `+ - * div rem and or xor shl shr sar == != < <= > >= <u <=u >u >=u`、実数の `f+ f- f* f/ f= f< f<= fneg fabs fsqrt i2f f2i fbits bitsf`（単項は `b` が `{"imm": 0}`） |
| `copy` | `{"dst", "src"}` |
| `load` | `{"dst", "base", "off", "width"}`（width は 1 か 8。1 はゼロ拡張） |
| `store` | `{"base", "off", "src", "width"}` |
| `frameaddr` | `{"dst", "slot", "base"}`（slot・base は null 可） |
| `addr` | `{"dst", "sym"}` |
| `call` | `{"dst", "fn", "args", "link"}`（dst・link は null 可。`fn` が `__rt_` で始まればランタイム） |
| `check` | `{"code", "rel", "a", "b"}` |
| `branch`（終端） | `{"rel", "a", "b", "then", "else"}` |
| `jump`（終端） | `{"target"}` |
| `ret`（終端） | `{"value"}`（null 可） |

実数（doc/22-real.md §3）を使うモジュールでは、2 つの欄が加わる（どちらも、実数のないモジュールでは書かない）。

- 関数の `"fregs": true`：temp 32..63 は浮動小数点の物理レジスタで、仮想の temp は 64 から。
- モジュールの最後の `"fsig": {"P.Norm": [[true, true, false], true], ...}`：実数の引数（引数の順に、実数なら true）と
  実数の結果を持つ手続き（ランタイムと `SysReal` の手続きも含む）。命令選択は、これと使われ方から temp のクラスを決める。

実数は temp の中ではビット列（符号付き 64 ビットの整数として書く）。

意味は `sable/quad.py` の docstring と `sable/quadinterp.py`（参照用の解釈実行器）が決める。
演算は RV64 のとおり：`div` の 0 除算は -1、`rem` の 0 除算は被除数、シフト量は下位 6 ビット。
フレームの配置（スロットの fp からのオフセット）は `quadinterp.frame_layout` と同じ規則で後半が決める。
