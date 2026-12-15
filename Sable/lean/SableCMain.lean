/-
  sablec：Lean だけで書いた Sable コンパイラ。ソースから RISC-V のアセンブリまで、Python を使わない。
    前半 SableC.Front.compile ：ソース → 構文解析 → 意味解析 → 下降 → Quad IR
    後半 SableC.Back.compile  ：tidy → 命令選択 → IRC（証明済みの検査器で確かめる）→ emit
  Python 版の `-O0 --regalloc irc` と同じ段を持つ（SSA と最適化はない）。

  使い方: sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]
  -o を省くと prog.s（Python と同じく最後の拡張子を .s に替えた名前、`defaultOut`）に書く。誤りは 行:桁: メッセージ で標準エラーへ、終了コード 1。

  ユニットを使うプログラムは、使う全てのユニットと一緒にコンパイルし、ユニットごとの .s
  （ユニット名の小文字 + .s、ランタイムなし）をプログラムの .s の隣に書く（Python の `__main__.py`）。
  `-c` はそのファイルだけ（ユニットでもプログラムでも）を、ランタイムなしの 1 つの .s にする。
  ユニットは、`uses` を書いたファイルのディレクトリ、次に `-I DIR` の順に探す。
-/
import SableC.Front
import SableC.Back
import SableC.QuadJson
import SableC.Opt.Pipeline

/-- コマンド行の引数。 -/
structure Args where
  src : Option String := none
  out : Option String := none
  k : Nat := 25
  quad : Option String := none
  /-- -O（SSA と最適化）。既定は -O0。 -/
  opt : Bool := false
  /-- `--dump` の段（-O のとき）。 -/
  dumps : List String := []
  /-- `--skip` で外すパス（-O の段ごとの比較のため）。 -/
  skip : List String := []
  /-- `-c`：このファイルだけをコンパイルする。 -/
  compileOnly : Bool := false
  /-- `-I DIR`：ユニットを探すディレクトリ（書いた順）。 -/
  search : Array String := #[]

/-- 使い方の 1 行。 -/
def usage : String :=
  "usage: sablec prog.pas [-o prog.s] [-c] [-I DIR] [--k N] [--emit-quad out.json] [-O | -O0] [--dump STAGES] [--skip PASSES]"

/-- argparse が値と見ずにオプションと見る引数か：`-` で始まり、`-` だけでも負の数でもない。 -/
def optionLike (s : String) : Bool :=
  let isNum (t : String) := !t.isEmpty && t.all Char.isDigit
  s.startsWith "-" && s != "-" && !(isNum (s.drop 1)) &&
    !(match (s.drop 1).splitOn "." with
      | [i, f] => (i.isEmpty || isNum i) && isNum f
      | _ => false)

/-- コマンド行の引数を読む。値を取るオプションの値がなければ Python（argparse）と同じ文。 -/
def parseArgs : List String → Args → Except String Args
  | [], a => .ok a
  | o :: rest, a =>
    if o == "-O" then parseArgs rest { a with opt := true }
    else if o == "-O0" then parseArgs rest { a with opt := false }
    else if o == "-c" then parseArgs rest { a with compileOnly := true }
    else if o.startsWith "-I" && o.length > 2 then parseArgs rest { a with search := a.search.push (o.drop 2) }
    else if o == "-o" || o == "-I" || o == "--k" || o == "--emit-quad" || o == "--dump" || o == "--skip" then
      match rest with
      | v :: rest =>
        if optionLike v then .error s!"argument {o}: expected one argument"
        else match o with
          | "-o" => parseArgs rest { a with out := some v }
          | "-I" => parseArgs rest { a with search := a.search.push v }
          | "--k" => match v.toNat? with
            | some k =>
              if 9 ≤ k ∧ k ≤ 25 then parseArgs rest { a with k := k }
              else .error "--k must be between 9 and 25: a0..a7 are needed for every call"
            | none => .error s!"argument --k: invalid int value: '{v}'"
          | "--dump" =>
            let ds := (v.splitOn ",").filter (· != "")
            match ds.filter (!SableC.Opt.stages.contains ·) with
            | [] => parseArgs rest { a with dumps := ds }
            | bad => .error s!"unknown stage(s) {", ".intercalate bad}"
          | "--skip" =>
            let ps := (v.splitOn ",").filter (· != "")
            match ps.filter (!SableC.Opt.passNames.contains ·) with
            | [] => parseArgs rest { a with skip := ps }
            | bad => .error s!"unknown pass(es) {", ".intercalate bad}"
          | _ => parseArgs rest { a with quad := some v }
      | [] => .error s!"argument {o}: expected one argument"
    else if optionLike o then .error s!"unknown option '{o}'"
    else match a.src with
      | none => parseArgs rest { a with src := some o }
      | some _ => .error "only one source file"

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

/-- 1 つのモジュールの .s（-O0 は `Back.compile`、-O は `Opt.compile`）と、-O の段ごとのダンプ。
    `runtime` でなければランタイムを付けない（ユニットと `-c`）。 -/
def compileModule (a : Args) (m : SableC.Module) (runtime : Bool) :
    Except String (String × List (String × Array String)) := do
  if a.opt then
    let out ← SableC.Opt.compile m { k := a.k, skip := a.skip, dumps := a.dumps }
    return (if runtime then out.asm else withoutRuntime out.asm, out.dumps)
  match SableC.Back.compile m a.k (runtime := runtime) with
  | .ok asm => return (asm, [])
  | .error e => throw (toString e)

/-- `sablec prog.pas [-o prog.s] [-c] [-I DIR] [--k N] [--emit-quad out.json] [-O | -O0] [--dump STAGES] [--skip PASSES]` -/
def main (argv : List String) : IO UInt32 := do
  let a ← match parseArgs argv {} with
    | .ok a => pure a
    | .error e => IO.eprintln s!"sablec: {e}\n{usage}"; return 2
  let some src := a.src | IO.eprintln usage; return 2
  let text ← match ← SableC.Front.readSource src with
    | .ok t => pure t
    | .error e => IO.eprintln s!"sablec: cannot read {src}: {e}"; return 1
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
  if a.opt then
    let missing := SableC.Opt.unported.filter (!a.skip.contains ·)
    if !missing.isEmpty then
      IO.eprintln s!"sablec: -O is not complete yet: {", ".intercalate missing} not ported (add --skip with them to run the rest)"
      return 2
  -- 全てのモジュールをコンパイルしてから書く。ランタイムを持つのはプログラムの .s だけ
  let mut outs := #[]
  for p in parts do
    match compileModule a p.module (runtime := !alone && !p.isUnit) with
    | .error e =>
      IO.eprintln s!"sablec: {e}"
      return 1
    | .ok out => outs := outs.push out
  -- ダンプは段ごとに、全てのモジュールの関数をまとめて（Python と同じ）
  for s in SableC.Opt.stages do
    let fs := outs.foldl (fun acc (_, ds) => acc ++ ((ds.lookup s).getD #[])) #[]
    if outs.any (fun (_, ds) => (ds.lookup s).isSome) then
      IO.println s!"==== {s} ====\n{"\n\n".intercalate fs.toList}\n"
  let asmPath := a.out.getD (defaultOut src)
  for (p, (asm, _)) in parts.zip outs.toList do
    -- 各ユニットの .s はプログラムの .s の隣に
    let path := if p.isUnit && !alone then
      SableC.Front.join (SableC.Front.parent asmPath) (p.name.toLower ++ ".s") else asmPath
    IO.FS.writeFile path asm
  return 0
