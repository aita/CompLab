# 10. 可視化 — `--viz` と `--serve`

ここまでの章では、ダンプと出来事の列を文字で追いました。同じものを目で追えるようにするのが
`--viz` です。コンパイラが各段で作ったものと、アルゴリズムが下した判断を記録し、それを再生する
HTML のページを 1 枚書き出します。

```
$ python3 -m sable examples/gcd.pas --viz gcd.html
```

Lean だけのコンパイラ `sablec`（[17 章](17-sablec.md)）の `--viz` も、同じ `viewer.html` に同じ形の記録を
埋めたページを書きます（17 章 §10）。`--serve` は Python 版だけです。

| ファイル | 中身 |
|---|---|
| `sable/trace.py` | 何を記録するか（支配木、割り付けの各回のグラフと出来事） |
| `sable/regalloc/irc.py` の `Event`, `IRC.snapshot` | 割り付けが自分で記録する出来事とグラフ |
| `sable/viz/page.py` | 記録を JSON にしてページに埋め込む |
| `sable/viz/viewer.html` | ページ本体（素の JavaScript と SVG） |
| `sable/viz/server.py` | `--serve`：同じページを編集つきのローカルなアプリとして出す（§5） |

---

## 1. 何が記録されるか

`compiler.compile_module` は、`Options.trace` が真のとき、関数ごとに辞書を 1 つ作ります。

| 鍵 | 中身 | 作るところ |
|---|---|---|
| `quad` | 整理（`tidy`）後の Quad IR の文字列 | `Q.show_function` |
| `dom` | 逆後行順、各ブロックの命令と後継、直近支配者、支配辺境 | `trace.dom_trace` |
| `ssa` | SSA 構築直後の Quad IR | |
| `opt` | 最適化後の Quad IR | |
| `select` | 命令選択直後の命令 | `R.format_instr` |
| `regalloc` | 割り付けの全ての回と最終結果 | `trace.regalloc_trace` |
| `sched` | `-O` の覗き穴の最適化と命令のスケジューリング（[21章 §17、§18](21-backopt.md)）の後の命令（色を代入したもの） | `compiler.compile_module` |

`-O0` では SSA を作らないので `dom`, `ssa`, `opt` はありません。`--regalloc=naive` では
`regalloc` がありません（ページの該当するタブは空になります）。

### 割り付けの記録

割り付けの記録は、割り付け自身が作ります。`IRC` は判断を下すたびに `Event` を 1 つ足します。

```python
@dataclass(slots=True)
class Event:
    """One step of the algorithm, for --viz."""
    kind: str
    node: int | None = None
    other: int | None = None
    note: str = ""
```

`kind` は `simplify`, `coalesce`（`note` が `George`, `Briggs`, `same`）, `constrain`, `freeze`,
`potential-spill`（`note` が費用）, `select`（`other` が色）, `actual-spill`、`-O` だけの
`callee-saved`（`node` が保存をやめた `s` レジスタ、`note` がスピルに回した temp の数。8 章 §6）で、
回の始まりに `round` が入ります。[8章 §8](08-regalloc.md)の出来事の表は、この列をそのまま印字したものです。

出来事だけでは再生できません。どの節点がどこにあり、どれとどれが干渉しているかが要ります。
そこで各回の Build の直後に `IRC.snapshot` がグラフを写し取ります（`self.phys` は物理レジスタの数で、
実数を使わないモジュールでは 32、使うモジュールでは 64 です。[23 章 §4](23-real.md)）。

```python
def snapshot(self) -> dict[str, Any]:
    """The graph as Build made it, for --viz."""
    virt = sorted(n for n in self.degree if n >= self.phys)
    edges = sorted((u, v) for u, v in self.adj_set if self.phys <= u < v)
    pre = {n: sorted(v for v in self.adj_list[n] if v < self.phys) for n in virt}
    moves = sorted({(m.dst, m.src) for k, m in enumerate(self.moves) if k in self.worklist_moves})
    return {"nodes": virt, "edges": edges, "precolored": pre, "moves": moves,
            "cost": {n: self.cost[n] for n in virt}, "K": self.K, "colours": self.colours}
```

