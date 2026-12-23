# 2. Quad IR と中間・後半部（OCaml 版）

この章は、Python 版 Sable の Quad IR・最適化・コード生成を OCaml にどう写したかを説明します。
アルゴリズムそのものは Python 版の文書に書いてあるので、そちらを参照してください。

| 内容 | Python 版の説明 | OCaml のモジュール |
|---|---|---|
| Quad IR | [03-quad](../../Sable/doc/03-quad.md) | `lib/ir/quad.ml`, `quadjson.ml`, `quadinterp.ml` |
| SSA（支配木・φ 配置・脱出） | [04-ssa](../../Sable/doc/04-ssa.md) | `lib/back/cfg.ml`, `dom.ml`, `ssa_build.ml`, `ssa_destruct.ml` |
| ラッチの写しの融合 | [21-backopt §7](../../Sable/doc/21-backopt.md) | `ssa_destruct.ml` `merge_latch_copies` |
| パスとパイプライン（`--skip`、`--list-passes`） | [05-scalar §6.1](../../Sable/doc/05-scalar.md) | `passes.ml`, `pipeline.ml` |
| スカラー最適化 | [05-scalar](../../Sable/doc/05-scalar.md) | `sccp.ml`, `simple.ml`, `pipeline.ml` |
| 積極的な不要コード除去、死んだ store の除去 | [05-scalar §8・§9](../../Sable/doc/05-scalar.md) | `adce.ml`, `dse.ml` |
| 和と積の組み替え・楽観的な大域値番号付け | [26-gvn](../../Sable/doc/26-gvn.md) | `reassoc.ml`, `gvn.ml` |
| 読み出しの値番号付け | [21-backopt §10](../../Sable/doc/21-backopt.md) | `loads.ml` |
| 定数の乗除算・0 除算検査の除去・区間 | [21-backopt §11, §12](../../Sable/doc/21-backopt.md) | `arith.ml`（x86-64 の逆数は `x86_64.ml`） |
| 部分冗長性の除去（遅延コード移動。ビット列は `bool array`） | [24-pre](../../Sable/doc/24-pre.md) | `pre.ml` |
| 脱出した変数のレジスタ昇格 | [19-promote](../../Sable/doc/19-promote.md) | `promote.ml` |
| 文字列と集合のその場の更新 | [21-backopt §6](../../Sable/doc/21-backopt.md) | `inplace.ml` |
| 末尾再帰とインライン展開（入れ子の手続きは §8） | [21-backopt §5, §8](../../Sable/doc/21-backopt.md) | `inline.ml` |
| ループ最適化（番地の帰納変数と LFTR は [21-backopt §4](../../Sable/doc/21-backopt.md)） | [06-loops](../../Sable/doc/06-loops.md) | `forest.ml`, `loopopts.ml` |
| 命令選択 | [07-select](../../Sable/doc/07-select.md) | `assem.ml`, `select.ml` |
| ループの回転・定数の前出し・shrink-wrapping | [21-backopt §1〜3, §9](../../Sable/doc/21-backopt.md) | `layout.ml`, `common.ml`, `select.ml`, `emit.ml` |
| レジスタ割り付け（callee-saved の費用は [21-backopt §13](../../Sable/doc/21-backopt.md)、再実体化と偏りのある彩色は [08-regalloc §12](../../Sable/doc/08-regalloc.md)） | [08-regalloc](../../Sable/doc/08-regalloc.md) | `liveness.ml`, `regalloc.ml`, `naive.ml` |
| 覗き穴の最適化・命令のスケジューリング（`-O`） | [21-backopt §17, §18](../../Sable/doc/21-backopt.md) | `peephole.ml`, `sched.ml` |
| アセンブリ出力 | [09-emit](../../Sable/doc/09-emit.md) | `emit.ml`, `back.ml` |

