# 1. フロントエンド — `lib/front/`

この章は、ソースの文字列から Quad IR（[2章](02-ir-back.md)）を作るまでを OCaml にどう移したかを説明します。
言語の定義は Sable の[付録 A](../../Sable/doc/A-language.md)、ユニットの仕様は
[付録 B §1](../../Sable/doc/B-units-dynlink.md) です。アルゴリズムの説明は Sable の
[01-syntax](../../Sable/doc/01-syntax.md)・[02-semant](../../Sable/doc/02-semant.md)・
[03-quad](../../Sable/doc/03-quad.md)・[14-units](../../Sable/doc/14-units.md) にあるので、
ここでは **OCaml に移すときに決めたこと**と、**Python と同じ結果にするために気をつけたこと**を書きます。

| ファイル | Python | 中身 |
|---|---|---|
| `source.ml` | `source.py` | 位置、`Compile_error`、診断の並べ方と書き方、UTF-8、Python の `repr` |
| `lexer.ml` | `lexer.py` | 字句解析 |
| `ast.ml` | `ast.py` | 構文木 |
| `parser.ml` | `parser.py` | 再帰下降の構文解析（プログラムとユニット） |
| `ast_print.ml` | — | 構文木をソースに戻す（テストの往復用） |
| `types.ml` | `types.py` | 型、大きさと整列、代入可能性 |
| `semant.ml` | `semant.py` | 意味解析、組み込みルーチン、ユニットの interface/implementation |
| `lower.ml` | `lower.py` | Quad への変換 |
| `front.ml` | `driver.py` の前半 | 公開 API、ユニットの読み込み、`merge` |

目標は次の 2 つです。

- 同じソースから、Python の `--emit-quad` と**同じ Quad**（ブロックとスロットは番号順に並べて比べる）を作ること。
- 誤りのあるソースには、Python と**同じ診断**（`行:桁: メッセージ` の行。同じ順序、同じ文面）を出すこと。

## 1.1 公開 API

```ocaml
val Front.compile_string : string -> (Sable_ir.Quad.module_, string) result
val Front.compile_program :
  search:string list -> string -> ((string * Sable_ir.Quad.module_) list, string) result
val Front.compile_program_ex :
  ?full:bool -> search:string list -> string -> (Front.part list, string) result
val Front.merge : ?main:string -> Sable_ir.Quad.module_ list -> Sable_ir.Quad.module_
```

- `compile_string` は 1 つのプログラム（`uses` なし）を受け取り、誤りなら `"行:桁: メッセージ"` を改行で
  つないだ文字列を返します。どんな入力でも例外は外に出しません（想定外の例外は `internal error: …` に
  します）。
- `compile_program ~search path` はファイルを読み、使うユニットを全て探して、ファイル自身のモジュールを
  先頭に、続いて各ユニットを「使うユニットの後」の順（Python の順）に返します。誤りは
  `パス:行:桁: メッセージ` で、パスは誤りのあるファイルのものです。`search` は `-I` のディレクトリです。
- `compile_program_ex ~full:false` は `sablec -c` 用で、使うユニットは `implementation` の手前までしか
  読まず、ファイル自身の部品だけを返します（Python の `front_file(full=False)` と
  `parse_comp_unit(iface_only=True)`）。
- `merge` はインタプリタ用に複数のモジュールを 1 つにします（Python の `driver.merge`）。フレームの
  スロット番号をモジュールごとにずらします。与えたモジュールを書き換えます。

`Quad.module_` には Python の `Q.Module.exports` に当たる `exports` 欄があり、フロントエンドが埋めます
（ユニットなら `U$.init` と interface のルーチン・変数のラベル）。`Emit` はここにあるラベルを Python と
同じ場所で `.globl` にします。Python の Quad JSON はこの欄を書かないので、`Quadjson` も読み書きしません。

## 1.2 文字と字句

Python はソースを `read_text()` で読みます。つまり UTF-8 を復号し、改行を `\n` にそろえます
（universal newlines）。OCaml ではバイト列なので、`Source.decode_utf8` で**コードポイントの配列**にし、
`\r\n` と `\r` を `\n` にしてから字句解析します。桁はコードポイントで数えるので、日本語のコメントが
あっても Python と同じ桁になります。

