/-
  sablec：Lean だけで書いた Sable コンパイラ。ソースから RISC-V のアセンブリまで、Python を使わない。
    前半 SableC.Front.compile    ：ソース → 構文解析 → 意味解析 → 下降 → Quad IR
    後半 -O  SableC.Opt.compile  ：in-place・展開・昇格 → SSA → 最適化 →（検査器）→ SSA から出る
                                   → 命令選択 → IRC（検査器）→ emit
         -O0 SableC.Back.compile ：tidy → 命令選択 → IRC（証明済みの検査器で確かめる）→ emit
  Python 版（`python3 -m sable`、--target riscv64・--regalloc irc）と同じ振る舞いのプログラムを書く
  （同じ命令列とは限らない）。既定は Python と同じ -O。全体の形は doc/17-sablec.md §1。

  使い方: sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--k K] [--dump DUMP] [--stats] [--viz HTML]
                 [--cert JSON] [--verify] [--emit-quad JSON] [--skip PASSES] [--list-passes] [source]
  コマンド行は Python の argparse と同じに読む（`SableC.ArgParse`：頭だけの長いオプション、`--k=9`、
  `-cO`、値は Python の `int()`、誤りは使い方と `sablec: error: …` で終了コード 2）。
  -o を省くと prog.s（Python と同じく最後の拡張子を .s に替えた名前、`defaultOut`）に書く。
  誤りは ファイル:行:桁: メッセージ で標準エラーへ、終了コード 1。
  内部の誤り（-O の上限つきの繰り返しが上限に届く `fuelOut` など）は `sablec: internal error: …` を
  標準エラーへ、終了コード 1 で、.s は書かない（Python の捕まえない例外と同じ終了コード。§9.5）。
  試験用に、環境変数 `SABLEC_DEBUG_FUEL_OUT` があれば -O の最初の関数で `fuelOut` を呼ぶ
  （コマンド行は Python と同じに保つので、オプションにはしない）。

  ユニットを使うプログラムは、使う全てのユニットと一緒にコンパイルし、ユニットごとの .s
  （ユニット名の小文字 + .s、ランタイムなし）をプログラムの .s の隣に書く（Python の `__main__.py`）。
  `-c` はそのファイルだけ（ユニットでもプログラムでも）を、ランタイムなしの 1 つの .s にする。
  ユニットは、`uses` を書いたファイルのディレクトリ、次に `-I DIR` の順に探す。

  Python と同じ形の報告（doc/17-sablec.md §10）：
    --stats       関数ごとのパスの数を標準エラーへ（`名前 inplace=… quads=(…, …) … coalesced=…`）
    --cert JSON   検査器 sable-check の読む証明書（Python の `json.dumps` と同じ書き方）
    --verify      その証明書を、sable-check と同じ検査（`Sable.Check.run`）でその場で確かめる
    --viz HTML    アルゴリズムを再生するページ。型紙は Python 版と同じ `sable/viz/viewer.html` を、
                  ビルドの時に埋め込む（`include_str`。ファイルは 1 つだけ）
  --serve（HTTP サーバと Quad IR のインタプリタが要る）は Python 版だけ。
-/
import SableC.Front
import SableC.Back
import SableC.QuadJson
import SableC.ArgParse
import SableC.Opt.Pipeline
import SableProof.Check

/-- コマンド行の引数。 -/
structure Args where
  src : Option String := none
  out : Option String := none
  k : Option Int := none
  quad : Option String := none
  /-- -O（SSA と最適化）。既定は Python と同じく -O。 -/
  opt : Bool := true
  /-- `--dump` の値（読むのはソースを読んだ後。Python と同じ）。 -/
  dump : String := ""
  /-- `--skip` で外すパス（-O の段ごとの比較のため。Python と同じオプション）。 -/
  skip : String := ""
  /-- `--list-passes`：-O のパスを走る順に書いて終える。 -/
  listPasses : Bool := false
  /-- `-c`：このファイルだけをコンパイルする。 -/
  compileOnly : Bool := false
  /-- `-I DIR`：ユニットを探すディレクトリ（書いた順）。 -/
  search : Array String := #[]
  /-- `--stats`：関数ごとのパスの数を標準エラーへ。 -/
  stats : Bool := false
  /-- `--viz HTML`。 -/
  viz : Option String := none
  /-- `--cert JSON`。 -/
  cert : Option String := none
  /-- `--verify`：証明書を検査器で確かめる。 -/
  verify : Bool := false
  /-- Python だけのオプション（最初のもの）。 -/
  unsupported : Option String := none