求められるのは「Python 版と**同じように動く**コードを、同じだけ速く出す」ことです。
構造は Python のモジュールと一対一に対応させ（関数の名前も Python と同じです）、反復の順序まで Python に
合わせているので、今はアセンブリもバイト単位で同じになっています。

## 2.1 データの表し方

### 値とオペランド

`operand = Temp of int | Imm of int64` です。値は RV64 と同じ 64 ビットの 2 の補数なので、
即値と演算はすべて `Int64` で扱います（OCaml の `int` は 63 ビットなので使いません）。
`load`/`store` のオフセット（`off`）も `Int64` です。Python では多倍長整数で、配列の下限 × 要素の大きさが
OCaml の 63 ビットを越えることがあるからです（`examples/bigoffset.pas`：`array[-2^59..]` の番地は
`off = 2^62` を足して作ります。以前の `int` では `-2^62` に回り、実行ファイルは SIGSEGV で落ちていました）。
64 ビットも越えるオフセット（下限が `2^62` 近い 8 バイトの要素の配列など）は、Python も下降（`lower.py`）と
Quad JSON の読み込みで `Q.signed` で 2^64 を法とした値に収めるようにしたので、今は両者が同じ出力です
（[03-quad §10](../../Sable/doc/03-quad.md)）。以前の Python は多倍長の値を `--dump`・`--emit-quad` に出し、
`li` で作り、`--interp` では不正な番地で止まっていました。`test/identity/cases/hugeoffset.pas` が、
`-O0` と `-O`、`--interp`、ダンプ、実行、AArch64 と x86-64 で同じことを確かめます。
temp・ブロック番号・スロット番号は `int` です。

`Quad.evaluate` は Python の `evaluate` と同じ意味を持ちます。
`div` の 0 除算は -1、`rem` の 0 除算は被除数、`min_int div -1` は `min_int`、シフト量は下位 6 ビットです。
符号なし比較には `Int64.unsigned_compare` を使います。

### dataclass の代わりにヴァリアント

Python の `Bin`・`Copy`・…・`Check` は、一つのヴァリアント `quad` のコンストラクタになります。
Python の最適化は命令をその場で書き換える（`q.dst = ...`）ので、インラインレコードのフィールドは
すべて `mutable` にしてあります。

```ocaml
type quad =
  | Bin of { mutable dst : temp; mutable op : op; mutable a : operand; mutable b : operand }
  | ...
  | Phi of phi
```

Python の命令は `eq=False` で、同一性で比べられます。OCaml でもインラインレコードは一つ一つ別の
ブロックなので、`==` で同じ命令かどうかを判定できます（SSA 構築で φ からもとの変数を引くところが
`id(p)` の代わりに `List.assq` を使っています）。
終端命令は別の型 `term`（`Branch | Jump | Ret`）で、`uses`/`defs` も `uses`/`term_uses` のように分けました。

### dict と順序：`Ordered_table`

Python の dict は挿入順に反復します。この順序は出力に現れます（ブロックの並び、スロットの配置、
φ の引数の並び）。そこで `lib/ir/ordered_table.ml` に、Python の dict と同じ意味の順序付き辞書を書きました。

* 新しいキーは末尾に入る。
* 既にあるキーの値を置き換えても位置は変わらない。
* 削除してから入れ直すと末尾に行く。

実装は、値と挿入番号を持つ `Hashtbl`（引くのは O(1)）と、挿入番号から (キー, 値) への `Map.Make (Int)`
（反復の順）の組です。置き換えは番号を変えず、削除は両方から消し、入れ直すと新しい番号が付きます。
`bindings` の結果は次に表を変えるまで取っておきます。`.mli` は Python の dict の操作だけを見せます。

`function_.blocks` と `function_.slots` が `Ordered_table` です。φ の引数は小さいので、同じ規則を守る
連想リスト（`phi_set`・`phi_remove`）で持っています。ほかの表（liveness、値番号表など）は
順序が結果に影響しないので、普通の `Hashtbl` や `Set.Make (Int)` です。

