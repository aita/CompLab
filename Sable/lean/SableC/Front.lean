/-
  Front：コンパイラの前半。ソース → 構文解析 → 意味解析 → 下降 → Quad IR（Python の `driver.py`）。
  本：doc/00-pipeline.md §1–§4、ユニットは doc/14-units.md §4–§7。
  誤りは位置つきの診断 `Diag` の並び `FrontError`（Python の `CompileError` と同じ並び）。
  表示（`ファイル名:行:桁: メッセージ`）は呼ぶ側がする。

  ユニット（付録 B §1、doc/14）を使うプログラムは、ユニットごとに 1 つ、プログラムに 1 つの
  Quad のモジュールになる。`frontFile` がユニットを探し、各ユニットの interface を 1 回だけ読み、
  各ユニットの implementation を調べ、それぞれを別のモジュールに下ろす（Python の `front_file`）。
  意味解析の表と記号（型・変数・手続き）は 1 回のコンパイルの全てのモジュールで分け合う
  （`Info.fresh`・`Info.withOwn`）。節の番号は全てのファイルで通しにする（`parseCompUnit`）。
-/
import SableC.Parser
import SableC.Semant
import SableC.Lower
import SableC.QuadJson

namespace SableC.Front

open Std (HashMap)

/-- 実数のライブラリ SysReal（`sable/runtime/sysreal.pas`）：実数を使う全てのモジュールが、書かずに
    使うユニット（doc/23-real.md）。ビルドの時に埋め込む。 -/
def realUnitSource : String := include_str "../../sable/runtime/sysreal.pas"

/-- いくつかのモジュールを 1 つに（Python の `driver.merge`、`--emit-quad` 用）。ラベルはもともと
    重ならない（ユニットのものは全て `U$` で始まる）。フレームのスロットの番号はモジュールごとなので、
    各モジュールのものを前のモジュールの番号の後ろにずらす。 -/
def merge (ms : List SableC.Module) (main : String := "sable_main") : SableC.Module := Id.run do
  let mut funcs : Array Function := #[]
  let mut data : Array Data := #[]
  let mut fsig : HashMap String FSig := {}
  let mut base := 0
  for m in ms do
    fsig := m.fsig.fold (fun s k v => s.insert k v) fsig
    let top := m.functions.foldl (fun t f => f.slots.foldl (fun t s => max t s.id) t) 0
    for f in m.functions do
      funcs := funcs.push (if base == 0 then f else
        { f with slots := f.slots.map fun s => { s with id := s.id + base },
                 blocks := f.blocks.map fun b => { b with body := b.body.map fun q =>
                   match q with
                   | .frameAddr d (some s) fb => .frameAddr d (some (s + base)) fb
                   | q => q } })
    data := data ++ m.data
    base := base + top
  return { functions := funcs, data, main, fsig }

/-- 前半：プログラムの文字列から Quad IR のモジュールへ（Python の `driver.front`）。
    ユニットは探さない：`uses` があれば、Python の `check`（ユニットを読む手段がない）と同じく
    最初の名前が `unit 'U' not found`。ファイルからなら `frontFile`。 -/
def compile (src : String) : Except FrontError SableC.Module := do
  let prog ← parse src |>.mapError (fun d => [d])
  if let n :: _ := prog.uses then throw [⟨n.pos, s!"unit '{n.text}' not found"⟩]
  let info ← check prog
  let m ← lower info |>.mapError (fun d => [d])
  if !info.reals then return m
  -- 実数を使うプログラムは SysReal と一緒に（Python の `front`）
  let (cu, _) ← parseCompUnit realUnitSource |>.mapError (fun d => [d])
  let .unit u := cu | throw [⟨⟨0, 0⟩, "SysReal is not a unit"⟩]
  let (sym, st) := (Checker.unitInterface u {}).run {}
  let _ := sym
  let st ← st.result
  let ((), st) := (Checker.unitImplementation u).run st
  let st ← st.result
  let r ← lower st.info |>.mapError (fun d => [d])
  return merge [m, r]

-- ------------------------------------------------------------------ パス

/-- Python の pathlib の綴り：`.` の部分、重なった `/`、末尾の `/` を除く。空なら `.`。 -/
def normPath (p : String) : String :=
  let parts := (p.splitOn "/").filter fun s => s != "" && s != "."
  let s := "/".intercalate parts
  if p.startsWith "/" then "/" ++ s else if s.isEmpty then "." else s

/-- `Path(p).parent`。 -/
def parent (p : String) : String :=
  let p := normPath p
  match (p.splitOn "/").dropLast with
  | [] => "."
  | [""] => "/"
  | ds => "/".intercalate ds

/-- `Path(d) / f`。 -/
def join (d f : String) : String := normPath (d ++ "/" ++ f)

/-- 通常のファイルか（Python の `Path.is_file`）。 -/
def isFile (p : String) : IO Bool := do
  match ← (System.FilePath.mk p).metadata.toBaseIO with
  | .ok md => return md.type == .file
  | .error _ => return false