/-- 使い方。 -/
def usage : String :=
  "usage: sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--k K] [--dump DUMP]\n" ++
  "              [--stats] [--viz HTML] [--cert JSON] [--verify]\n" ++
  "              [--emit-quad JSON] [--skip PASSES] [--list-passes] [source]"

/-- `-h`。 -/
def help : String :=
  usage ++ "\n\nSable to RISC-V (RV64IM), written in Lean only: compiles as python3 -m sable does.\n\n" ++
  "positional arguments:\n" ++
  "  source                a .pas program or unit\n\n" ++
  "options:\n" ++
  "  -h, --help            show this help message and exit\n" ++
  "  -o OUTPUT             write assembly here (default: next to the source, .s)\n" ++
  "  -c                    compile this file alone (a unit, or a program without its units) to assembly\n" ++
  "  -I DIR                look for units here too, after the source's directory\n" ++
  "  -O                    SSA optimisations (default)\n" ++
  "  -O0                   no SSA, no optimisation\n" ++
  "  --k K                 number of registers the allocator may use (9..25; default: all of them)\n" ++
  "  --dump DUMP           comma-separated stages to print: " ++ ",".intercalate SableC.Opt.stages ++ "\n" ++
  "  --stats               print what the passes did\n" ++
  "  --viz HTML            write a self-contained page that replays the algorithms\n" ++
  "  --cert JSON           write the certificate for the Lean checker\n" ++
  "  --verify              check the certificate with the Lean checker\n" ++
  "  --emit-quad JSON      write the Quad IR, as lowered, as JSON\n" ++
  "  --skip PASSES         leave these -O passes out (see --list-passes)\n" ++
  "  --list-passes         list the -O passes, in the order they run\n"

/-- Python の argparse が知っているオプション（その順に。頭の一致と "ambiguous option" は全てで決まるので、
    sablec がしないもの（`--target` など）もここに置く）。 -/
def options : Array SableC.ArgParse.OptSpec := #[
  ⟨["-h", "--help"], false⟩, ⟨["-o"], true⟩, ⟨["-c"], false⟩, ⟨["-I"], true⟩, ⟨["-O"], false⟩, ⟨["-O0"], false⟩,
  ⟨["--regalloc"], true⟩, ⟨["--target"], true⟩, ⟨["--k"], true⟩, ⟨["--dump"], true⟩, ⟨["--stats"], false⟩,
  ⟨["--viz"], true⟩, ⟨["--cert"], true⟩, ⟨["--verify"], false⟩, ⟨["--run"], false⟩, ⟨["--exe"], true⟩,
  ⟨["--toolchain"], true⟩, ⟨["--dynamic"], false⟩, ⟨["--dynamic-linker"], true⟩, ⟨["-rpath"], true⟩,
  ⟨["--interp"], false⟩, ⟨["--emit-quad"], true⟩, ⟨["--serve"], false⟩, ⟨["--port"], true⟩, ⟨["--skip"], true⟩,
  ⟨["--list-passes"], false⟩]

/-- `choices=` の誤り（Python 3.13 の文）。 -/
private def choice (i : Nat) (v : String) (cs : List String) : Except String Unit :=
  if cs.contains v then .ok ()
  else .error s!"argument {"/".intercalate options[i]!.names}: invalid choice: {SableC.ArgParse.pyRepr v} (choose from {", ".intercalate (cs.map SableC.ArgParse.pyRepr)})"

/-- `-h` を読んだしるし（`checkValue` がこれで読むのを止める）。 -/
def helpSentinel : String := "\x00help"

/-- 値の検査（Python の `type=int` と `choices=`）。読む順に呼ばれる。 -/
def checkValue (i : Nat) (v : Option String) : Except String Unit :=
  let v := v.getD ""
  match options[i]!.names.head! with
  | "-h" => .error helpSentinel             -- -h は読んだところで終わる（後の誤りは出ない）
  | "--regalloc" => choice i v ["irc", "naive"]
  | "--target" => choice i v ["riscv64", "aarch64", "x86_64"]
  | "--toolchain" => choice i v ["sable", "gnu"]
  | "--k" | "--port" =>
    if (SableC.ArgParse.pythonInt v).isSome then .ok ()
    else .error s!"argument {options[i]!.names.head!}: invalid int value: {SableC.ArgParse.pyRepr v}"
  | _ => .ok ()