### set の順序：`Probe_set`

Python のパスのうち、**set を反復する順序が出力を変える**ところが三つあります。

1. SSA 構築で、支配辺境 `d.frontier[x]` と定義場所の集合 `sites` を反復する順序。
   これが各ブロックの φ の並び順を決めます。
2. 引数の集合 `set(f.params) | {f.link}` の順序。引数だけが定義する temp の φ の順を決めます。
3. 帰納変数の境界を探す `bound_iv` が `loop.blocks` を反復し、最初に見つけた出口判定を使うこと。

CPython の int は自分自身にハッシュされるので、set の反復順は挿入の列から決定的に決まります
（小さい数だけならほぼ昇順ですが、表の大きさを越える数があると崩れます）。
`lib/ir/probe_set.ml` は CPython の `Objects/setobject.c` と同じ開番地法
（線形探索 9 回、その後 `perturb` による探索、3/5 で 4 倍に拡張、`set_merge` による複写と和）を
非負整数について再現し、同じ順で反復します。削除は使わないので実装していません。
この実装は、乱数で作った挿入列について Python の set と反復順が一致することを確かめてあります。

### 支配木・ループ・レジスタ割り付け

`Dom.t` は Python の `DomInfo` と同じフィールドを `Hashtbl` で持ちます。
`frontier` だけが `Probe_set.t` です。再帰的な木の走査は、Python と同じく明示的なスタック
（作業リスト）で書き、深い木でもスタックを使い切らないようにしています。

レジスタ割り付け（IRC）は、Python 版の時点ですでに set の順序に依存しないよう作られています。
Simplify は最小の節点（Python の `MinSet`）、Coalesce は最小の move、Freeze は最小の節点を取り、
SelectSpill はヒープの最小の（優先度, 節点）を取ります。
OCaml ではワークリストを `Set.Make (Int)` にし、`min_elt` で同じものを取ります。
スピルのヒープは「(優先度, 節点) の `Set`」にしました。ヒープから取り出すのは常に最小の要素なので、
ヒープの内部の形に関係なく同じ節点が選ばれます（重複した項目は、取り出された後は
ワークリストにない節点として読み飛ばされるだけなので、集合にしても結果は変わりません）。
優先度は Python と同じく（前のラウンドのスピルで作られた temp か, コスト / 次数）の組で、
浮動小数点の計算も同じ順で行うので、同じ値になります。

レジスタ昇格（`promote.ml`）は、Python の `Promotion.__init__` にあたる `analyse` をモジュールの
全ての手続きより先に 1 度だけ呼び（`back.ml`、`-O` のときだけ）、各手続きの `Cfg.tidy` の後、
SSA 構築の前に `rewrite` を呼びます。集合は `Set.Make (Int)` です。出力に順序が出るのは、
新しい temp の番号（スロット番号の昇順、次にブロックと命令の順）と、呼び出しの前後に置く
格納と読み直しの順（スロット番号の昇順）だけで、どちらも Python と同じ規則で決めています。
解析は全て不動点なので、集合を回る順序は結果に影響しません。
`rewrite` は持ち主の昇格 `rewrite_own` の後に、入れ子の手続きの中での外側の変数の昇格
`rewrite_outer` を呼びます（Python の `rewrite_own`・`rewrite_outer` と同じ。OCaml では `+` の
被演算子の評価順が決まっていないので、`let` で順に呼びます）。静的リンクの鎖は `int list`
（辿るリンクのスロットの列）で表し、入口に置く鎖は（長さ, 列）の辞書式の順に並べます。
Python のタプルの比較と同じ順です。

`-O` の後段の工夫（[21 章](../../Sable/doc/21-backopt.md)）も同じ形で写しました。