/-- ソースファイルを読む：UTF-8 でなければ誤り（Python の `read_source`）。誤りは理由の文。 -/
def readSource (src : String) : IO (Except String String) := do
  match ← (IO.FS.readBinFile src).toBaseIO with
  -- Python の `OSError.strerror` と同じ文
  | .error (.noFileOrDirectory ..) => return .error "No such file or directory"
  | .error (.permissionDenied ..) => return .error "Permission denied"
  | .error (.inappropriateType _ 21 _) => return .error "Is a directory"
  | .error e => return .error ((toString e).splitOn "\n").head!
  | .ok bytes =>
    match String.fromUTF8? bytes with
    | some s => return .ok s
    | none => return .error "not a UTF-8 text file"

-- ------------------------------------------------------------------ ユニット

/-- 1 つのモジュール：プログラムか、ユニットの 1 つ（Python の `driver.Part`）。 -/
structure Part where
  /-- `program` か `unit` の見出しに書いた名前。 -/
  name : String
  path : String
  isUnit : Bool
  /-- 使うユニット（ユニットなら interface の uses）の名前、書いた順。 -/
  uses : List String
  module : SableC.Module

/-- 前半の誤り：診断と、その位置があるファイル（Python の `CompileError.path`）。 -/
structure Located where
  path : String
  diags : FrontError

/-- `ファイル名:行:桁: メッセージ` の行の並び。 -/
def Located.lines (e : Located) : List String := e.diags.map fun d => s!"{e.path}:{d}"

/-- interface を読み終えたユニット。 -/
private structure Loaded where
  ast : A.UnitDef
  path : String
  /-- interface を調べ終えた検査器（implementation はこの続き）。 -/
  st : CState
  /-- `Info.units` の添字。 -/
  sym : Nat

/-- 1 回のコンパイルのユニット（Python の `driver.Units`）。 -/
private structure Units where
  search : List String
  /-- false なら、使うユニットは `implementation` まで読む（`-c`）。 -/
  full : Bool
  /-- 全てのモジュールで分け合う表（最後に走った検査器のもの）。 -/
  shared : Info := {}
  /-- 次のファイルの節の番号の始め。 -/
  nextId : Nat := 0
  /-- 小文字のユニット名 → `order` の添字。 -/
  loaded : HashMap String Nat := {}
  /-- 読んだユニット。どれも、それが使うユニットより後。 -/
  order : Array Loaded := #[]
  /-- interface を読んでいる途中のユニット（外から内へ）。 -/
  stack : Array A.Name := #[]

/-- ユニットを読むモナド：ファイルを読み、誤りはファイルつきで止まる。 -/
private abbrev UnitsM := StateT Units (ExceptT Located IO)

private def fail {α} (path : String) (ds : FrontError) : UnitsM α := throw ⟨path, ds⟩

/-- 検査器を走らせる：誤りがあれば `path` のファイルのものとして止まる。分け合う表を進める。 -/
private def runChecker {α} (path : String) (m : CheckM α) (st : CState) : UnitsM (α × CState) := do
  let (a, st) := m.run st
  match st.result with
  | .error ds => fail path ds
  | .ok st =>
    modify fun us => { us with shared := st.info }
    return (a, st)

mutual

/-- `path` のファイルの `uses` の各ユニットを読む（2 度目の名前は読まない。誤りは検査器が出す）。
    返すのは小文字の名前 → `Info.units` の添字。 -/
private partial def loadUses (names : List A.Name) (path : String) : UnitsM (HashMap String Nat) := do
  let mut m : HashMap String Nat := {}
  for n in names do
    unless m.contains n.id do
      m := m.insert n.id (← load n path)
  return m

/-- `uses` の名前 `n`（`user` のファイルに書いたもの）のユニットを読む（Python の `Units.load`）。
    `n.id ++ ".pas"` を `user` のディレクトリ、次に `-I` の順に探す。 -/
private partial def load (n : A.Name) (user : String) : UnitsM Nat := do
  let us ← get
  if let some i := us.stack.findIdx? (·.id == n.id) then
    let cycle := (us.stack.extract i us.stack.size).toList
    let names := cycle.map (·.text) ++ [cycle.head!.text]
    fail user [⟨n.pos, s!"circular unit reference: {" -> ".intercalate names}"⟩]
  if let some l := us.loaded[n.id]?.bind (us.order[·]?) then return l.sym
  let fname := n.id ++ ".pas"
  let mut found := none
  for d in parent user :: us.search do
    if ← isFile (join d fname) then
      found := some (join d fname)
      break
  let some path := found | fail user [⟨n.pos, s!"unit '{n.text}' not found"⟩]
  let text ← match ← readSource path with
    | .ok t => pure t
    | .error _ => fail user [⟨n.pos, s!"cannot read {fname}: not a UTF-8 text file"⟩]
  let (cu, next) ← match parseCompUnit text (ifaceOnly := !us.full) us.nextId with
    | .ok r => pure r
    | .error d => fail path [d]
  modify fun us => { us with nextId := next }
  match cu with
  | .program _ => fail user [⟨n.pos, s!"{fname} is a program, not unit '{n.text}'"⟩]
  | .unit u =>
    if u.name.id != n.id then
      fail user [⟨n.pos, s!"{fname} declares unit '{u.name.text}', not '{n.text}'"⟩]
    return (← interface u path).sym

