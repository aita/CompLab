/-
  SableProof：コンパイラの出す証明書の検査器と、その健全性の定理（doc/11-lean.md）。
    Mach（抽象機械）→ Liveness・Coloring・Remat（割付け）、Dom・SSA（SSA）、PCopy（並列コピー）、
    LL1（文法の LL(1) 性）、Fast・SSAFast（速い実装と、仕様との一致）、Cert・Check（証明書を読んで走らせる）。
  主な定理：`Sable.regalloc_sound`、`Sable.dom_sound`、`Sable.pcopy_sound`、`Sable.sequentialize_correct`、
  `Sable.ssa_use_dominated`、`Sable.checkSSAF_sound`、`Sable.LL1.sable_conflicts`。使う公理は propext・Classical.choice・Quot.sound の中だけ。
-/
import SableProof.Mach
import SableProof.Liveness
import SableProof.Remat
import SableProof.Coloring
import SableProof.Dom
import SableProof.Fast
import SableProof.SSA
import SableProof.SSAFast
import SableProof.PCopy
import SableProof.LL1
import SableProof.Cert
import SableProof.Check