- 文字列と集合のその場の更新（`inplace.ml`）は、展開より前にモジュールに 1 度だけ呼びます。
  Python と同じく、ブロックの命令を前から見て、文の形の書き換え（文字の連結、演算の行き先、構成子、
  要素の出し入れ）を先に、1 つの呼び出しの書き換え（`set_range` の 1 要素、`set_in`、`memzero`）を後に
  試します。書き換えの後は変わった最初の命令から読み続けます。temp ごとの使用と定義の数は手続きごとに
  1 度数えて（`Hashtbl`）書き換えのたびに直すので、パスは手続きの大きさにほぼ比例する時間で終わります。
  ブロックの体は書き換えの間だけ配列にし、新しい temp は書き換えを決めた後に Python と同じ順で作ります
  （失敗した試みは番号を使いません）。
- ラッチの写しの融合（`Ssa_destruct.merge_latch_copies`）は、Python と同じく `f.blocks` の順にブロックを、
  末尾のコピーを後ろから見て最初に融合できるものを 1 つ選び、生存解析（`Layout.liveness`）からやり直します。
- 末尾再帰とインライン展開（`inline.ml`）は、`back.ml` が全ての手続きを `Cfg.tidy` した後、昇格の
  `analyse` より先にモジュールに 1 度だけ呼びます。新しいブロックと temp の番号は出力に出るので、
  Python と同じ順（呼び出しの後半のブロック、次に `G` のブロックを `G` の順に。temp は命令の順、
  被演算子の順、最後に仮引数）で作ります。OCaml のレコードの更新 `{ r with ... }` で命令を写し、
  `map_operands` で temp を付け替えます。
  入れ子の手続きの展開（`link_slot`、`drop_written_only`）も同じ順で、呼び出しの無くなった入れ子の
  手続きは `m.functions` から消します（そのため `Quad.module_` の `functions` は `mutable` です）。
- ループの回転・定数の行き先・shrink-wrap（`layout.ml`、ループで始まる手続きの入口への写し `peel_entry` を含む）は Python の `cfg.py` の対応する関数の写しです。
  shrink-wrapping が続かないときに手続きを戻す `Layout.snapshot`・`restore` は、命令を `Quad.copy_quad`
  （`Call` と φ も含めて新しく作る）で写します。
  自然ループの体は `Layout.IS.t`（`Set.Make (Int)`）で、結果に順序が出る所では番号順に並べるか、
  順序によらない値（個数、最大値）だけを使います。ループの重みは `10^min(9, 深さ)` で、63 ビットの `int` に収まります。
- 番地の帰納変数（`Loopopts.ivpointers`）の、どの和をポインタにするかは、ループの体を番号順に、
  各ブロックの命令を前から見て決めます（Python の `sorted(l.blocks)`）。命令を挿入しながら走査するので、
  Python と同じく添字で進めます。
- レジスタ割り付けのループの深さは、深さ優先探索の後退辺と支配で数えます（ブロックの並びによりません）。
- 和と積の組み替え（`reassoc.ml`）は、葉を（順位, temp）の組の順に `List.sort` で並べるので、
  `Hashtbl` の走査の順を出力に出しません。大域値番号付け（`gvn.ml`）の値番号は `operand`（代表の temp か
  定数）で、鍵の中では Python の `(0, t)`・`(1, v)` と同じ順になる `KT | KI` に直して並べます（可換な演算の
  被演算子の順）。φ の鍵の引数は前任の番号順です。除去は支配木を再帰で降り、出るときに足した項目を消します。
- 読み出しの値番号付け（`loads.ml`）は、支配木の前順にブロックを回り、場所の表を `Hashtbl` で持ちます。
  表は引くだけで、回る順序が出力に出ることはありません（消すときも全ての項目を見ます）。場所は
  （オブジェクト, オフセット, 幅）の組で、オブジェクトは `OAddr of string | OFrame of slot_id * temp | OTemp of temp`
  です。Python のタプルの比較と同じ所で別名とみなします。