/-- 1 つのアクションを引数に。 -/
def takeAction (a : Args) (i : Nat) (v : Option String) : Args :=
  let v' := v.getD ""
  let unsup (o : String) := { a with unsupported := a.unsupported <|> some o }
  match options[i]!.names.head! with
  | "-o" => { a with out := v }
  | "-c" => { a with compileOnly := true }
  | "-I" => { a with search := a.search.push v' }
  | "-O" => { a with opt := true }
  | "-O0" => { a with opt := false }
  | "--k" => { a with k := SableC.ArgParse.pythonInt v' }
  | "--dump" => { a with dump := v' }
  | "--emit-quad" => { a with quad := v }
  | "--skip" => { a with skip := v' }
  | "--list-passes" => { a with listPasses := true }
  | "--stats" => { a with stats := true }
  | "--viz" => { a with viz := v }
  | "--cert" => { a with cert := v }
  | "--verify" => { a with verify := true }
  -- Python の既定の値なら何もしない。--toolchain は --run がなければ効かない。--port は --serve がなければ
  | "--regalloc" => if v' == "irc" then a else unsup s!"--regalloc {v'}"
  | "--target" => if v' == "riscv64" then a else unsup s!"--target {v'}"
  | "--toolchain" | "--port" => a
  | o => unsup o

/-- コマンド行を読む。`.error` は argparse の誤り（使い方と `sablec: error: …`、終了コード 2）。
    `-h` は `.ok none`。 -/
def parseArgs (argv : List String) : Except String (Option Args) := do
  let p ← match SableC.ArgParse.parse options [[4, 5]] checkValue argv with
    | .ok p => pure p
    | .error e => if e == helpSentinel then return none else throw e
  if !p.extras.isEmpty then throw s!"unrecognized arguments: {" ".intercalate p.extras.toList}"
  let a := p.actions.foldl (fun a (i, v) => takeAction a i v) ({} : Args)
  if let some o := a.unsupported then throw s!"{o} is Python Sable's only (python3 -m sable)"
  -- Python は空の文字列を偽と見る：ファイルなし
  let nonempty (x : Option String) := x.filter (· != "")
  return some { a with src := p.positional, out := nonempty a.out, quad := nonempty a.quad,
                       cert := nonempty a.cert }

/-- 既定の出力の名前：Python の `Path(src).with_suffix(".s")` と同じく、ファイル名の最後の拡張子
    （先頭でも末尾でもない最後の `.` から）を `.s` に替える。拡張子がなければ足す。
    `a.pas` → `a.s`、`E.PAS` → `E.s`、`a.txt` → `a.s`、`a.b.c` → `a.b.s`、`.pas` → `.pas.s`、`a.` → `a..s`。 -/
def defaultOut (src : String) : String :=
  let parts := src.splitOn "/"
  let name := parts.getLast!
  let dir := String.intercalate "/" parts.dropLast
  let stem := match name.revPosOf '.' with
    | some i => if 0 < i.byteIdx && i.byteIdx + 1 < name.utf8ByteSize then name.extract 0 i else name
    | none => name
  (if parts.length > 1 then dir ++ "/" else "") ++ stem ++ ".s"

/-- ランタイム（crt0.s と rt.s）を外したモジュールだけの .s（Python の `Output.program`）。 -/
def withoutRuntime (asm : String) : String :=
  if asm.endsWith SableC.runtimeSource then asm.dropRight SableC.runtimeSource.length else asm

/-- 1 つのモジュールの .s（-O は `Opt.compile`、-O0 は `Opt.compileO0` = `Back.compile` の .s）と、
    段ごとのダンプ（-O0 は quad・asm・alloc だけ、Python と同じ）と、関数ごとの報告。
    `runtime` でなければランタイムを付けない（ユニットと `-c`）。 -/
def compileModule (opt : Bool) (cfg : SableC.Opt.Config) (m : SableC.Module) (runtime : Bool) :
    Except String SableC.Opt.Output := do
  let out ← if opt then SableC.Opt.compile m cfg else SableC.Opt.compileO0 m cfg
  return if runtime then out else { out with asm := withoutRuntime out.asm }

/-- Python の `html.escape`（引用符も）。 -/
def htmlEscape (s : String) : String :=
  s.foldl (init := "") fun acc c => match c with
    | '&' => acc ++ "&amp;"
    | '<' => acc ++ "&lt;"
    | '>' => acc ++ "&gt;"
    | '"' => acc ++ "&quot;"
    | '\'' => acc ++ "&#x27;"
    | c => acc.push c

/-- `--viz` の型紙 `sable/viz/viewer.html`（Python 版の `viz/page.py` が読むのと同じファイル）。
    ビルドの時に実行ファイルへ埋め込むので、sablec をどこへ写しても読めなくなることはない。
    Lake はこのファイルの変化を追わない（`viewer.html` を直したら `SableCMain.lean` を touch して
    作り直す）ので、`tests/sablec_report.sh` が、写した sablec の書くページが今の型紙を埋めたものかを確かめる。 -/
def viewerTemplate : String := include_str "../sable/viz/viewer.html"

/-- `--viz` のページ（Python の `viz/page.render`）：型紙の `@@TITLE@@` と `@@DATA@@` を埋める。 -/
def vizPage (template title source : String) (functions : Array SableC.PyJson.Value) : String :=
  let data := SableC.PyJson.Value.obj #[("title", .str title), ("source", .str source), ("functions", .arr functions)]
  let data := (data.render (ascii := false)).replace "</" "<\\/"
  (template.replace "@@TITLE@@" (htmlEscape title)).replace "@@DATA@@" data

/-- Python の `Path(src).name`。 -/
def baseName (src : String) : String :=
  if src == "." || src == "/" then "" else (src.splitOn "/").getLast!

/-- argparse の誤り：使い方と `sablec: error: …` を標準エラーへ、終了コード 2。 -/
def argError (msg : String) : IO UInt32 := do
  IO.eprintln usage
  IO.eprintln s!"sablec: error: {msg}"
  return 2

/-- `--dump` と `--skip` の値を確かめる（Python と同じく、ソースを読んだ後で）。 -/
def checkStagesAndPasses (a : Args) : Except String (List String × List String) := do
  let dumps := (a.dump.splitOn ",").filter (· != "")
  let bad := (dumps.filter (!SableC.Opt.stages.contains ·)).eraseDups.mergeSort (· < ·)
  if !bad.isEmpty then throw s!"unknown stage(s) {", ".intercalate bad}"
  let skip := (a.skip.splitOn ",").filter (· != "")
  let badp := skip.filter (!SableC.Opt.passNames.contains ·)
  if !badp.isEmpty then throw s!"unknown pass(es) {", ".intercalate badp}"
  return (dumps, skip)

/-- `--list-passes`：-O のパスの名前、段、説明を 1 行ずつ（Python と同じ書き方）。 -/
def listPasses (infos : List SableC.Opt.Info) : String :=
  let pad (s : String) (n : Nat) := s.pushn ' ' (n - s.length)
  String.join (infos.map fun i => s!"{pad i.name 12}{pad i.level.name 8}{i.doc}\n")

/-- 段ごとのダンプを標準出力へ：段ごとに、全てのモジュールの関数をまとめて（Python と同じ）。 -/
def printDumps (outs : Array SableC.Opt.Output) : IO Unit := do
  for s in SableC.Opt.stages do
    let fs := outs.foldl (fun acc o => acc ++ ((o.dumps.lookup s).getD #[])) #[]
    if outs.any (fun o => (o.dumps.lookup s).isSome) then
      IO.println s!"==== {s} ====\n{"\n\n".intercalate fs.toList}\n"

/-- `--verify`：証明書を、sable-check と同じ検査（`Sable.Check.run`）でその場で確かめる。Python は
    sable-check を走らせ、その標準出力と標準エラーをこちらの標準エラーへ書く。終了コードは 0 か 3。 -/
def verifyCertificate (certText : String) : IO UInt32 := do
  let r := Sable.Check.run certText
  for l in r.out ++ r.err do IO.eprintln l
  if r.code != 0 then
    IO.eprintln "certificate REJECTED"
    return 3
  IO.eprintln "certificate accepted"
  return 0

/-- `sablec [-h] [-o OUTPUT] [-c] [-I DIR] [-O | -O0] [--k K] [--dump DUMP] [--emit-quad JSON] [--skip PASSES] [source]`

    読む順は Python と同じ：コマンド行、K の範囲、ソースの有無、ソースを読む、--dump の段。
    次に前半（全てのユニットも）、全てのモジュールをコンパイルし、最後にファイルを書く。 -/
def main (argv : List String) : IO UInt32 := do
  -- 内部の誤り（panic）は、その場で終了コード 1 で終える（§9.5）。出力のファイルは全てを
  -- コンパイルした後で書くので、書かれない
  SableC.Opt.exitOnPanic
  let a ← match parseArgs argv with
    | .ok (some a) => pure a
    | .ok none => IO.print help; return 0
    | .error e => return ← argError e
  let k := a.k.getD 25
  if !(9 ≤ k && k ≤ 25) then return ← argError "--k must be between 9 and 25: a0..a7 are needed for every call"
  if a.listPasses then
    IO.print (listPasses SableC.Opt.passInfos)
    return 0
  let some src0 := a.src | return ← argError "a source file is required"
  -- Path(a.source)：文の中のファイル名は pathlib の綴り
  let src := SableC.Front.normPath src0
  let text ← match ← SableC.Front.readSource src with
    | .ok t => pure t
    | .error e => IO.eprintln s!"sablec: cannot read {src}: {e}"; return 1
  let (dumps, skip) ← match checkStagesAndPasses a with
    | .ok r => pure r
    | .error e => return ← argError e
  let cfg : SableC.Opt.Config := {
    k := k.toNat, skip, dumps,
    debugFuelOut := (← IO.getEnv "SABLEC_DEBUG_FUEL_OUT").isSome,
    debugBadColour := (← IO.getEnv "SABLEC_DEBUG_BAD_COLOUR").isSome,
    checkPasses := (← IO.getEnv "SABLE_CHECK_PASSES").isSome,
    -- Python は --viz があれば（空でも）記録を取る。書くのは空でないときだけ
    cert := a.cert.isSome || a.verify, trace := a.viz.isSome, verify := a.verify }

  -- プログラム（かユニット）と、それが使うユニット。-c ならファイル自身のものだけ
  let parts ← match ← SableC.Front.frontFile src text a.search.toList (full := !a.compileOnly) with
    | .ok ps => pure ps
    | .error e =>
      -- 前半の誤りは Python 版と同じ形：ファイル名:行:桁: メッセージ（ファイルは誤りのあるもの）
      for l in e.lines do IO.eprintln l
      return 1
  let some root := parts.head? | return 1
  -- 1 つのモジュールだけを、ランタイムなしで書くか（-c、またはファイルがユニット）
  let alone := a.compileOnly || root.isUnit
  let parts := if alone then [root] else parts
  if let some q := a.quad then
    let m := if let [p] := parts then p.module else SableC.Front.merge (parts.map (·.module))
    IO.FS.writeFile q (SableC.QuadJson.render m)

  -- 全てのモジュールをコンパイルしてから書く。ランタイムを持つのはプログラムの .s だけ
  let mut outs := #[]
  for p in parts do
    match compileModule a.opt cfg p.module (runtime := !alone && !p.isUnit) with
    | .error e =>
      IO.eprintln s!"sablec: {e}"
      return 1
    | .ok out => outs := outs.push out
  printDumps outs
  let reports := outs.foldl (fun acc o => acc ++ o.fns) #[]
  -- --stats：関数ごとに 1 行、標準エラーへ（Python と同じ）
  if a.stats then
    for r in reports do
      IO.eprintln (" ".intercalate (r.name :: r.stats.toList.map fun (k, v) => s!"{k}={v}"))

  let asmPath := a.out.getD (defaultOut src)
  for (p, o) in parts.zip outs.toList do
    -- 各ユニットの .s はプログラムの .s の隣に
    let path := if p.isUnit && !alone then
      SableC.Front.join (SableC.Front.parent asmPath) (p.name.toLower ++ ".s") else asmPath
    IO.FS.writeFile path o.asm
  if let some viz := a.viz.filter (· != "") then
    IO.FS.writeFile viz (vizPage viewerTemplate (baseName src) text (reports.filterMap (·.trace)))
  -- 証明書：Python の `json.dumps`（ensure_ascii）と同じ書き方
  let cert := SableC.PyJson.Value.obj #[("version", .int 1), ("functions", .arr (reports.filterMap (·.cert)))]
  let certText := if cfg.cert then cert.render (ascii := true) else ""
  if let some path := a.cert then IO.FS.writeFile path certText
  if a.verify then return ← verifyCertificate certText
  return 0