節点は仮想 temp だけで、物理レジスタとの辺は節点ごとの `precolored` のリストにまとめます。
物理レジスタまで節点にすると、caller-saved の 14 本に全ての呼び出しをまたぐ値から辺が伸び、
グラフが読めなくなるからです。

ページは「スナップショット + 先頭から i 個の出来事」から、i 歩目の状態を毎回**作り直します**
（`viewer.html` の `replay`）。状態を前から順に更新するのではなく再計算するので、前へも後ろへも、
スライダーでどこへでも飛べます。

`trace.regalloc_trace` はさらに、最後の回の命令列（`code`）とその生存集合（`live_out`）、
色（`colour`）、色を代入した命令列（`final`）、スピルした temp（`spilled`）を加えます。

---

## 2. ページは 1 枚で閉じている

`page.render` は、記録を JSON にして `viewer.html` の `@@DATA@@` に埋め込むだけです。

```python
def render(title: str, source: str, trace: dict[str, Any]) -> str:
    data = json.dumps({"title": title, "source": source, **trace}, ensure_ascii=False)
    data = data.replace("</", "<\\/")
    page = resources.files("sable.viz").joinpath("viewer.html").read_text()
    return page.replace("@@TITLE@@", html.escape(title)).replace("@@DATA@@", data)
```

`</` を `<\/` にするのは、ソースの中の `</script>` という文字列が埋め込み先の `<script>` を
閉じてしまわないためです。ページはライブラリも外部の CSS もフォントも読まず、ネットワークに
一切出ません。グラフの配置も、力学モデル（ばねと斥力）を `viewer.html` の中で 260 回反復する
だけの自前のものです（`layoutGraph`）。`gcd.pas` のページは 81 KB ほどで、中の URL は SVG の
名前空間 `http://www.w3.org/2000/svg` だけでした。メールで送っても、オフラインで開いても、そのまま
動きます。

---

## 3. タブ

上部で関数を選び、6 つのタブを切り替えます。既定で開くのは「レジスタ割付」です。

### ソース

入力のプログラムに行番号を付けたものです。

### IR と SSA

「Quad IR」「SSA」「最適化後」の 3 つを横に並べます（[3章](03-quad.md)〜[6章](06-loops.md)）。
SSA の φ が最適化でどう消えるかを、左右に見比べられます。

### 支配木

![支配木のタブ（P.SumSq、B2 を選んだところ）](figures/viz-dom.png)

左が制御フローグラフ（破線は後退辺）、中が支配木、右が直近支配者と支配辺境の表です
（[4章](04-ssa.md)）。ブロックを選ぶと、それが支配するブロックが青く、支配辺境が黄色く光ります。
図は `P.SumSq` のループの先頭 `B2` を選んだところで、`B2` はループの本体 `B3`, `B4` を支配し、
支配辺境は `B2` 自身（後退辺の行き先）と、ループを飛ばす辺とループの出口が合流する `B5` です。
`B2` の中で定義される変数の φ は、この 2 か所が候補になります。ここでのブロックの番号は SSA の時点のもので、解体の後の番号（他のタブ）とは
一致しません。

### 生存解析

![生存解析のタブ（P.SumSq、%46 を選んだところ）](figures/viz-live.png)

命令と、その直後に生きている temp（live-out）の表です（[8章 §1](08-regalloc.md)）。temp を
選ぶと、それが生きている行が光ります。光った範囲で同時に生きている temp どうしが干渉します。
図ではループの変数 `i`（`%46`）を選んでいて、`li %46, 1` からループの後退ジャンプまでの範囲が
光っています。`addi %51, %46, 1` の行だけが光っていないのは、そこで `%46` が最後に使われ、
次の `mv %46, %51` で定義し直されるからです。

表に出ているのは命令選択の直後の命令列ではなく、**割り付けの最後の回が見た命令列**
（`regalloc_trace` の `code`）で、スピルの書き換えを含みます。最後の回の生存集合でなければ、
最後の回の干渉グラフと対応しないからです。図の 2〜6 行目の `sd %71, {off}(s0)` などは、1 回目で
スピルした保存用の temp の書き換えです。