- 積極的な不要コード除去（`adce.ml`）の後支配木は、`Dom.immediate_dominators` を逆にした CFG にかけて作ります
  （仮の出口は -1）。逆支配辺境は `Set.Make (Int)` で持ちます。印を広げる順も辺境を回る順も、どの分岐が生きるかを
  変えないので、出力は Python と同じです。死んだ store の除去（`dse.ml`）は、Python が int のビットで持つバイトの
  集合を `Set.Make (Int)` で持ち、場所は `Loads.location` を使います。
- 区間（`Arith.Ranges`）の角の計算は、Python の多倍長整数の代わりに `Int64` で桁あふれを調べてから行います
  （`add`・`sub`・`mul` が桁あふれするなら、Python と同じく区間を諦めます）。`magic` は `Int64` の符号なしの
  割り算（`Int64.unsigned_div`・`unsigned_rem`）で Hacker's Delight の手順を Python と同じ順に計算します。
  新しい temp の番号は Python と同じ順（bias、sign、t、u）で作ります。
- レジスタ割り付けの `-O` の変更（`weigh_callee_saved`、色の順番、保存用の temp の好み、自分を呼ぶループ）は
  `Regalloc.allocate ~tuned` で、`-O0` では使いません。スピルした temp の並びと費用の和の順は Python と同じ
  にしています（費用は浮動小数点なので、足す順で値が変わりえます）。
- 再実体化（[08-regalloc §12](../../Sable/doc/08-regalloc.md)）は、作り直せる命令かを機械の記述の
  `Target.remat`（`Target.remat_with` に、何も読まない命令の名前と fp だけを読む命令の名前を渡す）で、
  命令の大きさを `Target.remat_size`（RISC-V は `max_size` と同じ数え方、他は行の数）で決めます。
  `Regalloc.remat_values`・`dead_defs`・`rewrite ~remat ~cheap` と、`build` の後半の費用、
  `biased`（偏りのある彩色）が Python の同名の関数に対応します。`biased` は move の番号を `IS`（昇順）で
  回り、Python の `sorted(move_list[n])` と同じ順に見ます。
  消える定義の重みは move の鎖をたどって Python と同じく右から足します（`build` の `saved`。長い鎖でも
  スタックを深くしないよう、鎖を集めてから `List.fold_left` で足します）。
  偏りのある彩色で実スピルが出たら最初の色の規則で塗り直してスピルの費用を比べる所は、`assign_colors` と
  `paint` が Python の `IRC.assign_colors`・`IRC.paint` に対応します（`color` は `Hashtbl.copy` で取っておきます）。
- 覗き穴の最適化（`peephole.ml`）と命令のスケジューリング（`sched.ml`）は、`back.ml` が割り付けの
  後（分岐の届く範囲と shrink-wrap の選び直しが済んだ後）に、この順で呼びます。ダンプの段は `peep` と
  `sched` です。規則が同じレジスタかを問うときは temp の番号ではなく色を見るので、同じ色の move で
  結ばれた temp をどれの名前にするか（Python は、作り直した temp のコピーを名前にしないよう選びます。
  証明書だけに出る違いで、OCaml 版は証明書を作らないので最小の番号にします）は出力に出ません。
  AArch64 の `index` と `scaled` が見る生存は `Liveness.liveness` です。スケジューリングの依存グラフは
  直線の部分ごとに配列で作り、辺は Python と同じ順（後の命令ごとに前の命令を順に）に足し、準備のできた
  命令から優先度が最大で番号の最小のものを取ります。

`naive.py` のスピルスロット番号はプロセス全体のカウンタ（1000000 から）です。番号そのものは
出力に現れず、`f.slots` に入る順序だけが現れるので、OCaml でも一つのカウンタにしています。

## 2.2 JSON とインタプリタ