字句は `Lexer.tok` のヴァリアントです。予約語は `KEYWORD of Kw.t`、記号は `SYM of Sym.t` で、
`Kw.t`・`Sym.t` は閉じたヴァリアント、綴りは `Kw.to_string`・`Sym.to_string` の 1 か所にあります
（`Sym.all` は長いものが先で、最長一致はこの並びを前から試すだけです）。構文解析は `KEYWORD Kw.Begin` や
`at_sym st [ Sym.Comma ]` のように構成子で照合し、「`'%s' expected`」の綴りだけを `to_string` で作ります。

整数定数は `Int64` で持ちます。`Lexer.INT of int64 option` の `None` は「`INT_MAX` を超える」の印で、
意味解析が `integer constant out of range` にします。Python は任意長の整数なので、診断の中で大きな数を
書くときは `Lexer.big_decimal` で 10 進の文字列を作ります。

Python と違うところ（意図した差）：

- 英字・数字は ASCII だけです。Python の `isalpha` は Unicode の文字も英字とみなしますが、Sable の
  言語定義は ASCII なので、その場合の診断は異なることがあります。
- 文字列の値は 1 文字 1 バイトです。255 を超えるコードポイントは、Python では `latin-1` の符号化で
  失敗しますが、OCaml では 255 に丸めます。

## 1.3 構文木：ヴァリアントと ID

構文木は OCaml のレコードとヴァリアントです。

```ocaml
type expr = { uid : int; pos : pos; e : edesc }
and edesc = Name of name | IntLit of int64 option | Field of expr * string * string
          | Index of expr * expr * bool | Call of expr * arg list
          | Unary of unop * expr | Binary of binop * expr * expr | ...
type stmt = { uid : int; pos : pos; s : sdesc }
```

演算子は文字列ではなくヴァリアント（`unop = Neg | Pos | Not`、`binop = Eq | Ne | ... | Shl | Shr`）で、
綴りは `Ast.unop_text`・`binop_text` にだけあります。意味解析の定数畳み込み（`Semant.fold`）と
`Ast_print` の優先順位は構成子の網羅的な照合です。Quad への変換の `Lower.rel`（比較）と `Lower.arith`
（算術）は、それぞれが扱わない演算子を最後のワイルドカード（`| op -> invalid_arg ...`、
`| op -> failwith ...`）で断るので、構成子を足しても型では漏れが分かりません。

Python の意味解析は、構文木の節を**同一性**（`id()`）で引く辞書（`info.types[e]` など）に結果を書きます。
OCaml の構造的な等しさでは同じ形の 2 つの式を区別できないので、式と文には構文解析のときに一意な番号
（どちらも `uid`、`Parser.fresh` で振る）を付け、副表は `(int, _) Hashtbl.t` にしています。
名前（`Ast.name`）は綴り `text` と小文字の `id` を持ちます。どの節の記録も位置を `pos` と呼び、
`name`・`ty`・`body`・`uses` などの欄は、いくつかの記録で同じ名前です（OCaml の型による欄の選択に任せ、
関数の引数に型を書いて、どの記録かを示します）。

`Ast_print` は構文木をソースに戻します。優先順位に応じて括弧を付け、`{$R±}` の指令も戻すので、
「構文木 → テキスト → 構文木」の往復をテストできます。

## 1.4 型：同一性を `==` で

Python の型は `PType` のオブジェクトで、同じ型かどうかを `is` で比べる箇所があります（宣言した
レコード型やポインタ型は、同じ形でも別の型）。OCaml では

```ocaml
type ty = Integer | Boolean | Char | Byte | ...
        | Record of { fields : ...; mutable ... } | Pointer of { mutable target : ty } | ...
```

とし、同一性は物理的な等しさ `==` で比べます。引数のない構成子は 1 つしかないので `==` で正しく比べられ、
レコードやポインタはインラインレコード（宣言ごとに 1 つ作られる）なので宣言ごとに別の型になります。
前方参照のポインタは `mutable target` を後から埋めます（`resolve_pointers`）。

Python では順序型でない型に `bounds` を呼ぶと例外になりますが、その経路は誤りの後にしか通らないので、
OCaml では `(0, 0)` を返して処理を続けます。

## 1.5 意味解析