### レジスタ割付

![レジスタ割付のタブ（P.SumSq の 1 回目、38 歩目）](figures/viz-regalloc.png)

このページの中心です。左が干渉グラフ、右が説明・スタック・選んだ節点の詳細・手順の一覧です。

- 上のコントロールで回を選び（「1（スピルあり）」「2（最後）」など）、⏮ ◀ ▶ ⏭、スライダー、
  キーボードの ← → で 1 歩ずつ進めます。「再生」は 0.45 秒ごとに自動で進めます。
- 節点の塗りは、白が未彩色、薄いものがスタックに積まれたもの、色が割り当てたレジスタです。
  物理レジスタに融合した節点は、そのレジスタの色の輪に名前（`a0`, `s4` など）を書いて示します。
  仮想どうしで融合したものは `53+1` のように「代表 + 融合した数」で示します。
- 青い破線は融合の候補の move です。
- 実数を使うプログラム（[23 章](23-real.md)）では、整数のレジスタと浮動小数点のレジスタの 2 つの干渉
  グラフを、辺のない 2 つの部分として 1 枚に並べて描きます。物理レジスタは temp 0..63 で、`fa0`・`d8`・
  `xmm3` のように名前で示します。
- 右上の説明は、その歩の出来事を言葉にしたものです（`explain`）。例えば George の融合なら
  「%62 の隣接はどれも s4 とすでに干渉しているか、次数が K 未満なので、彩色できなくなることはない」
  と、判定の中身を書きます。
- 「このノード」には、状態、現在の次数（K と比べて）、費用、干渉する物理レジスタ、融合したもの、
  色が出ます。

図は `examples/gcd.pas` の `P.SumSq` の 1 回目、38 歩目の `actual-spill %61` です。`Sq` の展開（[21 章 §5](21-backopt.md)）を
入れる前の `-O` で録ったもので、今の `-O` では `Sq` が展開されてスピルが起きません（[8章 §8](08-regalloc.md)）。直前の
35〜37 歩で `%47`, `%46`, `%32` が `s1`, `s2`, `s3` を取り、スタックから降ろした `%61` にはもう色が
残っていません。「干渉するレジスタ」に `s3` だけがないのは、`%61` が `s3` を保存する temp だからで、
その `s3` は `%32` が取りました。スタックに残る `%60`, `%59` もこの後で実スピルになります。

「現在の次数」は、ページがグラフに残っている節点から数え直したもので、スタックに積んだ節点を
数えません。そのため実スピルの瞬間でも「24（< K）」のように K 未満を示すことがあります。
色が残らなかった理由は、次数ではなく、**隣がすでに使った色**（干渉するレジスタと、彩色済みの
隣の色）で読んでください。

融合の判定に落ちて保留された move（`active_moves` に入ったもの）は、出来事として記録されません。
[8章 §8](08-regalloc.md)の `P.Move` の `%51` のように、ある move がいつの間にか凍結される場合は、保留されていたということです。

### 結果

割り付けの結果（`final`）です。最後の回の命令列に色を代入し、両端が同じ色になった move を消した
もので、`regalloc.apply_colour`（`regalloc/certificate.py`）で作ります。証明書の `result`（[8章 §10](08-regalloc.md)）と同じ関数で
作るので、`-O0` では同じ命令列です。`.s` との違いは、`{off}` の穴とプロローグ・エピローグがまだないこと
だけです（[9章](09-emit.md)）。`-O` では、その後の覗き穴の最適化と命令のスケジューリングを通した命令列
（`sched`）を右に並べます。`.s` はこちらと同じです（`-O` の証明書の `result` は左の、割り付けの直後の列です）。

---

## 4. 1 回の割り付けを読む手順

ページを開いたら、次の順で見ると [8章](08-regalloc.md)の話がそのまま追えます。

1. 「生存解析」で、呼び出しをまたぐ temp を選び、`call` の行を含む範囲が光ることを確かめる。
2. 「レジスタ割付」の 0 歩目（Build）でその節点を選び、「干渉するレジスタ」に caller-saved が
   全部並んでいることを確かめる。
