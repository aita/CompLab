/-
  Fuel：-O のパスの繰り返しが、どう止まるか（doc/17-sablec.md §9.5）。

  Opt/ の繰り返しは次の 4 通りで、黙って途中で止まるものはない。
  1. 集まり（ブロック、命令、関数）を 1 度ずつ回る `for x in xs`。
  2. Python も同じ回数で打ち切る `for _ in [0:N]`：`Pipeline.scalarPasses` の `fixpoint 10`、`Backend.mergeRounds`、
     `Inline.ROUNDS`、`Regalloc.maxRounds`（これだけは届けば誤り）。打ち切りは出力の一部。
  3. Python の `while` を写した `while`/`repeat`：作業リスト、不動点、書き換えのたびに数が減る
     繰り返し（`Loop.forIn` は下では `partial`）。止まることは Python と同じ論法によるので、
     それぞれの前に一言書く。止まらなければ（誤り）sablec は止まらない：出力が変わることはない。
  4. 止まることの証拠から決めた上限つきの繰り返し（支配木を上る、表を探す、連鎖をたどる）。
     形は `let bound := …; for step in [0:bound + 1] do if step == bound then return fuelOut "…"`：
     上限はブロック・定義・表の大きさ。上限に届くのは内部の誤りなので `fuelOut` で知らせる
     （Python ならそこで AssertionError や KeyError、または止まらない）。

  `fuelOut` は純粋な関数の奥（`Scalar.copyprop` の `find` のように、値を返し、あちこちから呼ばれる
  ものも）から呼ばれるので、`Except` を通さず、Lean の実行時の panic を使う。sablec は始めに
  `exitOnPanic` を呼んでおくので、panic は文を標準エラーに書いて終了コード 1 でプロセスを終える
  （Python の、捕まえない例外のトレースバックと同じ終了コード）。.s は全ての関数をコンパイルした
  後で書くので、書かれない。
-/
namespace SableC.Opt

/-- 上限つきの繰り返し（上の 4）が上限に届いた：上限は止まることの証拠から決めたので、届くのは
    内部の誤り。標準エラーに `sablec: internal error: …` と書く（`panic!` と違い、文に位置を
    付けない）。`exitOnPanic` の後なら、そこで終了コード 1 で終わる。
    `never_extract`：`fuelOut "Dom.preorder"` は閉じた項なので、印がなければコンパイラが初期化の
    ときに 1 度だけ評価する定数にしてしまい、panic は（初期化の間は文を書かないので）黙って
    起き、上限に届いても何も起きない。 -/
@[never_extract]
def fuelOut {α : Type} [Inhabited α] (what : String) : α :=
  panic s!"sablec: internal error: {what}: the loop did not end within its bound"

/-- これより後の panic（`fuelOut`、そして `a[i]!` などの内部の誤り）で、文を書いた後に終了コード 1
    でプロセスを終える（Lean の実行時の `lean_set_exit_on_panic`。既定では、panic は文を書いて
    既定の値で先へ進む）。 -/
@[extern c inline "(lean_set_exit_on_panic(#1), lean_io_result_mk_ok(lean_box(0)))"]
opaque setExitOnPanic (flag : Bool) : BaseIO Unit

/-- `setExitOnPanic true`：sablec の `main` の始めに呼ぶ。 -/
def exitOnPanic : BaseIO Unit := setExitOnPanic true

end SableC.Opt