`Semant.checker` が 1 つのモジュールの解析状態、`Semant.info` が結果です。`info` は Python の `Info` と
同じ欄を持ちます。節ごとの表（`types`・`consts`・`refs`・`calls` など）は `info.tables` に、モジュールごとの
一覧（`routines`・`globals`・`exports` など）は `info` に直接あります。表の鍵は `uid` です。

- **辞書の順序**。Python の `dict` は挿入順で、スコープの名前の順がそのまま `exports` などの順になります。
  OCaml ではスコープの名前の表（`names`）を `Ordered_table`（2.1 節）にしています。
- **評価順**。OCaml は関数の引数を右から評価します。Quad への変換で temp やブロックの番号を Python と
  同じにするため、命令を出す呼び出しは必ず `let` で順番に並べています。
- **誤り**。Python と同じく、誤りは集めておいて最後に位置順（同じ位置なら出た順）に並べて報告します
  （`Source.sort_diags` は安定な整列です）。

## 1.6 ユニット

ユニットは付録 B §1 のとおりです。

- **読み込み**（`front.ml`）。`uses U` は、使う側のファイルのディレクトリ、次に各 `-I` の順に `u.pas`
  を探します。見つからない・プログラムだった・別の名前のユニットだった・循環している、の誤りは
  `uses` の中の名前の位置に出します。パスは Python の `pathlib` と同じ形に正規化します。誤りのある
  ファイルのパスは `Located` 例外で運びます。各ユニットは 1 度だけ読み、interface を解析した順に
  `order` に積みます（これが「使うユニットの後」の順になります）。
- **表の共有**。全てのモジュールの `info` は副表を共有します（`Semant.share`）。あるユニットの interface
  の式の型や定数を、使う側の解析や変換からも引けるようにするためです。
- **`U.x`**。修飾名は構文上 `Field` です。意味解析で `U` がユニットだと分かったら、その `Field` の節に
  対して合成した `Name` の式を別表（`alias`）に登録し、型・定数・呼び出しの情報を `Field` の `uid` にも
  写します。`U` を値として使うと `unit 'U' used as a value` です。ユニット自身の中で `U.x` とは書けません。
- **スコープ**。`uses` で入る名前は、プログラム（またはユニット）の大域スコープの外側の層に入ります。
  後から使ったユニットの名前が前のものを隠し、ユニットが使うユニットの名前は使う側には見えません。
- **ラベル**（§1.5）。ユニット `U` の中では、ルーチンは宣言の綴りで `U$R`・`U$R.Q`、変数は小文字で
  `U$x`、型付き定数は `U$.C.k`・`U$.C.R.k`、文字列は `U$S.n`、初期化は `U$.init` と `U$.inited` です。
  `Lower.global_label` が変数と型付き定数のラベルを決めます。
- **初期化**。主プログラムは、使う全てのユニットの `U$.init` を順に呼びます。各 `U$.init` は
  `U$.inited` を見て 2 度目なら何もせず、自分の使うユニットの初期化を先に呼びます。

## 1.7 テスト

`dune test` の `test/front/test_front.ml` は Python なしで動きます。

- 固定の例：`examples/*.pas` が通ること、`test/front/bad/*.pas`（231 個の誤りのあるプログラム）と
  `test/front/units/*/` の診断が、Python で作った `.err` と同じこと。
- QCheck の性質（`FRONT_COUNT` で回数を変えられます）：字句解析の往復、構文解析の往復
  （`Gen_ast` の乱数の構文木を `Ast_print` で戻して読み直す）、型の正しいプログラム（`Gen_prog`）で
  意味解析が例外を出さず結果が決定的なこと、でたらめな入力で `compile_string` が `Error` を返し
  例外を出さないこと、など。

Python との比較は開発用のスクリプトで行います（Python は試験の神託としてだけ使います）。

- `test/front/front_vs_python.sh`：例、`lean` の例、ユニットの例、`bad/`、`units/` の全てについて、
  Quad（`quadnorm.py` で並びをそろえる）と診断を Python と比べます。
- `test/front/random_vs_python.py`：Sable の `tests/props/gen.py` の乱数プログラムで比べます。
- `test/identity/compare.sh`：両方の作った実行形式の振る舞いの比較（バイト列の違いは数えるだけ。[3章](03-asm-link.md)）。

---

[目次](index.md) ／ [2. Quad IR と中間・後半部 →](02-ir-back.md)
