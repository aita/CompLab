/-
  Front：コンパイラの前半。ソース → 構文解析 → 意味解析 → 下降 → Quad IR。
  誤りは「行:桁: メッセージ」を一行に一つ並べた文字列（Python の `CompileError` と同じ）。
-/
import SableC.Parser
import SableC.Semant
import SableC.Lower
import SableC.QuadJson

namespace SableC.Front

/-- 前半：ソースから Quad IR のモジュールへ。誤りは位置つきの診断の並び
    （構文解析と下降は最初の一つ、意味解析は全てを位置順に）。 -/
def compile (src : String) : Except FrontError SableC.Module := do
  let prog ← parse src |>.mapError (fun d => [d])
  let info ← check prog
  lower info |>.mapError (fun d => [d])

/-- ソースファイルを読む：UTF-8 でなければ誤り（Python の `read_source`）。誤りは理由の文。 -/
def readSource (src : String) : IO (Except String String) := do
  match ← (IO.FS.readBinFile src).toBaseIO with
  | .error (.noFileOrDirectory ..) => return .error "No such file or directory"
  | .error e => return .error ((toString e).splitOn "\n").head!
  | .ok bytes =>
    match String.fromUTF8? bytes with
    | some s => return .ok s
    | none => return .error "not a UTF-8 text file"

end SableC.Front
