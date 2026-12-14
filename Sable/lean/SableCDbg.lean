import SableC.QuadRead
import SableC.Back
open SableC
def main (args : List String) : IO Unit := do
  let text ← IO.FS.readFile args[0]!
  let .ok m := QuadRead.parse text | IO.println "parse fail"
  let t0 ← IO.monoMsNow
  IO.println s!"parsed"
  for f in m.functions do
    let .ok f := Cfg.tidy f | IO.println "tidy fail"
    let .ok (instrs, nt) := Select.select f Assem.CALLEE | IO.println "sel fail"
    IO.println s!"{f.name} select {instrs.size} {(← IO.monoMsNow) - t0}"; (← IO.getStdout).flush
    let lo := Liveness.liveness instrs
    IO.println s!"live {lo.size} {(lo.foldl (· + ·.size) 0)} {(← IO.monoMsNow) - t0}"; (← IO.getStdout).flush
    let .ok r := Regalloc.allocate f.name instrs 25 nt 1000000 | IO.println "alloc fail"
    IO.println s!"alloc {r.rounds} {(← IO.monoMsNow) - t0}"; (← IO.getStdout).flush
    let result := Regalloc.applyColour r.code r.colour
    let cert := Regalloc.certificate r.code r.colour (Assem.colours 25).toOption.get! result
    IO.println s!"cert {cert.liveOut.length} {(← IO.monoMsNow) - t0}"; (← IO.getStdout).flush
    for (n, b) in Sable.regallocChecks cert do
      IO.println s!"{n} {b} {(← IO.monoMsNow) - t0}"; (← IO.getStdout).flush
