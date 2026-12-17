/-
  SableC：Lean だけで書いた Sable コンパイラ sablec のライブラリの根（doc/17-sablec.md）。
  全てのモジュールを読み込む（`lake build` の既定の対象）。道筋は次のとおり：
    前半  Lexer → Parser → Semant → Lower（Front）                 ソース → Quad IR
    -O    Opt/Pipeline（in-place・展開・昇格 → SSA → 最適化 → SSA から出る）
    後半  Select → Regalloc → Emit（Back。-O では Opt/Post も）      Quad IR → RISC-V
  各段の検査器は SableProof にある（doc/11-lean.md）。
-/
import SableC.ArgParse
import SableC.Assem
import SableC.Ast
import SableC.Back
import SableC.Cfg
import SableC.Emit
import SableC.Front
import SableC.Lexer
import SableC.Liveness
import SableC.Lower
import SableC.Parser
import SableC.PyJson
import SableC.Quad
import SableC.QuadJson
import SableC.QuadRead
import SableC.Regalloc
import SableC.Runtime
import SableC.Select
import SableC.Semant
import SableC.Source
import SableC.Types
import SableC.Opt.Pipeline
import SableC.Opt.Report