/-- ユニットの interface を読む（Python の `Units.interface`）：uses の各ユニットを読んでから、
    新しい検査器で interface を調べる。 -/
private partial def interface (u : A.UnitDef) (path : String) : UnitsM Loaded := do
  modify fun us => { us with stack := us.stack.push u.name }
  let loaded ← loadUses u.uses path
  modify fun us => { us with stack := us.stack.pop }
  let (sym, st) ← runChecker path (Checker.unitInterface u loaded) { info := (← get).shared.fresh }
  let l : Loaded := { ast := u, path, st, sym }
  modify fun us => { us with loaded := us.loaded.insert u.name.id us.order.size, order := us.order.push l }
  return l

end

/-- 読んだ名前のうち、読み終えたユニットの名前（宣言の綴り）。 -/
private def usesOf (names : List A.Name) : UnitsM (List String) := do
  let us ← get
  return names.filterMap fun n =>
    us.loaded[n.id]?.bind (us.order[·]?) |>.bind (us.shared.units[·.sym]?) |>.map (·.name)

/-- ユニットの implementation を調べる（interface の検査器の続き）。返すのはそのモジュールの Info。 -/
private def implementation (l : Loaded) : UnitsM (Part × Info) := do
  let st := { l.st with info := (← get).shared.withOwn l.st.info }
  let ((), st) ← runChecker l.path (Checker.unitImplementation l.ast) st
  return ({ name := l.ast.name.text, path := l.path, isUnit := true, uses := ← usesOf l.ast.uses,
            module := { functions := #[], data := #[] } }, st.info)

/-- SysReal を、このコンパイルのユニットとして調べて下ろす（Python の `real_unit`）。 -/
private def realUnit : UnitsM Part := do
  let path := "sysreal.pas"
  let (cu, next) ← match parseCompUnit realUnitSource (firstId := (← get).nextId) with
    | .ok r => pure r
    | .error d => fail path [d]
  modify fun us => { us with nextId := next }
  let .unit u := cu | fail path [⟨⟨0, 0⟩, "SysReal is not a unit"⟩]
  let (p, own) ← implementation (← interface u path)
  match lower ((← get).shared.withOwn own) with
  | .ok m => pure { p with module := m }
  | .error d => fail path [d]

/-- ソースファイル `path`（中身は `text`）の前半（Python の `front_file`）：プログラムなら、直接にも
    間接にも使う全てのユニットと一緒に（`full`）、ユニットならそれだけ、`full` でなければ（`-c`）
    ファイル自身のものだけ。先頭がファイル自身のモジュールで、ユニットはそれが使うユニットより後。
    誤りは、その位置があるファイルつき。 -/
def frontFile (path text : String) (search : List String := []) (full : Bool := true) :
    IO (Except Located (List Part)) := do
  let path := normPath path
  let go : UnitsM (List Part) := do
    let (cu, next) ← match parseCompUnit text with
      | .ok r => pure r
      | .error d => fail path [d]
    modify fun us => { us with nextId := next }
    let checked ← match cu with
      | .unit u =>
        let root ← implementation (← interface u path)
        let order := (← get).order.toList
        let rest := if full then order.filter (·.path != path) else []
        pure (root :: (← rest.mapM implementation))
      | .program prog =>
        let loaded ← loadUses prog.uses path
        let ((), st) ← runChecker path (Checker.program prog loaded) { info := (← get).shared.fresh }
        let root : Part := { name := prog.name, path, isUnit := false, uses := ← usesOf prog.uses,
                             module := { functions := #[], data := #[] } }
        let order := (← get).order.toList
        let rest := if full then order else []
        pure ((root, st.info) :: (← rest.mapM implementation))
    -- 全てを調べてから下ろす（Python と同じ）
    let shared := (← get).shared
    let parts ← checked.mapM fun (p, own) => do
      match lower (shared.withOwn own) with
      | .ok m => pure { p with module := m }
      | .error d => fail p.path [d]
    -- 実数を使うモジュールは SysReal を使う。SysReal はユニットを使わないので、最初のモジュールの
    -- すぐ後に置く（ユニットは、それが使うユニットより後）
    let reals := checked.map (·.2.reals)
    if !full || !reals.any id || parts.any (·.name == "SysReal") then return parts
    let parts := (parts.zip reals).map fun (p, r) => if r then { p with uses := p.uses ++ ["SysReal"] } else p
    let real ← realUnit
    return parts.take 1 ++ [real] ++ parts.drop 1
  match ← (go.run' { search := search.map normPath, full }).run with
  | .ok parts => return .ok parts
  | .error e => return .error e

end SableC.Front
