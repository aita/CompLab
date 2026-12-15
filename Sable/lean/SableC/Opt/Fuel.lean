/-
  Fuel：-O のパスの繰り返しが、どう止まるか（doc/17-sablec.md §9.5）。

  Opt/ の繰り返しは次の 4 通りで、黙って途中で止まるものはない。
  1. 集まり（ブロック、命令、関数）を 1 度ずつ回る `for x in xs`。
  2. Python も同じ回数で打ち切る `for _ in [0:N]`：`Pipeline.scalar` の 10 周、
     `mergeLatchCopies` の 64 回、`inlineModule` の `ROUNDS`。打ち切りは Python と同じ出力の一部。
  3. Python の `while` を写した `while`/`repeat`：作業リスト、不動点、書き換えのたびに数が減る
     繰り返し（`Loop.forIn` は下では `partial`）。止まることは Python と同じ論法によるので、
     それぞれの前に一言書く。止まらなければ（誤り）sablec は止まらない：出力が変わることはない。
  4. 止まることの証拠から決めた上限つきの繰り返し（支配木を上る、表を探す、連鎖をたどる）：
     上限はブロック・定義・表の大きさ。上限に届くのは内部の誤りなので `fuelOut` で知らせる
     （Python ならそこで AssertionError や KeyError、または止まらない）。
-/
namespace SableC.Opt

/-- 上限つきの繰り返し（上の 4）が上限に届いた：上限は止まることの証拠から決めたので、届くのは
    内部の誤り。純粋な関数からは `panic!` で、標準エラーに `PANIC … internal error` と書く。 -/
def fuelOut {α : Type} [Inhabited α] (what : String) : α :=
  panic! s!"internal error: {what}: the loop did not end within its bound"

end SableC.Opt