`lib/ir/json.ml` は小さな JSON の読み書きです（yojson は使いません）。整数は `int64` で読み、それ以外の数
（64 ビットを越える整数、小数部や指数のあるもの）は書かれたままの文字列（`Number`）で持ちます。
即値（`{"imm": v}`）は Python の `read_opnd` と同じく `int(v)`（小数は 0 の方へ切り捨て）を 2^64 を法として
64 ビットに収めます（`Json.to_wrapped_int64`。Python も `Q.signed` で収めるようにしました）。2^63 以上の
浮動小数点数は仮数 53 ビット × 2 の冪なので、その剰余も正確に求まります。即値以外の数（temp、`off`、
大きさなど）は 64 ビットの整数でなければ `number out of range` で止まります（Python は受け付けます）。
`off` は 64 ビットの整数なら Python と同じく 2^64 を法として読みます（`Json.to_wrapped_int64`）。
読めない JSON（`unknown op **`、版が 1 でない、など）はファイル名と理由だけを出して終了コード 1 です。
Python はトレースバックの最後の行（`KeyError: '**'`）を出すので文面は違います。存在しないブロックや
関数を指す JSON も、Python の `KeyError` に当たる OCaml の例外（`Not_found`）を出して終了コード 1 に
します（`sablec` の最後の例外処理）。
書き出しは Python の `json.dumps` の既定（区切り `", "` と `": "`、非 ASCII は `\uXXXX`）と同じ形なので、
`Quadjson.to_string` の出力は Python の `--emit-quad` と比べられます。
形式は [Sable/lean/QUAD.md](../../Sable/lean/QUAD.md) のとおりです。

`Quadinterp.run` は `quadinterp.py` と同じ参照意味論です。燃料（既定 5000 万命令）、
フレームの配置（`frame_layout`）、データの配置（`0x10000` から）、その後ろのスタック（8 MiB）と
ヒープ（必要なだけ伸び、1 GiB まで）を同じにし、ランタイム呼び出し（`__rt_write_int` など）は `runtime.py` と同じ動作を
OCaml で書いています。メモリの `Bytes` は倍々に取り直し、使ってよい範囲は `mapped` までです
（Python の `bytearray` の長さにあたります）。

ただし Pascal の呼び出しは OCaml の呼び出しにしません。フレーム（一時変数の表、ブロックの残りの命令、
戻り値の行き先）をリストに積んで 1 つのループで回すので、再帰の深さを決めるのは OCaml の
スタックではなく、Python と同じ 8 MiB のゲストのスタックです（`F(100000)` のような深い再帰も
動きます）。結果は `{ output; steps; ending }` で、`ending` は `Exited of int | Fault of string | Out_of_fuel`
です。スタックを越えたとき（`stack overflow`）と不正な番地は `Fault` に理由が入り、終了コード
（`Quadinterp.exit_code`）は SIGSEGV（-11）です。燃料が尽きても例外は投げず `Out_of_fuel`（124）です。
ランタイム呼び出しは名前の文字列ではなく `routine` のヴァリアント（`Runtime.of_name` で 1 度だけ引く）で
振り分けます。`rt_call` は出力・入力・文字列・メモリ・集合の種類ごとに `write_call`・`read_call`・
`string_call`・`memory_call`・`set_call` へ回します。
`sablec --interp` はどちらも Python と同じに扱います：出力の後に `sable: --interp: <理由>` で終了コード 245、
`sable: --interp: stopped after 50000000 steps` で 124。`Read` で整数を読むとき入力が尽きていれば
`Runtime error 106` です（Python の `runtime.py` も同じに直しました）。

## 2.3 公開する API

