/-
  sablec：Lean だけで書いた Sable コンパイラ。ソースから RISC-V のアセンブリまで、Python を使わない。
    前半 SableC.Front.compile ：ソース → 構文解析 → 意味解析 → 下降 → Quad IR
    後半 SableC.Back.compile  ：tidy → 命令選択 → IRC（証明済みの検査器で確かめる）→ emit
  Python 版の `-O0 --regalloc irc` と同じ段を持つ（SSA と最適化はない）。

  使い方: sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]
  -o を省くと prog.s（Python と同じく最後の拡張子を .s に替えた名前、`defaultOut`）に書く。誤りは 行:桁: メッセージ で標準エラーへ、終了コード 1。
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
  opt : Bool := false
  dumps : List String := []
  skip : List String := []

/-- 使い方の 1 行。 -/
def usage : String := "usage: sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]"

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
    else if o == "-o" || o == "--k" || o == "--emit-quad" || o == "--dump" || o == "--skip" then
      match rest with
      | v :: rest =>
        if optionLike v then .error s!"argument {o}: expected one argument"
        else match o with
          | "-o" => parseArgs rest { a with out := some v }
          | "--k" => match v.toNat? with
            | some k =>
              if 9 ≤ k ∧ k ≤ 25 then parseArgs rest { a with k := k }
              else .error "--k must be between 9 and 25: a0..a7 are needed for every call"
            | none => .error s!"argument --k: invalid int value: '{v}'"
          | "--dump" => parseArgs rest { a with dumps := (v.splitOn ",").filter (· != "") }
          | "--skip" => parseArgs rest { a with skip := (v.splitOn ",").filter (· != "") }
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

/-- `sablec prog.pas [-o prog.s] [--k N] [--emit-quad out.json]` -/
def main (argv : List String) : IO UInt32 := do
  let a ← match parseArgs argv {} with
    | .ok a => pure a
    | .error e => IO.eprintln s!"sablec: {e}\n{usage}"; return 2
  let some src := a.src | IO.eprintln usage; return 2
  let text ← match ← SableC.Front.readSource src with
    | .ok t => pure t
    | .error e => IO.eprintln s!"sablec: cannot read {src}: {e}"; return 1
  match ← SableC.Front.compileFile src text with
  | .error ds =>
    -- 前半の誤りは Python 版と同じ形：ファイル名:行:桁: メッセージ
    for d in ds do IO.eprintln s!"{src}:{d}"
    return 1
  | .ok m =>
    if let some q := a.quad then
      IO.FS.writeFile q (SableC.QuadJson.render m)
    if a.opt then
      let missing := SableC.Opt.unported.filter (!a.skip.contains ·)
      if !missing.isEmpty then
        IO.eprintln s!"sablec: -O is not complete yet: {", ".intercalate missing} not ported (add --skip with them to run the rest)"
        return 2
      match SableC.Opt.compile m { k := a.k, skip := a.skip, dumps := a.dumps } with
      | .error e =>
        IO.eprintln s!"sablec: {e}"
        return 1
      | .ok out =>
        for (s, fs) in out.dumps do
          IO.println s!"==== {s} ====\n{"\n\n".intercalate fs.toList}\n"
        IO.FS.writeFile (a.out.getD (defaultOut src)) out.asm
        return 0
    match SableC.Back.compile m a.k with
    | .error e =>
      IO.eprintln s!"sablec: {e}"
      return 1
    | .ok asm =>
      IO.FS.writeFile (a.out.getD (defaultOut src)) asm
      return 0