3. ▶ で進め、George の融合で保存用の temp が `s` レジスタの輪に変わっていくところ、
   `potential-spill` で保存用の temp が積まれるところを見る。
4. 最後まで進めて、実スピルが出たら回を「2（最後）」に切り替え、書き換えでできた短い temp が
   `s` レジスタに融合されるところを見る。
5. 「結果」で、残った move と `sd`/`ld` を確かめる。

---

## 5. `--serve` — 編集できるローカルなアプリ

`--viz` のページは書き出した時点のプログラムしか見せません。プログラムを書き換えながら見たいときは
`--serve` を使います。

```
$ python3 -m sable --serve [prog.pas] [--port 8000]
Sable visualiser: http://127.0.0.1:8000/   (Ctrl+C to stop)
```

`sable/viz/server.py` は標準ライブラリの `http.server`（`ThreadingHTTPServer`）だけで書いた小さな
サーバで、**127.0.0.1 でだけ**待ち受けます。配るページは `--viz` と同じ `viewer.html` で、埋め込む
データに `"server": true` が入ると、先頭に「編集」タブが増えます。ソースを省くと
`examples/gcd.pas` で始まります。

![--serve の編集タブ（readsum.pas を選んでコンパイルしたところ）](figures/viz-serve.png)

「編集」タブには、エディタ、例題の選択（`examples/` の `.pas`）、最適化（`-O`）のチェック、K の値
（9〜25）、標準入力の欄、出力の欄、各関数の `--stats` があります。例題を選ぶか、Ctrl+Enter
（あるいは「コンパイルして実行」）で、ソースがサーバに送られます。サーバは

1. フロントエンド（字句・構文・意味解析と lowering）を通し、
2. できた Quad IR を **Quad IR のインタプリタ**で実行し（燃料 `FUEL = 3_000_000` ステップで打ち切る）、
3. 同じモジュールを記録つきでコンパイルして、

新しいページのデータ・出力・終了コード・統計・かかった時間を返します。ページはそのデータで全ての
タブを描き直します。実行に RISC-V のツールも qemu も要らないのは、2 でインタプリタを使うからです。
図は `readsum.pas` を選んだところで、例題に `.in` があれば標準入力の欄に入り、出力の
`hello Sable, sum = 55` は `examples/readsum.out` と同じです。

コンパイルの誤りは出力の欄に赤で出ます。例えば `program X; begin WriteLn(y) end.` を送ると、
応答は次のとおりでした。

```
{"errors": ["1:26: 'y' is not declared"]}
```

### エンドポイント

| 要求 | 応答 |
|---|---|
| `GET /` | 最初のプログラムを埋め込んだページ |
| `GET /examples` | `examples/` の `.pas` の名前の一覧（JSON） |
| `GET /examples/NAME.pas` | `{"source": ..., "stdin": ...}`（`.in` があればその中身） |
| `POST /compile` | 要求 `{source, stdin, optimize, k, title}`、応答 `{page, output, code, note, stats, ms}` か `{errors}` |

K はサーバ側でも 9..25 に収めます（`max(9, min(25, k))`）。ソースは 200,000 バイトまでで、コンパイラが
例外を出してもサーバは止まらず、`内部エラー：…` を誤りとして返します。

---

## 6. まとめ

- 記録はデータだけ（`trace.py`）。割り付けは自分で出来事を記録し、各回の Build の直後のグラフを
  スナップショットに残す。
- ページは JSON を埋め込んだ 1 枚の HTML で、外部のものを一切読まない。状態はスナップショットと
  出来事の接頭辞から毎回作り直すので、どの歩にも飛べる。
- タブはソース、IR と SSA、支配木、生存解析、レジスタ割付、結果。生存解析と結果のタブは
  最後の回の命令列を見せる。
- `--serve` は同じページに編集タブを足したローカルなアプリで、実行はインタプリタで行う。

---

[← 9. 出力とランタイム](09-emit.md) ／ [目次](index.md) ／ [11. Lean による検査器 →](11-lean.md)