```ocaml
(* sable_ir *)
Quad.mk_function : ?link:temp option -> ?has_calls:bool -> name:string -> params:temp list
                   -> entry:block_id -> next_temp:int -> next_block:int -> unit -> function_
Quad.new_temp : function_ -> temp
Quad.new_block : function_ -> block            (* f.blocks の末尾に入る *)
Quad.show_function : function_ -> string        (* Python の Q.show_function と同じ文字列 *)
Quadjson.to_string : module_ -> string
Quadjson.of_string : string -> module_
Quadinterp.run : ?stdin:string -> ?fuel:int -> module_ -> Quadinterp.result

(* sable_back *)
Back.compile : ?target:Target.t -> ?skip:string list -> optimize:bool
               -> regalloc:Back.regalloc (Irc | Naive) -> k:int -> Quad.module_ -> Back.output
Back.show_dumps : Back.output list -> string list -> string   (* --dump：プログラムとユニットの分を合わせて *)
Back.show_stats : Back.output -> string                  (* --stats *)
```

アセンブリにはランタイムを含めません（Python の `Output.program` に当たります）。
ランタイム（crt0.s と rt.s）は別のオブジェクトとしてリンクします。`skip` は外す `-O` のパスの名前です。

`-O` のパスは Python の `passes.py`・`pipeline.py` と同じ形です（[05-scalar §6.1](../../Sable/doc/05-scalar.md)）。
パスは記録 `'c Passes.pass = { info; run : 'c -> report }`（`info` は名前・段・説明・`--stats` の数の名前）で、
`run` は文脈 `'c` を書き換え、何かを変えたか（`Changed`）、数（`Counts`）、手続きごとの数（`By_routine`）を
報告します。並びは `'c Passes.step`（`Pass`、`Fixpoint (rounds, passes)`、ループの森のための
`Nest { info; enter; passes }`）のリストで、`Pipeline` が段ごとの並び（`module_passes`・`before_ssa`・`ssa`・
`out_of_ssa`・`selection`・`after_allocation`）を持ち、`Back` がその段に着いたところで `Passes.run` に
走らせます。パスを足すには、`Pipeline` に値を 1 つ書き、並びのどこかに置きます（Python・Lean の並びと
同じ場所に）。環境変数 `SABLE_CHECK_PASSES` があれば、SSA の上のパスの後ごとに `Ssa_build.check_ssa` で
確かめます。

## 2.4 Python と同じであることの確かめ方

`test/back/oracle.py` が Python 版を呼び、Quad JSON と、各構成のアセンブリ・全ダンプ・統計を書き出します。
`test/back/compare.sh` が同じ JSON を `sablec --run` で各構成にコンパイルして動かし、標準出力と終了コードを
期待値（例題の `.out` と `.code`、それ以外は Python の Quad インタプリタの結果）と比べます。
アセンブリとダンプも OCaml の後半（`test/back/backc.exe`）にかけて `cmp` で比べますが、
こちらは数えて報告するだけで、違っても失敗にはしません。
構成は `-O`/`-O0` × `irc`/`naive` × K=25/9 の 8 通りです（AArch64 と x86-64 でも K 最大/9 の
8 通りずつ比べます。[4 章](04-targets.md)）。Python は試験の時だけ使い、
OCaml のビルドは Python に依存しません。

入力は四種類です。

* `Sable/examples/*.pas` の全例題。
* `Sable/bench/big.py` の大きな手続き（命令が 900 を越えて長い分岐になる場合、スピルの多い場合）。
* `Sable/tests/props/gen.py` が作る乱数の Pascal プログラム。
* `test/back/genquad.exe` が作る乱数の Quad モジュール（前半が書かない形の IR）。4 番目の引数に
  `nested` を付けると、入れ子の手続きがスロットを共有するモジュール（レジスタ昇格の試験用）。

どの入力・どの構成でも振る舞いが一致し、今はアセンブリ・ダンプ・統計もバイト単位で一致しています。

## 2.5 性質テスト（QCheck）

`dune test test/back` で動きます（回数は環境変数 `SABLE_QCHECK_COUNT` で変えられます）。
乱数の Quad モジュールは `test/back/quadgen.ml` が作ります。前半が作るのと同じく φ のない、
同じ temp に何度も代入する形で、入口で全変数を初期化し、フレームのスロットを読み書きし、
補助の手続きを呼び、範囲検査（失敗すると実行時エラー 201）を含みます。
後ろ向きの辺は、ほかの命令が書かないカウンタが正の間だけ通るので、必ず停止します。

