/-
  Front：コンパイラの前半。ソース → 構文解析 → 意味解析 → 下降 → Quad IR。
  誤りは位置つきの診断 `Diag` の並び `FrontError`（Python の `CompileError` と同じ並び）。
  表示（`ファイル名:行:桁: メッセージ`）は呼ぶ側がする。
-/
import SableC.Parser
import SableC.Semant
import SableC.Lower
import SableC.QuadJson

namespace SableC.Front

/-- 構文解析を済ませたプログラムの前半。誤りは位置つきの診断の並び
    （下降は最初の一つ、意味解析は全てを位置順に）。
    `unitFile id` は、`uses` の名前 `id`（小文字）のユニットのファイル `id.pas` があるか。 -/
def compileProgram (prog : A.Program) (unitFile : String → Bool) : Except FrontError SableC.Module := do
  -- sablec にユニットはない。Python の `use_units` は uses の最初の名前で必ず止まる
  -- （重複の誤りはそれより後の名前にしか出ず、投げた CompileError に捨てられる）。見つからなければ
  -- Python と同じ診断、見つかればユニットを読まずに断る（黙って uses を捨てはしない）。
  if let n :: _ := prog.uses then
    throw [if unitFile n.id
      then ⟨n.pos, s!"unit '{n.text}': units are not supported by sablec, compile with python3 -m sable"⟩
      else ⟨n.pos, s!"unit '{n.text}' not found"⟩]
  let info ← check prog
  lower info |>.mapError (fun d => [d])

/-- 前半：ソースから Quad IR のモジュールへ（構文解析の誤りは最初の一つ）。ユニットのファイルは
    ないものとする。ファイルから読むなら `compileFile`。 -/
def compile (src : String) (unitFile : String → Bool := fun _ => false) :
    Except FrontError SableC.Module := do
  compileProgram (← parse src |>.mapError (fun d => [d])) unitFile

/-- ファイル `path`（中身は `text`）の前半。ユニットはソースのディレクトリで探す
    （Python の `Units.load`：`Path(path).parent / (id + ".pas")` が通常のファイルか）。
    調べるのは `uses` の最初の名前だけで足りる（`compileProgram` を見よ）。 -/
def compileFile (path : String) (text : String) : IO (Except FrontError SableC.Module) := do
  match parse text with
  | .error d => return .error [d]
  | .ok prog =>
    let dir := (System.FilePath.mk path).parent.getD "."
    let found ← match prog.uses.head? with
      | some n => do
        match ← (dir / (n.id ++ ".pas")).metadata.toBaseIO with
        | .ok md => pure (md.type == .file)
        | .error _ => pure false
      | none => pure false
    return compileProgram prog fun _ => found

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
