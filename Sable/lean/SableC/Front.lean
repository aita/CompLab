/-
  Front：コンパイラの前半。ソース → 構文解析 → 意味解析 → 下降 → Quad IR。
  誤りは「行:桁: メッセージ」を一行に一つ並べた文字列（Python の `CompileError` と同じ）。
-/
import SableC.Parser
import SableC.Semant
import SableC.Lower
import SableC.QuadJson

namespace SableC.Front

def compile (src : String) : Except String SableC.Module := do
  let prog ← match parse src with
    | .ok p => pure p
    | .error d => throw (showDiags [d])
  let info ← match check prog with
    | .ok i => pure i
    | .error ds => throw (showDiags ds)
  lower info

end SableC.Front