| テスト | 内容 |
|---|---|
| evaluate | 64 ビットのビット配列で書いた独立のモデル（加算器・筆算の乗除算）と `Quad.evaluate` が全演算で一致する |
| dominators | 乱数の CFG で、支配関係・直接支配者・支配辺境が総当たり（「a を除くと b に届かない」）と一致する |
| strict SSA | SSA 構築の後、各 temp の定義は一つで、すべての使用を支配し、φ の引数が先行ブロックと一致する |
| sequentialize | 乱数の並列コピーを順に並べた結果が並列の意味と同じで、コピーの数が「自明でないコピーの数 + 循環の数」に等しい（最小） |
| IRC | 乱数のコードで、全仮想 temp が K 色のどれかを持ち、定義とその後に生きている temp が同じレジスタを持たない |
| 解釈の不変 | tidy・SSA 構築・sccp・copyprop・dvnt・reassoc・gvn・dce・adce・dse・loadvn・divconst・divchecks・pre・scalar・loops・addrfold・optimize・SSA 脱出のそれぞれの後で、インタプリタの出力と終了コードが変わらず、SSA のパスの後は strict SSA のままである |
| JSON | 書いて読んで書くと同じ文字列になり、`show_function` も変わらない |
| 昇格 | `Quadgen.nested_gen` の、入れ子の手続きがスロットを共有するモジュールで、`Promote.promote` の後も、その後の SSA・`optimize`・SSA 脱出の後も解釈の結果が変わらない。番地を手続きに渡したスロットは昇格しない。半数以上のモジュールで何かが昇格すること（生成器がパスを試していること）も確かめる。`P.F.G0` は静的リンクを自分のスロット 5 に置き、その中に入れ子の `P.F.G0.H` があって、`H` はスロット 5 を読む鎖で `P.F` のスロットをループの中で読み書きし、自分自身か `P.F.G1` を呼ぶ。4 分の 1 以上のモジュールで `H` が外側のスロットを昇格すること、中間部の後で `H` がスロット 5 を入口のブロックでしか名指さないこと（鎖を 1 回だけ辿る）も確かめる |

## 2.6 Python と違うところ

出力が変わる違いはありません。Python の任意精度整数と `Int64` が分かれうる所は次のように揃えています。

- 即値は Python でも 64 ビットに収めます。`strength_reduce` の `i shl 63`（`i * -2^63`）、`2^63` 個を越える
  `case` の範囲、`Lo..Hi` のような部分範囲の検査（`<=u 2^64 - 1`、つまり `-1`）、Quad JSON の即値です
  （以前は Python が `9223372036854775808` のような範囲外の即値を作り、AArch64 では落ちていました）。
  `examples/wideranges.pas` がこれらを試します。
- `checkelim` の範囲（`bound_iv` の `n - 1`・`n + 1` と、定数の足し引き）は、Python の範囲が `Int64` を出て
  一回りして戻ってきたように見えないよう、128 ビットの 2 の補数（`Loopopts.Wide`）で数えます。
- `addrfold` の `a - (-2^63)` は、`Int64.neg` が `min_int` のままになる所を Python と同じに扱います。
- Quad JSON で呼び出しの引数の数が仮引数と違うとき（手で書いた JSON だけ）、Python の `zip` と同じく
  短い方に合わせます。負の temp のレジスタ名は Python のリストと同じく後ろから数えます。

残る違いは、即値と `off` 以外の JSON の数が 64 ビットを越えるとき、それに JSON の誤りの文面です（§2.2）。

---

[← 1. フロントエンド](01-front.md) ／ [目次](index.md) ／ [3. アセンブラ、リンカ、ドライバ →](03-asm-link.md)
